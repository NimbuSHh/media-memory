import Foundation
import Dispatch

private final class WorkerPressureMonitor {
    private let source = DispatchSource.makeMemoryPressureSource(
        eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility)
    )

    init(notify: @escaping @Sendable (Bool, Bool) -> Void) {
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = source.data
            notify(event.contains(.critical), event.isDisjoint(with: [.warning, .critical]))
        }
        source.activate()
    }

    deinit { source.cancel() }
}

/// Audio, alignment and embeddings keep their serial lane. Independent visual
/// requests share a bounded gate, including interactive and background calls.
public actor ModelRuntime {
    private let configuration: ModelConfiguration
    private let credentials: ModelCredentials
    private let client: HTTPModelClient
    private let worker: MLXWorker?

    private let lightGate = AsyncOperationGate()
    private let heavyGate: AsyncOperationGate
    private var descriptionWidth: Int
    private var pressureMonitor: WorkerPressureMonitor?
    private var memoryConstrained = false
    private var criticalPressure = false
    private var idleCleanup: Task<Void, Never>?
    private var workerGeneration = 0
    private var lastWorkerUse = ContinuousClock.now
    nonisolated let initialDescriptionConcurrency: Int

    public init(
        configuration: ModelConfiguration,
        credentials: ModelCredentials,
        workRoot: URL
    ) throws {
        try configuration.validate()
        self.configuration = configuration
        self.credentials = credentials
        initialDescriptionConcurrency = PipelineOptions.sharedModelGate ? 1 : configuration.descriptionConcurrency
        descriptionWidth = initialDescriptionConcurrency
        heavyGate = AsyncOperationGate(capacity: initialDescriptionConcurrency)
        client = HTTPModelClient()
        if configuration.usesLocalWorker {
            guard let paths = configuration.localWorker else {
                throw ModelConfigurationError.missingLocalWorker
            }
            worker = try MLXWorker(
                configuration: .init(
                    forcedAlignerModelID: configuration.aligner.modelID,
                    embeddingModelID: configuration.embedding.modelID,
                    pythonLauncherPath: paths.pythonLauncherPath,
                    modelRootPath: paths.modelRootPath
                ),
                workRoot: workRoot
            )
        } else {
            worker = nil
        }
    }

    public init(
        configuration: ModelConfiguration,
        apiKey: String,
        workRoot: URL
    ) throws {
        try self.init(
            configuration: configuration,
            credentials: ModelCredentials(asr: apiKey, description: apiKey),
            workRoot: workRoot
        )
    }

    public func transcribe(audioURL: URL) async throws -> ModelTranscription {
        try await PipelineTiming.measure("asr_gate", id: "model") {
            try await lightGate.acquire(priority: .background)
        }
        do {
            guard configuration.asr.transport == .openAITranscription,
                  let endpointURL = configuration.asr.endpointURL else {
                throw ModelConfigurationError.invalidEndpoint(.asr)
            }
            let value = try await client.transcribe(
                endpointURL: endpointURL,
                apiKey: credentials.asr,
                audioURL: audioURL,
                modelID: configuration.asr.modelID
            )
            await lightGate.release()
            return value
        } catch {
            await lightGate.release()
            throw error
        }
    }

    public func align(audioURL: URL, text: String, language: String) async throws -> [AlignedToken] {
        try await PipelineTiming.measure("alignment_gate", id: "model") {
            try await lightGate.acquire(priority: .background)
        }
        do {
            let value: [AlignedToken]
            switch configuration.aligner.transport {
            case .localWorker:
                guard let worker else { throw ModelConfigurationError.missingLocalWorker }
                defer { scheduleWorkerCleanup() }
                value = try await worker.align(audioURL: audioURL, text: text, language: language)
            case .mediaMemoryAlignment:
                guard let endpointURL = configuration.aligner.endpointURL else {
                    throw ModelConfigurationError.invalidEndpoint(.aligner)
                }
                value = try await client.align(
                    endpointURL: endpointURL,
                    apiKey: credentials.aligner,
                    audioURL: audioURL,
                    text: text,
                    language: language,
                    modelID: configuration.aligner.modelID
                )
            default:
                throw ModelConfigurationError.unsupportedTransport(
                    .aligner,
                    configuration.aligner.transport
                )
            }
            await lightGate.release()
            return value
        } catch {
            await lightGate.release()
            throw error
        }
    }

    public func embed(
        text: String,
        imageURLs: [URL] = [],
        instruction: String
    ) async throws -> EmbeddingVector {
        try await embed(
            text: text,
            imageURLs: imageURLs,
            instruction: instruction,
            priority: .background,
            cancellationBehavior: .terminateProcess
        )
    }

    public func embedQuery(
        text: String,
        instruction: String
    ) async throws -> EmbeddingVector {
        try await embed(
            text: text,
            imageURLs: [],
            instruction: instruction,
            priority: .foreground,
            cancellationBehavior: .preserveProcess
        )
    }

    private func embed(
        text: String,
        imageURLs: [URL],
        instruction: String,
        priority: AsyncOperationPriority,
        cancellationBehavior: MLXWorkerCancellationBehavior
    ) async throws -> EmbeddingVector {
        try await PipelineTiming.measure("embedding_gate", id: "model") {
            try await lightGate.acquire(priority: priority)
        }
        do {
            let value: EmbeddingVector
            switch configuration.embedding.transport {
            case .localWorker:
                guard let worker else { throw ModelConfigurationError.missingLocalWorker }
                defer { scheduleWorkerCleanup() }
                value = try await worker.embed(
                    text: text,
                    imageURLs: imageURLs,
                    instruction: instruction,
                    cancellationBehavior: cancellationBehavior
                )
            case .mediaMemoryEmbedding:
                guard let endpointURL = configuration.embedding.endpointURL else {
                    throw ModelConfigurationError.invalidEndpoint(.embedding)
                }
                value = try await client.embed(
                    endpointURL: endpointURL,
                    apiKey: credentials.embedding,
                    text: text,
                    imageURLs: imageURLs,
                    instruction: instruction,
                    modelID: configuration.embedding.modelID
                )
            default:
                throw ModelConfigurationError.unsupportedTransport(
                    .embedding,
                    configuration.embedding.transport
                )
            }
            await lightGate.release()
            return value
        } catch {
            await lightGate.release()
            throw error
        }
    }

    public nonisolated func matchesModelSettings(
        _ other: ModelConfiguration, credentials proposed: ModelCredentials
    ) -> Bool {
        configuration.asr == other.asr && configuration.aligner == other.aligner &&
        configuration.embedding == other.embedding && configuration.description == other.description &&
        configuration.localWorker == other.localWorker && credentials == proposed
    }

    func setDescriptionConcurrency(_ value: Int) async {
        guard !PipelineOptions.sharedModelGate else { return }
        descriptionWidth = ModelConfiguration.boundedConcurrency(value)
        await heavyGate.setCapacity(descriptionWidth)
    }

    func shouldPrefetchSource() async -> Bool {
        guard !memoryConstrained else { return false }
        if let explicit = PipelineOptions.sourcePrefetch { return explicit }
        guard let url = configuration.description.endpointURL else { return false }
        return await client.observedLocalOMLX(url: url, model: configuration.description.modelID)
    }

    public func describe(
        kind: MediaKind = .video,
        images: [TimedImageInput],
        evidenceText: String
    ) async throws -> SegmentDescription {
        try await verifiedDescription(
            kind: kind, images: images, evidenceText: evidenceText, candidate: nil, verify: false
        ).value
    }

    func verifiedDescription(
        kind: MediaKind, images: [TimedImageInput], evidenceText: String,
        candidate: VerifiedDescription.Candidate?, verify: Bool, verifyLocal: Bool = false
    ) async throws -> VerifiedDescription {
        try await PipelineTiming.measure("description_gate", id: "model") {
            try await heavyGate.acquire(priority: .background)
        }
        do {
            guard configuration.description.transport == .openAIChatCompletion,
                  let endpointURL = configuration.description.endpointURL else {
                throw ModelConfigurationError.invalidEndpoint(.description)
            }
            let request = { @Sendable [client, credentials, configuration] in
                try await client.verifiedDescription(
                    endpointURL: endpointURL, apiKey: credentials.description, kind: kind,
                    images: images, evidenceText: evidenceText, modelID: configuration.description.modelID,
                    candidate: candidate, verify: verify,
                    localProof: { verifyLocal ? DescriptionProof.local(configuration) : nil }
                )
            }
            // A foreground comparison can pass queued library descriptions
            // between requests. Never interrupt an in-flight generation.
            let value: VerifiedDescription
            if PipelineOptions.sharesCullingGate(endpoint: endpointURL, width: descriptionWidth) {
                value = try await CullingAutoAnalyzer.gate.withPermit(operation: request)
            } else {
                value = try await request()
            }
            await heavyGate.release()
            return value
        } catch {
            await heavyGate.release()
            throw error
        }
    }

    deinit { idleCleanup?.cancel() }

    // Runs for the app and for standalone MCP clients. A timer owns neither the
    // runtime nor a pending inference. Keep the embedding model warm for search.
    private func scheduleWorkerCleanup() {
        if pressureMonitor == nil {
            pressureMonitor = WorkerPressureMonitor { [weak self] critical, normal in
                Task { await self?.handlePressure(critical: critical, normal: normal) }
            }
        }
        lastWorkerUse = .now
        workerGeneration &+= 1
        let generation = workerGeneration
        idleCleanup?.cancel()
        idleCleanup = Task(priority: .utility) { [weak self] in
            do {
                try await Task.sleep(for: .seconds(30))
                await self?.reclaimIdleWorker(generation: generation)
                try await Task.sleep(for: .seconds(90))
                await self?.reclaim(generation: generation, releaseAligner: true)
            } catch { return }
        }
    }

    public func trimPausedModels() async {
        await reclaim(generation: workerGeneration, releaseAligner: true)
    }

    private func reclaimIdleWorker(generation: Int) async {
        await reclaim(generation: generation, releaseAligner: memoryConstrained, stop: criticalPressure)
    }

    func handlePressure(critical: Bool, normal: Bool = false, now: ContinuousClock.Instant = .now) async {
        memoryConstrained = !normal
        criticalPressure = critical && !normal
        guard !normal else { return }
        let idle = lastWorkerUse.duration(to: now) >= .seconds(30)
        await reclaim(generation: workerGeneration, releaseAligner: idle, stop: critical && idle)
    }

    private func reclaim(generation: Int, releaseAligner: Bool, stop: Bool = false) async {
        guard let worker, generation == workerGeneration, await lightGate.acquireIfIdle() else { return }
        if generation == workerGeneration, !Task.isCancelled {
            if stop {
                workerGeneration &+= 1
                idleCleanup?.cancel()
                await worker.stop()
            } else {
                await worker.trimIfRunning(releaseAligner: releaseAligner)
            }
        }
        await lightGate.release()
    }

    public func stopDirectModels() async {
        do {
            try await lightGate.acquire(priority: .background)
        } catch {
            return
        }
        workerGeneration &+= 1
        idleCleanup?.cancel()
        if let worker { await worker.stop() }
        await lightGate.release()
    }
}

/// Source compatibility for extensions and tests written against V0.
public typealias LocalModelRuntime = ModelRuntime
