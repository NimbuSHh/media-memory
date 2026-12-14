import Foundation

/// Consistent live projection. Superseded journals remain accessible through loadComparisonRuns.
public struct CullingSelectionSnapshot: Sendable {
    public let batch: CullingBatch
    public let selection: CullingSelectionState
    public let grouping: CullingGroupingSnapshot?
    public let runs: [CullingStoredComparisonRun]
}

extension CullingStore {
    public func loadSelectionState(batchID: String) throws -> CullingSelectionState {
        // Also called inside decision transactions.
        try selectionSnapshot(batchID: batchID).selection
    }

    public func loadSelectionSnapshot(batchID: String) throws -> CullingSelectionSnapshot {
        try connection.inReadTransaction { try selectionSnapshot(batchID: batchID) }
    }

    private func selectionSnapshot(batchID: String) throws -> CullingSelectionSnapshot {
        var epochs = [String: Int64]()
        let batch = try materialize(requiredBatch(batchID)) { epochs[$0] = $1 }
        let records = try selectionRecords(batchID: batchID)
        let control = try comparisonControl(batchID: batchID)
        let partitions = try loadFixedPartitions(batchID: batchID).partitions
        var partitionByID: [String: String] = [:]
        let byID = Dictionary(uniqueKeysWithValues: batch.items.map { ($0.id, $0) })
        let live = try comparisonRuns(batchID: batchID, matching: .current)
        let runs = live.filter { run in
            !run.foreground && run.constraintRevision == control.constraintRevision
                && run.sourceFingerprints.allSatisfy { id, fingerprint in
                    byID[id]?.asset.fingerprint == fingerprint && epochs[id] == run.analysisEpochs[id]
                }
        }
        for partition in partitions {
            for (id, fingerprint) in partition.members where byID[id]?.asset.fingerprint == fingerprint { partitionByID[id] = partition.id }
        }
        let snapshot = try loadGroupingSnapshot(batchID: batchID)
        var order = snapshot?.orderedAssetIDs.filter { byID[$0] != nil } ?? []
        let known = Set(order)
        order += batch.items.map(\.id).filter { !known.contains($0) }
        let comparisonEvidence = nonconflictingComparisonEdges(runs)
        let evaluation = CullingSelectionPolicy.evaluate(items: order.compactMap { byID[$0] }, records: records,
            edges: comparisonEvidence.edges, preferredIDs: runs.flatMap(\.preferredIDs),
            automaticAlternativesEnabled: control.automaticSuggestionsEnabled && control.automaticAlternativesEnabled,
            fixedPartitionByID: partitionByID, controlRevision: control.revision,
            comparisonConflictIDs: comparisonEvidence.conflictIDs)
        return CullingSelectionSnapshot(batch: batch,
            selection: .init(records: records, evaluation: evaluation, control: control),
            grouping: snapshot, runs: live)
    }

    public func applySelection(batchID: String, targets: [CullingSelectionTarget], override: CullingSelectionOverride,
                               origin: CullingSelectionDecisionOrigin = .direct,
                               operationID: String = UUID().uuidString,
                               expectedEvaluationRevision: String? = nil) throws -> CullingSelectionReceipt {
        try applySelectionDecisions(batchID: batchID,
            decisions: targets.map { CullingSelectionDecision(target: $0, override: override, origin: origin) },
            operationID: operationID, expectedEvaluationRevision: expectedEvaluationRevision)
    }

    public func applySelectionDecisions(batchID: String, decisions: [CullingSelectionDecision],
                                        operationID: String = UUID().uuidString,
                                        expectedEvaluationRevision: String? = nil,
                                        expectedConstraintRevision: Int64? = nil) throws -> CullingSelectionReceipt {
        guard !decisions.isEmpty, !operationID.isEmpty,
              Set(decisions.map(\.target.assetID)).count == decisions.count else {
            throw CullingSelectionError.invalidOperation("范围为空、重复或操作编号缺失。")
        }
        struct Command: Encodable { var batchID: String; var decisions: [CullingSelectionDecision]; var evaluation: String?; var constraints: Int64? }
        let digest = selectionDigest(Command(batchID: batchID, decisions: decisions,
                                             evaluation: expectedEvaluationRevision, constraints: expectedConstraintRevision))
        return try connection.inTransaction {
            if let existing: CullingSelectionReceipt = try decisionEvent(id: operationID, kind: "selection") {
                guard existing.requestDigest == digest else { throw CullingSelectionError.invalidOperation("操作编号已用于其他请求。") }
                return existing
            }
            var batch = try requiredBatch(batchID)
            if let expectedEvaluationRevision,
               try loadSelectionState(batchID: batchID).evaluation.revision != expectedEvaluationRevision {
                throw CullingSelectionError.staleEvaluation
            }
            if let expectedConstraintRevision,
               try comparisonControl(batchID: batchID).constraintRevision != expectedConstraintRevision {
                throw CullingSelectionError.staleConstraints
            }
            var patches: [CullingSelectionPatch] = []
            let records = try selectionRecords(batchID: batchID)
            for decision in decisions {
                let target = decision.target
                guard batch.assetIDs.contains(target.assetID) else { throw CullingStoreError.notInBatch(target.assetID) }
                let item = try item(assetID: target.assetID, batchID: batchID)
                guard item.asset.fingerprint == target.sourceFingerprint else { throw CullingStoreError.sourceChanged(target.assetID) }
                let before = records[target.assetID]
                guard (before?.manualRevision ?? 0) == target.expectedManualRevision else {
                    throw CullingSelectionError.staleSelection(target.assetID)
                }
                if decision.override == .include {
                    guard item.isAvailable else { throw CullingStoreError.sourceUnavailable(target.assetID) }
                    guard target.verifiedSourceFingerprint == item.asset.fingerprint else { throw CullingStoreError.unverifiedSource(target.assetID) }
                }
                let after = CullingSelectionRecord(assetID: target.assetID, sourceFingerprint: target.sourceFingerprint,
                    override: decision.override, manualRevision: (before?.manualRevision ?? 0) + 1,
                    origin: decision.origin, operationID: operationID)
                patches.append(CullingSelectionPatch(before: before, after: after))
            }
            for patch in patches { try putSelection(patch.after, batchID: batchID) }
            let receipt = CullingSelectionReceipt(id: operationID, batchID: batchID, patches: patches, requestDigest: digest)
            try putDecisionEvent(id: operationID, batchID: batchID, kind: "selection", value: receipt)
            try invalidateSelectionState(batchID: batchID)
            batch.updatedAt = Date(); try putBatch(batch)
            return receipt
        }
    }

    public func undoSelection(_ receipt: CullingSelectionReceipt,
                              operationID: String = UUID().uuidString) throws -> CullingSelectionReceipt {
        try connection.inTransaction {
            if let existing: CullingSelectionReceipt = try decisionEvent(id: operationID, kind: "selection") {
                guard existing.requestDigest == "undo:" + receipt.id else { throw CullingSelectionError.invalidOperation("操作编号已使用。") }
                return existing
            }
            var batch = try requiredBatch(receipt.batchID)
            let records = try selectionRecords(batchID: batch.id)
            var inverse: [CullingSelectionPatch] = []
            for patch in receipt.patches {
                guard batch.assetIDs.contains(patch.after.assetID) else { throw CullingStoreError.notInBatch(patch.after.assetID) }
                let item = try item(assetID: patch.after.assetID, batchID: batch.id)
                guard item.asset.fingerprint == patch.after.sourceFingerprint else { throw CullingStoreError.sourceChanged(item.id) }
                guard let current = records[item.id], current.manualRevision == patch.after.manualRevision else {
                    throw CullingSelectionError.staleSelection(item.id)
                }
                var restored = patch.before ?? CullingSelectionRecord(assetID: item.id, sourceFingerprint: item.asset.fingerprint)
                restored.manualRevision = current.manualRevision + 1; restored.operationID = operationID; restored.updatedAt = Date()
                // A source-stale historical manual choice is never rebound by undo.
                if restored.sourceFingerprint != item.asset.fingerprint { restored.override = .inherit }
                restored.sourceFingerprint = item.asset.fingerprint
                inverse.append(CullingSelectionPatch(before: current, after: restored))
            }
            for patch in inverse { try putSelection(patch.after, batchID: batch.id) }
            let result = CullingSelectionReceipt(id: operationID, batchID: batch.id, patches: inverse, requestDigest: "undo:" + receipt.id)
            try putDecisionEvent(id: operationID, batchID: batch.id, kind: "selection", value: result)
            try invalidateSelectionState(batchID: batch.id)
            batch.updatedAt = Date(); try putBatch(batch)
            return result
        }
    }

    public func saveComparisonControl(batchID: String, control proposed: CullingComparisonControl,
                                      expectedRevision: Int64) throws -> CullingComparisonControl {
        try connection.inTransaction {
            _ = try requiredBatch(batchID)
            let old = try comparisonControl(batchID: batchID)
            guard old.revision == expectedRevision else { throw CullingSelectionError.staleEvaluation }
            var next = old
            next.automaticSuggestionsEnabled = proposed.automaticSuggestionsEnabled
            next.automaticAlternativesEnabled = proposed.automaticSuggestionsEnabled && proposed.automaticAlternativesEnabled
            next.deferredScopeRevisions = proposed.deferredScopeRevisions
            next.revision += 1
            try putComparisonControl(next, batchID: batchID)
            if !next.automaticSuggestionsEnabled {
                try invalidateComparisonRuns(batchID: batchID, sources: nil, status: .paused, reason: "comparisonDisabled", automaticOnly: true)
            }
            try invalidateSelectionState(batchID: batchID)
            return next
        }
    }

    public func continueComparisonBudget(batchID: String) throws -> CullingComparisonControl {
        try connection.inTransaction {
            _ = try requiredBatch(batchID)
            var control = try comparisonControl(batchID: batchID)
            // Old active runs belong to their old allowance and must not silently use the new one.
            try invalidateComparisonRuns(batchID: batchID, sources: nil, status: .paused, reason: "newBudgetEpoch", automaticOnly: true)
            control.budgetEpoch = UUID().uuidString; control.usedRequests = 0; control.activeSeconds = 0; control.revision += 1
            try putComparisonControl(control, batchID: batchID)
            return control
        }
    }

    public func startComparisonRun(batchID: String, runID: String = UUID().uuidString, scopeID: String,
                                   sourceFingerprints: [String: String], inputRevision: String, payload: Data,
                                   requestLimit: Int, foreground: Bool, explicitBudget: Bool = false,
                                   expectedConstraintRevision: Int64) throws -> CullingStoredComparisonRun {
        try validateRunInput(runID: runID, scopeID: scopeID, inputRevision: inputRevision,
                             count: sourceFingerprints.count, requestLimit: requestLimit, bytes: payload.count)
        return try connection.inTransaction {
            let batch = try requiredBatch(batchID)
            let control = try comparisonControl(batchID: batchID)
            guard control.constraintRevision == expectedConstraintRevision else { throw CullingSelectionError.staleConstraints }
            if let existing = try comparisonRun(runID) {
                guard existing.batchID == batchID, existing.scopeID == scopeID, existing.sourceFingerprints == sourceFingerprints,
                      existing.inputRevision == inputRevision else { throw CullingSelectionError.invalidOperation("运行编号已使用。") }
                return existing
            }
            try invalidateComparisonRuns(batchID: batchID, sources: nil, status: .stale,
                                         reason: "superseded", scopeID: scopeID)
            return try insertComparisonRun(batchID: batchID, members: Set(batch.assetIDs), control: control,
                reserved: reservedComparisonRequests(batchID: batchID, budgetEpoch: control.budgetEpoch),
                runID: runID, scopeID: scopeID, sourceFingerprints: sourceFingerprints, inputRevision: inputRevision,
                payload: payload, requestLimit: requestLimit, foreground: foreground, explicitBudget: explicitBudget)
        }
    }

    /// Reserve in the same order as single inserts. No model dispatch takes place in this transaction.
    package func enqueueAutomaticComparisons(batchID: String, scopes: [CullingGroupingScope],
                                            expectedConstraintRevision: Int64) throws -> [CullingStoredComparisonRun] {
        try Task.checkCancellation()
        return try connection.inTransaction {
            let members = Set(try requiredBatch(batchID).assetIDs)
            let control = try comparisonControl(batchID: batchID)
            guard control.constraintRevision == expectedConstraintRevision else { throw CullingSelectionError.staleConstraints }
            guard control.automaticSuggestionsEnabled else { throw CullingSelectionError.staleRun }
            let live = try comparisonRuns(batchID: batchID, matching: .current)
            var reserved = reservedComparisonRequests(live, budgetEpoch: control.budgetEpoch)
            let existing = Dictionary(grouping: live, by: \.scopeID)
            var inserted = [CullingStoredComparisonRun]()
            var seen = Set<String>()
            for scope in scopes {
                try Task.checkCancellation()
                guard seen.insert(scope.id).inserted, control.deferredScopeRevisions[scope.id] != scope.revision else { continue }
                let previous = existing[scope.id] ?? []
                if previous.contains(where: { $0.inputRevision == scope.revision }) { continue }
                for old in previous { try invalidateComparisonRun(old, status: .stale, reason: "superseded") }
                reserved -= reservedComparisonRequests(previous, budgetEpoch: control.budgetEpoch)
                let run = try CullingComparisonRun(scopeID: scope.id, scopeRevision: scope.revision, memberIDs: scope.memberIDs,
                    sourceFingerprints: scope.sourceFingerprints, constraintRevision: control.constraintRevision,
                    verifyAlternatives: control.automaticAlternativesEnabled)
                let payload = try JSONEncoder().encode(run)
                try validateRunInput(runID: run.id, scopeID: scope.id, inputRevision: scope.revision,
                                     count: run.sourceFingerprints.count, requestLimit: run.budget, bytes: payload.count)
                let stored = try insertComparisonRun(batchID: batchID, members: members, control: control, reserved: reserved,
                    runID: run.id, scopeID: scope.id, sourceFingerprints: run.sourceFingerprints, inputRevision: scope.revision,
                    payload: payload, requestLimit: run.budget, foreground: false, explicitBudget: false)
                reserved += reservedComparisonRequests([stored], budgetEpoch: control.budgetEpoch)
                inserted.append(stored)
            }
            if !inserted.isEmpty { try invalidateSelectionState(batchID: batchID) }
            try Task.checkCancellation()
            return inserted
        }
    }

    private func validateRunInput(runID: String, scopeID: String, inputRevision: String,
                                  count: Int, requestLimit: Int, bytes: Int) throws {
        guard !runID.isEmpty, !scopeID.isEmpty, !inputRevision.isEmpty, (2...60).contains(count),
              (1...64).contains(requestLimit), bytes <= 4 * 1_024 * 1_024 else {
            throw CullingSelectionError.invalidOperation("比较范围或预算不合法。")
        }
    }

    private func insertComparisonRun(batchID: String, members: Set<String>, control: CullingComparisonControl,
                                     reserved: Int, runID: String, scopeID: String, sourceFingerprints: [String: String],
                                     inputRevision: String, payload: Data, requestLimit: Int, foreground: Bool,
                                     explicitBudget: Bool) throws -> CullingStoredComparisonRun {
        let usesBatchBudget = !foreground && !explicitBudget
        if usesBatchBudget, !control.automaticSuggestionsEnabled { throw CullingSelectionError.staleRun }
        var epochs: [String: Int64] = [:]
        for (id, fingerprint) in sourceFingerprints {
            guard members.contains(id) else { throw CullingStoreError.notInBatch(id) }
            guard let asset = try assetRecord(id), asset.snapshot.fingerprint == fingerprint else { throw CullingStoreError.sourceChanged(id) }
            epochs[id] = try analysisEpoch(assetID: id)
        }
        let exhausted = usesBatchBudget && (control.usedRequests + requestLimit > control.requestLimit
            || control.activeSeconds >= control.timeLimitSeconds)
        let waiting = usesBatchBudget && !exhausted && control.usedRequests + reserved + requestLimit > control.requestLimit
        let now = Date()
        let run = CullingStoredComparisonRun(id: runID, batchID: batchID, scopeID: scopeID,
            sourceFingerprints: sourceFingerprints, analysisEpochs: epochs, inputRevision: inputRevision,
            constraintRevision: control.constraintRevision, generation: 1,
            status: exhausted ? .partial : .queued, reason: exhausted ? "budgetExhausted" : waiting ? "waitingBudgetReservation" : nil,
            payload: payload, requestLimit: requestLimit, usedRequests: 0, foreground: foreground,
            budgetSource: usesBatchBudget ? .batch : .explicit, budgetEpoch: control.budgetEpoch, pendingRequestID: nil, activeSeconds: 0,
            timeLimitSeconds: sourceFingerprints.count > 6 ? 900 : 300, edges: [], preferredIDs: [],
            createdAt: now, updatedAt: now)
        try putComparisonRun(run)
        return run
    }

    public func loadComparisonRuns(batchID: String) throws -> [CullingStoredComparisonRun] {
        try comparisonRuns(batchID: batchID, matching: .all)
    }

    package func pausedComparisonRuns(batchID: String) throws -> [CullingStoredComparisonRun] {
        try comparisonRuns(batchID: batchID, matching: .paused)
    }

    enum RunFilter: String {
        case all = ""
        case current = "AND status <> 'stale'"
        case reserving = "AND status IN ('queued','running')"
        case paused = "AND status = 'paused'"
    }

    func comparisonRuns(batchID: String, matching filter: RunFilter) throws -> [CullingStoredComparisonRun] {
        let statement = try connection.prepare("SELECT payload FROM culling_comparison_run WHERE batch_id = ? \(filter.rawValue) ORDER BY created_at, run_id")
        try statement.bind(.text(batchID), at: 1)
        var result: [CullingStoredComparisonRun] = []
        while try statement.step() { result.append(try decode(statement.blob(at: 0))) }
        return result
    }

    /// Claims waiting reservations before a driver selects work. Merely waiting
    /// never spends a request; exhausted balances become an explicit terminal state.
    public func activateWaitingComparisonRuns(batchID: String) throws -> [CullingStoredComparisonRun] {
        try activateWaitingComparisonRuns(batchID: batchID, includingStale: true)
    }

    package func activateWaitingComparisonRuns(batchID: String, includingStale: Bool) throws -> [CullingStoredComparisonRun] {
        try Task.checkCancellation()
        return try connection.inTransaction {
            _ = try requiredBatch(batchID)
            let control = try comparisonControl(batchID: batchID)
            var runs = try comparisonRuns(batchID: batchID, matching: includingStale ? .all : .current)
            var reserved = reservedComparisonRequests(runs, budgetEpoch: control.budgetEpoch)
            for index in runs.indices where runs[index].status == .queued && runs[index].reason == "waitingBudgetReservation" {
                var run = runs[index]
                if (try? validateComparisonSources(run)) == nil || run.constraintRevision != control.constraintRevision {
                    run.generation += 1; run.status = .stale; run.reason = "sourceOrScopeChanged"
                    run.edges = []; run.preferredIDs = []
                } else if !run.usesBatchBudget {
                    run.reason = nil
                } else if !control.automaticSuggestionsEnabled || run.budgetEpoch != control.budgetEpoch {
                    run.generation += 1; run.status = .paused; run.reason = "comparisonDisabledOrOldBudget"
                } else {
                    let remaining = max(0, run.requestLimit - run.usedRequests)
                    if remaining == 0 || control.usedRequests + remaining > control.requestLimit
                        || run.activeSeconds >= run.timeLimitSeconds || control.activeSeconds >= control.timeLimitSeconds {
                        run.status = .partial; run.reason = "budgetExhausted"
                    } else if control.usedRequests + reserved + remaining <= control.requestLimit {
                        run.reason = nil; reserved += remaining
                    } else { continue }
                }
                run.updatedAt = Date(); try putComparisonRun(run)
                runs[index] = run
            }
            if !includingStale { runs.removeAll { $0.status == .stale } }
            return runs
        }
    }

    public func recordComparisonDispatch(runID: String, generation: Int64, requestID: String,
                                         payload: Data) throws -> CullingStoredComparisonRun {
        try Task.checkCancellation()
        guard !requestID.isEmpty, payload.count <= 4 * 1_024 * 1_024 else { throw CullingSelectionError.invalidOperation("请求编号或状态大小不合法。") }
        return try connection.inTransaction {
            var run = try requiredComparisonRun(runID)
            guard run.generation == generation else { throw CullingSelectionError.staleRun }
            let existing = try connection.prepare("SELECT run_id, generation, status FROM culling_comparison_request WHERE request_id = ?")
            try existing.bind(.text(requestID), at: 1)
            if try existing.step() {
                guard existing.text(at: 0) == runID, existing.integer(at: 1) == generation,
                      existing.text(at: 2) == "dispatched", run.pendingRequestID == requestID else { throw CullingSelectionError.staleRun }
                return run // Idempotent accounting only; caller must not issue a second network request.
            }
            guard run.status == .queued || run.status == .running, run.pendingRequestID == nil else { throw CullingSelectionError.staleRun }
            try validateComparisonSources(run)
            var control = try comparisonControl(batchID: run.batchID)
            guard control.constraintRevision == run.constraintRevision else { throw CullingSelectionError.staleConstraints }
            guard run.usedRequests < run.requestLimit, run.activeSeconds < run.timeLimitSeconds else { throw CullingSelectionError.budgetExhausted }
            if run.usesBatchBudget {
                guard control.automaticSuggestionsEnabled, control.budgetEpoch == run.budgetEpoch else { throw CullingSelectionError.staleRun }
                guard control.usedRequests < control.requestLimit, control.activeSeconds < control.timeLimitSeconds else { throw CullingSelectionError.budgetExhausted }
                if run.reason == "waitingBudgetReservation" {
                    let remaining = max(0, run.requestLimit - run.usedRequests)
                    guard control.usedRequests + remaining <= control.requestLimit else { throw CullingSelectionError.budgetExhausted }
                    let reserved = try reservedComparisonRequests(batchID: run.batchID, budgetEpoch: control.budgetEpoch)
                    guard control.usedRequests + reserved + remaining <= control.requestLimit else { throw CullingSelectionError.budgetReserved }
                    run.reason = nil
                }
                control.usedRequests += 1; try putComparisonControl(control, batchID: run.batchID)
            }
            let request = try connection.prepare("INSERT INTO culling_comparison_request(request_id, run_id, generation, step_key, attempt, status, payload) VALUES (?, ?, ?, ?, 1, 'dispatched', ?)")
            try request.bind(.text(requestID), at: 1); try request.bind(.text(runID), at: 2)
            try request.bind(.integer(generation), at: 3); try request.bind(.text(requestID), at: 4); try request.bind(.blob(Data()), at: 5)
            _ = try request.step()
            run.usedRequests += 1; run.pendingRequestID = requestID; run.payload = payload
            run.status = .running; run.updatedAt = Date(); try putComparisonRun(run)
            return run
        }
    }

    public func saveComparisonProgress(runID: String, generation: Int64, payload: Data,
                                       lastRequestID: String? = nil, status: CullingStoredComparisonStatus,
                                       reason: String? = nil, edges: [CullingReplacementEdge] = [],
                                       preferredIDs: [String] = [], activeSeconds: Double = 0,
                                       suggestions: [CullingComparisonSuggestionCommit] = []) throws -> CullingStoredComparisonRun {
        try Task.checkCancellation()
        guard payload.count <= 4 * 1_024 * 1_024, activeSeconds.isFinite, activeSeconds >= 0 else {
            throw CullingSelectionError.invalidOperation("比较状态或耗时不合法。")
        }
        struct Commit: Encodable {
            let payload: Data
            let status: CullingStoredComparisonStatus
            let reason: String?
            let edges: [CullingReplacementEdge]
            let preferredIDs: [String]
            let activeSeconds: Double
            let suggestions: [CullingComparisonSuggestionCommit]
        }
        let commitDigest = Data(selectionDigest(Commit(payload: payload, status: status, reason: reason,
            edges: edges, preferredIDs: preferredIDs, activeSeconds: activeSeconds, suggestions: suggestions)).utf8)
        return try connection.inTransaction {
            var run = try requiredComparisonRun(runID)
            guard run.generation == generation else { throw CullingSelectionError.staleRun }
            // A retry can recover the already committed state, but it cannot mutate the
            // same response into different evidence or spend its active time twice.
            if let lastRequestID {
                let prior = try connection.prepare("SELECT status,payload FROM culling_comparison_request WHERE request_id=? AND run_id=? AND generation=?")
                try prior.bind(.text(lastRequestID), at: 1); try prior.bind(.text(runID), at: 2); try prior.bind(.integer(generation), at: 3)
                if try prior.step(), prior.text(at: 0) == "completed" {
                    guard prior.blob(at: 1) == commitDigest else { throw CullingSelectionError.invalidEvidence("同一响应不能重复提交不同结果。") }
                    return run
                }
            }
            guard run.status == .queued || run.status == .running else { throw CullingSelectionError.staleRun }
            try validateComparisonSources(run)
            var control = try comparisonControl(batchID: run.batchID)
            guard control.constraintRevision == run.constraintRevision else { throw CullingSelectionError.staleConstraints }
            if run.usesBatchBudget { guard control.automaticSuggestionsEnabled, control.budgetEpoch == run.budgetEpoch else { throw CullingSelectionError.staleRun } }
            guard Set(suggestions.map(\.assetID)).count == suggestions.count else {
                throw CullingSelectionError.invalidEvidence("联合评分包含重复素材。")
            }
            for update in suggestions {
                guard let fingerprint = run.sourceFingerprints[update.assetID],
                      fingerprint == update.suggestion.sourceFingerprint,
                      update.writeContext.analysisEpoch == run.analysisEpochs[update.assetID],
                      let asset = try assetRecord(update.assetID), asset.available else {
                    throw CullingSelectionError.staleRun
                }
                try validateAutomaticSuggestion(update.suggestion, asset: asset.snapshot)
                // Another valid assessment may have arrived while the model was
                // running. Preserve it without losing the independent comparison.
                if try analysisWriteContext(assetID: update.assetID) == update.writeContext {
                    try persistSuggestion(assetID: update.assetID, suggestion: update.suggestion)
                }
            }
            if let pending = run.pendingRequestID {
                guard pending == lastRequestID else { throw CullingSelectionError.staleRun }
                let request = try connection.prepare("UPDATE culling_comparison_request SET status = 'completed',payload=? WHERE request_id = ? AND run_id = ? AND generation = ? AND status = 'dispatched'")
                try request.bind(.blob(commitDigest), at: 1); try request.bind(.text(pending), at: 2)
                try request.bind(.text(runID), at: 3); try request.bind(.integer(generation), at: 4)
                _ = try request.step()
            } else if lastRequestID != nil { throw CullingSelectionError.staleRun }
            guard Set(preferredIDs).isSubset(of: Set(run.sourceFingerprints.keys)) else { throw CullingSelectionError.invalidEvidence("首选不在比较范围内。") }
            for edge in edges {
                guard edge.keeperID != edge.alternativeID,
                      run.sourceFingerprints[edge.keeperID] == edge.sourceFingerprints[edge.keeperID],
                      run.sourceFingerprints[edge.alternativeID] == edge.sourceFingerprints[edge.alternativeID],
                      run.sourceFingerprints[edge.keeperID] != nil, run.sourceFingerprints[edge.alternativeID] != nil,
                      !edge.evidenceRevision.isEmpty, Set(edge.requestIDs).count >= 2 else {
                    throw CullingSelectionError.invalidEvidence("替代关系缺少匹配来源或双轮证据。")
                }
                for id in Set(edge.requestIDs) {
                    let statement = try connection.prepare("SELECT status FROM culling_comparison_request WHERE request_id = ? AND run_id = ?")
                    try statement.bind(.text(id), at: 1); try statement.bind(.text(runID), at: 2)
                    guard try statement.step(), statement.text(at: 0) == "completed" else { throw CullingSelectionError.invalidEvidence("请求尚未完成或不属于当前比较。") }
                }
            }
            let delta = max(0, activeSeconds - run.activeSeconds)
            run.activeSeconds += delta
            if run.usesBatchBudget { control.activeSeconds += delta; try putComparisonControl(control, batchID: run.batchID) }
            run.payload = payload; run.pendingRequestID = nil; run.status = status; run.reason = reason
            run.edges = edges; run.preferredIDs = preferredIDs; run.updatedAt = Date()
            if (run.usedRequests >= run.requestLimit || run.activeSeconds >= run.timeLimitSeconds) && status.reservesBudget {
                run.status = .partial; run.reason = "budgetExhausted"
            }
            try putComparisonRun(run); try invalidateSelectionState(batchID: run.batchID)
            return run
        }
    }

    public func pauseComparisonRun(runID: String, cancelled: Bool = false) throws -> CullingStoredComparisonRun {
        try connection.inTransaction {
            var run = try requiredComparisonRun(runID)
            // A response may have committed between the UI snapshot and this
            // pause. Do not turn a completed/stale run back into resumable work.
            guard run.status == .queued || run.status == .running else { return run }
            try interruptPendingComparisonRequest(run)
            run.generation += 1; run.status = cancelled ? .cancelled : .paused
            run.reason = cancelled ? "cancelled" : "paused"; run.pendingRequestID = nil; run.updatedAt = Date()
            try putComparisonRun(run)
            return run
        }
    }

    public func resumeComparisonRun(runID: String, payload: Data? = nil,
                                     additionalRequests: Int = 0) throws -> CullingStoredComparisonRun {
        guard (0...64).contains(additionalRequests) else { throw CullingSelectionError.invalidOperation("追加预算不合法。") }
        return try connection.inTransaction {
            var run = try requiredComparisonRun(runID)
            guard run.status == .paused || run.status == .partial || run.status == .failed || run.status == .cancelled else { throw CullingSelectionError.staleRun }
            try validateComparisonSources(run)
            let control = try comparisonControl(batchID: run.batchID)
            guard control.constraintRevision == run.constraintRevision else { throw CullingSelectionError.staleConstraints }
            if additionalRequests > 0 {
                run.requestLimit = run.usedRequests + additionalRequests
                run.timeLimitSeconds = run.activeSeconds + (run.sourceFingerprints.count > 6 ? 900 : 300)
                run.budgetSource = .explicit
            }
            if run.usesBatchBudget {
                guard control.automaticSuggestionsEnabled else { throw CullingSelectionError.staleRun }
                let reserved = try reservedComparisonRequests(batchID: run.batchID, budgetEpoch: control.budgetEpoch)
                let remaining = max(0, run.requestLimit-run.usedRequests)
                guard control.usedRequests + remaining <= control.requestLimit,
                      control.activeSeconds < control.timeLimitSeconds else { throw CullingSelectionError.budgetExhausted }
                run.reason = control.usedRequests + reserved + remaining > control.requestLimit ? "waitingBudgetReservation" : nil
                run.budgetEpoch = control.budgetEpoch
            } else { run.reason = nil }
            guard run.usedRequests < run.requestLimit, run.activeSeconds < run.timeLimitSeconds else { throw CullingSelectionError.budgetExhausted }
            run.generation += 1; run.pendingRequestID = nil; run.status = .queued; run.updatedAt = Date()
            if let payload { run.payload = payload }
            try putComparisonRun(run); return run
        }
    }

    public func analysisWriteContext(assetID: String) throws -> CullingAnalysisWriteContext {
        guard try assetRecord(assetID) != nil else { throw CullingStoreError.missingAsset(assetID) }
        let suggestion: CullingSuggestion? = try read("culling_suggestion", id: assetID)
        return CullingAnalysisWriteContext(analysisEpoch: try analysisEpoch(assetID: assetID), suggestionRevision: suggestion?.effectiveRevision)
    }

    func analysisEpoch(assetID: String) throws -> Int64 {
        let statement = try connection.prepare("SELECT analysis_epoch FROM culling_asset WHERE id = ?")
        try statement.bind(.text(assetID), at: 1)
        guard try statement.step() else { throw CullingStoreError.missingAsset(assetID) }
        return statement.integer(at: 0)
    }

    func invalidateSelectionState(batchID: String) throws {
        let statement = try connection.prepare("DELETE FROM culling_selection_state WHERE batch_id = ?")
        try statement.bind(.text(batchID), at: 1); _ = try statement.step()
    }

    func invalidateComparisonRuns(batchID: String, sources: Set<String>?, status: CullingStoredComparisonStatus,
                                  reason: String, automaticOnly: Bool = false, scopeID: String? = nil) throws {
        for run in try comparisonRuns(batchID: batchID, matching: .current) {
            if automaticOnly && !run.usesBatchBudget { continue }
            if let sources, sources.isDisjoint(with: run.sourceFingerprints.keys) { continue }
            if let scopeID, run.scopeID != scopeID { continue }
            if run.status == .stale { continue }
            // Disabling background work does not invalidate already completed evidence.
            if status == .paused, !run.status.reservesBudget { continue }
            try invalidateComparisonRun(run, status: status, reason: reason)
        }
        try invalidateSelectionState(batchID: batchID)
    }

    func invalidateComparisonRun(_ original: CullingStoredComparisonRun, status: CullingStoredComparisonStatus,
                                 reason: String) throws {
        var run = original
        try interruptPendingComparisonRequest(run)
        run.generation += 1; run.status = status; run.reason = reason; run.pendingRequestID = nil; run.updatedAt = Date()
        if status == .stale { run.edges = []; run.preferredIDs = [] }
        try putComparisonRun(run)
    }

    func comparisonControl(batchID: String) throws -> CullingComparisonControl {
        let statement = try connection.prepare("SELECT payload FROM culling_comparison_control WHERE batch_id = ?")
        try statement.bind(.text(batchID), at: 1)
        if try statement.step() { return try decode(statement.blob(at: 0)) }
        var control = CullingComparisonControl()
        // Missing controls must have a stable identity across read-only loads.
        control.budgetEpoch = "initial:" + batchID
        return control
    }

    func putComparisonControl(_ control: CullingComparisonControl, batchID: String) throws {
        let statement = try connection.prepare("INSERT INTO culling_comparison_control(batch_id,payload) VALUES (?,?) ON CONFLICT(batch_id) DO UPDATE SET payload=excluded.payload")
        try statement.bind(.text(batchID), at: 1); try statement.bind(.blob(JSONEncoder().encode(control)), at: 2); _ = try statement.step()
    }

    func selectionRecords(batchID: String) throws -> [String: CullingSelectionRecord] {
        let statement = try connection.prepare("SELECT asset_id,payload FROM culling_selection WHERE batch_id = ?")
        try statement.bind(.text(batchID), at: 1)
        var values: [String: CullingSelectionRecord] = [:]
        while try statement.step() { if let id = statement.text(at: 0) { values[id] = try decode(statement.blob(at: 1)) } }
        return values
    }

    func putSelection(_ record: CullingSelectionRecord, batchID: String) throws {
        let statement = try connection.prepare("INSERT INTO culling_selection(batch_id,asset_id,payload) VALUES (?,?,?) ON CONFLICT(batch_id,asset_id) DO UPDATE SET payload=excluded.payload")
        try statement.bind(.text(batchID), at: 1); try statement.bind(.text(record.assetID), at: 2)
        try statement.bind(.blob(JSONEncoder().encode(record)), at: 3); _ = try statement.step()
    }

    func decisionEvent<T: Decodable>(id: String, kind: String) throws -> T? {
        let statement = try connection.prepare("SELECT kind,payload FROM culling_decision_event WHERE operation_id = ?")
        try statement.bind(.text(id), at: 1)
        guard try statement.step() else { return nil }
        guard statement.text(at: 0) == kind else { throw CullingSelectionError.invalidOperation("操作编号已用于其他类型。") }
        return try decode(statement.blob(at: 1))
    }

    func putDecisionEvent<T: Encodable>(id: String, batchID: String, kind: String, value: T) throws {
        let statement = try connection.prepare("INSERT INTO culling_decision_event(operation_id,batch_id,created_at,kind,payload) VALUES (?,?,?,?,?)")
        try statement.bind(.text(id), at: 1); try statement.bind(.text(batchID), at: 2); try statement.bind(.real(Date().timeIntervalSince1970), at: 3)
        try statement.bind(.text(kind), at: 4); try statement.bind(.blob(JSONEncoder().encode(value)), at: 5); _ = try statement.step()
    }

    package func comparisonRun(_ id: String) throws -> CullingStoredComparisonRun? {
        let statement = try connection.prepare("SELECT payload FROM culling_comparison_run WHERE run_id = ?")
        try statement.bind(.text(id), at: 1)
        return try statement.step() ? decode(statement.blob(at: 0)) : nil
    }
    func requiredComparisonRun(_ id: String) throws -> CullingStoredComparisonRun {
        guard let run = try comparisonRun(id) else { throw CullingSelectionError.staleRun }
        return run
    }
    func putComparisonRun(_ run: CullingStoredComparisonRun) throws {
        let statement = try connection.prepare("INSERT INTO culling_comparison_run(run_id,batch_id,status,created_at,payload) VALUES (?,?,?,?,?) ON CONFLICT(run_id) DO UPDATE SET status=excluded.status,payload=excluded.payload")
        try statement.bind(.text(run.id), at: 1); try statement.bind(.text(run.batchID), at: 2)
        try statement.bind(.text(run.status.rawValue), at: 3); try statement.bind(.real(run.createdAt.timeIntervalSince1970), at: 4)
        try statement.bind(.blob(JSONEncoder().encode(run)), at: 5); _ = try statement.step()
    }
    /// Independent value or an opposing direct observation in another still-valid
    /// scope vetoes automatic replacement. Silence about a pair supplies no vote.
    func nonconflictingComparisonEdges(_ storedRuns: [CullingStoredComparisonRun]) -> (edges: [CullingReplacementEdge], conflictIDs: [String]) {
        guard storedRuns.contains(where: { !$0.edges.isEmpty }) else { return ([], []) }
        let decoded: [(CullingStoredComparisonRun, CullingComparisonRun, [CullingComparisonRecord])] = storedRuns.compactMap { stored in
            guard let run = try? JSONDecoder().decode(CullingComparisonRun.self, from: stored.payload),
                  run.id == stored.id, run.scopeID == stored.scopeID,
                  run.sourceFingerprints == stored.sourceFingerprints else { return nil }
            let current = run.records.filter { record in
                record.request.contextRevision == run.contextRevision
                    && record.request.images.allSatisfy { run.renderingRevisions[$0.assetID] == $0.renderingRevision }
                    && (try? CullingComparisonProtocol.validate(record.response, request: record.request)) != nil
            }
            return (stored, run, current)
        }
        var conflicts = Set<String>()
        let edges = decoded.flatMap { origin, _, evidence in origin.edges.filter { edge in
            let requests = evidence.filter { edge.requestIDs.contains($0.request.id) }.map(\.request)
            guard Set(requests.map(\.id)).count >= 2, Set(requests.map(\.requestKey)).count >= 2,
                  requests.allSatisfy({ $0.evidenceRevision == edge.evidenceRevision }) else { return false }
            let conflict = decoded.contains { other, run, current in
                guard other.id != origin.id,
                      other.sourceFingerprints[edge.keeperID] == edge.sourceFingerprints[edge.keeperID],
                      other.sourceFingerprints[edge.alternativeID] == edge.sourceFingerprints[edge.alternativeID] else { return false }
                if run.distinctMomentIDs.contains(edge.alternativeID),
                   current.contains(where: { $0.response.distinctMomentIDs.contains(edge.alternativeID) }) { return true }
                let pair = Set([edge.keeperID, edge.alternativeID])
                let direct = current.filter { record in
                    record.request.mode != .nominate && pair.isSubset(of: Set(record.request.memberIDs))
                        && record.response.relations.contains { Set([$0.a, $0.b]) == pair }
                }
                guard let latest = direct.last,
                      let relation = latest.response.relations.first(where: { Set([$0.a, $0.b]) == pair }) else { return false }
                if let pairedID = latest.request.pairedRequestID {
                    guard let first = direct.first(where: { $0.request.id == pairedID }),
                          first.request.evidenceRevision == latest.request.evidenceRevision,
                          let prior = first.response.relations.first(where: { Set([$0.a, $0.b]) == pair }),
                          prior.verdict == relation.verdict, prior.preferredID == relation.preferredID,
                          prior.substitutable == relation.substitutable else { return true }
                }
                return relation.verdict == .different_value || relation.verdict == .undetermined
                    || relation.substitutable == .no || !relation.needsDetail.isEmpty
                    || (relation.verdict == .preferred && relation.preferredID == edge.alternativeID)
            }
            if conflict { conflicts.formUnion([edge.keeperID, edge.alternativeID]) }
            return !conflict
        } }
        return (edges, conflicts.sorted())
    }
    func validateComparisonSources(_ run: CullingStoredComparisonRun) throws {
        for (id, fingerprint) in run.sourceFingerprints {
            guard let asset = try assetRecord(id), asset.snapshot.fingerprint == fingerprint,
                  try analysisEpoch(assetID: id) == run.analysisEpochs[id] else { throw CullingSelectionError.staleRun }
        }
    }
    func interruptPendingComparisonRequest(_ run: CullingStoredComparisonRun) throws {
        guard let requestID = run.pendingRequestID else { return }
        let query = try connection.prepare("UPDATE culling_comparison_request SET status='interrupted' WHERE request_id=? AND run_id=? AND generation=? AND status='dispatched'")
        try query.bind(.text(requestID), at: 1); try query.bind(.text(run.id), at: 2)
        try query.bind(.integer(run.generation), at: 3); _ = try query.step()
    }
    func reservedComparisonRequests(batchID: String, budgetEpoch: String) throws -> Int {
        reservedComparisonRequests(try comparisonRuns(batchID: batchID, matching: .reserving), budgetEpoch: budgetEpoch)
    }
    private func reservedComparisonRequests(_ runs: [CullingStoredComparisonRun], budgetEpoch: String) -> Int {
        runs.filter { $0.usesBatchBudget && $0.budgetEpoch == budgetEpoch && $0.status.reservesBudget && $0.reason != "waitingBudgetReservation" }
            .reduce(0) { $0 + max(0, $1.requestLimit - $1.usedRequests) }
    }
}
