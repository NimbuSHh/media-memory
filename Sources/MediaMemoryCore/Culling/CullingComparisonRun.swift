import Foundation

public enum CullingComparisonStage: String, Codable, Sendable {
    case nominate, decide, scan, challenge, detail, relocalize, verify, finished
}

public struct CullingComparisonPlan: Equatable, Sendable {
    public var memberIDs: [String]
    public var mode: CullingComparisonTaskMode
    public var anchorID: String?
    public var pairedRequestID: String?
    public var detailTargets: [CullingComparisonDetailTarget]
    public var nativeOverviewOnly: Bool
}

struct CullingComparisonDetailJob: Codable, Equatable, Sendable {
    var memberIDs: [String]
    var targets: [CullingComparisonDetailTarget]
}

/// A bounded, serializable search journal. No filesystem, transport or database is owned by this value.
/// Persist the dispatched value before sending a request, and commit the response with a generation CAS.
public struct CullingComparisonRun: Codable, Sendable, Identifiable {
    public static let version = "comparative-culling-v2-joint"
    public var id: String
    public var generation: Int64
    public var scopeID: String
    public var scopeRevision: String
    public var constraintRevision: Int64?
    public var memberIDs: [String]
    public var sourceFingerprints: [String: String]
    public var status: CullingComparisonStatus
    public var stage: CullingComparisonStage
    public var reason: String?
    public var usedRequests: Int
    public var budget: Int
    public var activeSeconds: Double
    public var timeBudget: Double
    public var pendingRequest: CullingComparisonRequest?
    public var lastRequestID: String?
    public var records: [CullingComparisonRecord]
    public var primaryCandidates: [String]
    public var distinctMomentIDs: [String]
    public var unresolvedIDs: [String]
    public var unavailableIDs: [String]
    public var searchComplete: Bool
    public var verifyAlternatives: Bool
    public var referenceID: String?
    public var scanRound: Int
    public var renderingRevisions: [String: String]
    public var nativeRenderingIDs: [String]
    public var replacementEdges: [CullingReplacementEdge]
    public var contextRevision: String?
    /// Results from the latest request are committed together with its journal.
    /// Optional fields preserve the ability to read pre-joint runs.
    public var latestAnalysisResults: [CullingAnalysisResult]?
    public var attemptedScoringIDs: [String]?
    public var attemptedTechnicalReviewIDs: [String]?
    /// Source checks required before persisting a zero-call reuse step.
    var reusedSourceIDs: [String]?

    var pool: [String]
    var blocks: [[String]]
    var blockIndex: Int
    var nominated: [[String]]
    var ballotIndex: Int?
    var scanReferenceID: String?
    var challengeQueue: [String]
    var disputedIDs: [String]
    var referenceConfirmed: Bool
    var verificationIndices: [Int]
    var verificationIndex: Int
    var detailJob: CullingComparisonDetailJob?
    var attemptedDetailPairs: [String]
    var completedDetailPairs: [String]

    public init(id: String = UUID().uuidString, generation: Int64 = 1, scopeID: String = UUID().uuidString,
                scopeRevision: String, memberIDs: [String], sourceFingerprints: [String: String],
                constraintRevision: Int64? = nil, verifyAlternatives: Bool = false,
                requestLimit: Int? = nil) throws {
        guard (2...60).contains(memberIDs.count), Set(memberIDs).count == memberIDs.count,
              memberIDs.allSatisfy({ sourceFingerprints[$0]?.isEmpty == false }) else { throw CullingComparisonError.invalidScope }
        self.id = id; self.generation = generation; self.scopeID = scopeID; self.scopeRevision = scopeRevision
        self.constraintRevision = constraintRevision; self.memberIDs = memberIDs; self.sourceFingerprints = sourceFingerprints
        self.status = .queued; self.stage = memberIDs.count > 6 ? .nominate : .decide
        self.reason = nil; self.usedRequests = 0; self.budget = max(0, min(Self.requestBudget(memberCount: memberIDs.count), requestLimit ?? Int.max))
        self.activeSeconds = 0; self.timeBudget = memberIDs.count > 6 ? 900 : 300
        self.pendingRequest = nil; self.lastRequestID = nil; self.records = []
        self.primaryCandidates = []; self.distinctMomentIDs = []; self.unresolvedIDs = memberIDs
        self.unavailableIDs = []; self.searchComplete = false; self.verifyAlternatives = verifyAlternatives
        self.referenceID = nil; self.scanRound = 0; self.renderingRevisions = [:]; self.nativeRenderingIDs = []
        self.replacementEdges = []; self.contextRevision = nil; self.pool = memberIDs; self.blocks = Self.chunks(memberIDs, size: 6)
        self.blockIndex = 0; self.nominated = []; self.ballotIndex = nil; self.scanReferenceID = nil
        self.challengeQueue = []; self.disputedIDs = []; self.referenceConfirmed = false
        self.verificationIndices = []; self.verificationIndex = 0; self.detailJob = nil
        self.attemptedDetailPairs = []; self.completedDetailPairs = []
    }

    public static func requestBudget(memberCount: Int) -> Int {
        guard memberCount > 6 else { return 6 }
        var count = memberCount, nominations = 0
        while count > 6 { let calls = (count + 5) / 6; nominations += calls; count = 2 * calls }
        return min(64, 2 * nominations + 2 * ((memberCount - 1 + 4) / 5) + 6)
    }

    public var coveredCount: Int { memberIDs.count - Set(unresolvedIDs).union(unavailableIDs).count }
    public var isRunnable: Bool { [.queued, .running].contains(status) && pendingRequest == nil && stage != .finished }
    /// A finished search with conflicting opinions is a result for the user,
    /// not an invitation to repeat the same observations with more budget.
    public var awaitsUserChoice: Bool {
        status == .partial && stage == .finished && unavailableIDs.isEmpty
            && !records.isEmpty && !searchComplete
    }
    public var canContinueAnalysis: Bool {
        [.paused, .partial, .failed, .cancelled].contains(status) && !awaitsUserChoice
    }

    public mutating func pause() {
        guard status == .queued || status == .running else { return }
        generation += 1; status = .paused; pendingRequest = nil; reason = "已暂停，已完成比较仍保留。"
    }
    public mutating func cancel() { generation += 1; status = .cancelled; pendingRequest = nil; reason = "已取消，未采用迟到结果。" }
    /// Unknown in-flight work remains charged. An explicit continuation is the only way to add budget.
    public mutating func resume(additionalBudget: Int = 0, generation newGeneration: Int64? = nil) {
        guard status != .stale && status != .completed && !awaitsUserChoice else { return }
        generation = newGeneration ?? (generation + 1)
        pendingRequest = nil
        unavailableIDs = [] // An explicit continuation may follow restoration of an offline source.
        budget += max(0, min(64, additionalBudget))
        if additionalBudget > 0 { timeBudget += memberIDs.count > 6 ? 900 : 300 }
        status = .queued; reason = nil
        if stage == .finished { stage = memberIDs.count > 6 ? .scan : .decide; ballotIndex = nil
            if let referenceID { startScan(reference: referenceID, countRound: false) } else { pool = readable(memberIDs) } }
    }
    public mutating func markInterrupted() { if pendingRequest != nil { pendingRequest = nil; status = .partial; reason = "interrupted" } }
    public mutating func markStale(_ message: String) {
        generation += 1; status = .stale; pendingRequest = nil; reason = message
        searchComplete = false; unresolvedIDs = memberIDs; replacementEdges = []
    }
    public mutating func fail(_ message: String, serviceFailure: Bool = false) {
        lastRequestID = pendingRequest?.id ?? lastRequestID; pendingRequest = nil
        status = serviceFailure ? .paused : .failed; reason = message
    }
    public mutating func exhaust() { status = .partial; reason = "budgetExhausted"; pendingRequest = nil; refreshSummary() }

    /// Advances zero-cost structural steps before returning at most one model request plan.
    public mutating func nextPlan() -> CullingComparisonPlan? {
        reusedSourceIDs = nil
        guard let plan = plannedStep() else { return nil }
        guard usedRequests < budget, activeSeconds < timeBudget else { exhaust(); return nil }
        return plan
    }

    private mutating func plannedStep() -> CullingComparisonPlan? {
        guard isRunnable else { return nil }
        if let first = ballotIndex, records.indices.contains(first) {
            let request = records[first].request
            return .init(memberIDs: Self.permuted(request.memberIDs), mode: request.mode, anchorID: request.anchorID,
                         pairedRequestID: request.id, detailTargets: stage == .detail ? detailJob?.targets ?? [] : [],
                         nativeOverviewOnly: stage == .relocalize)
        }
        for _ in 0..<100 {
            switch stage {
            case .nominate:
                if blockIndex >= blocks.count {
                    let interleaved = (0..<2).flatMap { column in
                        nominated.compactMap { $0.indices.contains(column) ? $0[column] : nil }
                    }
                    pool = orderedUnique(interleaved)
                    if pool.isEmpty { pool = readable(memberIDs) }
                    if pool.count > 6 { blocks = Self.chunks(pool, size: 6); blockIndex = 0; nominated = []; continue }
                    stage = .decide; continue
                }
                let block = readable(blocks[blockIndex])
                if block.count < 2 { nominated.append(block); blockIndex += 1; continue }
                return plan(block, .nominate)
            case .decide:
                let candidates = readable(pool)
                guard candidates.count >= 2 else { finishUnverifiable(candidates); return nil }
                return plan(candidates, .decide)
            case .scan:
                guard let referenceID else { finishUnverifiable([]); return nil }
                if blockIndex >= blocks.count { finishScan(); if !isRunnable { return nil }; continue }
                let candidates = readable([referenceID] + blocks[blockIndex]).filter { $0 != referenceID }
                guard !unavailableIDs.contains(referenceID) else { finishUnverifiable(readable(memberIDs)); return nil }
                if candidates.isEmpty { blockIndex += 1; continue }
                // Keep the original blocks/order. Only omit a whole request if
                // two independent, current observations already settled every
                // reference/member relation. Nomination alone never qualifies.
                if candidates.allSatisfy({ hasConfirmedRelation(referenceID, $0) }) {
                    reusedSourceIDs = orderedUnique((reusedSourceIDs ?? []) + [referenceID] + candidates)
                    blockIndex += 1; continue
                }
                var input = candidates
                input.insert(referenceID, at: min(blockIndex % (input.count + 1), input.count))
                return plan(input, .challenge, anchor: referenceID)
            case .challenge:
                guard let referenceID else { finishUnverifiable([]); return nil }
                challengeQueue = readable(challengeQueue).filter { $0 != referenceID }
                if challengeQueue.isEmpty { finishChallenges(); if !isRunnable { return nil }; continue }
                return plan([referenceID] + Array(challengeQueue.prefix(5)), .challenge, anchor: referenceID)
            case .detail, .relocalize:
                guard let job = detailJob, readable(job.memberIDs).count == 2 else { finishUnverifiable(primaryCandidates); return nil }
                return .init(memberIDs: job.memberIDs, mode: .decide, anchorID: nil, pairedRequestID: nil,
                             detailTargets: stage == .detail ? job.targets : [], nativeOverviewOnly: stage == .relocalize)
            case .verify:
                if verificationIndex >= verificationIndices.count { finish(); return nil }
                let first = verificationIndices[verificationIndex]
                guard records.indices.contains(first), recordIsCurrent(records[first]) else { verificationIndex += 1; continue }
                let request = records[first].request
                return .init(memberIDs: Self.permuted(request.memberIDs), mode: request.mode, anchorID: request.anchorID,
                             pairedRequestID: request.id, detailTargets: [], nativeOverviewOnly: false)
            case .finished: return nil
            }
        }
        fail("比较状态无法继续，请重新发起该范围的比较。")
        return nil
    }

    /// Called only after decoding/validating inputs; callers must durably save this before sending.
    public mutating func dispatch(_ request: CullingComparisonRequest) throws {
        guard isRunnable, request.memberIDs.allSatisfy({ memberIDs.contains($0) }),
              request.id != lastRequestID, !records.contains(where: { $0.request.id == request.id }),
              contextRevision == nil || contextRevision == request.contextRevision,
              usedRequests < budget, activeSeconds < timeBudget else { throw CullingComparisonError.staleRequest }
        contextRevision = request.contextRevision
        usedRequests += 1; pendingRequest = request; status = .running
        for image in request.images where !image.sourcePixelDetail { renderingRevisions[image.assetID] = image.renderingRevision }
    }

    public mutating func accept(_ response: CullingComparisonResponse, requestID: String, generation expected: Int64) throws {
        guard generation == expected, status == .running, let request = pendingRequest, request.id == requestID else { throw CullingComparisonError.staleRequest }
        try CullingComparisonProtocol.validate(response, request: request)
        pendingRequest = nil; lastRequestID = request.id
        let record = CullingComparisonRecord(request: request, response: response)
        records.append(record)
        switch stage {
        case .nominate:
            let choices = response.primaryCandidates.isEmpty ? seeds(readable(request.memberIDs)) : response.primaryCandidates
            nominated.append(choices); blockIndex += 1
        case .scan:
            inspectScan(record); blockIndex += 1
        case .decide, .challenge, .detail, .relocalize:
            if let first = ballotIndex {
                ballotIndex = nil
                completePair(first: records[first], second: record)
            } else {
                ballotIndex = records.count - 1
                if stage == .decide { primaryCandidates = response.primaryCandidates }
            }
        case .verify:
            verificationIndex += 1
        case .finished: throw CullingComparisonError.staleRequest
        }
        refreshSummary()
        if status == .running && stage == .finished { finish() }
        // A final scan/verification may finish without another request. Settle it
        // before persistence sees an exhausted running state and pauses the run.
        if status == .running && (usedRequests >= budget || activeSeconds >= timeBudget) { _ = nextPlan() }
    }

    public mutating func noteUnavailable(_ ids: [String]) {
        unavailableIDs = orderedUnique(unavailableIDs + ids.filter { memberIDs.contains($0) })
        refreshSummary()
    }

    /// A native RAW render changed the geometry: discard old ROI and ask again on the new overview.
    mutating func relocalizeNative(_ ids: [String], revisions: [String: String]) {
        nativeRenderingIDs = orderedUnique(nativeRenderingIDs + ids)
        for (id, value) in revisions { renderingRevisions[id] = value }
        ballotIndex = nil; stage = .relocalize
        refreshSummary()
    }

    private func plan(_ ids: [String], _ mode: CullingComparisonTaskMode, anchor: String? = nil) -> CullingComparisonPlan {
        .init(memberIDs: ids, mode: mode, anchorID: anchor, pairedRequestID: nil, detailTargets: [], nativeOverviewOnly: false)
    }
    private func readable(_ ids: [String]) -> [String] { ids.filter { !unavailableIDs.contains($0) } }
    private func orderedUnique(_ ids: [String]) -> [String] { var seen = Set<String>(); return ids.filter { seen.insert($0).inserted } }
    private func ordered(_ ids: Set<String>) -> [String] { memberIDs.filter { ids.contains($0) } }
    private func seeds(_ ids: [String]) -> [String] { ids.count > 1 ? [ids[0], ids[ids.count - 1]] : ids }
    static func chunks(_ values: [String], size: Int) -> [[String]] {
        stride(from: 0, to: values.count, by: size).map { Array(values[$0..<min($0 + size, values.count)]) }
    }
    static func permuted(_ ids: [String]) -> [String] { ids.count < 2 ? ids : Array(ids.dropFirst()) + [ids[0]] }
    private func recordIsCurrent(_ record: CullingComparisonRecord) -> Bool {
        record.request.images.allSatisfy { renderingRevisions[$0.assetID] == $0.renderingRevision }
    }
    private func isNativeSupported(_ relation: CullingComparisonRelation, record: CullingComparisonRecord) -> Bool {
        guard relation.criterion == .technical else { return true }
        return [relation.a, relation.b].allSatisfy { id in
            relation.evidenceRefs.contains { ref in
                ref.id == id && record.request.images.indices.contains(ref.imageIndex)
                    && record.request.images[ref.imageIndex].sourcePixelDetail
            }
        }
    }
    private func samePairEvidence(_ first: CullingComparisonRecord, _ second: CullingComparisonRecord) -> Bool {
        first.request.id != second.request.id && second.request.pairedRequestID == first.request.id
            && first.request.evidenceRevision == second.request.evidenceRevision
            && first.request.requestKey != second.request.requestKey
            && recordIsCurrent(first) && recordIsCurrent(second)
    }

    /// A missing, unknown or conflicting second vote never endorses the first vote.
    /// Single challenge observations may cover the search, but never create replacement edges.
    private func supportedRelation(_ a: String, _ b: String,
                                   in current: [CullingComparisonRecord]) -> CullingComparisonRelation? {
        let pair = Set([a, b])
        guard let latest = current.last(where: {
            $0.request.mode != .nominate && pair.isSubset(of: Set($0.request.memberIDs))
        }), let relation = latest.response.relations.first(where: { Set([$0.a, $0.b]) == pair }),
              relation.needsDetail.isEmpty, isNativeSupported(relation, record: latest),
              relation.isDecisive || relation.verdict == .different_value else { return nil }
        if let firstID = latest.request.pairedRequestID {
            guard let first = current.first(where: { $0.request.id == firstID }), samePairEvidence(first, latest),
                  let prior = first.response.relations.first(where: { $0.pairKey == relation.pairKey }),
                  prior.needsDetail.isEmpty, isNativeSupported(prior, record: first),
                  prior.verdict == relation.verdict, prior.preferredID == relation.preferredID else { return nil }
        }
        return relation
    }

    private func hasConfirmedRelation(_ reference: String, _ member: String) -> Bool {
        let current = records.filter(recordIsCurrent)
        let pair = Set([reference, member])
        guard let latest = current.last(where: {
            $0.request.mode != .nominate && pair.isSubset(of: Set($0.request.memberIDs))
        }), let firstID = latest.request.pairedRequestID,
              let first = current.first(where: { $0.request.id == firstID }),
              samePairEvidence(first, latest),
              pair.allSatisfy({ id in
                  first.response.assessments.first(where: { $0.id == id })?.status == .observed
                      && latest.response.assessments.first(where: { $0.id == id })?.status == .observed
              }), let relation = supportedRelation(reference, member, in: current) else { return false }
        return relation.verdict == .equivalent || relation.verdict == .different_value
            || relation.preferredID == reference
    }

    private mutating func completePair(first: CullingComparisonRecord, second: CullingComparisonRecord) {
        let compatible = samePairEvidence(first, second)
        let common = compatible ? Set(first.response.primaryCandidates).intersection(second.response.primaryCandidates) : []
        let union = Set(first.response.primaryCandidates).union(second.response.primaryCandidates)
        let candidates = !common.isEmpty ? ordered(common) : ordered(union)
        switch stage {
        case .decide:
            primaryCandidates = candidates
            referenceID = candidates.first ?? readable(pool).first
            referenceConfirmed = !common.isEmpty
            disputedIDs = common.isEmpty ? ordered(union.isEmpty ? Set(pool) : union) : []
            if memberIDs.count > 6, let referenceID { startScan(reference: referenceID) }
            else { concludeOrRequestDetails() }
        case .challenge:
            let processed = Set(first.request.memberIDs).subtracting([first.request.anchorID].compactMap { $0 })
            challengeQueue.removeAll { processed.contains($0) }
            if let next = candidates.first, !common.isEmpty {
                referenceID = next; primaryCandidates = candidates; referenceConfirmed = true
                // Candidate intersection alone does not resolve a challenger's direct relation.
                let current = records.filter(recordIsCurrent)
                for id in first.request.memberIDs where id != next && !candidates.contains(id) {
                    if let relation = supportedRelation(next, id, in: current),
                       relation.verdict == .different_value || relation.verdict == .equivalent || relation.preferredID == next {
                        disputedIDs.removeAll { $0 == id }
                    } else { disputedIDs = orderedUnique(disputedIDs + [id]) }
                }
                disputedIDs.removeAll { candidates.contains($0) }
            } else {
                disputedIDs = orderedUnique(disputedIDs + first.request.memberIDs)
                referenceConfirmed = false
            }
        case .relocalize:
            if let targets = symmetricTargets(first.response.relations + second.response.relations,
                                              ids: first.request.memberIDs) {
                detailJob?.targets = targets; stage = .detail
            } else { reason = "原生渲染下未能定位双方主体，保留待核对。"; status = .partial; stage = .finished; refreshSummary() }
        case .detail:
            if let job = detailJob { completedDetailPairs.append(CullingComparisonDigest.of(job.memberIDs.sorted())) }
            detailJob = nil
            if let next = candidates.first, !common.isEmpty {
                let changed = referenceID != next
                referenceID = next; primaryCandidates = candidates; referenceConfirmed = true
                if memberIDs.count > 2 && (changed || !compatible) {
                    if scanRound < 2 { startScan(reference: next) }
                    else { status = .partial; stage = .finished; reason = "新细节改变首选，尚有成员待你判断。" }
                } else { concludeOrRequestDetails() }
            } else { referenceConfirmed = false; status = .partial; stage = .finished; reason = "原尺寸比较仍有分歧。" }
        default: break
        }
    }

    private mutating func startScan(reference: String, countRound: Bool = true) {
        stage = .scan; scanReferenceID = reference
        if countRound { scanRound += 1 }
        blocks = Self.chunks(memberIDs.filter { $0 != reference }, size: 5); blockIndex = 0
        challengeQueue = []; ballotIndex = nil
    }
    private mutating func inspectScan(_ record: CullingComparisonRecord) {
        guard let anchor = record.request.anchorID else { return }
        for relation in record.response.relations {
            guard relation.a == anchor || relation.b == anchor else { continue }
            let other = relation.a == anchor ? relation.b : relation.a
            if relation.verdict == .undetermined || relation.preferredID == other || !relation.needsDetail.isEmpty
                || !isNativeSupported(relation, record: record) {
                challengeQueue = orderedUnique(challengeQueue + [other])
            }
        }
        challengeQueue = orderedUnique(challengeQueue + record.response.assessments.filter { $0.status == .unresolved }.map(\.id))
    }
    private mutating func finishScan() {
        challengeQueue = orderedUnique(challengeQueue + disputedIDs).filter { $0 != referenceID }
        if !challengeQueue.isEmpty { stage = .challenge; ballotIndex = nil }
        else { concludeOrRequestDetails() }
    }
    private mutating func finishChallenges() {
        if referenceID != scanReferenceID, let referenceID {
            if scanRound < 2 { startScan(reference: referenceID) }
            else { status = .partial; stage = .finished; reason = "两轮扫描后首选仍在变化，已有候选已保存。" }
        } else { concludeOrRequestDetails() }
    }

    private func symmetricTargets(_ relations: [CullingComparisonRelation], ids: [String]) -> [CullingComparisonDetailTarget]? {
        guard ids.count == 2 else { return nil }
        var targets: [CullingComparisonDetailTarget] = []
        var subjects: Set<String>?
        for id in ids {
            let candidates = relations.flatMap(\.needsDetail).filter { $0.id == id }
            var unique: [CullingComparisonDetailTarget] = []
            for target in candidates where !unique.contains(target) { unique.append(target) }
            let labels = Set(unique.map { $0.subject.trimmingCharacters(in: .whitespacesAndNewlines) })
            guard !unique.isEmpty, unique.count <= 2, !labels.contains(""), subjects == nil || subjects == labels else { return nil }
            subjects = labels
            targets += unique
        }
        return targets
    }
    private mutating func concludeOrRequestDetails() {
        refreshSummary()
        let current = records.filter(recordIsCurrent)
        for record in current.reversed() {
            for relation in record.response.relations where !relation.needsDetail.isEmpty || !isNativeSupported(relation, record: record) {
                guard relation.a == referenceID || relation.b == referenceID else { continue }
                let ids = ordered(Set([relation.a, relation.b]))
                let key = CullingComparisonDigest.of(ids.sorted())
                guard !attemptedDetailPairs.contains(key), let targets = symmetricTargets([relation], ids: ids) else { continue }
                attemptedDetailPairs.append(key); detailJob = .init(memberIDs: ids, targets: targets)
                stage = .detail; ballotIndex = nil; return
            }
        }
        if verifyAlternatives && referenceConfirmed && stage != .verify {
            verificationIndices = records.indices.filter { index in
                let record = records[index]
                return record.request.mode == .challenge && record.request.anchorID == referenceID
                    && record.request.pairedRequestID == nil && recordIsCurrent(record)
                    && !records.contains { $0.request.pairedRequestID == record.request.id }
            }
            verificationIndex = 0
            if !verificationIndices.isEmpty { stage = .verify; return }
        }
        finish()
    }
    private mutating func finishUnverifiable(_ candidates: [String]) {
        primaryCandidates = candidates; status = .partial; reason = "unverifiable"; stage = .finished; refreshSummary()
    }
    private mutating func finish() {
        refreshSummary()
        stage = .finished
        searchComplete = referenceConfirmed && !primaryCandidates.isEmpty
            && unresolvedIDs.isEmpty && unavailableIDs.isEmpty
        status = searchComplete ? .completed : .partial
        if reason == nil && !searchComplete { reason = "仍有候选、技术细节或比较分歧待核对。" }
    }

    private mutating func refreshSummary() {
        let current = records.filter(recordIsCurrent)
        distinctMomentIDs = ordered(Set(current.flatMap { $0.response.distinctMomentIDs }))
        var unresolved = Set(unavailableIDs)
        // An earlier unresolved assessment stays visible until a later observation exists.
        for id in memberIDs {
            if current.reversed().compactMap({ $0.response.assessments.first { $0.id == id } }).first?.status == .unresolved {
                unresolved.insert(id)
            }
        }
        let protected = Set(distinctMomentIDs).union(primaryCandidates)
        if let referenceID {
            for member in memberIDs where member != referenceID && !protected.contains(member) {
                let relation = supportedRelation(referenceID, member, in: current)
                let clear = relation?.verdict == .equivalent || relation?.preferredID == referenceID
                let different = relation?.verdict == .different_value
                if different { if !distinctMomentIDs.contains(member) { distinctMomentIDs.append(member) } }
                else if !clear { unresolved.insert(member) }
            }
        } else { unresolved.formUnion(memberIDs) }
        // Unresolved or contradictory native issues may not be hidden simply because a photo was nominated.
        for record in current {
            for relation in record.response.relations where !relation.needsDetail.isEmpty || !isNativeSupported(relation, record: record) {
                let laterClear = supportedRelation(relation.a, relation.b, in: current) != nil
                if !laterClear { unresolved.formUnion([relation.a, relation.b]) }
            }
            if let paired = record.request.pairedRequestID,
               let first = current.first(where: { $0.request.id == paired }) {
                for relation in first.response.relations + record.response.relations {
                    if supportedRelation(relation.a, relation.b, in: current) == nil {
                        unresolved.formUnion([relation.a, relation.b])
                    }
                }
            }
        }
        if !referenceConfirmed { unresolved.formUnion(primaryCandidates) }
        unresolved.formUnion(disputedIDs.filter { $0 != referenceID && !primaryCandidates.contains($0) })
        unresolvedIDs = ordered(unresolved)
        replacementEdges = verifiedEdges(current)
    }

    private func verifiedEdges(_ current: [CullingComparisonRecord]) -> [CullingReplacementEdge] {
        var edges: [CullingReplacementEdge] = []
        var opposed = Set<String>()
        let distinct = Set(distinctMomentIDs), unresolved = Set(unresolvedIDs)
        for second in current {
            guard let paired = second.request.pairedRequestID,
                  let first = current.first(where: { $0.request.id == paired }), samePairEvidence(first, second) else { continue }
            for relation in second.response.relations {
                guard relation.isDecisive, relation.substitutable == .yes, isNativeSupported(relation, record: second),
                      let prior = first.response.relations.first(where: { $0.pairKey == relation.pairKey }),
                      prior.isDecisive, prior.substitutable == .yes, prior.verdict == relation.verdict,
                      prior.preferredID == relation.preferredID, isNativeSupported(prior, record: first) else { continue }
                let pair = ordered(Set([relation.a, relation.b]))
                let keeper = relation.preferredID ?? pair[0]
                let alternative = keeper == relation.a ? relation.b : relation.a
                guard !distinct.contains(alternative), !unresolved.contains(alternative) else { continue }
                guard let latest = supportedRelation(keeper, alternative, in: current),
                      latest.verdict == relation.verdict, latest.preferredID == relation.preferredID,
                      latest.substitutable == .yes else { continue }
                if edges.contains(where: { $0.keeperID == alternative && $0.alternativeID == keeper }) { opposed.insert(relation.pairKey) }
                edges.append(.init(keeperID: keeper, alternativeID: alternative,
                    sourceFingerprints: [keeper: sourceFingerprints[keeper]!, alternative: sourceFingerprints[alternative]!],
                    evidenceRevision: second.request.evidenceRevision, requestIDs: [first.request.id, second.request.id],
                    reason: relation.reason, scopeID: scopeID, constraintRevision: constraintRevision,
                    isEquivalent: relation.verdict == .equivalent))
            }
        }
        var seen = Set<String>()
        return edges.reversed().filter { edge in
            let pair = CullingComparisonDigest.of([edge.keeperID, edge.alternativeID].sorted())
            return !opposed.contains(pair) && seen.insert(pair).inserted
        }.reversed()
    }
}
