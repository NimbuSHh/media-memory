import Foundation

/// Human annotations have their own database and never reference rebuildable media/segment rows.
/// Call under the application's existing instance lock. All commands are synchronous transactions
/// inside this actor: no filesystem reads, model calls, or suspension occurs within a transaction.
public actor CullingStore {
    public static let supportedSchemaVersion: Int64 = 2
    let connection: SQLiteConnection
    public let migrationBackupURL: URL?

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        connection = try SQLiteConnection(url: url)
        migrationBackupURL = try Self.prepare(connection, url: url)
    }

    public func createBatch(name: String, purpose: String = "本次拍摄的展示与留存",
                            assets: [MediaAssetRecord]) throws -> CullingBatch {
        guard !assets.isEmpty else { throw CullingStoreError.emptyBatch }
        var seen = Set<String>()
        let unique = assets.filter { seen.insert($0.id).inserted }
        return try connection.inTransaction {
            // An asynchronously captured create command must not replace a newer source projection.
            // Refresh already tracked sources through synchronizeAssets before creating a batch.
            for asset in unique where try assetRecord(asset.id) == nil { try putAsset(asset) }
            let record = BatchRecord(id: UUID().uuidString, name: name, purpose: purpose,
                                     assetIDs: unique.map(\.id), createdAt: Date(), updatedAt: Date(),
                                     view: CullingViewState(), completedAt: nil, completionSignature: nil)
            try putBatch(record)
            return try materialize(record)
        }
    }

    /// Explicitly extends the fixed membership in input order. Existing members, annotations,
    /// reviews and view settings remain untouched. Repeated or empty additions are a no-op.
    /// As with createBatch, only synchronizeAssets may refresh an already tracked source.
    public func appendAssets(batchID: String, assets: [MediaAssetRecord]) throws -> CullingBatch {
        try connection.inTransaction {
            try materialize(appendMembers(batchID: batchID, assets: assets))
        }
    }

    /// The importer immediately refreshes the whole projection. Avoid building
    /// an intermediate copy that the caller would discard.
    package func appendImportedAssets(batchID: String, assets: [MediaAssetRecord]) throws {
        try connection.inTransaction { _ = try appendMembers(batchID: batchID, assets: assets) }
    }

    private func appendMembers(batchID: String, assets: [MediaAssetRecord]) throws -> BatchRecord {
        var record = try requiredBatch(batchID)
        var seen = Set(record.assetIDs)
        let additions = assets.filter { seen.insert($0.id).inserted }
        guard !additions.isEmpty else { return record }
        // A delayed import must not restore an old snapshot over a newer live projection.
        for asset in additions where try assetRecord(asset.id) == nil { try putAsset(asset) }
        record.assetIDs.append(contentsOf: additions.map(\.id))
        record.updatedAt = Date()
        record.completedAt = nil
        record.completionSignature = nil
        try putBatch(record)
        return record
    }

    public func listBatches() throws -> [CullingBatch] {
        let statement = try connection.prepare("SELECT payload FROM culling_batch ORDER BY rowid DESC")
        var result: [CullingBatch] = []
        while try statement.step() {
            let record: BatchRecord = try decode(statement.blob(at: 0))
            result.append(try materialize(record))
        }
        return result.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Selector metadata only. Items and derived completion counts require loadBatch.
    public func listBatchSummaries() throws -> [CullingBatch] {
        let statement = try connection.prepare("SELECT payload FROM culling_batch ORDER BY rowid DESC")
        var result: [CullingBatch] = []
        while try statement.step() {
            let record: BatchRecord = try decode(statement.blob(at: 0))
            result.append(CullingBatch(id: record.id, name: record.name, purpose: record.purpose,
                createdAt: record.createdAt, updatedAt: record.updatedAt, view: record.view,
                items: [], completedAt: nil, isComplete: false))
        }
        return result.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func loadBatch(id: String) throws -> CullingBatch? {
        guard let record: BatchRecord = try read("culling_batch", id: id) else { return nil }
        return try materialize(record)
    }

    /// Full live library projection. Never deletes an annotation or rewrites its source version.
    /// Absence preserves the last known fingerprint, so temporary unavailability does not revoke review.
    public func synchronizeAssets(_ assets: [MediaAssetRecord]) throws {
        try connection.inTransaction {
            // Work only on registered assets. A missing asset goes offline but
            // retains its last snapshot, annotations and analysis epoch.
            let online = try connection.prepare("SELECT id FROM culling_asset WHERE available <> 0")
            var absent = Set<String>()
            while try online.step() {
                guard let id = online.text(at: 0) else { throw CullingStoreError.invalidDatabase }
                absent.insert(id)
            }
            let lookup = try connection.prepare("SELECT payload, available FROM culling_asset WHERE id = ?")
            var changed = Set<String>()
            for asset in assets {
                absent.remove(asset.id)
                try lookup.reset()
                try lookup.bind(.text(asset.id), at: 1)
                guard try lookup.step() else { continue }
                let prior: CullingAssetSnapshot = try decode(lookup.blob(at: 0))
                let available = lookup.integer(at: 1) != 0
                if prior.fingerprint != asset.fingerprint { changed.insert(asset.id) }
                if available != (asset.status == .ready && asset.isPlayable) || prior != CullingAssetSnapshot(asset) {
                    try putAsset(asset)
                }
            }
            let offline = try connection.prepare("UPDATE culling_asset SET available = 0 WHERE id = ?")
            for id in absent {
                try offline.reset()
                try offline.bind(.text(id), at: 1)
                _ = try offline.step()
            }
            if !changed.isEmpty { try invalidateSelectionSources(changed) }
        }
    }

    public func saveView(batchID: String, view: CullingViewState) throws {
        try connection.inTransaction {
            var record = try requiredBatch(batchID)
            guard view.revision >= record.view.revision else { throw CullingStoreError.staleView }
            record.view = view
            record.updatedAt = Date()
            try putBatch(record)
        }
    }

    public func finishBatch(id: String) throws -> CullingBatch {
        try connection.inTransaction {
            var record = try requiredBatch(id)
            let batch = try materialize(record)
            guard !batch.items.isEmpty, batch.items.allSatisfy(\.isReviewed) else {
                throw CullingStoreError.incompleteBatch
            }
            record.completedAt = Date()
            record.updatedAt = Date()
            record.completionSignature = try signature(batch.items)
            try putBatch(record)
            return try materialize(record)
        }
    }

    /// grade nil clears the decision; -1 is a deletion candidate, never filesystem deletion.
    /// Confirmation of a reject/range conflict must bind the rangeRevision that was displayed.
    public func applyGrade(batchID: String, targets: [CullingMutationTarget], grade: Int?,
                           rejectRangeRevisionOverrides: [String: Int64] = [:],
                           markReviewed: Bool = false) throws -> CullingMutationReceipt {
        try validateGrade(grade)
        return try mutate(batchID: batchID, targets: targets) { item, target in
            if grade == -1 { try requireRangeContext(item, target: target) }
            if grade == -1, !item.currentRanges.isEmpty,
               rejectRangeRevisionOverrides[item.id] != item.annotation.rangeRevision {
                throw CullingStoreError.rangeConflict(item.id)
            }
            if markReviewed { try requireVerified(item, target: target) }
            preserveLegacyRangeSource(&item.annotation)
            item.annotation.grade = grade
            item.annotation.manualGradeOverride = true
            item.annotation.sourceFingerprint = target.sourceFingerprint
            item.annotation.sourceBatchID = batchID
            item.annotation.revision += 1
            item.annotation.updatedAt = Date()
            item.review = CullingReview(revision: item.review.revision + 1)
            if markReviewed, grade != nil {
                item.review.sourceFingerprint = target.sourceFingerprint
                item.review.annotationRevision = item.annotation.revision
            }
            return true
        }
    }

    public func deferItems(batchID: String, targets: [CullingMutationTarget]) throws -> CullingMutationReceipt {
        try mutate(batchID: batchID, targets: targets) { item, _ in
            item.review = CullingReview(deferred: true, revision: item.review.revision + 1)
            return false
        }
    }

    public func markReviewed(batchID: String, targets: [CullingMutationTarget]) throws -> CullingMutationReceipt {
        try mutate(batchID: batchID, targets: targets) { item, target in
            try requireVerified(item, target: target)
            guard item.currentGrade != nil else { throw CullingStoreError.incompleteBatch }
            if item.isAutomaticGrade, target.expectedSuggestionRevision != item.currentSuggestionRevision {
                throw CullingStoreError.staleSuggestion(item.id)
            }
            item.review = CullingReview(sourceFingerprint: target.sourceFingerprint,
                                        annotationRevision: item.annotation.revision,
                                        revision: item.review.revision + 1,
                                        suggestionRevision: item.isAutomaticGrade ? item.currentSuggestionRevision : nil)
            return false
        }
    }

    /// Releases only the grade override. Unlike an explicit clear, the latest automatic grade
    /// becomes effective again; this action never claims that the automatic report was reviewed.
    public func resetManualGrade(batchID: String, targets: [CullingMutationTarget]) throws -> CullingMutationReceipt {
        try mutate(batchID: batchID, targets: targets) { item, target in
            preserveLegacyRangeSource(&item.annotation)
            item.annotation.grade = nil
            item.annotation.manualGradeOverride = false
            item.annotation.sourceFingerprint = target.sourceFingerprint
            item.annotation.sourceBatchID = batchID
            item.annotation.revision += 1
            item.annotation.updatedAt = Date()
            item.review = CullingReview(revision: item.review.revision + 1)
            return true
        }
    }

    /// Saving a useful range on a rejected asset clears rejection in the same transaction.
    /// Ranges from previous source versions remain visible as history and are never silently clamped.
    public func saveRange(batchID: String, target: CullingMutationTarget,
                          range: CullingRange) throws -> CullingMutationReceipt {
        try mutate(batchID: batchID, targets: [target]) { item, target in
            try requireVerified(item, target: target)
            try requireRangeContext(item, target: target)
            guard item.asset.hasTimeline, range.startMS >= 0, range.startMS < range.endMS,
                  range.endMS <= item.asset.durationMS, range.sourceFingerprint == target.sourceFingerprint,
                  !range.id.isEmpty else { throw CullingStoreError.invalidRange }
            let rejected = item.currentGrade == -1
            materializeManualRanges(&item)
            if rejected {
                item.annotation.grade = nil
                item.annotation.manualGradeOverride = true
                item.annotation.sourceFingerprint = target.sourceFingerprint
                item.annotation.sourceBatchID = batchID
            }
            if let index = item.annotation.ranges.firstIndex(where: { $0.id == range.id && $0.sourceFingerprint == target.sourceFingerprint }) {
                item.annotation.ranges[index] = range
            } else {
                item.annotation.ranges.append(range)
            }
            item.annotation.revision += 1
            item.annotation.rangeRevision += 1
            item.annotation.updatedAt = Date()
            item.review = CullingReview(revision: item.review.revision + 1)
            return true
        }
    }

    public func removeRange(batchID: String, target: CullingMutationTarget,
                            rangeID: String) throws -> CullingMutationReceipt {
        try mutate(batchID: batchID, targets: [target]) { item, target in
            try requireRangeContext(item, target: target)
            guard item.currentRanges.contains(where: { $0.id == rangeID }) else {
                throw CullingStoreError.invalidRange
            }
            materializeManualRanges(&item)
            item.annotation.ranges.removeAll { $0.id == rangeID && $0.sourceFingerprint == target.sourceFingerprint }
            item.annotation.revision += 1
            item.annotation.rangeRevision += 1
            item.annotation.updatedAt = Date()
            item.review = CullingReview(revision: item.review.revision + 1)
            return true
        }
    }

    /// Explicit reanalysis starts without any prior automatic result, including legacy or
    /// source-stale reports. Suggestions are shared by all batches containing an asset.
    /// Manual annotations remain authoritative; reviews of deleted reports are invalidated.
    public func resetAutomaticAnalysis(batchID: String, targets: [CullingMutationTarget]) throws -> CullingBatch {
        guard !targets.isEmpty else { throw CullingStoreError.emptyBatch }
        let ids = Set(targets.map(\.assetID))
        guard ids.count == targets.count else { throw CullingStoreError.duplicateTarget }
        return try connection.inTransaction {
            let batch = try requiredBatch(batchID)
            for target in targets {
                guard batch.assetIDs.contains(target.assetID) else { throw CullingStoreError.notInBatch(target.assetID) }
                let item = try item(assetID: target.assetID, batchID: batchID)
                guard item.asset.fingerprint == target.sourceFingerprint else {
                    throw CullingStoreError.sourceChanged(target.assetID)
                }
                let deletion = try connection.prepare("DELETE FROM culling_suggestion WHERE id = ?")
                try deletion.bind(.text(target.assetID), at: 1)
                _ = try deletion.step()
            }
            try invalidateSelectionSources(ids)
            let query = try connection.prepare("SELECT payload FROM culling_batch")
            var records: [BatchRecord] = []
            while try query.step() { records.append(try decode(query.blob(at: 0))) }
            for var record in records where !ids.isDisjoint(with: record.assetIDs) {
                record.view.automaticFailures = record.view.automaticFailures?.filter { !ids.contains($0.key) }
                if record.id == batchID { record.view.automaticRunIDs = targets.map(\.assetID) }
                record.view.automaticReanalysisIDs.removeAll { ids.contains($0) }
                record.view.automaticDetailIDs.removeAll { ids.contains($0) }
                record.view.revision += 1
                for id in record.assetIDs where ids.contains(id) {
                    let item = try item(assetID: id, batchID: record.id)
                    if item.review.suggestionRevision != nil {
                        try putReview(CullingReview(deferred: item.review.deferred, revision: item.review.revision + 1),
                                      batchID: record.id, assetID: id)
                        record.completedAt = nil; record.completionSignature = nil
                    }
                }
                record.updatedAt = Date()
                try putBatch(record)
            }
            return try materialize(requiredBatch(batchID))
        }
    }

    /// Suggestions are independent from human state and never appear in undo patches.
    public func saveSuggestion(assetID: String, suggestion: CullingSuggestion) throws {
        try validateGrade(suggestion.grade)
        guard let asset = try assetRecord(assetID) else { throw CullingStoreError.missingAsset(assetID) }
        guard asset.snapshot.fingerprint == suggestion.sourceFingerprint else {
            throw CullingStoreError.sourceChanged(assetID)
        }
        // A full automatic report must enter through the verified API.
        guard suggestion.analysis == nil else {
            throw CullingStoreError.invalidAutomaticSuggestion("完整报告需要原片核对记录。")
        }
        try persistSuggestion(assetID: assetID, suggestion: suggestion)
    }

    public func saveAutomaticSuggestion(assetID: String, suggestion: CullingSuggestion,
                                        verifiedSourceFingerprint: String,
                                        writeContext: CullingAnalysisWriteContext? = nil) throws {
        // A cancelled analysis may already be waiting to enter this actor. Do not
        // publish its result after a pause, batch switch, or replacement analysis.
        try Task.checkCancellation()
        try connection.inTransaction {
            guard let asset = try assetRecord(assetID) else { throw CullingStoreError.missingAsset(assetID) }
            guard asset.available else { throw CullingStoreError.sourceUnavailable(assetID) }
            guard asset.snapshot.fingerprint == suggestion.sourceFingerprint else { throw CullingStoreError.sourceChanged(assetID) }
            guard verifiedSourceFingerprint == asset.snapshot.fingerprint else { throw CullingStoreError.unverifiedSource(assetID) }
            if let writeContext {
                let current = try analysisWriteContext(assetID: assetID)
                guard current == writeContext else { throw CullingSelectionError.staleRun }
            }
            try validateAutomaticSuggestion(suggestion, asset: asset.snapshot)
            try Task.checkCancellation()
            try persistSuggestion(assetID: assetID, suggestion: suggestion)
        }
    }

    /// Undo only the fields owned by this operation; source projections and suggestions stay current.
    /// Revisions always increase, including undo/redo, to prevent an ABA match with an old review.
    public func undo(_ receipt: CullingMutationReceipt) throws -> CullingMutationReceipt {
        try connection.inTransaction {
            var batch = try requiredBatch(receipt.batchID)
            var inverse: [CullingHumanPatch] = []
            for patch in receipt.patches {
                guard batch.assetIDs.contains(patch.assetID) else { throw CullingStoreError.notInBatch(patch.assetID) }
                var item = try item(assetID: patch.assetID, batchID: batch.id)
                guard item.asset.fingerprint == patch.sourceFingerprint else { throw CullingStoreError.sourceChanged(item.id) }
                guard item.annotation.revision == patch.afterAnnotation.revision else {
                    throw CullingStoreError.staleAnnotation(item.id)
                }
                guard item.review.revision == patch.afterReview.revision else { throw CullingStoreError.staleReview(item.id) }
                let beforeAnnotation = item.annotation
                let beforeReview = item.review
                if patch.changesAnnotation {
                    item.annotation = patch.beforeAnnotation
                    item.annotation.revision = beforeAnnotation.revision + 1
                    item.annotation.rangeRevision = beforeAnnotation.rangeRevision
                        + (patch.beforeAnnotation.rangeRevision == patch.afterAnnotation.rangeRevision ? 0 : 1)
                    item.annotation.updatedAt = Date()
                }
                if item.currentGrade == -1, !item.hasManualRanges, !item.currentRanges.isEmpty,
                   item.currentSuggestionRevision != patch.suggestionRevision {
                    throw CullingStoreError.staleSuggestion(item.id)
                }
                item.review = patch.beforeReview
                item.review.revision = beforeReview.revision + 1
                if patch.changesAnnotation,
                   item.review.sourceFingerprint == patch.sourceFingerprint,
                   item.review.annotationRevision == patch.beforeAnnotation.revision {
                    item.review.annotationRevision = item.annotation.revision
                }
                if patch.changesAnnotation { try write("culling_annotation", id: item.id, value: item.annotation) }
                try putReview(item.review, batchID: batch.id, assetID: item.id)
                inverse.append(CullingHumanPatch(assetID: item.id, sourceFingerprint: patch.sourceFingerprint,
                    beforeAnnotation: beforeAnnotation, afterAnnotation: item.annotation,
                    beforeReview: beforeReview, afterReview: item.review, changesAnnotation: patch.changesAnnotation,
                    suggestionRevision: item.currentSuggestionRevision))
            }
            batch.updatedAt = Date()
            try putBatch(batch)
            return CullingMutationReceipt(id: UUID().uuidString, batchID: batch.id,
                                           assetIDs: inverse.map(\.assetID), patches: inverse)
        }
    }

    public func redo(_ receipt: CullingMutationReceipt) throws -> CullingMutationReceipt { try undo(receipt) }

    func mutate(batchID: String, targets: [CullingMutationTarget],
                        operation: (inout CullingItem, CullingMutationTarget) throws -> Bool) throws -> CullingMutationReceipt {
        guard Set(targets.map(\.assetID)).count == targets.count else { throw CullingStoreError.duplicateTarget }
        guard !targets.isEmpty else { throw CullingStoreError.emptyBatch }
        return try connection.inTransaction {
            var batch = try requiredBatch(batchID)
            var patches: [CullingHumanPatch] = []
            for target in targets {
                guard batch.assetIDs.contains(target.assetID) else { throw CullingStoreError.notInBatch(target.assetID) }
                var item = try item(assetID: target.assetID, batchID: batchID)
                guard item.asset.fingerprint == target.sourceFingerprint else { throw CullingStoreError.sourceChanged(item.id) }
                guard item.annotation.revision == target.expectedAnnotationRevision else {
                    throw CullingStoreError.staleAnnotation(item.id)
                }
                let beforeAnnotation = item.annotation
                let beforeReview = item.review
                let changesAnnotation = try operation(&item, target)
                if changesAnnotation { try write("culling_annotation", id: item.id, value: item.annotation) }
                try putReview(item.review, batchID: batchID, assetID: item.id)
                patches.append(CullingHumanPatch(assetID: item.id, sourceFingerprint: target.sourceFingerprint,
                    beforeAnnotation: beforeAnnotation, afterAnnotation: item.annotation,
                    beforeReview: beforeReview, afterReview: item.review, changesAnnotation: changesAnnotation,
                    suggestionRevision: item.currentSuggestionRevision))
            }
            batch.updatedAt = Date()
            try putBatch(batch)
            return CullingMutationReceipt(id: UUID().uuidString, batchID: batchID,
                                           assetIDs: targets.map(\.assetID), patches: patches)
        }
    }

    func requireVerified(_ item: CullingItem, target: CullingMutationTarget) throws {
        guard item.isAvailable else { throw CullingStoreError.sourceUnavailable(item.id) }
        guard target.verifiedSourceFingerprint == item.asset.fingerprint else {
            throw CullingStoreError.unverifiedSource(item.id)
        }
    }

    func validateGrade(_ grade: Int?) throws {
        if let grade, grade != -1 && !(1...5).contains(grade) { throw CullingStoreError.invalidGrade }
    }

    func preserveLegacyRangeSource(_ annotation: inout CullingAnnotation) {
        if annotation.manualRangeSourceFingerprint == nil,
           annotation.rangeRevision > 0 || !annotation.ranges.isEmpty {
            annotation.manualRangeSourceFingerprint = annotation.sourceFingerprint ?? annotation.ranges.first?.sourceFingerprint
        }
    }

    func requireRangeContext(_ item: CullingItem, target: CullingMutationTarget) throws {
        guard item.asset.hasTimeline, !item.hasManualRanges else { return }
        if item.currentAutoReport != nil || target.expectedSuggestionRevision != nil,
           target.expectedSuggestionRevision != item.currentSuggestionRevision {
            throw CullingStoreError.staleSuggestion(item.id)
        }
    }

    func materializeManualRanges(_ item: inout CullingItem) {
        let current = item.currentRanges
        item.annotation.ranges = item.annotation.ranges.filter { $0.sourceFingerprint != item.asset.fingerprint } + current
        item.annotation.manualRangeOverride = true
        item.annotation.manualRangeSourceFingerprint = item.asset.fingerprint
    }

    func persistSuggestion(assetID: String, suggestion: CullingSuggestion) throws {
        var candidate = suggestion
        if let previous: CullingSuggestion = try read("culling_suggestion", id: assetID) {
            if var report = candidate.analysis, let oldReport = previous.analysis {
                // Analyzer-generated UUIDs are not a content change; retain stable range identity.
                var unusedOldRanges = oldReport.ranges
                report.ranges = report.ranges.map { range in
                    guard let index = unusedOldRanges.firstIndex(where: {
                        $0.startMS == range.startMS && $0.endMS == range.endMS
                            && $0.use == range.use && $0.sourceFingerprint == range.sourceFingerprint
                    }) else { return range }
                    let old = unusedOldRanges.remove(at: index)
                    var stable = range; stable.id = old.id; return stable
                }
                candidate.analysis = report
            }
            var comparable = candidate; comparable.createdAt = previous.createdAt; comparable.revision = nil
            var oldComparable = previous; oldComparable.revision = nil
            if comparable == oldComparable { return }
            // Never reuse a caller-supplied historical revision for changed content (A→B→A).
            candidate.revision = UUID().uuidString
        } else if candidate.revision?.isEmpty != false {
            candidate.revision = UUID().uuidString
        }
        try write("culling_suggestion", id: assetID, value: candidate)
    }

    func validateAutomaticSuggestion(_ suggestion: CullingSuggestion, asset: CullingAssetSnapshot) throws {
        try validateGrade(suggestion.grade)
        guard suggestion.grade != nil, let report = suggestion.analysis else {
            throw CullingStoreError.invalidAutomaticSuggestion("缺少有效评分或完整报告。")
        }
        func validConfidence(_ value: Double) -> Bool { value.isFinite && (0...1).contains(value) }
        func nonempty(_ value: String) -> Bool { !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let maximum = CullingScoring.isFivePointVersion(report.scoringVersion) ? 5.0 : 100.0
        guard report.score.isFinite, (0...maximum).contains(report.score),
              report.scoringVersion == nil || CullingScoring.isFivePointVersion(report.scoringVersion),
              validConfidence(report.confidence),
              nonempty(report.coverage), nonempty(report.engineVersion), nonempty(suggestion.method),
              suggestion.createdAt.timeIntervalSinceReferenceDate.isFinite else {
            throw CullingStoreError.invalidAutomaticSuggestion("评分、置信度或分析来源不合法。")
        }
        if let variance = report.luminanceVariance, !variance.isFinite || variance < 0 {
            throw CullingStoreError.invalidAutomaticSuggestion("亮度统计不合法。")
        }
        if report.learnedAesthetic != nil && report.scoringVersion != CullingScoring.learnedVersion {
            throw CullingStoreError.invalidAutomaticSuggestion("整体审美预测与评分版本不一致。")
        }
        if report.dimensionScores != nil {
            guard let score = try? CullingScoring.validatedScore(for: report), score == report.score else {
                throw CullingStoreError.invalidAutomaticSuggestion("子分不合法，或总分与记录的评分规则不一致。")
            }
        }
        if report.overallScore != nil && !CullingScoring.isFivePointVersion(report.scoringVersion) {
            throw CullingStoreError.invalidAutomaticSuggestion("整体观感必须注明有效的五分制评分版本。")
        }
        if CullingScoring.isFivePointVersion(report.scoringVersion) {
            guard report.dimensionScores != nil else {
                throw CullingStoreError.invalidAutomaticSuggestion("五分制评分必须有完整分项依据。")
            }
            if report.overallScore != nil && asset.mediaKind != .image {
                throw CullingStoreError.invalidAutomaticSuggestion("整体观感子分只用于照片。")
            }
        }
        if [CullingScoring.photoVersion, CullingScoring.learnedVersion].contains(report.scoringVersion ?? "") && asset.mediaKind != .image {
            throw CullingStoreError.invalidAutomaticSuggestion("照片三维评分不能用于视频。")
        }
        if report.photoCalibration != nil, asset.mediaKind != .image || report.dimensionScores == nil {
            throw CullingStoreError.invalidAutomaticSuggestion("照片观感校准必须绑定照片的子分。")
        }
        if let mode = report.assessmentMode, !["overview", "native", "video"].contains(mode) {
            throw CullingStoreError.invalidAutomaticSuggestion("评估方式不合法。")
        }
        if report.dimensionScores != nil || report.assessmentMode != nil, suggestion.grade != -1 {
            guard let grade = try? CullingScoring.grade(for: report), grade == suggestion.grade else {
                throw CullingStoreError.invalidAutomaticSuggestion("评级须与记录的总分规则一致。")
            }
        }
        for issue in report.issues {
            guard nonempty(issue.code), nonempty(issue.title), nonempty(issue.severity), validConfidence(issue.confidence) else {
                throw CullingStoreError.invalidAutomaticSuggestion("问题标注或置信度不合法。")
            }
            if let time = issue.timeMS, !asset.hasTimeline || time < 0 || time > asset.durationMS {
                throw CullingStoreError.invalidAutomaticSuggestion("问题时间超出原视频。")
            }
            if let region = issue.region {
                guard region.count == 4, region.allSatisfy(\.isFinite),
                      region[0] >= 0, region[1] >= 0, region[2] > 0, region[3] > 0,
                      region[0] + region[2] <= 1.000_001, region[1] + region[3] <= 1.000_001 else {
                    throw CullingStoreError.invalidAutomaticSuggestion("问题区域必须在画面内。")
                }
            }
        }
        guard Set(report.ranges.map(\.id)).count == report.ranges.count else {
            throw CullingStoreError.invalidAutomaticSuggestion("自动区间ID重复。")
        }
        for range in report.ranges {
            guard asset.hasTimeline, !range.id.isEmpty, range.sourceFingerprint == asset.fingerprint,
                  range.startMS >= 0, range.startMS < range.endMS, range.endMS <= asset.durationMS,
                  range.use == .visual || asset.audioTrackCount > 0 else {
                throw CullingStoreError.invalidAutomaticSuggestion("自动区间超出原视频或音轨不存在。")
            }
        }
        if suggestion.grade == -1, !report.ranges.isEmpty {
            throw CullingStoreError.invalidAutomaticSuggestion("删除候选不能同时包含自动判定的可用区间。")
        }
    }

    struct BatchRecord: Codable {
        var id: String
        var name: String
        var purpose: String
        var assetIDs: [String]
        var createdAt: Date
        var updatedAt: Date
        var view: CullingViewState
        var completedAt: Date?
        var completionSignature: String?
    }

    struct AssetRecord {
        var snapshot: CullingAssetSnapshot
        var available: Bool
    }

    func requiredBatch(_ id: String) throws -> BatchRecord {
        guard let record: BatchRecord = try read("culling_batch", id: id) else { throw CullingStoreError.missingBatch(id) }
        return record
    }

    func putBatch(_ batch: BatchRecord) throws { try write("culling_batch", id: batch.id, value: batch) }

    func materialize(_ record: BatchRecord) throws -> CullingBatch {
        try materialize(record, onEpoch: { _, _ in })
    }

    func materialize(_ record: BatchRecord, onEpoch: (String, Int64) -> Void) throws -> CullingBatch {
        // Keep the original membership order. The four primary-key lookups and
        // analysis epoch come from the same row, with one prepare per batch.
        let query = try connection.prepare("""
            SELECT a.payload, a.available, n.payload, s.payload, r.payload, a.analysis_epoch
            FROM culling_asset a
            LEFT JOIN culling_annotation n ON n.id = a.id
            LEFT JOIN culling_suggestion s ON s.id = a.id
            LEFT JOIN culling_review r ON r.asset_id = a.id AND r.batch_id = ?
            WHERE a.id = ?
            """)
        try query.bind(.text(record.id), at: 1)
        let items = try record.assetIDs.map { id -> CullingItem in
            try query.bind(.text(id), at: 2)
            guard try query.step() else { throw CullingStoreError.missingAsset(id) }
            let asset: CullingAssetSnapshot = try decode(query.blob(at: 0))
            let annotation: CullingAnnotation? = try query.blob(at: 2).map { try decode($0) }
            let suggestion: CullingSuggestion? = try query.blob(at: 3).map { try decode($0) }
            let review: CullingReview? = try query.blob(at: 4).map { try decode($0) }
            let available = query.integer(at: 1) != 0
            onEpoch(id, query.integer(at: 5))
            try query.reset()
            return CullingItem(asset: asset, annotation: annotation ?? CullingAnnotation(), review: review ?? CullingReview(),
                               suggestion: suggestion.map(CullingScoring.updatingLegacy), isAvailable: available)
        }
        let complete = try record.completionSignature != nil && !items.isEmpty && items.allSatisfy(\.isReviewed)
            && record.completionSignature == signature(items)
        return CullingBatch(id: record.id, name: record.name, purpose: record.purpose,
                            createdAt: record.createdAt, updatedAt: record.updatedAt, view: record.view,
                            items: items, completedAt: complete ? record.completedAt : nil, isComplete: complete)
    }

    func signature(_ items: [CullingItem]) throws -> String {
        // JSON, rather than delimiter concatenation, keeps arbitrary file IDs/fingerprints unambiguous.
        let values = items.map { [$0.id, $0.asset.fingerprint, String($0.annotation.revision), String($0.review.revision)] }
        return try JSONEncoder().encode(values).base64EncodedString()
    }

    func item(assetID: String, batchID: String) throws -> CullingItem {
        guard let asset = try assetRecord(assetID) else { throw CullingStoreError.missingAsset(assetID) }
        let annotation: CullingAnnotation = try read("culling_annotation", id: assetID) ?? CullingAnnotation()
        let stored: CullingSuggestion? = try read("culling_suggestion", id: assetID)
        let suggestion = stored.map(CullingScoring.updatingLegacy)
        let statement = try connection.prepare("SELECT payload FROM culling_review WHERE batch_id = ? AND asset_id = ?")
        try statement.bind(.text(batchID), at: 1)
        try statement.bind(.text(assetID), at: 2)
        let review: CullingReview = try statement.step() ? decode(statement.blob(at: 0)) : CullingReview()
        return CullingItem(asset: asset.snapshot, annotation: annotation, review: review,
                           suggestion: suggestion, isAvailable: asset.available)
    }

    func putReview(_ review: CullingReview, batchID: String, assetID: String) throws {
        let statement = try connection.prepare("""
            INSERT INTO culling_review(batch_id, asset_id, payload) VALUES (?, ?, ?)
            ON CONFLICT(batch_id, asset_id) DO UPDATE SET payload = excluded.payload
            """)
        try statement.bind(.text(batchID), at: 1)
        try statement.bind(.text(assetID), at: 2)
        try statement.bind(.blob(JSONEncoder().encode(review)), at: 3)
        _ = try statement.step()
    }

    func assetRecord(_ id: String) throws -> AssetRecord? {
        let statement = try connection.prepare("SELECT payload, available FROM culling_asset WHERE id = ?")
        try statement.bind(.text(id), at: 1)
        guard try statement.step() else { return nil }
        return AssetRecord(snapshot: try decode(statement.blob(at: 0)), available: statement.integer(at: 1) != 0)
    }

    func putAsset(_ asset: MediaAssetRecord) throws {
        let statement = try connection.prepare("""
            INSERT INTO culling_asset(id, payload, available) VALUES (?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET payload = excluded.payload, available = excluded.available
            """)
        try statement.bind(.text(asset.id), at: 1)
        try statement.bind(.blob(JSONEncoder().encode(CullingAssetSnapshot(asset))), at: 2)
        try statement.bind(.integer(asset.status == .ready && asset.isPlayable ? 1 : 0), at: 3)
        _ = try statement.step()
    }

    func read<T: Decodable>(_ table: String, id: String) throws -> T? {
        let statement = try connection.prepare("SELECT payload FROM \(table) WHERE id = ?")
        try statement.bind(.text(id), at: 1)
        guard try statement.step() else { return nil }
        return try decode(statement.blob(at: 0))
    }

    func write<T: Encodable>(_ table: String, id: String, value: T) throws {
        let statement = try connection.prepare("INSERT INTO \(table)(id, payload) VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET payload = excluded.payload")
        try statement.bind(.text(id), at: 1)
        try statement.bind(.blob(JSONEncoder().encode(value)), at: 2)
        _ = try statement.step()
    }

    func decode<T: Decodable>(_ data: Data?) throws -> T {
        guard let data else { throw CullingStoreError.invalidDatabase }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func prepare(_ connection: SQLiteConnection, url: URL) throws -> URL? {
        let versionQuery = try connection.prepare("PRAGMA user_version")
        guard try versionQuery.step() else { throw CullingStoreError.invalidDatabase }
        let version = versionQuery.integer(at: 0)
        _ = try versionQuery.step()
        guard [0, 1, supportedSchemaVersion].contains(version) else { throw CullingStoreError.unsupportedSchemaVersion(version) }
        var backupURL: URL?
        if version == 0 {
            let tables = try connection.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
            guard try !tables.step() else { throw CullingStoreError.invalidDatabase }
            try connection.inTransaction {
                try connection.execute("""
                    CREATE TABLE culling_asset(id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL, available INTEGER NOT NULL, analysis_epoch INTEGER NOT NULL DEFAULT 0);
                    CREATE TABLE culling_annotation(id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL);
                    CREATE TABLE culling_suggestion(id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL);
                    CREATE TABLE culling_batch(id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL);
                    CREATE TABLE culling_review(batch_id TEXT NOT NULL, asset_id TEXT NOT NULL, payload BLOB NOT NULL,
                        PRIMARY KEY(batch_id, asset_id));
                    """)
                try createSelectionSchema(connection)
                try connection.execute("PRAGMA user_version = 2")
            }
        } else {
            for table in ["culling_asset", "culling_annotation", "culling_suggestion", "culling_batch"] {
                _ = try connection.prepare("SELECT id, payload FROM \(table) LIMIT 0")
            }
            _ = try connection.prepare("SELECT available FROM culling_asset LIMIT 0")
            _ = try connection.prepare("SELECT batch_id, asset_id, payload FROM culling_review LIMIT 0")
            if version == 1 {
                let destination = url.deletingLastPathComponent().appendingPathComponent("culling-pre-v2-\(UUID().uuidString).sqlite")
                try connection.backup(to: destination)
                backupURL = destination
                try connection.inTransaction {
                    try connection.execute("ALTER TABLE culling_asset ADD COLUMN analysis_epoch INTEGER NOT NULL DEFAULT 0")
                    try createSelectionSchema(connection)
                    try connection.execute("PRAGMA user_version = 2")
                }
            }
        }
        _ = try connection.prepare("SELECT analysis_epoch FROM culling_asset LIMIT 0")
        for (table, columns) in [
            ("culling_selection", "batch_id,asset_id,payload"), ("culling_selection_state", "batch_id,payload"),
            ("culling_group_feature", "asset_id,source_fingerprint,feature_version,payload"),
            ("culling_group", "batch_id,group_id,kind,payload"), ("culling_group_member", "batch_id,asset_id,group_id"),
            ("culling_comparison_run", "run_id,batch_id,status,created_at,payload"),
            ("culling_comparison_request", "request_id,run_id,generation,step_key,attempt,status,payload"),
            ("culling_decision_event", "operation_id,batch_id,created_at,kind,payload"),
            ("culling_comparison_control", "batch_id,payload")
        ] { _ = try connection.prepare("SELECT \(columns) FROM \(table) LIMIT 0") }
        try connection.execute("PRAGMA journal_mode = WAL")
        try connection.execute("PRAGMA synchronous = FULL")
        // A new store is opened only under the app instance lock. In-flight work
        // from a previous process cannot be assumed unissued or resumed for free.
        try connection.inTransaction {
            let query = try connection.prepare("SELECT payload FROM culling_comparison_run WHERE status IN ('running','queued')")
            var runs: [CullingStoredComparisonRun] = []
            while try query.step() {
                guard let data = query.blob(at: 0) else { throw CullingStoreError.invalidDatabase }
                runs.append(try JSONDecoder().decode(CullingStoredComparisonRun.self, from: data))
            }
            for var run in runs {
                run.generation += 1
                run.status = run.pendingRequestID == nil ? .paused : .partial
                run.reason = "interrupted"; run.pendingRequestID = nil; run.updatedAt = Date()
                let update = try connection.prepare("UPDATE culling_comparison_run SET status=?,payload=? WHERE run_id=?")
                try update.bind(.text(run.status.rawValue), at: 1)
                try update.bind(.blob(JSONEncoder().encode(run)), at: 2); try update.bind(.text(run.id), at: 3); _ = try update.step()
            }
            try connection.execute("UPDATE culling_comparison_request SET status='interrupted' WHERE status='dispatched'")
        }
        return backupURL
    }

    private static func createSelectionSchema(_ connection: SQLiteConnection) throws {
        try connection.execute("""
            CREATE TABLE culling_group_feature(asset_id TEXT NOT NULL,source_fingerprint TEXT NOT NULL,feature_version TEXT NOT NULL,payload BLOB NOT NULL,
                PRIMARY KEY(asset_id,source_fingerprint,feature_version));
            CREATE TABLE culling_group(batch_id TEXT NOT NULL,group_id TEXT NOT NULL,kind TEXT NOT NULL,payload BLOB NOT NULL,PRIMARY KEY(batch_id,group_id));
            CREATE TABLE culling_group_member(batch_id TEXT NOT NULL,asset_id TEXT NOT NULL,group_id TEXT NOT NULL,PRIMARY KEY(batch_id,asset_id));
            CREATE INDEX culling_group_member_group ON culling_group_member(batch_id,group_id);
            CREATE TABLE culling_selection(batch_id TEXT NOT NULL,asset_id TEXT NOT NULL,payload BLOB NOT NULL,PRIMARY KEY(batch_id,asset_id));
            CREATE TABLE culling_selection_state(batch_id TEXT PRIMARY KEY NOT NULL,payload BLOB NOT NULL);
            CREATE TABLE culling_comparison_run(run_id TEXT PRIMARY KEY NOT NULL,batch_id TEXT NOT NULL,status TEXT NOT NULL,created_at REAL NOT NULL,payload BLOB NOT NULL);
            CREATE INDEX culling_comparison_run_batch ON culling_comparison_run(batch_id,status);
            CREATE TABLE culling_comparison_request(request_id TEXT PRIMARY KEY NOT NULL,run_id TEXT NOT NULL,generation INTEGER NOT NULL,step_key TEXT NOT NULL,attempt INTEGER NOT NULL,status TEXT NOT NULL,payload BLOB NOT NULL,
                UNIQUE(run_id,step_key,attempt));
            CREATE INDEX culling_comparison_request_run ON culling_comparison_request(run_id);
            CREATE TABLE culling_decision_event(operation_id TEXT PRIMARY KEY NOT NULL,batch_id TEXT NOT NULL,created_at REAL NOT NULL,kind TEXT NOT NULL,payload BLOB NOT NULL);
            CREATE INDEX culling_decision_event_batch ON culling_decision_event(batch_id,created_at);
            CREATE TABLE culling_comparison_control(batch_id TEXT PRIMARY KEY NOT NULL,payload BLOB NOT NULL);
            """)
    }
}
