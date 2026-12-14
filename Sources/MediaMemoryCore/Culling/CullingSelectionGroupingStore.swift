import Foundation

public struct CullingFixedPartitionState: Codable, Equatable, Sendable {
    public var partitions: [CullingFixedPartition]
    public var revision: Int64
}
public struct CullingGroupingMutationReceipt: Codable, Equatable, Sendable {
    public var id: String
    public var batchID: String
    public var before: [CullingFixedPartition]
    public var after: [CullingFixedPartition]
    public var revision: Int64
    public var requestDigest: String
}

extension CullingStore {
    public func loadGroupingFeatures(assetIDs: [String], featureVersion: String = CullingGroupingFeature.currentVersion) throws -> [String: CullingGroupingFeature] {
        var result: [String: CullingGroupingFeature] = [:]
        let versions = featureVersion == CullingGroupingFeature.currentVersion
            ? [featureVersion, CullingGroupingFeature.legacyVersion] : [featureVersion]
        let q = try connection.prepare("SELECT payload FROM culling_group_feature WHERE asset_id=? AND source_fingerprint=? AND feature_version=?")
        for id in Set(assetIDs) {
            guard let asset = try assetRecord(id) else { continue }
            for version in versions {
                try q.reset()
                try q.bind(.text(id), at: 1); try q.bind(.text(asset.snapshot.fingerprint), at: 2); try q.bind(.text(version), at: 3)
                if try q.step() { result[id] = try decode(q.blob(at: 0)); break }
            }
        }
        return result
    }
    public func saveGroupingFeatures(_ features: [CullingGroupingFeature], expectedEpochs: [String: Int64]? = nil) throws {
        try Task.checkCancellation()
        try connection.inTransaction {
            for feature in features {
                guard let asset = try assetRecord(feature.assetID), asset.snapshot.fingerprint == feature.sourceFingerprint else { throw CullingStoreError.sourceChanged(feature.assetID) }
                if let expectedEpochs { guard expectedEpochs[feature.assetID] == (try analysisEpoch(assetID: feature.assetID)) else { throw CullingSelectionError.staleRun } }
                let q = try connection.prepare("INSERT INTO culling_group_feature(asset_id,source_fingerprint,feature_version,payload) VALUES (?,?,?,?) ON CONFLICT(asset_id,source_fingerprint,feature_version) DO UPDATE SET payload=excluded.payload")
                try q.bind(.text(feature.assetID), at: 1); try q.bind(.text(feature.sourceFingerprint), at: 2)
                try q.bind(.text(feature.featureVersion), at: 3); try q.bind(.blob(JSONEncoder().encode(feature)), at: 4); _ = try q.step()
            }
        }
    }
    public func loadGroupingSnapshot(batchID: String) throws -> CullingGroupingSnapshot? {
        let q = try connection.prepare("SELECT payload FROM culling_group WHERE batch_id=? AND group_id='__snapshot__' AND kind='snapshot'")
        try q.bind(.text(batchID), at: 1)
        return try q.step() ? decode(q.blob(at: 0)) : nil
    }
    public func saveGroupingSnapshot(batchID: String, snapshot: CullingGroupingSnapshot, expectedConstraintRevision: Int64,
                                     verifiedGroups: [CullingComparisonService.VerifiedGroup] = []) throws {
        try Task.checkCancellation()
        try connection.inTransaction {
            let batch = try requiredBatch(batchID)
            let control = try comparisonControl(batchID: batchID)
            guard control.constraintRevision == expectedConstraintRevision else { throw CullingSelectionError.staleConstraints }
            let members = snapshot.groups.flatMap(\.memberIDs)
            guard Set(members).count == members.count, Set(members) == Set(batch.assetIDs),
                  Set(snapshot.orderedAssetIDs).count == snapshot.orderedAssetIDs.count,
                  Set(snapshot.orderedAssetIDs) == Set(batch.assetIDs) else { throw CullingSelectionError.invalidOperation("分组成员不完整或重复。") }
            for group in snapshot.groups {
                for id in group.memberIDs {
                    guard let asset = try assetRecord(id), group.sourceFingerprints[id] == asset.snapshot.fingerprint else { throw CullingStoreError.sourceChanged(id) }
                }
            }
            let previous = try loadGroupingSnapshot(batchID: batchID)
            if previous == snapshot { return }
            let q = try connection.prepare("INSERT INTO culling_group(batch_id,group_id,kind,payload) VALUES (?,'__snapshot__','snapshot',?) ON CONFLICT(batch_id,group_id) DO UPDATE SET payload=excluded.payload")
            try q.bind(.text(batchID), at: 1); try q.bind(.blob(JSONEncoder().encode(snapshot)), at: 2); _ = try q.step()
            let clear = try connection.prepare("DELETE FROM culling_group_member WHERE batch_id=?")
            try clear.bind(.text(batchID), at: 1); _ = try clear.step()
            let row = try connection.prepare("INSERT INTO culling_group_member(batch_id,asset_id,group_id) VALUES (?,?,?)")
            for group in snapshot.groups {
                for id in group.memberIDs {
                    try row.reset()
                    try row.bind(.text(batchID), at: 1); try row.bind(.text(id), at: 2); try row.bind(.text(group.id), at: 3); _ = try row.step()
                }
            }
            // Only scopes whose members/versions changed become stale; unrelated work survives imports.
            let planned = CullingGrouping.comparisonScopes(in: snapshot, includingSuppressed: true)
            let scopes = Dictionary(planned.map { ($0.id, $0.sourceFingerprints) }, uniquingKeysWith: { first, _ in first })
            let revisions = Dictionary(planned.map { ($0.id, $0.revision) }, uniquingKeysWith: { first, _ in first })
            let current = try comparisonRuns(batchID: batchID, matching: .current)
            for run in current where !run.foreground {
                if scopes[run.scopeID] != run.sourceFingerprints || run.inputRevision != revisions[run.scopeID] {
                    try invalidateComparisonRun(run, status: .stale, reason: "scopeChanged")
                }
            }
            if previous == nil, !verifiedGroups.isEmpty, control.automaticSuggestionsEnabled {
                let eligible = Dictionary(grouping: CullingGrouping.comparisonScopes(in: snapshot), by: \.id)
                var occupied = Set(current.map(\.scopeID))
                for group in verifiedGroups where eligible[group.scope.id] == [group.scope] {
                    try Task.checkCancellation()
                    guard group.original.batchID == batchID, group.original.constraintRevision == control.constraintRevision - 1,
                          occupied.insert(group.scope.id).inserted else { continue }
                    try retainFinishedGroup(group, batchID: batchID, control: control)
                }
            }
            try invalidateSelectionState(batchID: batchID)
        }
    }

    // The edit invalidates all old generations immediately. Only the exact journal
    // invalidated by that edit may be retained, atomically with its new group.
    private func retainFinishedGroup(_ group: CullingComparisonService.VerifiedGroup, batchID: String,
                                     control: CullingComparisonControl) throws {
        let old = group.original
        guard control.deferredScopeRevisions[old.scopeID] != old.inputRevision,
              group.journal.verifyAlternatives == control.automaticAlternativesEnabled,
              var stored = try comparisonRun(old.id), stored.status == .stale, stored.reason == "constraintsChanged",
              stored.batchID == batchID, stored.scopeID == old.scopeID, stored.inputRevision == old.inputRevision,
              stored.generation == old.generation + 1, stored.constraintRevision == old.constraintRevision,
              stored.payload == old.payload, stored.analysisEpochs == old.analysisEpochs,
              stored.sourceFingerprints == old.sourceFingerprints else { return }
        for (id, fingerprint) in old.sourceFingerprints {
            guard let asset = try assetRecord(id), asset.available, asset.snapshot.fingerprint == fingerprint,
                  try analysisEpoch(assetID: id) == old.analysisEpochs[id] else { return }
        }
        var journal = group.journal
        journal.generation = stored.generation
        journal.constraintRevision = control.constraintRevision
        for i in journal.replacementEdges.indices {
            journal.replacementEdges[i].constraintRevision = control.constraintRevision
        }
        stored.constraintRevision = control.constraintRevision
        stored.status = old.status
        stored.reason = old.reason
        stored.edges = journal.replacementEdges
        stored.preferredIDs = old.preferredIDs
        stored.payload = try JSONEncoder().encode(journal)
        try putComparisonRun(stored)
    }
    public func loadFixedPartitions(batchID: String) throws -> CullingFixedPartitionState {
        let q = try connection.prepare("SELECT payload FROM culling_group WHERE batch_id=? AND kind='partition' ORDER BY group_id")
        try q.bind(.text(batchID), at: 1)
        var result: [CullingFixedPartition] = []
        while try q.step() { result.append(try decode(q.blob(at: 0))) }
        return CullingFixedPartitionState(partitions: result, revision: try comparisonControl(batchID: batchID).constraintRevision)
    }
    public func saveFixedPartitions(batchID: String, partitions: [CullingFixedPartition], expectedRevision: Int64,
                                     operationID: String = UUID().uuidString,
                                     expectedGroupSignatures: [String: String]? = nil) throws -> CullingGroupingMutationReceipt {
        struct Command: Encodable { let batchID: String; let partitions: [CullingFixedPartition]; let expectedRevision: Int64; let groupSignatures: [String: String]? }
        let digest = selectionDigest(Command(batchID: batchID, partitions: partitions, expectedRevision: expectedRevision,
            groupSignatures: expectedGroupSignatures))
        return try connection.inTransaction {
            if let existing: CullingGroupingMutationReceipt = try decisionEvent(id: operationID, kind: "grouping") {
                guard existing.requestDigest == digest else { throw CullingSelectionError.invalidOperation("操作编号已使用。") }
                return existing
            }
            let batch = try requiredBatch(batchID), before = try loadFixedPartitions(batchID: batchID)
            guard before.revision == expectedRevision else { throw CullingSelectionError.staleConstraints }
            if let expectedGroupSignatures {
                let actual = Dictionary((try loadGroupingSnapshot(batchID: batchID))?.groups.map { ($0.id, $0.signature) } ?? [],
                    uniquingKeysWith: { a, _ in a })
                guard expectedGroupSignatures.allSatisfy({ actual[$0.key] == $0.value }) else { throw CullingSelectionError.staleConstraints }
            }
            let members = partitions.flatMap { $0.members.keys }
            guard !operationID.isEmpty, Set(partitions.map(\.id)).count == partitions.count,
                  partitions.allSatisfy({ !$0.id.isEmpty && $0.id != "__snapshot__" && !$0.members.isEmpty }),
                  Set(members).count == members.count, Set(members).isSubset(of: Set(batch.assetIDs)) else { throw CullingSelectionError.invalidOperation("人工分组范围重复或不合法。") }
            let priorMembers = Dictionary(before.partitions.flatMap { $0.members.map { ($0.key, $0.value) } }, uniquingKeysWith: { first, _ in first })
            for partition in partitions {
                for (id, fingerprint) in partition.members {
                    guard let asset = try assetRecord(id), asset.snapshot.fingerprint == fingerprint || priorMembers[id] == fingerprint else { throw CullingStoreError.sourceChanged(id) }
                }
            }
            let clear = try connection.prepare("DELETE FROM culling_group WHERE batch_id=? AND kind IN ('partition','snapshot')")
            try clear.bind(.text(batchID), at: 1); _ = try clear.step()
            let clearMembers = try connection.prepare("DELETE FROM culling_group_member WHERE batch_id=?")
            try clearMembers.bind(.text(batchID), at: 1); _ = try clearMembers.step()
            for partition in partitions {
                let q = try connection.prepare("INSERT INTO culling_group(batch_id,group_id,kind,payload) VALUES (?,?,'partition',?)")
                try q.bind(.text(batchID), at: 1); try q.bind(.text(partition.id), at: 2); try q.bind(.blob(JSONEncoder().encode(partition)), at: 3); _ = try q.step()
            }
            var control = try comparisonControl(batchID: batchID)
            control.constraintRevision += 1; control.revision += 1; try putComparisonControl(control, batchID: batchID)
            try invalidateComparisonRuns(batchID: batchID, sources: nil, status: .stale, reason: "constraintsChanged")
            let receipt = CullingGroupingMutationReceipt(id: operationID, batchID: batchID, before: before.partitions,
                after: partitions, revision: control.constraintRevision, requestDigest: digest)
            try putDecisionEvent(id: operationID, batchID: batchID, kind: "grouping", value: receipt)
            return receipt
        }
    }
    public func undoGrouping(_ receipt: CullingGroupingMutationReceipt, operationID: String = UUID().uuidString) throws -> CullingGroupingMutationReceipt {
        try saveFixedPartitions(batchID: receipt.batchID, partitions: receipt.before, expectedRevision: receipt.revision, operationID: operationID)
    }
    func invalidateSelectionSources(_ ids: Set<String>) throws {
        for id in ids {
            let epoch = try connection.prepare("UPDATE culling_asset SET analysis_epoch=analysis_epoch+1 WHERE id=?")
            try epoch.bind(.text(id), at: 1); _ = try epoch.step()
            let features = try connection.prepare("DELETE FROM culling_group_feature WHERE asset_id=?")
            try features.bind(.text(id), at: 1); _ = try features.step()
        }
        let batches = try connection.prepare("SELECT payload FROM culling_batch")
        var affected: [BatchRecord] = []
        while try batches.step() {
            let batch: BatchRecord = try decode(batches.blob(at: 0))
            if !ids.isDisjoint(with: batch.assetIDs) { affected.append(batch) }
        }
        for batch in affected {
            try invalidateComparisonRuns(batchID: batch.id, sources: ids, status: .stale, reason: "sourceOrAnalysisChanged")
            let snapshot = try connection.prepare("DELETE FROM culling_group WHERE batch_id=? AND kind='snapshot'")
            try snapshot.bind(.text(batch.id), at: 1); _ = try snapshot.step()
            let members = try connection.prepare("DELETE FROM culling_group_member WHERE batch_id=?")
            try members.bind(.text(batch.id), at: 1); _ = try members.step()
        }
    }
}
