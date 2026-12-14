import Foundation

/// 逐个认领当前素材的片段，独立生成和提交。只在代表帧已归任务
/// 独占后放行下一份原片，保持单一原片缓存；暂停会等待所有子任务归还认领。
public actor DescriptionQueue {
    public typealias EventHandler = @Sendable (IndexingEvent) async -> Void

    private let database: MediaDatabase
    typealias FramesReady = @Sendable () async throws -> Void
    typealias Generator = @Sendable (SegmentIndexTarget, FramesReady?) async throws -> Void
    private let generate: Generator
    private let canAdvance: @Sendable (SegmentIndexTarget) async -> Bool
    private var concurrency: Int
    private let resize: @Sendable (Int) async -> Void
    private let sourceCache: LocalSourceCache

    public init(
        database: MediaDatabase,
        descriptionService: DescriptionService,
        sourceCache: LocalSourceCache
    ) {
        self.init(
            database: database, sourceCache: sourceCache,
            concurrency: descriptionService.initialConcurrency,
            canAdvance: { await descriptionService.canPrepareNextSource(after: $0) },
            resize: { await descriptionService.setConcurrency($0) }
        ) { target, ready in
            _ = try await descriptionService.description(for: target, onFramesReady: ready)
        }
    }

    init(
        database: MediaDatabase, sourceCache: LocalSourceCache, concurrency: Int,
        canAdvance: @escaping @Sendable (SegmentIndexTarget) async -> Bool = { _ in false },
        resize: @escaping @Sendable (Int) async -> Void = { _ in },
        generate: @escaping Generator
    ) {
        precondition(ModelConfiguration.descriptionConcurrencyRange.contains(concurrency))
        self.database = database
        self.sourceCache = sourceCache
        self.concurrency = concurrency
        self.generate = generate
        self.canAdvance = canAdvance
        self.resize = resize
    }

    /// Leave active jobs alone. Reducing the limit only stops new admissions.
    public func setConcurrency(_ value: Int) async {
        concurrency = PipelineOptions.sharedModelGate ? 1 : ModelConfiguration.boundedConcurrency(value)
        await resize(concurrency)
        notifyNewEvidence()
    }

    public func prepareQueue() async throws -> IndexingProgress {
        try await database.reconcileDescribeJobs()
        return try await database.describeProgress()
    }

    public func progress() async throws -> IndexingProgress {
        try await database.describeProgress()
    }

    public func retryFailed() async throws -> IndexingProgress {
        try await database.retryFailedJobs(kind: .describeSegment)
        return try await database.describeProgress()
    }

    /// 仅供应用级后台协调器在启动时调用；在线补队不会回收 running。
    public func recoverInterrupted() async throws -> IndexingProgress {
        try await database.recoverInterruptedJobs(kind: .describeSegment)
        return try await prepareQueue()
    }

    public func runUntilIdle(
        onEvent: EventHandler? = nil,
        onSourceUnavailable: SourceUnavailableHandler? = nil
    ) async throws -> IndexRunSummary {
        _ = try await prepareQueue()
        return try await runPreparedQueue(onEvent: onEvent, onSourceUnavailable: onSourceUnavailable)
    }

    private enum Signal: Sendable { case moreWork, finished }
    private enum Outcome: Sendable { case success, failed, obsolete }
    private var parked = false
    private var signals: AsyncStream<Signal>.Continuation?

    /// Evidence can arrive while all existing workers are awaiting HTTP. Wake
    /// the drain so a free slot need not wait for an unrelated response.
    public func notifyNewEvidence() {
        signals?.yield(.moreWork)
    }

    public func runPreparedQueue(
        onEvent: EventHandler? = nil,
        onSourceUnavailable: SourceUnavailableHandler? = nil
    ) async throws -> IndexRunSummary {
        guard signals == nil else {
            notifyNewEvidence()
            return IndexRunSummary(succeeded: 0, failed: 0)
        }
        let (events, signal) = AsyncStream<Signal>.makeStream()
        signals = signal
        parked = false
        defer {
            signal.finish()
            signals = nil
        }
        var iterator = events.makeAsyncIterator()
        return try await withThrowingTaskGroup(of: Outcome.self) { group in
            var succeeded = 0, failed = 0, active = 0
            while true {
                try Task.checkCancellation()
                while !parked && active < concurrency {
                    try Task.checkCancellation()
                    let source = await sourceCache.cachedAssetID()
                    guard !parked, case .target(let target) = try await database.claimNextDescribeJob(
                        restrictToAssetID: source
                    ) else { break }
                    // Even a cancelled child must start so that it can return its claim.
                    active += 1
                    group.addTask {
                        defer { signal.yield(.finished) }
                        return try await self.process(target, onEvent: onEvent, onSourceUnavailable: onSourceUnavailable)
                    }
                }
                guard active > 0 else { break }
                guard let event = await iterator.next(isolation: self) else { throw CancellationError() }
                if case .finished = event, let outcome = try await group.next() {
                    active -= 1
                    switch outcome {
                    case .success: succeeded += 1
                    case .failed: failed += 1
                    case .obsolete: break
                    }
                }
            }
            try Task.checkCancellation()
            return IndexRunSummary(succeeded: succeeded, failed: failed)
        }
    }

    private func process(
        _ target: SegmentIndexTarget, onEvent: EventHandler?,
        onSourceUnavailable: SourceUnavailableHandler?
    ) async throws -> Outcome {
        let claim = target.job.claimToken
        do {
            try Task.checkCancellation()
            try await database.updateIndexJob(claim: claim, stage: "describing")
            await publish(target: target, stage: "describing", onEvent: onEvent)
            let ready: FramesReady = { try await self.framesReady(for: target, onEvent: onEvent) }
            if concurrency > 1 {
                try await generate(target, ready)
            } else if onEvent != nil, await canAdvance(target) {
                try await sourceCache.serialDescription.withPermit { [generate] in
                    try await generate(target, ready)
                }
            } else {
                try await generate(target, nil)
            }
            await publish(target: target, stage: "described", onEvent: onEvent)
            return .success
        } catch where Task.isCancelled || error is CancellationError {
            await sourceCache.cancelStaging()
            try await returnToQueue(claim)
            throw CancellationError()
        } catch let unavailable as SourceUnavailableError {
            // Publish the circuit state before the app can restart the lane.
            switch await resolveSourceDisposition(onSourceUnavailable, unavailable) {
            case .park:
                // Close admission before a sibling can pick up the returned job.
                parked = true
                try await returnToQueue(claim, stage: "source_unavailable")
                return .obsolete
            case .failJob:
                return try await recordFailure(target, unavailable, onEvent)
            }
        } catch MediaDatabaseDerivationError.descriptionInputChanged {
            try await returnToQueue(claim, stage: "input_changed")
        } catch MediaDatabaseDerivationError.missingTarget, DescriptionServiceError.missingSegment {
            try await returnToQueue(claim, stage: "target_unavailable")
        } catch MediaDatabaseDerivationError.staleClaim {
            return .obsolete
        } catch {
            return try await recordFailure(target, error, onEvent)
        }
        return .obsolete
    }

    private func framesReady(for target: SegmentIndexTarget, onEvent: EventHandler?) async throws {
        try Task.checkCancellation()
        try await database.updateIndexJob(claim: target.job.claimToken, stage: MediaDatabase.framesReadyStage)
        let id = target.asset.id
        let released: Bool
        do {
            released = try await sourceCache.removeIfUnused(assetID: id) { [database] in
                try await !database.hasActiveProcessingWork(
                    assetID: id, requiresEvidence: true, requiresDescriptions: true, sourceOnly: true
                )
            }
        } catch {
            // The normal lane teardown retries cleanup and reports persistent
            // errors. Early removal is optional once the frames are independent.
            try Task.checkCancellation()
            PipelineTiming.mark("source_release_deferred", id: id)
            return
        }
        if released {
            await publish(target: target, stage: "source_released", onEvent: onEvent)
            notifyNewEvidence()
        }
    }

    private func recordFailure(
        _ target: SegmentIndexTarget, _ error: Error, _ onEvent: EventHandler?
    ) async throws -> Outcome {
        guard try await fail(target.job.claimToken, message: error.localizedDescription) else { return .obsolete }
        await publish(target: target, stage: "describe_failed", onEvent: onEvent)
        return .failed
    }

    private func returnToQueue(
        _ claim: JobClaimToken,
        stage: String = "paused"
    ) async throws {
        do {
            try await database.returnIndexJobToQueue(claim: claim, stage: stage)
        } catch MediaDatabaseDerivationError.staleClaim {
            // Recovery or deletion already invalidated this execution.
        }
    }

    private func fail(_ claim: JobClaimToken, message: String) async throws -> Bool {
        do {
            try await database.failIndexJob(claim: claim, message: message)
            return true
        } catch MediaDatabaseDerivationError.staleClaim {
            // A newer attempt owns the job; the old execution cannot fail it.
            return false
        }
    }

    private func publish(
        target: SegmentIndexTarget,
        stage: String,
        onEvent: EventHandler?
    ) async {
        guard let onEvent, let progress = try? await database.describeProgress() else { return }
        await onEvent(
            IndexingEvent(
                assetID: target.asset.id,
                assetName: target.asset.filename,
                segmentOrdinal: target.segment.ordinal,
                stage: stage,
                progress: progress
            )
        )
    }
}
