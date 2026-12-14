import AppKit
import CryptoKit
import MediaMemoryCore

extension CullingViewModel {
    var selectionEvaluation: CullingSelectionEvaluation { selectionState?.evaluation ?? .init() }
    var selectedForUseCount: Int { selectionEvaluation.selectedIDs.count }
    func isSelectedForUse(_ item: CullingItem) -> Bool { selectedUseIDSet.contains(item.id) }
    func selectionLabel(_ item: CullingItem) -> String {
        if staleSelectionIDSet.contains(item.id) { return "原片已变化 · 旧选择待核对" }
        if selectionConflictIDSet.contains(item.id) { return "本次选用 · 与删除评级冲突" }
        if selectionEvaluation.comparisonConflictIDs?.contains(item.id) == true { return "比较意见不一致 · 保留原选用" }
        if let keeper = selectionEvaluation.replacementByID[item.id] { return "相似备选 · 已保留 \(itemIndex[keeper]?.asset.filename ?? "替代项")" }
        if let record = selectionState?.records[item.id], record.sourceFingerprint == item.asset.fingerprint, record.override == .exclude { return "本次暂不选用" }
        switch selectionEvaluation.origins[item.id] {
        case .explicitManual: return "本次手动选用"
        case .manualRating: return "选用 · 人工星级起点"
        case .comparison: return "选用 · 比较建议"
        case .automaticRating: return "选用 · 自动星级起点"
        case nil: return "尚未选用"
        }
    }
    func preferredDisplayID(in ids: [String]) -> String? {
        guard ids.count <= 60 else { return nil }
        let candidates = groupRecommendation(in: ids).candidateIDs
        let eligible = candidates.filter { id in
            guard let item = itemIndex[id], item.currentGrade != -1 else { return false }
            return !(selectionState?.records[id].map { $0.sourceFingerprint == item.asset.fingerprint && $0.override == .exclude } ?? false)
        }
        if preferenceState.isActive, let model = preferenceState.candidate {
            return eligible.max { a, b in
                let av = itemIndex[a].flatMap(CullingPreferenceFeatures.init(item:)).map(model.value) ?? 0
                let bv = itemIndex[b].flatMap(CullingPreferenceFeatures.init(item:)).map(model.value) ?? 0
                return av == bv ? (capturePositions[a] ?? 0) > (capturePositions[b] ?? 0) : av < bv
            }
        }
        return eligible.first
    }
    func preferredComparisonID(in ids: [String], excluding currentID: String?) -> String? {
        if let candidate = groupRecommendation(in: ids).candidateIDs.first(where: { $0 != currentID }) { return candidate }
        return ids.compactMap { itemIndex[$0] }.filter { $0.asset.mediaKind == .image && $0.id != currentID }
            .sorted { a, b in
                let left = a.currentAutoReport?.comparableScore ?? -1, right = b.currentAutoReport?.comparableScore ?? -1
                return left == right ? (capturePositions[a.id] ?? 0) < (capturePositions[b.id] ?? 0) : left > right
            }.first?.id
    }
    var initialCardItems: [CullingItem] {
        var seen = Set<Int>()
        return visibleItems.filter { item in
            guard let group = groupIndexByID[item.id] else { return true }
            return seen.insert(group).inserted
        }
    }
    var activeComparisonItems: [CullingItem] {
        if !manualComparisonIDs.isEmpty, view.filter == "manualComparison" { return manualComparisonIDs.compactMap { itemIndex[$0] } }
        if let ids = activeSimilarityGroupIDs { return ids.compactMap { itemIndex[$0] } }
        if let id = current?.id, let burst = groupingSnapshot?.burstScopes.first(where: { $0.memberIDs.contains(id) }) {
            return burst.memberIDs.compactMap { itemIndex[$0] }
        }
        return selectedItems.filter { $0.asset.mediaKind == .image }
    }
    var activeComparisonRun: CullingComparisonRun? {
        storedComparison(for: focusedComparisonScope?.memberIDs ?? activeComparisonItems.map(\.id)).flatMap(comparisonRun)
    }
    func storedComparison(for memberIDs: [String]) -> CullingStoredComparisonRun? {
        let ids = Set(memberIDs)
        return comparisonRuns.reversed().first {
            $0.status != .stale && $0.sourceFingerprints.count == ids.count && ids.isSubset(of: $0.sourceFingerprints.keys)
        }
    }
    var comparisonWindows: [CullingGroupingScope] {
        let items = activeComparisonItems
        guard items.count >= 2 else { return [] }
        let ids = Set(items.map(\.id))
        if view.filter != "manualComparison", let snapshot = groupingSnapshot {
            if let group = snapshot.groups.first(where: { Set($0.memberIDs) == ids }) {
                return CullingGrouping.comparisonScopes(for: group, constraintRevision: snapshot.constraintRevision)
            }
            if let burst = snapshot.burstScopes.first(where: { Set($0.memberIDs) == ids }) {
                return CullingGrouping.windows(of: burst)
            }
        }
        return (try? CullingGrouping.manualScope(batchID: batch?.id ?? "", items: items)).map { [$0] } ?? []
    }
    var comparisonWindowIndex: Int { comparisonWindowIndex(in: comparisonWindows) }
    func comparisonWindowIndex(in windows: [CullingGroupingScope]) -> Int {
        guard windows.count > 1, let id = current?.id else { return 0 }
        return windows.lastIndex(where: { $0.memberIDs.contains(id) }) ?? 0
    }
    var focusedComparisonScope: CullingGroupingScope? {
        let windows = comparisonWindows, index = comparisonWindowIndex(in: windows)
        return windows.indices.contains(index) ? windows[index] : nil
    }
    func moveComparisonWindow(_ offset: Int) {
        let windows = comparisonWindows, index = comparisonWindowIndex(in: windows) + offset
        guard windows.indices.contains(index), let first = windows[index].memberIDs.first else { return }
        let second = windows[index].memberIDs[1]
        navigate {
            self.view.selectedAssetID = first; self.view.selectedAssetIDs = [first]
            self.compareID = second; self.view.comparisonAssetID = second
            self.mode = "compare"; self.view.presentationMode = "compare"
            self.loadPreview(); self.persistView()
        }
    }
    var groupsForMerge: [CullingPhotoGroup] {
        let items = selectedItems
        let selected = Set(items.map(\.id))
        guard !selected.isEmpty, items.allSatisfy({ $0.asset.mediaKind == .image }) else { return [] }
        let groups = groupingSnapshot?.groups.filter { !selected.isDisjoint(with: $0.memberIDs) } ?? []
        guard groups.allSatisfy({ $0.memberIDs.allSatisfy { itemIndex[$0]?.asset.mediaKind == .image } }) else { return [] }
        return groups
    }
    var mergeGroupItems: [CullingItem] { groupsForMerge.flatMap(\.memberIDs).compactMap { itemIndex[$0] } }
    func toggleGroupSelection(_ ids: [String]) {
        guard !isBusy, !ids.isEmpty, ids.allSatisfy({ itemIndex[$0] != nil }) else { return }
        navigate {
            let selected = Set(self.view.selectedAssetIDs), members = Set(ids)
            if members.isSubset(of: selected) { self.view.selectedAssetIDs.removeAll { members.contains($0) } }
            else { self.view.selectedAssetIDs += ids.filter { !selected.contains($0) } }
            self.view.selectedAssetID = ids.first; self.persistView()
        }
    }
    var attentionIDs: Set<String> {
        var ids = Set(selectionEvaluation.conflictIDs + selectionEvaluation.staleManualIDs)
        for id in selectionEvaluation.comparisonConflictIDs ?? [] {
            let record = selectionState?.records[id]
            if record == nil || record?.override == .inherit || record?.sourceFingerprint != itemIndex[id]?.asset.fingerprint { ids.insert(id) }
        }
        for item in batch?.items ?? [] where needsHumanReview(item) {
            let manual = selectionState?.records[item.id]
            if manual?.sourceFingerprint != item.asset.fingerprint || manual?.override == .inherit || manual == nil { ids.insert(item.id) }
        }
        for stored in comparisonRuns where [.partial, .failed].contains(stored.status) {
            guard selectionState?.control.deferredScopeRevisions[stored.scopeID] != stored.inputRevision,
                  let run = comparisonRun(stored) else { continue }
            for id in run.unresolvedIDs + run.unavailableIDs {
                if selectionState?.records[id]?.override == nil || selectionState?.records[id]?.override == .inherit { ids.insert(id) }
            }
        }
        return ids
    }
    func showSelectionSection(_ section: String) {
        navigate {
            self.manualComparisonIDs = []; self.view.manualComparisonAssetIDs = nil; self.view.similarityAnchorID = nil
            self.view.filter = section; self.view.query = ""; self.view.grades = []; self.view.mediaKind = nil
            self.mode = "grid"; self.view.presentationMode = "grid"; self.view.sort = "capture"
            self.updateGroups(); self.filtersChanged()
        }
    }
    func reloadSelection() async throws {
        guard let store, let id = batch?.id else { return }
        let projection = try await store.loadSelectionSnapshot(batchID: id)
        guard batch?.id == id else { return }
        applySelectionSnapshot(projection)
    }
    func applySelectionSnapshot(_ projection: CullingSelectionSnapshot) {
        if selectionState != projection.selection { selectionState = projection.selection }
        if groupingSnapshot != projection.grouping { groupingSnapshot = projection.grouping }
        if comparisonRuns != projection.runs { comparisonRuns = projection.runs }
        capturePositions = Dictionary(uniqueKeysWithValues: (projection.grouping?.orderedAssetIDs ?? projection.batch.items.map(\.id)).enumerated().map { ($0.element, $0.offset) })
        updateGroups()
    }
    private func currentComparisonService() async throws -> CullingComparisonService {
        if let comparisonService, comparisonServiceEndpoint == app?.configuration?.description { return comparisonService }
        let credentials = try await Task.detached(priority: .utility) {
            try ModelCredentialStore.loadStoredModelCredentials(for: [.description])
        }.value
        comparisonServiceEndpoint = app?.configuration?.description
        let service = CullingComparisonService(endpoint: comparisonServiceEndpoint, apiKey: credentials.description)
        comparisonService = service
        return service
    }

    private func verifyUnchangedGroups(_ prior: [CullingStoredComparisonRun], snapshot: CullingGroupingSnapshot,
                                       batch: CullingBatch, revision: Int64) async throws -> [CullingComparisonService.VerifiedGroup] {
        guard !prior.isEmpty, revision > 0, selectionState?.control.automaticSuggestionsEnabled == true else { return [] }
        let scopes = Dictionary(grouping: CullingGrouping.comparisonScopes(in: snapshot), by: \.id)
        let endpoint = app?.configuration?.description
        var verified: [CullingComparisonService.VerifiedGroup] = []
        for old in prior where old.batchID == batch.id && old.constraintRevision == revision - 1
            && old.usesBatchBudget && !old.foreground && (old.status == .completed || (old.status == .partial && old.reason != "budgetExhausted")) {
            try Task.checkCancellation()
            guard let matches = scopes[old.scopeID], matches.count == 1, let scope = matches.first,
                  scope.kind == .group, old.inputRevision == scope.revision,
                  old.sourceFingerprints == scope.sourceFingerprints else { continue }
            do {
                let service = try await currentComparisonService()
                var inputs: [CullingComparisonInput] = []
                for id in scope.memberIDs {
                    guard let item = itemIndex[id] else { break }
                    let (asset, url) = try await authorized(item)
                    inputs.append(.init(asset: asset, url: url))
                }
                if let result = try await service.verifyUnchangedGroup(old, scope: scope, purpose: batch.purpose, inputs: inputs) {
                    verified.append(result)
                }
            } catch is CancellationError { throw CancellationError() }
            catch { continue } // Missing authorization or configuration follows normal scheduling.
        }
        return endpoint == app?.configuration?.description ? verified : []
    }

    func startGrouping(retryFailed: Bool = false, preserving priorRuns: [CullingStoredComparisonRun] = []) {
        if retryFailed { groupingRetryFailedRequested = true }
        guard groupingTask == nil, importTask == nil, app?.isCullingPresented == true, let batch, let store else { return }
        let batchID = batch.id, items = batch.items
        let retryFailed = groupingRetryFailedRequested; groupingRetryFailedRequested = false
        let token = UUID(); groupingGeneration = token
        groupingProgress = "正在按场景整理照片…"
        groupingTask = cullingTask("culling_grouping") { [weak self] in
            guard let self else { return }
            var needsAnotherPass = false
            defer {
                if self.groupingGeneration == token {
                    self.groupingTask = nil
                    self.groupingProgress = nil
                    if needsAnotherPass || self.groupingRetryFailedRequested { self.startGrouping() }
                    else { self.startAutomaticAnalysis(); self.startComparisonDriver() }
                }
            }
            do {
                var features = try await store.loadGroupingFeatures(assetIDs: items.map(\.id))
                let cached = features
                if retryFailed { features = features.filter { $0.value.state != .failed && $0.value.sceneFailure == nil } }
                let pending = items.filter { $0.asset.mediaKind == .image
                    && (features[$0.id] == nil || features[$0.id]?.featureVersion != CullingGroupingFeature.currentVersion) }
                for (index, item) in pending.enumerated() {
                    try Task.checkCancellation()
                    guard self.batch?.id == batchID, self.groupingGeneration == token else { return }
                    self.groupingProgress = "正在按场景整理照片 \(index + 1)/\(pending.count)"
                    let epoch = try await store.analysisWriteContext(assetID: item.id).analysisEpoch
                    var feature: CullingGroupingFeature
                    do {
                        let (asset, url) = try await self.authorized(item)
                        feature = try await self.inspector.groupingFeature(asset: asset, url: url)
                    } catch is CancellationError { throw CancellationError() }
                    catch CullingInspectionError.sourceChanged {
                        feature = CullingGroupingFeature.failed(asset: item.asset, message: "原片已变化，旧分组证据未复用。")
                    }
                    catch CullingStoreError.sourceChanged {
                        feature = CullingGroupingFeature.failed(asset: item.asset, message: "原片已变化，旧分组证据未复用。")
                    }
                    catch {
                        if let old = cached[item.id], old.sourceFingerprint == item.asset.fingerprint {
                            feature = old; feature.featureVersion = CullingGroupingFeature.currentVersion
                            feature.sceneFailure = String(error.localizedDescription.prefix(512))
                        } else { feature = CullingGroupingFeature.failed(asset: item.asset, message: error.localizedDescription) }
                    }
                    try Task.checkCancellation()
                    guard self.batch?.id == batchID, self.groupingGeneration == token else { return }
                    try await PipelineTiming.measure("culling_feature_commit", id: PipelineTiming.cullingID) {
                        try await store.saveGroupingFeatures([feature], expectedEpochs: [item.id: epoch])
                    }
                    features[item.id] = feature
                }
                guard let current = try await store.loadBatch(id: batchID) else { return }
                let fixed = try await store.loadFixedPartitions(batchID: batchID)
                let prior = try await store.loadGroupingSnapshot(batchID: batchID)
                let allFeatures = Array(features.values)
                let snapshot = await Task.detached(priority: .utility) {
                    CullingGrouping.build(batchID: batchID, items: current.items, features: allFeatures,
                        fixedPartitions: fixed.partitions, previous: prior)
                }.value
                let verified = try await self.verifyUnchangedGroups(priorRuns, snapshot: snapshot, batch: current, revision: fixed.revision)
                try Task.checkCancellation()
                guard self.batch?.id == batchID, self.groupingGeneration == token else { return }
                try await PipelineTiming.measure("culling_group_commit", id: PipelineTiming.cullingID) {
                    try await store.saveGroupingSnapshot(batchID: batchID, snapshot: snapshot, expectedConstraintRevision: fixed.revision, verifiedGroups: verified)
                }
                if self.batch?.id == batchID { try await self.reloadSelection() }
                if current.items.contains(where: { $0.asset.mediaKind == .image && features[$0.id] == nil }) {
                    needsAnotherPass = true
                }
            } catch is CancellationError { }
            catch { if self.batch?.id == batchID { self.notice = "分组暂未更新：\(error.localizedDescription)" } }
        }
    }
    func selectionTargets(_ items: [CullingItem], records: [String: CullingSelectionRecord], includes: Set<String>) async throws -> [CullingSelectionTarget] {
        var targets: [CullingSelectionTarget] = []
        for item in items {
            var verified: String?
            if includes.contains(item.id) {
                let (asset, url) = try await authorized(item)
                verified = try await inspector.verifySource(asset: asset, url: url).fingerprint
            }
            targets.append(.init(assetID: item.id, sourceFingerprint: item.asset.fingerprint,
                expectedManualRevision: records[item.id]?.manualRevision ?? 0, verifiedSourceFingerprint: verified))
        }
        return targets
    }
    func setSelection(_ override: CullingSelectionOverride, items: [CullingItem]? = nil) {
        applySelections((items ?? selectedItems).map { ($0, override, CullingSelectionDecisionOrigin.direct) }, groupOperation: false)
    }
    func applySelections(_ values: [(CullingItem, CullingSelectionOverride, CullingSelectionDecisionOrigin)], groupOperation: Bool) {
        guard !isBusy, !values.isEmpty, let store, let batchID = batch?.id, let state = selectionState else { return }
        if groupOperation, view.filter == "groups", let id = current?.id,
           Set(groupingSnapshot?.groups.first(where: { $0.memberIDs.contains(id) })?.memberIDs ?? []) != Set(activeSimilarityGroupIDs ?? []) {
            notice = "本组有新增或变化的成员，请返回初选并重新打开完整组。"; return
        }
        if rangeDirty { navigate { self.applySelections(values, groupOperation: groupOperation) }; return }
        isBusy = true
        let operationID = UUID().uuidString
        Task {
            defer { isBusy = false }
            do {
                let targets = try await selectionTargets(values.map { $0.0 }, records: state.records,
                    includes: Set(values.filter { $0.1 == .include }.map { $0.0.id }))
                let decisions = zip(values, targets).map { value, target in CullingSelectionDecision(target: target, override: value.1, origin: value.2) }
                let receipt = try await store.applySelectionDecisions(batchID: batchID, decisions: decisions, operationID: operationID,
                    expectedEvaluationRevision: groupOperation ? state.evaluation.revision : nil,
                    expectedConstraintRevision: groupOperation ? state.control.constraintRevision : nil)
                selectionUndo = receipt; selectionRedo = nil; groupingUndo = nil; groupingRedo = nil; undoEntry = nil; redoEntry = nil
                canUndo = true; canRedo = false
                do { try await reloadSelection() }
                catch { self.error = "选用已保存，但界面刷新失败：\(error.localizedDescription)" }
                notice = "已保存 \(values.count) 项本次选用决定"
                if groupOperation, processingGroupAdvances { moveSimilarityGroup(1) }
            } catch { self.error = error.localizedDescription; try? await reloadSelection() }
        }
    }
    func selectOnlyCurrentInScope() {
        guard let id = current?.id else { return }
        applySelections(activeComparisonItems.map { ($0, $0.id == id ? .include : .exclude, .onlyThis) }, groupOperation: true)
    }
    func excludeCurrentScope() { applySelections(activeComparisonItems.map { ($0, .exclude, .noneInScope) }, groupOperation: true) }
    func acceptCurrentSuggestion() {
        let selected = selectionEvaluation.selectedSet
        let replacement = selectionEvaluation.replacementByID
        let values = activeComparisonItems.compactMap { item -> (CullingItem, CullingSelectionOverride, CullingSelectionDecisionOrigin)? in
            if let record = selectionState?.records[item.id], record.sourceFingerprint == item.asset.fingerprint, record.override != .inherit { return nil }
            if selected.contains(item.id) { return (item, .include, .acceptedSuggestion) }
            if replacement[item.id] != nil, selectionState?.control.automaticAlternativesEnabled == true { return (item, .exclude, .acceptedSuggestion) }
            return nil
        }
        applySelections(values, groupOperation: true)
    }
    func performSelectionUndo(redo: Bool) -> Bool {
        let selection = redo ? selectionRedo : selectionUndo
        let grouping = redo ? groupingRedo : groupingUndo
        if selection == nil, grouping == nil, !redo, let eventID = preferenceUndoEventID {
            preferenceUndoEventID = nil
            Task { do { preferenceState = try await preferenceStore?.retract(eventID: eventID) ?? preferenceState; canUndo = undoEntry != nil; notice = "已撤回最近一次偏好记录" } catch { self.error = error.localizedDescription } }
            return true
        }
        guard selection != nil || grouping != nil else { return false }
        guard !isBusy, let store else { return true }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                if let selection {
                    let inverse = try await store.undoSelection(selection)
                    if redo { selectionUndo = inverse; selectionRedo = nil } else { selectionRedo = inverse; selectionUndo = nil }
                } else if let grouping {
                    let inverse = try await store.undoGrouping(grouping)
                    if redo { groupingUndo = inverse; groupingRedo = nil } else { groupingRedo = inverse; groupingUndo = nil }
                    restartGrouping(preserving: comparisonRuns)
                }
                if !redo, let id = preferenceUndoEventID { preferenceState = try await preferenceStore?.retract(eventID: id) ?? preferenceState; preferenceUndoEventID = nil }
                canUndo = selectionUndo != nil || groupingUndo != nil; canRedo = selectionRedo != nil || groupingRedo != nil
                try await reloadSelection(); notice = redo ? "已重做最近一步" : "已撤销最近一步"
            } catch { self.error = error.localizedDescription }
        }
        return true
    }
    func splitCurrentGroup() {
        guard let id = current?.id, let group = groupingSnapshot?.groups.first(where: { $0.memberIDs.contains(id) }), group.memberIDs.count > 1 else { return }
        changeGrouping(expectedGroupSignatures: [group.id: group.signature]) { state, items in
            try CullingGrouping.fixing(group: group, memberGroups: [[id], group.memberIDs.filter { $0 != id }], items: items, existing: state.partitions)
        }
    }
    func mergeSelectedGroups() {
        guard let snapshot = groupingSnapshot, groupsForMerge.count >= 2 else { return }
        let groups = groupsForMerge
        let expected = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.signature) })
        changeGrouping(expectedGroupSignatures: expected) { state, items in
            try CullingGrouping.merging(groupIDs: Set(groups.map(\.id)), snapshot: snapshot,
                items: items, existing: state.partitions)
        }
    }
    func restoreAutomaticGrouping() {
        let ids = Set(activeComparisonItems.map(\.id))
        changeGrouping { state, _ in state.partitions.filter { Set($0.members.keys).isDisjoint(with: ids) } }
    }
    func changeGrouping(expectedGroupSignatures: [String: String]? = nil,
                        _ operation: @escaping (CullingFixedPartitionState, [CullingItem]) throws -> [CullingFixedPartition]) {
        guard !isBusy, let store, let batch else { return }
        isBusy = true
        let expectedRevision = selectionState?.control.constraintRevision
        Task {
            defer { isBusy = false }
            do {
                let fixed = try await store.loadFixedPartitions(batchID: batch.id)
                guard fixed.revision == expectedRevision else { throw CullingSelectionError.staleConstraints }
                let partitions = try operation(fixed, batch.items)
                let priorRuns = comparisonRuns
                groupingUndo = try await store.saveFixedPartitions(batchID: batch.id, partitions: partitions, expectedRevision: fixed.revision,
                    expectedGroupSignatures: expectedGroupSignatures)
                groupingRedo = nil; selectionUndo = nil; selectionRedo = nil; undoEntry = nil; redoEntry = nil; canUndo = true; canRedo = false
                view.similarityAnchorID = nil; view.filter = "initial"; mode = "grid"; view.presentationMode = "grid"
                persistView()
                try await reloadSelection(); restartGrouping(preserving: priorRuns)
            } catch { self.error = error.localizedDescription }
        }
    }
    func restartGrouping(preserving priorRuns: [CullingStoredComparisonRun]) {
        groupingGeneration = UUID(); groupingTask?.cancel(); groupingTask = nil; groupingProgress = nil
        startGrouping(preserving: priorRuns)
    }
    func startManualComparison() {
        let items = selectedItems
        guard (2...60).contains(items.count), items.allSatisfy({ $0.asset.mediaKind == .image }) else {
            error = "请勾选 2–60 张照片进行比较。"; return
        }
        navigate {
            self.manualComparisonIDs = items.map(\.id); self.view.manualComparisonAssetIDs = self.manualComparisonIDs; self.view.filter = "manualComparison"; self.view.similarityAnchorID = nil
            self.view.selectedAssetID = items[0].id; self.view.selectedAssetIDs = [items[0].id]
            self.compareID = items[1].id; self.view.comparisonAssetID = items[1].id
            self.mode = "compare"; self.view.presentationMode = "compare"
            self.loadPreview(); self.persistView()
        }
    }
    func compareCurrentScope() {
        guard let scope = focusedComparisonScope else { error = "请选择至少两张照片进行比较。"; return }
        requestComparisonAnalysis([scope], manual: view.filter == "manualComparison")
    }

    /// Analysis never navigates, changes the displayed photo, or chooses photos
    /// for export. Existing terminal results are reused until explicit reanalysis.
    func requestComparisonAnalysis(_ scopes: [CullingGroupingScope], manual: Bool = false) {
        guard let batchID = batch?.id else { return }
        comparisonPaused = false
        Task {
            do {
                await comparisonPauseTask?.value
                guard batch?.id == batchID else { return }
                let resumed = try await prepareComparisonAnalysis(scopes, manual: manual)
                guard batch?.id == batchID else { return }
                if !resumed { notice = "已有分析结果已保留；有分歧的照片可直接查看并选择。"; return }
                startComparisonDriver()
            } catch is CancellationError { }
            catch {
                if batch?.id == batchID { self.error = error.localizedDescription; try? await reloadSelection() }
            }
        }
    }

    @discardableResult
    func prepareComparisonAnalysis(_ scopes: [CullingGroupingScope], manual: Bool = false) async throws -> Bool {
        guard let store, let batchID = batch?.id else { return false }
        let token = comparisonGeneration
        try await reloadSelection()
        var scheduled = false
        for scope in scopes {
            guard batch?.id == batchID, comparisonGeneration == token, !Task.isCancelled else { return false }
            if let stored = comparisonRuns.reversed().first(where: {
                $0.status != .stale && $0.scopeID == scope.id && $0.inputRevision == scope.revision
                    && $0.sourceFingerprints == scope.sourceFingerprints
            }), var run = comparisonRun(stored) {
                if [.queued, .running].contains(stored.status) { scheduled = true; continue }
                guard run.canContinueAnalysis else { continue }
                let extra = CullingComparisonRun.requestBudget(memberCount: run.memberIDs.count)
                run.resume(additionalBudget: extra, generation: stored.generation + 1)
                let resumed = try await store.resumeComparisonRun(runID: stored.id, payload: JSONEncoder().encode(run), additionalRequests: extra)
                try await publishRegisteredRuns([resumed], batchID: batchID, token: token, store: store)
            } else {
                try await enqueueComparison(scope: scope, manual: manual, explicit: true, refresh: false)
            }
            scheduled = true
        }
        try await reloadSelection()
        return scheduled
    }
    func enqueueComparison(scope: CullingGroupingScope, manual: Bool, explicit: Bool, refresh: Bool = true) async throws {
        guard let store, let batch, let state = selectionState else { return }
        let token = comparisonGeneration
        let run = try CullingComparisonRun(scopeID: scope.id, scopeRevision: scope.revision, memberIDs: scope.memberIDs,
            sourceFingerprints: scope.sourceFingerprints, constraintRevision: state.control.constraintRevision,
            verifyAlternatives: state.control.automaticAlternativesEnabled)
        let stored = try await store.startComparisonRun(batchID: batch.id, runID: run.id, scopeID: scope.id,
            sourceFingerprints: run.sourceFingerprints, inputRevision: scope.revision, payload: JSONEncoder().encode(run),
            requestLimit: run.budget, foreground: manual, explicitBudget: explicit, expectedConstraintRevision: state.control.constraintRevision)
        try await publishRegisteredRuns([stored], batchID: batch.id, token: token, store: store)
        if refresh { try await reloadSelection() }
    }
    func enqueueAutomaticComparisons() async throws {
        guard !comparisonPaused, !view.automaticAnalysisPaused, importTask == nil, groupingTask == nil, let snapshot = groupingSnapshot,
              selectionState?.control.automaticSuggestionsEnabled == true else { return }
        guard let store, let batchID = batch?.id, let control = selectionState?.control else { return }
        let token = comparisonGeneration
        let analysisIDs = Set(analysisScopeItems.map(\.id))
        let live = Dictionary(grouping: comparisonRuns.filter { $0.status != .stale }, by: \.scopeID)
        let scopes = CullingGrouping.comparisonScopes(in: snapshot).filter { scope in
            // Low-rated and not-yet-rated groups also deserve a visible answer.
            control.deferredScopeRevisions[scope.id] != scope.revision
                && !analysisIDs.isDisjoint(with: scope.memberIDs)
                && live[scope.id]?.contains(where: { $0.inputRevision == scope.revision }) != true
        }
        guard !scopes.isEmpty else { return }
        let added = try await store.enqueueAutomaticComparisons(batchID: batchID, scopes: scopes,
            expectedConstraintRevision: control.constraintRevision)
        try await publishRegisteredRuns(added, batchID: batchID, token: token, store: store)
        if added.contains(where: { live[$0.scopeID] != nil }) || added.count != scopes.count { try await reloadSelection() }
    }
    private func publishRegisteredRuns(_ added: [CullingStoredComparisonRun], batchID: String,
                                       token: UUID, store: CullingStore) async throws {
        guard token == comparisonGeneration, batch?.id == batchID, !Task.isCancelled else {
            // A pause may have raced the commit before these IDs reached the UI.
            for run in added where run.status == .queued { _ = try? await store.pauseComparisonRun(runID: run.id) }
            throw CancellationError()
        }
        guard !added.isEmpty else { return }
        if added.count == 1, let run = added.first, let index = comparisonRuns.firstIndex(where: { $0.id == run.id }) {
            comparisonRuns[index] = run // Resuming a journal must not change its priority.
            return
        }
        let replaced = Set(added.map(\.scopeID))
        comparisonRuns = comparisonRuns.filter { !replaced.contains($0.scopeID) } + added
    }
    func startComparisonDriver() {
        guard comparisonTask == nil, analysisTask == nil, !comparisonPaused,
              groupingTask == nil, importTask == nil, groupingSnapshot != nil,
              batch != nil, app?.isCullingPresented == true,
              !view.automaticAnalysisPaused || comparisonRuns.contains(where: { !$0.usesBatchBudget && [.queued, .running].contains($0.status) }) else { return }
        let token = comparisonGeneration
        comparisonTask = cullingTask("culling_comparisons") { [weak self] in
            guard let self else { return }
            defer {
                if self.comparisonGeneration == token {
                    self.comparisonTask = nil
                // Missing score rows get an isolated fallback only after the
                // joint run has exhausted the information it can reuse.
                if self.nextAnalysisWork(preferDetails: true) != nil { self.startAutomaticAnalysis() }
                }
            }
            while !Task.isCancelled, self.comparisonGeneration == token, self.analysisTask == nil, !self.comparisonPaused {
                if !(await self.performComparisonStep()) { break }
                await Task.yield()
            }
        }
    }
    @discardableResult
    func performComparisonStep() async -> Bool {
        guard !comparisonPaused, !comparisonInFlight, let store, let batch,
              app?.isCullingPresented == true else { return false }
        comparisonInFlight = true
        defer { comparisonInFlight = false; comparisonProgress = nil }
        let token = comparisonGeneration, batchID = batch.id
        do {
            try await PipelineTiming.measure("culling_enqueue", id: PipelineTiming.cullingID) {
                try await enqueueAutomaticComparisons()
            }
            let refreshed = try await PipelineTiming.measure("culling_reservations", id: PipelineTiming.cullingID) {
                try await store.activateWaitingComparisonRuns(batchID: batchID, includingStale: false)
            }
            guard token == comparisonGeneration, self.batch?.id == batchID, !Task.isCancelled else { return false }
            if comparisonRuns != refreshed { comparisonRuns = refreshed }
            let analysisIDs = Set(analysisScopeItems.map(\.id))
            let runnable = comparisonRuns.filter { [.queued, .running].contains($0.status)
                && $0.reason != "waitingBudgetReservation"
                && (!$0.usesBatchBudget || (!view.automaticAnalysisPaused && !analysisIDs.isDisjoint(with: $0.sourceFingerprints.keys))) }
            guard !runnable.isEmpty else { return false }
            let activeIDs = Set(focusedComparisonScope?.memberIDs ?? activeComparisonItems.map(\.id))
            guard let stored = runnable.first(where: { $0.foreground || Set($0.sourceFingerprints.keys) == activeIDs }) ?? runnable.first else { return false }
            if !stored.foreground && (importTask != nil || groupingTask != nil) { return false }
            var run = try JSONDecoder().decode(CullingComparisonRun.self, from: stored.payload)
            run.generation = stored.generation
            run.budget = stored.requestLimit; run.usedRequests = stored.usedRequests; run.timeBudget = stored.timeLimitSeconds
            if !run.isRunnable { run.resume(generation: stored.generation) }
            comparisonProgress = "AI 正在分析这组 \(run.memberIDs.count) 张照片，已有结果可随时查看"
            let service = try await currentComparisonService()
            var inputs: [CullingComparisonInput] = []
            var scoreIDs = Set<String>()
            var technicalReviews: [String: CullingSuggestion] = [:]
            var writeContexts: [String: CullingAnalysisWriteContext] = [:]
            for id in run.memberIDs {
                if let item = itemIndex[id], let (asset, url) = try? await authorized(item) {
                    inputs.append(.init(asset: asset, url: url))
                    if analysisIDs.contains(id), needsInitialAnalysis(item), !(run.attemptedScoringIDs ?? []).contains(id) {
                        scoreIDs.insert(id)
                        writeContexts[id] = try await store.analysisWriteContext(assetID: id)
                    } else if analysisIDs.contains(id), needsDetailAnalysis(item),
                              !(run.attemptedTechnicalReviewIDs ?? []).contains(id), let previous = item.suggestion {
                        technicalReviews[id] = previous
                        writeContexts[id] = try await store.analysisWriteContext(assetID: id)
                    }
                }
            }
            guard token == comparisonGeneration, self.batch?.id == batchID, !Task.isCancelled else { return false }
            let generation = stored.generation
            let advanced = try await service.advance(run: run, inputs: inputs, purpose: batch.purpose,
                foreground: stored.foreground || Set(stored.sourceFingerprints.keys) == activeIDs,
                scoringIDs: scoreIDs, technicalReviews: technicalReviews) { dispatched in
                    guard await MainActor.run(body: { self.comparisonGeneration == token && self.batch?.id == batchID && !self.comparisonPaused }) else { throw CancellationError() }
                    guard let request = dispatched.pendingRequest else { throw CullingSelectionError.staleRun }
                    _ = try await store.recordComparisonDispatch(runID: dispatched.id, generation: generation,
                        requestID: request.id, payload: JSONEncoder().encode(dispatched))
                }
            guard token == comparisonGeneration, self.batch?.id == batchID, !Task.isCancelled else { return false }
            let latest = try await store.comparisonRun(stored.id)
            let status = CullingStoredComparisonStatus(rawValue: advanced.status.rawValue) ?? .failed
            let updates = (advanced.latestAnalysisResults ?? []).compactMap { result -> CullingComparisonSuggestionCommit? in
                guard let suggestion = result.suggestion, let context = writeContexts[result.assetID] else { return nil }
                return .init(assetID: result.assetID, suggestion: suggestion, writeContext: context)
            }
            try await PipelineTiming.measure("culling_comparison_commit", id: PipelineTiming.cullingID) {
                _ = try await store.saveComparisonProgress(runID: stored.id, generation: generation,
                    payload: JSONEncoder().encode(advanced), lastRequestID: latest?.pendingRequestID,
                    status: status, reason: advanced.reason, edges: advanced.replacementEdges,
                    preferredIDs: advanced.primaryCandidates, activeSeconds: advanced.activeSeconds, suggestions: updates)
            }
            guard token == comparisonGeneration, self.batch?.id == batchID, !Task.isCancelled else { return false }
            try await refresh()
            for update in updates {
                guard let revision = update.suggestion.revision,
                      itemIndex[update.assetID]?.suggestion?.revision == revision else { continue }
                clearAnalysisRequests(for: update.assetID)
                if analysisFailures[update.assetID] != nil { analysisFailures.removeValue(forKey: update.assetID) }
            }
            persistView()
            if advanced.status == .paused {
                comparisonPaused = true; view.automaticAnalysisPaused = true
                analysisWarning = "AI 分析已暂停：\(advanced.reason ?? "服务暂不可用")"; persistView()
                return false
            }
            // True means one step settled, including a final result. The next
            // iteration finds remaining work without reissuing completed calls.
            return true
        } catch is CancellationError { return false }
        catch {
            if token == comparisonGeneration { notice = "比较未完成：\(error.localizedDescription)"; try? await reloadSelection() }
            return false
        }
    }
    func stopComparisonTasks() {
        comparisonGeneration = UUID(); comparisonTask?.cancel(); comparisonTask = nil; comparisonService = nil
        let active = comparisonRuns.filter { [.queued, .running].contains($0.status) }
        if let store {
            let previous = comparisonPauseTask
            comparisonPauseTask = Task {
                await previous?.value
                for run in active { _ = try? await store.pauseComparisonRun(runID: run.id) }
            }
        }
    }
    func resumePausedAnalysisComparisons() async throws {
        guard let store, let batchID = batch?.id else { return }
        let ids = Set(analysisScopeItems.map(\.id))
        let runs = try await store.pausedComparisonRuns(batchID: batchID)
        for stored in runs where !ids.isDisjoint(with: stored.sourceFingerprints.keys) {
            guard stored.usedRequests < stored.requestLimit, stored.activeSeconds < stored.timeLimitSeconds,
                  !stored.usesBatchBudget || selectionState?.control.automaticSuggestionsEnabled == true else { continue }
            var run = try JSONDecoder().decode(CullingComparisonRun.self, from: stored.payload)
            run.resume(generation: stored.generation + 1)
            do { _ = try await store.resumeComparisonRun(runID: stored.id, payload: JSONEncoder().encode(run)) }
            catch CullingSelectionError.budgetExhausted { continue }
        }
        try await reloadSelection()
    }
    func pauseComparisons() { comparisonPaused = true; stopComparisonTasks(); comparisonProgress = nil; Task { try? await reloadSelection() } }
    func continueComparisons() {
        if let scope = focusedComparisonScope {
            requestComparisonAnalysis([scope], manual: view.filter == "manualComparison")
            return
        }
        continueBatchComparisons()
    }
    func continueBatchComparisons() {
        guard let store, let batchID = batch?.id else { return }
        guard comparisonTask == nil, analysisTask == nil else { notice = "分析正在进行，已有结果可随时查看。"; return }
        comparisonPaused = false; view.automaticAnalysisPaused = false; analysisWarning = nil; persistView()
        Task {
            do {
                await comparisonPauseTask?.value
                try await reloadSelection()
                guard self.batch?.id == batchID else { return }
                let candidates = comparisonRuns.filter {
                    [.paused, .partial].contains($0.status) && !$0.foreground
                        && comparisonRun($0)?.canContinueAnalysis == true
                }
                guard !candidates.isEmpty else { notice = "没有需要继续的分析；已有推荐和待你判断的照片均已保留。"; return }
                _ = try await store.continueComparisonBudget(batchID: batchID)
                for stored in candidates {
                    guard self.batch?.id == batchID, var run = comparisonRun(stored) else { return }
                    let extra = stored.usedRequests >= stored.requestLimit || stored.activeSeconds >= stored.timeLimitSeconds
                        ? CullingComparisonRun.requestBudget(memberCount: run.memberIDs.count) : 0
                    run.resume(additionalBudget: extra, generation: stored.generation + 1)
                    _ = try await store.resumeComparisonRun(runID: stored.id, payload: JSONEncoder().encode(run), additionalRequests: extra)
                }
                try await reloadSelection(); startComparisonDriver()
            } catch { self.error = error.localizedDescription }
        }
    }
    func setComparisonOptions(suggestions: Bool, alternatives: Bool) {
        guard let store, let batchID = batch?.id, var control = selectionState?.control else { return }
        control.automaticSuggestionsEnabled = suggestions
        control.automaticAlternativesEnabled = suggestions && alternatives
        let expected = control.revision
        Task {
            do {
                _ = try await store.saveComparisonControl(batchID: batchID, control: control, expectedRevision: expected)
                if !suggestions { stopComparisonTasks() }
                try await reloadSelection(); startComparisonDriver()
            } catch { self.error = error.localizedDescription }
        }
    }
    func deferCurrentComparison() {
        guard let store, let batchID = batch?.id, var control = selectionState?.control, let run = activeComparisonRun else { return }
        control.deferredScopeRevisions[run.scopeID] = run.scopeRevision
        Task {
            do { _ = try await store.saveComparisonControl(batchID: batchID, control: control, expectedRevision: control.revision); try await reloadSelection() }
            catch { self.error = error.localizedDescription }
        }
    }
    func prepareExport(mode: String = "selected") {
        guard let batch else { return }
        let items: [CullingItem]
        switch mode {
        case "manual": items = batch.items.filter { selectionEvaluation.origins[$0.id] == .explicitManual }
        case "top": items = batch.items.filter { ($0.currentGrade ?? 0) >= 4 }
        case "best": items = batch.items.filter { $0.currentGrade == 5 }
        case "checked": items = selectedItems
        case "filtered": items = visibleItems
        default: items = batch.items.filter { selectionEvaluation.selectedSet.contains($0.id) }
        }
        prepareExportItems(items, mode: mode)
    }
    func prepareExportItems(_ items: [CullingItem], mode: String) {
        guard let batch, !items.isEmpty else { notice = "当前没有可导出的素材。"; return }
        var contexts: [String: CullingExportSelectionContext] = [:]
        for item in items {
            let group = groupingSnapshot?.groups.first { $0.memberIDs.contains(item.id) }
            let stored = comparisonRuns.reversed().first { $0.sourceFingerprints[item.id] == item.asset.fingerprint && $0.status != .stale }
            let run = stored.flatMap { try? JSONDecoder().decode(CullingComparisonRun.self, from: $0.payload) }
            contexts[item.id] = .init(source: selectionEvaluation.origins[item.id]?.rawValue ?? "explicitRange",
                manualRevision: selectionState?.records[item.id]?.manualRevision ?? 0,
                manualDecisionOrigin: selectionState?.records[item.id]?.origin.rawValue,
                groupRevision: group.map { String($0.revision) }, scopeRevision: run?.scopeRevision,
                comparisonSummary: run.map { $0.searchComplete ? "已完成全员比较" : "比较未完成：\($0.reason ?? "仍有未决")" },
                evidenceIDs: run?.records.map { $0.request.id } ?? [],
                alternativeIDs: selectionEvaluation.replacementByID.filter { $0.value == item.id }.map(\.key).sorted(),
                unresolved: attentionIDs.contains(item.id) || run?.unresolvedIDs.contains(item.id) == true)
        }
        exportSnapshot = .init(batchID: batch.id, batchName: batch.name, items: items, allItems: batch.items,
            contexts: contexts, manualRevisions: selectionState?.records.mapValues(\.manualRevision) ?? [:],
            constraintRevision: String(selectionState?.control.constraintRevision ?? 0),
            evaluationRevision: selectionEvaluation.revision, mode: mode)
    }
    func refreshExportSnapshot() {
        guard let snapshot = exportSnapshot else { return }
        if snapshot.metadata.mode == "explicitRange" {
            let ids = Set(snapshot.items.map(\.id)); prepareExportItems(batch?.items.filter { ids.contains($0.id) } ?? [], mode: "explicitRange")
        } else { prepareExport(mode: snapshot.metadata.mode) }
    }
    func exportFrozenSnapshot(_ snapshot: CullingExportSnapshot, addToLibrary: Bool = false) {
        guard !isBusy, let store, snapshot.metadata.batchID == batch?.id else { return }
        isBusy = true
        Task {
            defer { if exportTask == nil { isBusy = false } }
            do {
                guard let current = try await store.loadBatch(id: snapshot.metadata.batchID) else { throw CullingStoreError.missingBatch(snapshot.metadata.batchID) }
                let state = try await store.loadSelectionState(batchID: current.id)
                guard !snapshot.hasHumanOrSourceChanges(items: current.items, manualRevisions: state.records.mapValues(\.manualRevision), constraintRevision: String(state.control.constraintRevision)) else {
                    self.batch = current; try await reloadSelection(); refreshExportSnapshot()
                    notice = "人工选择、评级、片段或原片已变化，清单已刷新，请核对后导出。"; return
                }
                let panel = NSOpenPanel(); panel.title = "选择导出位置"
                panel.message = "复制清单中的 \(snapshot.items.count) 个完整原文件，并附本次选用、评级和片段标记。"
                panel.prompt = "导出到这里"; panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
                guard panel.runModal() == .OK, let destination = panel.url else { return }
                exportSnapshot = nil; exportProgress = "正在核对并复制 \(snapshot.items.count) 个原文件…"
                exportTask = Task {
                    defer { isBusy = false; exportProgress = nil; exportTask = nil }
                    do {
                        var sources: [CullingExportSource] = []
                        for item in snapshot.items {
                            try Task.checkCancellation()
                            let (_, url) = try await authorized(item)
                            sources.append(.init(item: item, url: url, selectionContext: snapshot.contexts[item.id]))
                        }
                        let exporter = addToLibrary ? app?.libraryExporter() ?? CullingExporter() : CullingExporter()
                        let result = try await exporter.export(sources: sources, to: destination,
                            batchName: snapshot.batchName, snapshot: snapshot.metadata)
                        lastExportURL = result; notice = "已导出 \(snapshot.items.count) 个完整原文件及冻结选用清单。"
                        if addToLibrary {
                            let originals = result.appending(path: "originals", directoryHint: .isDirectory)
                            if app?.importCullingExport(originals) == true {
                                notice = "导出成功，已提交本批原片的入库请求。"
                            } else {
                                notice = "导出成功，媒体库暂不可用。稍后可将导出目录中的 originals 文件夹加入媒体库。"
                            }
                        }
                        NSWorkspace.shared.activateFileViewerSelecting([result])
                    } catch is CancellationError { notice = "导出已取消，已保存的选片结果不受影响。" }
                    catch { self.error = error.localizedDescription }
                }
            } catch { self.error = error.localizedDescription }
        }
    }
    func setPreferenceEnabled(_ enabled: Bool) {
        Task { do { preferenceState = try await preferenceStore?.setEnabled(enabled) ?? preferenceState } catch { self.error = error.localizedDescription } }
    }
    func clearPreferences() {
        Task { do { preferenceState = try await preferenceStore?.clear() ?? .init() } catch { self.error = error.localizedDescription } }
    }
    func recordPreference(preferredID: String) {
        guard preferenceState.enabled, let batch, let current, let comparison, current.id != comparison.id,
              [current.id, comparison.id].contains(preferredID),
              let a = CullingPreferenceFeatures(item: current), let b = CullingPreferenceFeatures(item: comparison) else {
            notice = "需要两张具有当前评分特征的照片；偏好记录只在你开启学习后保存。"; return
        }
        let run = activeComparisonRun
        let baseline = run?.primaryCandidates.first(where: { [current.id, comparison.id].contains($0) })
        let event = CullingPreferenceEvent(batchID: batch.id, scopeID: run?.scopeID ?? groupingSnapshot?.groups.first(where: { $0.memberIDs.contains(current.id) })?.id ?? current.id,
            shownIDs: [current.id, comparison.id], fingerprints: [current.id: current.asset.fingerprint, comparison.id: comparison.asset.fingerprint],
            preferredID: preferredID, features: [current.id: a, comparison.id: b], baselinePreferredID: baseline,
            exposure: run == nil ? .unknown : .shown, suggestionRevision: run?.scopeRevision)
        Task {
            do { preferenceState = try await preferenceStore?.record(event) ?? preferenceState; preferenceUndoEventID = event.id; canUndo = true; notice = "已记录这两张之间的明确偏好。" }
            catch { self.error = error.localizedDescription }
        }
    }
}
