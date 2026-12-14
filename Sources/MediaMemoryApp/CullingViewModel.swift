import AppKit
import AVKit
import Combine
import MediaMemoryCore

@MainActor
final class CullingViewModel: ObservableObject {
    @Published var batches: [CullingBatch] = []
    @Published var batch: CullingBatch?
    @Published var view = CullingViewState()
    @Published var mode = "grid"
    @Published var compareID: String?
    @Published var photo: CullingPhotoImage?
    @Published var comparisonPhoto: CullingPhotoImage?
    @Published var player: AVPlayer?
    @Published var isPlaying = false
    @Published var previewError: String?
    @Published var isLoadingPreview = false
    @Published var isBusy = false
    @Published var error: String?
    @Published var notice: String?
    @Published var importProgress: String?
    @Published var importIssues: [String] = []
    @Published var sourceAccessRevision: [String: Int] = [:]
    @Published var exportProgress: String?
    @Published var lastExportURL: URL?
    @Published var analysisProgress: String?
    @Published var analysisWarning: String?
    @Published var analyzingAssetIDs: Set<String> = []
    @Published var isReviewingDetails = false
    @Published var zoom: Double = 0
    @Published var center = CGPoint(x: 0.5, y: 0.5)
    @Published var comparisonCenter = CGPoint(x: 0.5, y: 0.5)
    @Published var synchronizedPanning = true
    @Published var playbackMS: Int64 = 0
    @Published var rangeStart = "0.0"
    @Published var rangeEnd = "0.0"
    @Published var rangeUse: CullingRangeUse = .both
    @Published var rangeDirty = false
    @Published var showUnsavedRange = false
    @Published var rejectConflicts: [CullingItem] = []
    @Published var canUndo = false
    @Published var canRedo = false
    weak var app: AppModel?
    var store: CullingStore?
    var sources: CullingSourceCatalog?
    var sourceAssets: [MediaAssetRecord] = []
    var importTask: Task<Void, Never>?
    var importBatchID: String?
    var importIsOpeningBatch = false
    var exportTask: Task<Void, Never>?
    var previewTask: Task<Void, Never>?
    var analysisTask: Task<Void, Never>?
    var isResettingAnalysis = false
    var analysisGeneration = UUID()
    var viewSaveTask: Task<Void, Never>?
    var timeObserver: Any?
    var playerRateObservation: NSKeyValueObservation?
    var generation = UUID()
    var frozenID: String?
    var pendingNavigation: (() -> Void)?
    var pendingReject: [CullingItem] = []
    var rangeDraftAssetID: String?
    var rangeDraftFingerprint: String?
    var undoEntry: (CullingMutationReceipt, CullingViewState)?
    var redoEntry: (CullingMutationReceipt, CullingViewState)?
    @Published var selectionState: CullingSelectionState? {
        didSet { selectedUseIDSet = selectionState?.evaluation.selectedSet ?? []; staleSelectionIDSet = Set(selectionState?.evaluation.staleManualIDs ?? []); selectionConflictIDSet = Set(selectionState?.evaluation.conflictIDs ?? []) }
    }
    var selectedUseIDSet = Set<String>()
    var staleSelectionIDSet = Set<String>()
    var selectionConflictIDSet = Set<String>()
    @Published var groupingSnapshot: CullingGroupingSnapshot?
    @Published var groupingProgress: String?
    @Published var comparisonRuns: [CullingStoredComparisonRun] = [] {
        didSet {
            // Payloads may change without a generation bump. Keep only exact matches.
            var current: [String: (payload: Data, run: CullingComparisonRun)] = [:]
            for stored in comparisonRuns where stored.status != .stale {
                if let cached = decodedComparisonRuns[stored.id], cached.payload == stored.payload {
                    current[stored.id] = cached
                }
            }
            decodedComparisonRuns = current
        }
    }
    var decodedComparisonRuns: [String: (payload: Data, run: CullingComparisonRun)] = [:]
    @Published var comparisonProgress: String?
    @Published var exportSnapshot: CullingExportSnapshot?
    @Published var preferenceState = CullingPreferenceState()
    @Published var manualComparisonIDs: [String] = []
    @Published var comparisonPaused = false
    @Published var processingGroupAdvances = false
    var preferenceStore: CullingPreferenceStore?
    var groupingGeneration = UUID()
    var groupingTask: Task<Void, Never>?
    var groupingRetryFailedRequested = false
    var comparisonTask: Task<Void, Never>?
    var comparisonPauseTask: Task<Void, Never>?
    var comparisonService: CullingComparisonService?
    var comparisonServiceEndpoint: ModelEndpoint?
    var comparisonGeneration = UUID()
    var comparisonInFlight = false
    var selectionUndo: CullingSelectionReceipt?
    var selectionRedo: CullingSelectionReceipt?
    var groupingUndo: CullingGroupingMutationReceipt?
    var groupingRedo: CullingGroupingMutationReceipt?
    var preferenceUndoEventID: String?
    var groupIndexByID: [String: Int] = [:]
    var capturePositions: [String: Int] = [:]
    var itemIndex: [String: CullingItem] = [:]
    let inspector = CullingMediaInspector.shared

    var allAssets: [MediaAssetRecord] {
        let directIDs = Set(sourceAssets.map(\.id))
        return (app?.assets ?? []).filter { !directIDs.contains($0.id) } + sourceAssets
    }

    var current: CullingItem? { batch?.items.first { $0.id == view.selectedAssetID } }
    var comparison: CullingItem? { batch?.items.first { $0.id == compareID } }
    var selectedItems: [CullingItem] {
        guard !view.selectedAssetIDs.isEmpty else { return [] }
        let ids = Set(view.selectedAssetIDs)
        let items = mode == "grid" || view.filter == "groups" ? visibleItems : batch?.items ?? []
        return items.filter { ids.contains($0.id) }
    }
    @Published var similarityGroups: [[String]] = []
    func resultFreshness(_ item: CullingItem) -> CullingResultFreshness {
        item.resultFreshness(engineVersion: CullingAutoAnalyzer.engineVersion,
            reanalysisRequested: view.automaticReanalysisIDs.contains(item.id))
    }
    var analysisFailures: [String: String] {
        get {
            Dictionary(uniqueKeysWithValues: (batch?.items ?? []).compactMap { item in
                guard let message = failureMessage(item) else { return nil }
                return (item.id, message)
            })
        }
        set {
            view.automaticFailures = Dictionary(uniqueKeysWithValues: (batch?.items ?? []).compactMap { item in
                guard let message = newValue[item.id] else { return nil }
                return (item.id, CullingAnalysisFailure(sourceFingerprint: item.asset.fingerprint,
                    stage: isInitialAnalysisComplete(item) ? "details" : "suggestion", message: message,
                    suggestionRevision: item.suggestion?.effectiveRevision))
            })
        }
    }
    func failureMessage(_ item: CullingItem) -> String? {
        guard let failure = view.automaticFailures?[item.id], failure.sourceFingerprint == item.asset.fingerprint else { return nil }
        if failure.stage == "suggestion", isInitialAnalysisComplete(item) { return nil }
        if let revision = failure.suggestionRevision, revision != item.suggestion?.effectiveRevision { return nil }
        return failure.message
    }
    func isAnalysisComplete(_ item: CullingItem) -> Bool {
        isInitialAnalysisComplete(item) && !needsDetailAnalysis(item) && failureMessage(item) == nil
    }
    func isInitialAnalysisComplete(_ item: CullingItem) -> Bool { resultFreshness(item) == .current }
    func isWaitingForDetails(_ item: CullingItem) -> Bool {
        isInitialAnalysisComplete(item) && needsDetailAnalysis(item) && !isCheckingDetails(item)
            && failureMessage(item) == nil && item.isAvailable
    }
    func isCheckingDetails(_ item: CullingItem) -> Bool {
        isReviewingDetails && analyzingAssetIDs.contains(item.id)
    }
    var initialAnalysisCount: Int { batch?.items.filter { isInitialAnalysisComplete($0) }.count ?? 0 }
    var waitingDetailCount: Int { batch?.items.filter { isWaitingForDetails($0) }.count ?? 0 }
    var checkingDetailCount: Int { batch?.items.filter { isCheckingDetails($0) }.count ?? 0 }
    var analyzedCount: Int { batch?.items.filter { isAnalysisComplete($0) }.count ?? 0 }
    func scoreLabel(_ item: CullingItem) -> String {
        [.legacy, .reanalysisPending].contains(resultFreshness(item)) ? "之前的评分" : "自动评分"
    }
    func scoreText(_ item: CullingItem) -> String {
        guard let report = item.currentAutoReport else { return "待评分" }
        guard CullingScoring.isFivePointVersion(report.scoringVersion) else { return "旧评分待重算" }
        return "\(resultFreshness(item) == .current ? "" : "之前 ")\(report.score.formatted(.number.precision(.fractionLength(2)))) / 5"
    }
    var previousResultCount: Int {
        batch?.items.filter { [.legacy, .reanalysisPending].contains(resultFreshness($0)) }.count ?? 0
    }
    var missingResultCount: Int { batch?.items.filter { !isInitialAnalysisComplete($0) }.count ?? 0 }
    var analysisScopeItems: [CullingItem] {
        guard let ids = view.automaticRunIDs else { return batch?.items ?? [] }
        let set = Set(ids)
        return batch?.items.filter { set.contains($0.id) } ?? []
    }
    var scopeSuggestionCount: Int { analysisScopeItems.filter { isInitialAnalysisComplete($0) }.count }
    var scopeFailureCount: Int { analysisScopeItems.filter { failureMessage($0) != nil }.count }
    func isUnverifiable(_ item: CullingItem) -> Bool {
        (!item.isAvailable && (!isInitialAnalysisComplete(item) || needsDetailAnalysis(item)))
            || item.currentAutoReport?.issues.contains { ["detail_review_inconclusive", "native_detail_unavailable"].contains($0.code) } == true
    }
    var scopeUnverifiableCount: Int { analysisScopeItems.filter { isUnverifiable($0) }.count }
    var scopeDetailCount: Int { analysisScopeItems.filter { isWaitingForDetails($0) || isCheckingDetails($0) }.count }
    var pendingAnalysisCount: Int { analysisScopeItems.filter { isRunnable($0) }.count }
    var unfinishedComparisonCount: Int {
        let ids = Set(analysisScopeItems.map(\.id))
        return comparisonRuns.filter {
            ![.completed, .stale].contains($0.status) && !ids.isDisjoint(with: $0.sourceFingerprints.keys)
                && comparisonRun($0)?.awaitsUserChoice != true
        }.count
    }
    var comparisonChoiceCount: Int {
        let ids = Set(analysisScopeItems.map(\.id))
        return comparisonRuns.filter {
            $0.status != .stale && !ids.isDisjoint(with: $0.sourceFingerprints.keys) && comparisonRun($0)?.awaitsUserChoice == true
        }.count
    }
    var analysisSummaryTitle: String {
        "\(view.automaticRunIDs == nil ? "" : "所选素材 · ")\(scopeSuggestionCount)/\(analysisScopeItems.count) 项已有选片建议"
    }
    var analysisSummaryDetail: String {
        if let groupingProgress { return groupingProgress }
        if let comparisonProgress { return comparisonProgress }
        if let analysisProgress { return analysisProgress }
        if view.automaticAnalysisPaused && (pendingAnalysisCount > 0 || unfinishedComparisonCount > 0) { return "已暂停，已有评分、候选和手动决定均已保存。" }
        if pendingAnalysisCount > 0 { return "已有建议可直接用于选片，其他素材正在等待分析。" }
        let pending = unfinishedComparisonCount
        let choices = comparisonChoiceCount
        if pending > 0 || choices > 0 {
            return (["已有结果可直接选片。", choices > 0 ? "\(choices) 组模型有分歧，需要你判断。" : "",
                     pending > 0 ? "\(pending) 组分析暂停或未成功，可在 AI 分析中处理。" : ""].filter { !$0.isEmpty }).joined(separator: " ")
        }
        return scopeFailureCount + scopeUnverifiableCount > 0
            ? "本次处理已结束，请查看未成功或未能核实的项目。" : "本次处理已完成，可以继续选片或导出。"
    }
    var showsSuggestionProgress: Bool {
        analysisScopeItems.contains { isRunnable($0) && needsInitialAnalysis($0) }
    }
    var canRestoreAutomaticGrade: Bool { selectedItems.contains { $0.hasManualGrade } }
    var detailReviewItems: [CullingItem] {
        selectedItems.filter { $0.asset.mediaKind == .image && $0.isAvailable
            && isInitialAnalysisComplete($0) && !isWaitingForDetails($0) && !analyzingAssetIDs.contains($0.id) }
    }
    func resultLabel(_ item: CullingItem) -> String {
        if analyzingAssetIDs.contains(item.id) { return isReviewingDetails ? "正在核对主体细节" : "正在生成建议" }
        if failureMessage(item) != nil { return isInitialAnalysisComplete(item) ? "细节核对未成功" : "分析未成功" }
        if isUnverifiable(item) { return "部分细节未能核实" }
        if !item.isAvailable { return "原片暂不可用" }
        if !isInitialAnalysisComplete(item) { return item.currentAutoReport == nil ? "等待分析" : "等待更新建议" }
        return needsDetailAnalysis(item) ? "主体细节待核对" : "已有选片建议"
    }
    func showAnalysisItems(_ filter: String) {
        navigate {
            self.view.similarityAnchorID = nil; self.view.filter = filter
            self.view.grades = []; self.view.mediaKind = nil; self.view.query = ""
            self.setMode("grid"); self.filtersChanged()
        }
    }
    func visibleIssues(_ item: CullingItem) -> [CullingIssue] {
        item.currentAutoReport?.issues.filter {
            $0.code != "detail_review_pending"
                && ($0.code != "audio_not_evaluated" || item.asset.audioTrackCount > 0)
        } ?? []
    }
    func needsHumanReview(_ item: CullingItem) -> Bool {
        guard !item.isReviewed else { return false }
        if item.automaticGradeConflict || isUnverifiable(item) { return true }
        guard isAnalysisComplete(item), let report = item.currentAutoReport, report.reviewRecommended else { return false }
        if report.issues.contains(where: { $0.code == "detail_review_pending" && $0.severity == "info" }) {
            return visibleIssues(item).contains { $0.severity != "info" }
        }
        return true
    }
    var suggestedReviewCount: Int { batch?.items.filter { needsHumanReview($0) }.count ?? 0 }
    func updateGroups() {
        let priorSelection = view.selectedAssetID
        let priorComparison = compareID
        itemIndex = Dictionary(uniqueKeysWithValues: (batch?.items ?? []).map { ($0.id, $0) })
        if activeSimilarityGroupIndex == nil {
            let groups = groupingSnapshot?.groups.filter { $0.memberIDs.count > 1 }.map(\.memberIDs) ?? []
            if similarityGroups != groups { similarityGroups = groups }
        }
        groupIndexByID = Dictionary(uniqueKeysWithValues: similarityGroups.enumerated().flatMap { index, ids in ids.map { ($0, index) } })
        if view.similarityAnchorID != nil, activeSimilarityGroupIndex == nil {
            view.similarityAnchorID = nil
            if view.filter == "groups" {
                mode = "grid"; view.presentationMode = "grid"
                view.selectedAssetIDs = []
                notice = "拍摄组已更新，已返回分组列表。"
            }
        }
        if let members = activeSimilarityGroupIDs {
            view.selectedAssetIDs.removeAll { !members.contains($0) }
            if !members.contains(view.selectedAssetID ?? "") {
                view.selectedAssetID = members.first; frozenID = nil
                if mode != "grid" { view.selectedAssetIDs = members.first.map { [$0] } ?? [] }
            }
            if mode == "compare", compareID == current?.id || !members.contains(compareID ?? "") {
                compareID = members.first { $0 != current?.id }
                view.comparisonAssetID = compareID
            }
        }
        if mode != "grid", priorSelection != view.selectedAssetID || priorComparison != compareID {
            loadPreview()
        }
    }
    var activeSimilarityGroupIndex: Int? {
        guard view.filter == "groups", let anchor = view.similarityAnchorID else { return nil }
        return groupIndexByID[anchor]
    }
    var activeSimilarityGroupIDs: [String]? {
        activeSimilarityGroupIndex.map { similarityGroups[$0] }
    }
    var groupingCounts: (total: Int, grouped: Int, independent: Int) {
        let ids = Set((batch?.items ?? []).map(\.id))
        let groups = (groupingSnapshot?.groups ?? []).map { Set($0.memberIDs).intersection(ids) }.filter { $0.count > 1 }
        let independent = ids.subtracting(Set(groups.flatMap { $0 })).count
        return (groups.count + independent, groups.count, independent)
    }
    var isSimilarityGroupList: Bool { view.filter == "groups" && activeSimilarityGroupIndex == nil }
    var matchingSimilarityGroupIndices: [Int] {
        similarityGroups.indices.filter { index in
            view.query.isEmpty || items(inSimilarityGroup: index).contains {
                $0.asset.filename.localizedCaseInsensitiveContains(view.query)
            }
        }
    }
    func items(inSimilarityGroup index: Int) -> [CullingItem] {
        guard similarityGroups.indices.contains(index) else { return [] }
        return similarityGroups[index].compactMap { itemIndex[$0] }
    }
    func similarityGroupIndex(containing id: String) -> Int? {
        groupIndexByID[id]
    }
    var comparisonCandidates: [CullingItem] {
        let currentID = current?.id
        return visibleItems.filter { $0.asset.mediaKind == .image && $0.id != currentID }
    }
    func showSimilarityGroups() {
        navigate { [weak self] in
            guard let self else { return }
            self.pause(); self.notice = nil; self.frozenID = nil
            self.view.filter = "groups"; self.view.similarityAnchorID = nil
            self.view.search = ""; self.view.grades = []; self.view.mediaKind = nil
            self.mode = "grid"; self.view.presentationMode = "grid"
            self.view.selectedAssetIDs = []
            self.updateGroups()
            self.persistView()
        }
    }
    func openSimilarityGroup(containing id: String, compare: Bool = false) {
        guard similarityGroupIndex(containing: id) != nil else { return }
        navigate { [weak self] in
            guard let self, let index = self.similarityGroupIndex(containing: id) else { return }
            let members = self.similarityGroups[index]
            let first = self.preferredDisplayID(in: members) ?? id
            self.pause(); self.notice = nil; self.frozenID = nil
            self.view.filter = "groups"; self.view.similarityAnchorID = id
            self.view.search = ""; self.view.grades = []; self.view.mediaKind = nil
            self.view.selectedAssetID = first; self.view.selectedAssetIDs = [first]
            self.mode = compare ? "compare" : "grid"; self.view.presentationMode = self.mode
            self.compareID = compare ? self.preferredComparisonID(in: members, excluding: first) : nil
            self.view.comparisonAssetID = self.compareID
            self.zoom = 0; self.center = CGPoint(x: 0.5, y: 0.5)
            self.persistView(); self.loadPreview()
        }
    }
    func moveSimilarityGroup(_ step: Int) {
        guard let index = activeSimilarityGroupIndex,
              similarityGroups.indices.contains(index + step),
              let id = similarityGroups[index + step].first else { return }
        let wasSingle = mode == "single"
        openSimilarityGroup(containing: id, compare: mode == "compare")
        if wasSingle { setMode("single") }
    }
    var comparisonCandidateIndex: Int? { comparisonCandidates.firstIndex { $0.id == compareID } }
    func moveComparison(_ step: Int) {
        let candidates = comparisonCandidates
        guard let index = candidates.firstIndex(where: { $0.id == compareID }), candidates.indices.contains(index + step) else { return }
        setComparison(candidates[index + step].id)
    }
    var visibleItems: [CullingItem] {
        if view.filter == "groups" {
            if let index = activeSimilarityGroupIndex { return items(inSimilarityGroup: index) }
            return matchingSimilarityGroupIndices.flatMap { items(inSimilarityGroup: $0) }
        }
        if view.filter == "manualComparison" { return manualComparisonIDs.compactMap { itemIndex[$0] } }
        let scopeIDs: Set<String> = ["waitingDetails", "analysisFailures", "unverifiable"].contains(view.filter)
            ? Set(analysisScopeItems.map(\.id)) : []
        let selectedUseIDs = selectedUseIDSet
        let needsAttentionIDs = view.filter == "attention" ? attentionIDs : []
        let groups = similarityGroups
        let groupPositions = view.sort == "group"
            ? Dictionary(uniqueKeysWithValues: groups.enumerated().flatMap { gi, ids in ids.enumerated().map { ($0.element, (gi, $0.offset)) } }) : [:]
        let grouped = view.filter == "independent" ? Set(groups.flatMap { $0 }) : []
        let result = (batch?.items ?? []).filter { item in
            // Result-state filters must remain exact even when the selected
            // item's status changes after an automatic save.
            if mode != "grid", item.id == frozenID,
               !["unanalyzed", "newResults", "previousResults", "initialResults", "waitingDetails", "checkingDetails", "analysisFailures", "unverifiable", "independent"].contains(view.filter) { return true }
            guard view.query.isEmpty || item.asset.filename.localizedCaseInsensitiveContains(view.query) else { return false }
            guard view.mediaKind == nil || view.mediaKind == item.asset.mediaKind else { return false }
            guard view.grades.isEmpty || view.grades.contains(item.currentGrade ?? 0) else { return false }
            switch view.filter {
            case "independent": return !grouped.contains(item.id)
            case "selected": return selectedUseIDs.contains(item.id)
            case "attention": return needsAttentionIDs.contains(item.id)
            case "unrated": return item.currentGrade == nil
            case "unanalyzed": return !isInitialAnalysisComplete(item)
            case "newResults": return isInitialAnalysisComplete(item)
            case "initialResults": return isInitialAnalysisComplete(item)
            case "waitingDetails": return (isWaitingForDetails(item) || isCheckingDetails(item)) && scopeIDs.contains(item.id)
            case "checkingDetails": return isCheckingDetails(item)
            case "analysisFailures": return failureMessage(item) != nil && scopeIDs.contains(item.id)
            case "unverifiable": return isUnverifiable(item) && scopeIDs.contains(item.id)
            case "previousResults": return [.legacy, .reanalysisPending].contains(resultFreshness(item))
            case "issues": return !visibleIssues(item).isEmpty
            case "suggestedReview": return needsHumanReview(item)
            case "manual": return item.hasManualGrade
            case "keepers": return (item.currentGrade ?? 0) > 0
            case "pending": return item.needsReview
            case "best": return item.currentGrade == 5
            case "reject": return item.currentGrade == -1
            case "groups": return grouped.contains(item.id)
            case "deferred": return item.review.deferred
            default: return true
            }
        }
        func ordered(_ lhs: CullingItem, _ rhs: CullingItem) -> Bool {
            let first: Bool
            func nameOrder() -> Bool {
                let comparison = lhs.asset.relativePath.localizedStandardCompare(rhs.asset.relativePath)
                return comparison == .orderedSame ? lhs.id < rhs.id : comparison == .orderedAscending
            }
            switch view.sort {
            case "capture":
                let order = capturePositions
                first = (order[lhs.id] ?? Int.max) < (order[rhs.id] ?? Int.max)
            case "grade":
                let l = lhs.currentGrade ?? 0, r = rhs.currentGrade ?? 0
                first = l == r ? nameOrder() : l > r
            case "score":
                let l = lhs.currentAutoReport?.comparableScore ?? -1
                let r = rhs.currentAutoReport?.comparableScore ?? -1
                first = l == r ? nameOrder() : l > r
            case "group":
                let l = groupPositions[lhs.id]?.0 ?? Int.max
                let r = groupPositions[rhs.id]?.0 ?? Int.max
                if l == r, l != Int.max {
                    first = (groupPositions[lhs.id]?.1 ?? 0) < (groupPositions[rhs.id]?.1 ?? 0)
                } else { first = l == r ? nameOrder() : l < r }
            default: first = nameOrder()
            }
            return first
        }
        return result.sorted { view.ascending ? ordered($0, $1) : ordered($1, $0) }
    }

    func start(app: AppModel) async {
        self.app = app
        do {
            let directory = try ApplicationPaths.baseDirectoryURL()
            if store == nil {
                store = try await Task.detached { try CullingStore(url: directory.appendingPathComponent("culling.sqlite")) }.value
            }
            if preferenceStore == nil {
                preferenceStore = try CullingPreferenceStore(url: directory.appendingPathComponent("culling-preferences.json"))
                preferenceState = await preferenceStore!.load()
            }
            if sources == nil {
                sources = try await Task.detached { try CullingSourceCatalog(url: directory.appendingPathComponent("culling-sources.json")) }.value
            }
            sourceAssets = try await sources?.reconcile(knownAssets: app.assets) ?? []
            try await store?.synchronizeAssets(allAssets)
            try await refresh()
            let lastID = UserDefaults.standard.string(forKey: "culling.lastBatchID")
            if batch == nil, let latest = batches.first(where: { $0.id == lastID }) ?? batches.first, let full = try await store?.loadBatch(id: latest.id) { openBatch(full) }
            else if batch != nil { loadPreview(); startAutomaticAnalysis() }
        } catch { self.error = error.localizedDescription }
    }

    func synchronize() async {
        guard let store else { return }
        do {
            let old = current?.asset.fingerprint
            sourceAssets = try await sources?.reconcile(knownAssets: app?.assets ?? []) ?? sourceAssets
            try await store.synchronizeAssets(allAssets)
            try await refresh()
            startGrouping()
            if old != current?.asset.fingerprint { loadPreview() }
            startAutomaticAnalysis()
        } catch { self.error = error.localizedDescription }
    }

    func createBatch(name: String, purpose: String, assets: [MediaAssetRecord]) async -> Bool {
        guard let store, !isBusy else { return false }
        isBusy = true; defer { isBusy = false }
        do {
            sourceAssets = try await sources?.reconcile(knownAssets: app?.assets ?? []) ?? sourceAssets
            try await store.synchronizeAssets(allAssets)
            let canonical = assets.map { asset in
                sourceAssets.first { $0.standardizedPath == asset.standardizedPath && $0.fingerprint == asset.fingerprint } ?? asset
            }
            let created = try await store.createBatch(name: name, purpose: purpose, assets: canonical)
            try await refresh()
            openBatch(created)
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    func chooseBatch(_ id: String) {
        guard !isBusy, let store, id != batch?.id, importTask == nil else { return }
        navigate { [weak self] in
            guard let self else { return }
            self.isBusy = true; self.persistView()
            Task {
                defer { self.isBusy = false }
                await self.viewSaveTask?.value
                do { if let next = try await store.loadBatch(id: id) { self.openBatch(next) } }
                catch { self.error = error.localizedDescription }
            }
        }
    }

    func chooseSources(append: Bool) {
        guard !isBusy, importTask == nil else { return }
        navigate { [weak self] in
            guard let self else { return }
            let panel = NSOpenPanel()
            panel.title = append ? "添加到当前选片" : "打开拍摄素材"
            panel.message = "选择文件夹，或多选照片和视频。直接读取原片，可随时补充素材。"
            panel.prompt = append ? "添加素材" : "开始选片"
            panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
            guard panel.runModal() == .OK else { return }
            self.openSources(panel.urls, append: append)
        }
    }

    // Task-local IDs link asynchronous stages without including any media identifiers.
    func cullingTask(_ stage: String, operation: @escaping @MainActor @Sendable () async -> Void) -> Task<Void, Never> {
        let trace = PipelineTiming.newID()
        return Task {
            await PipelineTiming.$cullingID.withValue(trace) {
                await PipelineTiming.measure(stage, id: trace) { await operation() }
            }
        }
    }

    func openSources(_ urls: [URL], append: Bool) {
        guard let sources, let store, importTask == nil, !isBusy, !urls.isEmpty else { return }
        importBatchID = append ? batch?.id : nil
        importIsOpeningBatch = importBatchID == nil
        if importIsOpeningBatch { isBusy = true }
        let title = urls.count == 1 ? urls[0].lastPathComponent
            : "拍摄素材 · \(Date().formatted(date: .numeric, time: .omitted))"
        let originalCount = append ? batch?.items.count ?? 0 : 0
        let known = allAssets
        importIssues = []; importProgress = "正在读取素材…"
        importTask = cullingTask("culling_import") { [weak self] in
            guard let self else { return }
            defer {
                self.importProgress = nil; self.importTask = nil
                self.startGrouping(retryFailed: true); self.startComparisonDriver()
                self.startAutomaticAnalysis()
                if self.importIsOpeningBatch { self.isBusy = false; self.importIsOpeningBatch = false }
            }
            do {
                try await sources.open(urls, knownAssets: known) { [weak self] update in
                    guard let self else { throw CancellationError() }
                    try await PipelineTiming.measure("culling_import_commit", id: PipelineTiming.cullingID) {
                        try await self.acceptImport(update, title: title, sources: sources, store: store)
                    }
                }
                let added = max(0, (self.batch?.items.count ?? 0) - originalCount)
                self.notice = self.importBatchID == nil ? "没有找到可读取的照片或视频。" : added == 0 ? "这些素材已在当前选片中，读取状态已更新。" : "已添加 \(added) 项素材。"
            } catch is CancellationError {
                self.notice = "已停止添加；已加入的素材与评级均已保存。"
            } catch { self.error = error.localizedDescription }
        }
    }

    func acceptImport(_ update: CullingSourceCatalog.Update, title: String,
                              sources: CullingSourceCatalog, store: CullingStore) async throws {
        let previousFingerprint = current?.asset.fingerprint
        let members = Dictionary(uniqueKeysWithValues: (batch?.items ?? []).map { ($0.id, $0.asset.fingerprint) })
        let changed = update.assets.filter { fresh in
            members[fresh.id].map { $0 != fresh.fingerprint } == true
        }
        sourceAssets = try await sources.reconcile(knownAssets: app?.assets ?? [])
        try await store.synchronizeAssets(allAssets)
        for asset in update.assets { sourceAccessRevision[asset.id, default: 0] += 1 }
        importIssues += update.issues
        importIssues += changed.map { "\($0.filename) 的内容已变化，之前的评级已保留，请重新查看修改后的原片。" }
        importProgress = "正在读取 \(update.completed)/\(update.total) · 已出现的素材可以开始选片"
        guard !update.assets.isEmpty else { return }
        if let id = importBatchID {
            if update.assets.contains(where: { members[$0.id] == nil }) {
                view.automaticRunIDs = nil; persistView()
            }
            try await store.appendImportedAssets(batchID: id, assets: update.assets)
            try await refresh()
            startAutomaticAnalysis()
            if previousFingerprint != current?.asset.fingerprint || update.assets.contains(where: { $0.id == current?.id }) { loadPreview() }
        } else {
            let created = try await store.createBatch(name: title, assets: update.assets)
            importBatchID = created.id
            try await refresh()
            openBatch(created)
            importIsOpeningBatch = false; isBusy = false
        }
    }

    func cancelImport() { importTask?.cancel() }

    func exportOriginals(_ items: [CullingItem]) { prepareExportItems(items, mode: "explicitRange") }

    func cancelExport() { exportTask?.cancel() }

    func openBatch(_ next: CullingBatch) {
        stopComparisonTasks(); groupingGeneration = UUID(); groupingTask?.cancel(); groupingTask = nil; groupingProgress = nil
        groupingSnapshot = nil; selectionState = nil; comparisonRuns = []; manualComparisonIDs = []
        similarityGroups = []; groupIndexByID = [:]; selectionUndo = nil; selectionRedo = nil
        groupingUndo = nil; groupingRedo = nil; comparisonPaused = false
        persistView(); pause()
        stopAnalysisTask()
        analysisWarning = nil
        batch = next; view = next.view
        if view.filter == "all" { view.filter = "initial" }
        if view.filter == "manualComparison" {
            let ids = view.manualComparisonAssetIDs ?? []
            let availableIDs = Set(next.items.filter { $0.asset.mediaKind == .image }.map(\.id))
            if (2...60).contains(ids.count), Set(ids).count == ids.count, Set(ids).isSubset(of: availableIDs) {
                manualComparisonIDs = ids
            } else { view.filter = "initial"; view.presentationMode = "grid"; view.manualComparisonAssetIDs = nil }
        }
        if ["initialResults", "newResults"].contains(view.filter) { view.filter = "all" }
        UserDefaults.standard.set(next.id, forKey: "culling.lastBatchID")
        if !next.items.contains(where: { $0.id == view.selectedAssetID }) { view.selectedAssetID = next.items.first?.id }
        view.selectedAssetIDs = view.selectedAssetID.map { [$0] } ?? []
        undoEntry = nil; redoEntry = nil; canUndo = false; canRedo = false
        mode = view.presentationMode ?? "grid"
        compareID = next.view.comparisonAssetID; frozenID = nil; rangeDirty = false; zoom = 0
        updateGroups()
        if view.filter == "groups", view.similarityAnchorID == nil, mode != "grid" {
            if let id = current?.id, similarityGroupIndex(containing: id) != nil { view.similarityAnchorID = id }
            else { mode = "grid"; view.presentationMode = "grid" }
            updateGroups()
        }
        if isSimilarityGroupList { view.selectedAssetIDs = [] }
        if mode == "grid" {
            let visibleIDs = Set(visibleItems.map(\.id))
            view.selectedAssetIDs.removeAll { !visibleIDs.contains($0) }
        }
        if let draft = view.rangeDraft {
            view.selectedAssetID = draft.assetID; view.selectedAssetIDs = [draft.assetID]
            rangeStart = draft.start; rangeEnd = draft.end
            rangeUse = current?.asset.audioTrackCount == 0 ? .visual : draft.use
            rangeDraftAssetID = draft.assetID; rangeDraftFingerprint = draft.sourceFingerprint
            rangeDirty = true; mode = "single"
        }
        loadPreview()
        Task {
            guard self.batch?.id == next.id, self.app?.isCullingPresented == true else { return }
            try? await self.reloadSelection()
            guard self.batch?.id == next.id, self.app?.isCullingPresented == true else { return }
            self.startGrouping(); self.startComparisonDriver()
        }
        startAutomaticAnalysis()
    }

    func select(_ id: String, extending: Bool = false) {
        guard !isBusy else { return }
        navigate { [weak self] in
            guard let self else { return }
            self.notice = nil
            if extending {
                if self.view.selectedAssetIDs.contains(id) { self.view.selectedAssetIDs.removeAll { $0 == id } }
                else { self.view.selectedAssetIDs.append(id) }
            } else { self.view.selectedAssetIDs = [id] }
            if self.view.selectedAssetID != id {
                if self.mode == "compare", self.compareID == id {
                    self.compareID = self.view.selectedAssetID
                    self.view.comparisonAssetID = self.compareID
                }
                self.pause(); self.view.selectedAssetID = id; self.view.playbackMS = 0
                self.frozenID = nil; self.zoom = 0; self.center = CGPoint(x: 0.5, y: 0.5)
                self.loadPreview()
            }
            self.persistView()
        }
    }

    func selectAllVisible() {
        guard !isBusy, mode == "grid", !isSimilarityGroupList else { return }
        view.selectedAssetIDs = visibleItems.map(\.id); persistView()
    }

    func move(_ step: Int) {
        guard !isSimilarityGroupList else { return }
        let items = visibleItems
        guard !items.isEmpty else { return }
        let index = items.firstIndex { $0.id == view.selectedAssetID } ?? 0
        select(items[min(max(index + step, 0), items.count - 1)].id)
    }

    func filtersChanged() {
        notice = nil
        frozenID = nil
        let ids = Set(visibleItems.map(\.id))
        view.selectedAssetIDs.removeAll { !ids.contains($0) }
        // A changed filter is a request to browse its results, not keep a hidden
        // inspected item available for rating outside that result set.
        if mode != "grid" { setMode("grid") }
        persistView()
    }

    func updateFilters(_ change: @escaping (inout CullingViewState) -> Void) {
        navigate { [weak self] in
            guard let self else { return }
            change(&self.view)
            self.filtersChanged()
        }
    }

    func clearFilters() {
        navigate { [weak self] in
            guard let self else { return }
            self.view.filter = "all"; self.view.similarityAnchorID = nil; self.view.search = ""
            self.view.grades = []; self.view.mediaKind = nil
            self.filtersChanged()
        }
    }

    func setMode(_ value: String) {
        navigate { [weak self] in
            guard let self else { return }
            self.notice = nil
            let visible = self.visibleItems
            if value != "grid", !visible.contains(where: { $0.id == self.current?.id }) {
                self.view.selectedAssetID = visible.first?.id
            }
            if value == "compare" {
                let photos = visible.filter { $0.asset.mediaKind == .image }
                guard photos.count >= 2 else {
                    self.notice = "至少需要两张照片才能对比。可先清除筛选或添加照片。"
                    return
                }
                let selected = photos.filter { self.view.selectedAssetIDs.contains($0.id) }
                if selected.count == 2, !selected.contains(where: { $0.id == self.current?.id }) {
                    self.view.selectedAssetID = selected.first?.id
                } else if self.current?.asset.mediaKind != .image { self.view.selectedAssetID = photos.first?.id }
            }
            self.mode = value; self.view.presentationMode = value
            if value == "compare" {
                self.pause()
                self.compareID = self.selectedItems.first { $0.id != self.current?.id && $0.asset.mediaKind == .image }?.id
                    ?? self.preferredComparisonID(in: self.focusedComparisonScope?.memberIDs ?? self.visibleItems.map(\.id), excluding: self.current?.id)
            } else {
                self.compareID = nil
            }
            if value != "grid" { self.view.selectedAssetIDs = self.current.map { [$0.id] } ?? [] }
            self.view.comparisonAssetID = self.compareID
            self.persistView(); self.loadPreview()
        }
    }

    func setComparison(_ id: String?) {
        guard !isBusy, id != current?.id else { return }
        if let id, !comparisonCandidates.contains(where: { $0.id == id }) { return }
        compareID = id; view.comparisonAssetID = id; persistView(); loadPreview()
    }
    func focusComparison() {
        guard !isBusy, let other = comparison else { return }
        let previous = current?.id
        select(other.id)
        compareID = previous; view.comparisonAssetID = previous
        persistView(); loadPreview()
    }
    func setZoom(_ value: Double) { guard !isBusy else { return }; zoom = value; loadPreview() }

    func loadPreview() {
        previewTask?.cancel(); generation = UUID()
        let request = generation
        pause(); photo = nil; comparisonPhoto = nil; previewError = nil
        guard let item = current else { isLoadingPreview = false; return }
        isLoadingPreview = true
        let wantsFull = zoom != 0
        let other = mode == "compare" ? comparison : nil
        previewTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == request { self.isLoadingPreview = false } }
            do {
                let (asset, url) = try await self.authorized(item)
                if asset.mediaKind == .image {
                    let result = wantsFull
                        ? try await self.inspector.photoFullResolution(asset: asset, url: url)
                        : try await self.inspector.photoPreview(asset: asset, url: url)
                    guard !Task.isCancelled, self.generation == request else { return }
                    self.photo = result
                } else {
                    _ = try await self.inspector.verifySource(asset: asset, url: url)
                    let avAsset = AVURLAsset(url: url)
                    let playable = try await AsyncTimeout.run(for: .seconds(20), operationName: "选片视频") {
                        try await avAsset.load(.isPlayable)
                    }
                    guard playable else { throw CullingStoreError.sourceUnavailable(item.id) }
                    _ = try await self.inspector.verifySource(asset: asset, url: url)
                    guard !Task.isCancelled, self.generation == request else { return }
                    let player = AVPlayer(playerItem: AVPlayerItem(asset: avAsset))
                    self.player = player
                    self.playerRateObservation = player.observe(\.rate, options: [.initial, .new]) { [weak self] player, _ in
                        let playing = player.rate != 0
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == request else { return }
                            self.isPlaying = playing
                        }
                    }
                    let position = min(max(0, self.view.playbackMS), max(0, asset.durationMS - 1))
                    player.seek(to: CMTime(value: position, timescale: 1_000), completionHandler: { _ in })
                    self.playbackMS = position
                    self.timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 250, timescale: 1_000), queue: .main) { [weak self] time in
                        MainActor.assumeIsolated {
                            guard let self, self.generation == request, time.seconds.isFinite else { return }
                            self.playbackMS = Int64(time.seconds * 1_000)
                            if abs(self.playbackMS - self.view.playbackMS) >= 2_000 { self.persistView() }
                        }
                    }
                    if !self.rangeDirty {
                        self.rangeStart = "0.0"; self.rangeEnd = String(format: "%.1f", Double(asset.durationMS) / 1_000)
                        self.rangeUse = asset.audioTrackCount > 0 ? .both : .visual
                    }
                }
                if let other {
                    let (asset, url) = try await self.authorized(other)
                    let result = wantsFull
                        ? try await self.inspector.photoFullResolution(asset: asset, url: url)
                        : try await self.inspector.photoPreview(asset: asset, url: url)
                    guard !Task.isCancelled, self.generation == request else { return }
                    self.comparisonPhoto = result
                }
            } catch {
                if !Task.isCancelled, self.generation == request { self.previewError = error.localizedDescription }
            }
        }
    }

    func thumbnail(_ item: CullingItem) async -> CGImage? {
        do {
            let (asset, url) = try await authorized(item)
            if asset.mediaKind == .image { return try await inspector.photoPreview(asset: asset, url: url, maximumPixelSize: 360).image }
            return try await inspector.videoThumbnail(asset: asset, url: url, timeMS: 0, maximumPixelSize: 360).image
        } catch { return nil }
    }

    func authorized(_ item: CullingItem) async throws -> (MediaAssetRecord, URL) {
        try await PipelineTiming.measure("culling_authorization", id: PipelineTiming.cullingID) {
            try await resolveAuthorizedSource(item)
        }
    }

    private func resolveAuthorizedSource(_ item: CullingItem) async throws -> (MediaAssetRecord, URL) {
        let pair: (MediaAssetRecord, URL)
        if let direct = try await sources?.authorizedSource(assetID: item.id) { pair = direct }
        else if let app { pair = try await app.authorizedCullingSource(assetID: item.id) }
        else { throw CullingStoreError.sourceUnavailable(item.id) }
        guard pair.0.fingerprint == item.asset.fingerprint else { throw CullingStoreError.sourceChanged(item.id) }
        return pair
    }

    func targets(_ items: [CullingItem], verify: Bool) async throws -> [CullingMutationTarget] {
        var result: [CullingMutationTarget] = []
        for item in items {
            var verified: String?
            if verify {
                let (asset, url) = try await authorized(item)
                verified = try await inspector.verifySource(asset: asset, url: url).fingerprint
            }
            result.append(CullingMutationTarget(assetID: item.id, sourceFingerprint: item.asset.fingerprint,
                expectedAnnotationRevision: item.annotation.revision, verifiedSourceFingerprint: verified,
                expectedSuggestionRevision: item.currentSuggestionRevision))
        }
        return result
    }

    func grade(_ value: Int?) {
        guard !isBusy, !selectedItems.isEmpty else { return }
        if rangeDirty { navigate { [weak self] in self?.grade(value) }; return }
        let items = selectedItems
        let conflicts = value == -1 ? items.filter { !$0.currentRanges.isEmpty } : []
        if !conflicts.isEmpty { pendingReject = items; rejectConflicts = conflicts; return }
        guard let batchID = batch?.id else { return }
        isBusy = true
        Task { await applyGrade(value, items: items, batchID: batchID) }
    }

    func confirmReject() {
        guard !isBusy, let batchID = batch?.id else { return }
        let items = pendingReject
        let overrides = Dictionary(uniqueKeysWithValues: rejectConflicts.map { ($0.id, $0.annotation.rangeRevision) })
        rejectConflicts = []; pendingReject = []
        isBusy = true
        Task { await applyGrade(-1, items: items, batchID: batchID, overrides: overrides) }
    }

    func applyGrade(_ value: Int?, items: [CullingItem], batchID: String, overrides: [String: Int64] = [:]) async {
        let nextID: String? = {
            guard view.autoAdvance, mode == "single", items.count == 1, current?.asset.mediaKind == .image else { return nil }
            let list = visibleItems
            guard let index = list.firstIndex(where: { $0.id == items[0].id }), index + 1 < list.count else { return nil }
            return list[index + 1].id
        }()
        let ok = await mutate(batchID: batchID, reserved: true) { store, id in
            let targets = try await self.targets(items, verify: true)
            return try await store.applyGrade(batchID: id, targets: targets, grade: value,
                rejectRangeRevisionOverrides: overrides, markReviewed: true)
        }
        if ok {
            frozenID = current?.id
            notice = "已保存 \(items.count) 项：\(Self.gradeLabel(value))"
            if let nextID { select(nextID) }
        }
    }

    func deferSelected() {
        guard !isBusy, let batchID = batch?.id else { return }
        let items = selectedItems
        isBusy = true
        Task { _ = await mutate(batchID: batchID, reserved: true) { store, id in
            try await store.deferItems(batchID: id, targets: self.targets(items, verify: false))
        } }
    }

    func confirmExisting() {
        guard !isBusy, let batchID = batch?.id else { return }
        let items = selectedItems
        isBusy = true
        Task { _ = await mutate(batchID: batchID, reserved: true) { store, id in
            try await store.markReviewed(batchID: id, targets: self.targets(items, verify: true))
        } }
    }

    func mutate(batchID: String? = nil, reserved: Bool = false,
                        _ operation: (CullingStore, String) async throws -> CullingMutationReceipt) async -> Bool {
        guard (!isBusy || reserved), let store, let id = batchID ?? batch?.id else { return false }
        isBusy = true; defer { isBusy = false }
        notice = nil
        let previousView = view
        do {
            let receipt = try await operation(store, id)
            selectionUndo = nil; selectionRedo = nil; groupingUndo = nil; groupingRedo = nil
            undoEntry = (receipt, previousView); redoEntry = nil; canUndo = true; canRedo = false
            do { try await refresh() }
            catch { self.error = "人工结果已保存，但界面刷新失败：\(error.localizedDescription)" }
            if mode == "grid" {
                let visible = Set(visibleItems.map(\.id))
                view.selectedAssetIDs.removeAll { !visible.contains($0) }
            }
            persistView()
            return true
        } catch {
            self.error = error.localizedDescription
            try? await refresh()
            return false
        }
    }

    func undo(redo: Bool = false) {
        navigate { [weak self] in self?.performUndo(redo: redo) }
    }

    func performUndo(redo: Bool) {
        if performSelectionUndo(redo: redo) { return }
        guard !isBusy, let store, let entry = redo ? redoEntry : undoEntry else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let oldView = view
                let inverse = try await store.undo(entry.0)
                try await refresh()
                var restored = entry.1; restored.revision = max(view.revision, restored.revision) + 1
                restored.automaticAnalysisPaused = view.automaticAnalysisPaused
                restored.automaticReanalysisIDs = view.automaticReanalysisIDs
                restored.automaticDetailIDs = view.automaticDetailIDs
                view = restored; frozenID = view.selectedAssetID
                mode = view.presentationMode ?? "grid"; compareID = view.comparisonAssetID
                updateGroups()
                if redo { undoEntry = (inverse, oldView); redoEntry = nil }
                else { redoEntry = (inverse, oldView); undoEntry = nil }
                canUndo = undoEntry != nil; canRedo = redoEntry != nil
                loadPreview(); persistView()
                notice = redo ? "已重做最近一步" : "已撤销最近一步"
            } catch { self.error = error.localizedDescription }
        }
    }

    func saveRange() async -> Bool {
        guard !rangeDirty || (rangeDraftAssetID == current?.id && rangeDraftFingerprint == current?.asset.fingerprint) else {
            error = "原视频已变化。请放弃这次未保存的标记，再重新选择片段。"; return false
        }
        guard let item = current, let start = Double(rangeStart), let end = Double(rangeEnd),
              start.isFinite, end.isFinite, start >= 0, start < end,
              end <= Double(item.asset.durationMS) / 1_000 else {
            error = "请输入视频时长内的有效起止秒数，起点须早于终点。"; return false
        }
        let range = CullingRange(startMS: Int64(start * 1_000), endMS: Int64(end * 1_000),
            use: item.asset.audioTrackCount > 0 ? rangeUse : .visual, sourceFingerprint: item.asset.fingerprint)
        let ok = await mutate { store, id in
            let target = try await self.targets([item], verify: true)[0]
            return try await store.saveRange(batchID: id, target: target, range: range)
        }
        if ok {
            rangeDirty = false; view.rangeDraft = nil; persistView()
            notice = "片段已标记，导出时会附上起止时间，视频仍保留完整原片。"
        }
        return ok
    }

    func removeRange(_ range: CullingRange) {
        guard let item = current else { return }
        Task { _ = await mutate { store, id in
            try await store.removeRange(batchID: id, target: self.targets([item], verify: false)[0], rangeID: range.id)
        } }
    }

    func markRangeBoundary(start: Bool) {
        if start { rangeStart = String(format: "%.3f", Double(playbackMS) / 1_000) }
        else { rangeEnd = String(format: "%.3f", Double(playbackMS) / 1_000) }
        rangeEdited()
    }

    func rangeEdited() {
        if !rangeDirty { rangeDraftAssetID = current?.id; rangeDraftFingerprint = current?.asset.fingerprint }
        rangeDirty = true
        if let id = rangeDraftAssetID, let fingerprint = rangeDraftFingerprint {
            view.rangeDraft = CullingRangeDraft(assetID: id, sourceFingerprint: fingerprint,
                start: rangeStart, end: rangeEnd, use: rangeUse)
            persistView()
        }
    }

    func seek(_ ms: Int64) { player?.seek(to: CMTime(value: ms, timescale: 1_000)) }
    func togglePlayback() {
        guard mode == "single", current?.asset.mediaKind == .video, let player else { return }
        if player.rate == 0 {
            if playbackMS >= (current?.asset.durationMS ?? 0) - 50 { player.seek(to: .zero) }
            player.play()
        } else { player.pause() }
        isPlaying = player.rate != 0
    }
    func pause() {
        playerRateObservation?.invalidate(); playerRateObservation = nil
        if let player {
            let seconds = player.currentTime().seconds
            if seconds.isFinite { view.playbackMS = max(0, Int64(seconds * 1_000)) }
            player.pause()
            if let timeObserver { player.removeTimeObserver(timeObserver) }
        }
        timeObserver = nil; player = nil; isPlaying = false
    }

    func navigate(_ action: @escaping () -> Void) {
        guard !isBusy else { return }
        if rangeDirty { pendingNavigation = action; showUnsavedRange = true }
        else { action() }
    }
    func resolveUnsaved(save: Bool) {
        showUnsavedRange = false
        Task {
            if save, !(await saveRange()) { return }
            rangeDirty = false; view.rangeDraft = nil; persistView()
            let action = pendingNavigation; pendingNavigation = nil; action?()
        }
    }
    func cancelNavigation() { pendingNavigation = nil; showUnsavedRange = false }
    func requestExit(_ action: @escaping () -> Void) { navigate(action) }
    func stop() {
        previewTask?.cancel(); generation = UUID(); pause(); persistView()
        stopAnalysisTask(); stopComparisonTasks(); groupingGeneration = UUID(); groupingTask?.cancel(); groupingTask = nil; groupingProgress = nil
        photo = nil; comparisonPhoto = nil
    }

    func persistView() {
        guard let store, let batchID = batch?.id else { return }
        if let player, player.currentTime().seconds.isFinite { view.playbackMS = Int64(max(0, player.currentTime().seconds) * 1_000) }
        view.revision += 1
        let snapshot = view
        if let index = batches.firstIndex(where: { $0.id == batchID }) { batches[index].view = snapshot }
        // Each task captures the batch and revision; the store rejects out-of-order arrivals.
        viewSaveTask = Task {
            do { try await store.saveView(batchID: batchID, view: snapshot) }
            catch CullingStoreError.staleView { }
            catch { self.error = error.localizedDescription }
        }
    }

    func refresh(analysisToken: UUID? = nil, expectedBatchID: String? = nil) async throws {
        guard let store else { return }
        let id = batch?.id
        let latest = try await store.listBatchSummaries()
        var snapshot: CullingSelectionSnapshot?
        if let id, latest.contains(where: { $0.id == id }) {
            snapshot = try await PipelineTiming.measure("culling_projection", id: PipelineTiming.cullingID) {
                try await store.loadSelectionSnapshot(batchID: id)
            }
        }
        guard batch?.id == id else { return }
        if let analysisToken {
            try Task.checkCancellation()
            guard analysisGeneration == analysisToken, batch?.id == expectedBatchID else { return }
        }
        batches = latest
        if let snapshot {
            batch = snapshot.batch
            applySelectionSnapshot(snapshot)
            PipelineTiming.mark("culling_view_published", id: PipelineTiming.cullingID)
        } else if id != nil { batch = nil }
    }

    func finish() {
        guard let store, let batch, !isBusy else { return }
        navigate { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.isBusy = true; defer { self.isBusy = false }
                do {
                    self.batch = try await store.finishBatch(id: batch.id)
                    try await self.refresh(); self.notice = "已确认这组选片，所有评级已保存。"
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    func resumeAnalysis() {
        let ids = Set(analysisScopeItems.map(\.id))
        analysisFailures = analysisFailures.filter { !ids.contains($0.key) }
        view.automaticAnalysisPaused = false; comparisonPaused = false; analysisWarning = nil
        persistView()
        let batchID = batch?.id
        Task {
            await comparisonPauseTask?.value
            guard batch?.id == batchID, !view.automaticAnalysisPaused else { return }
            do {
                try await resumePausedAnalysisComparisons()
                startAutomaticAnalysis()
            } catch { self.error = error.localizedDescription }
        }
    }

    func cancelAnalysis() {
        view.automaticAnalysisPaused = true; comparisonPaused = true
        persistView(); stopComparisonTasks(); stopAnalysisTask()
    }

    func stopAnalysisTask(reload: Bool = true) {
        analysisGeneration = UUID()
        analysisTask?.cancel(); analysisTask = nil; analysisProgress = nil
        analyzingAssetIDs = []; isReviewingDetails = false
        // A store transaction may have committed just before cancellation.
        // Reload that truth without allowing the old worker to publish state.
        let token = analysisGeneration
        if reload, let batchID = batch?.id {
            Task { [weak self] in
                guard let self, self.analysisGeneration == token, self.batch?.id == batchID else { return }
                try? await self.refresh(analysisToken: token, expectedBatchID: batchID)
            }
        }
    }

    func reanalyzeSelected() {
        guard !isBusy, let store, let batchID = batch?.id else { return }
        let items = selectedItems
        let ids = Set(items.map(\.id))
        guard !ids.isEmpty else { return }
        let previousWorker = analysisTask
        stopComparisonTasks(); groupingGeneration = UUID(); groupingTask?.cancel(); groupingTask = nil; groupingProgress = nil
        isBusy = true; isResettingAnalysis = true
        stopAnalysisTask(reload: false)
        let token = analysisGeneration
        notice = nil
        persistView()
        Task {
            defer { isBusy = false; isResettingAnalysis = false }
            do {
                await viewSaveTask?.value
                let reset = try await store.resetAutomaticAnalysis(batchID: batchID,
                    targets: targets(items, verify: false))
                if batch?.id == batchID {
                    batch = reset
                    if let index = batches.firstIndex(where: { $0.id == batchID }) { batches[index] = reset }
                    view.revision = max(view.revision, reset.view.revision)
                    view.automaticReanalysisIDs.removeAll { ids.contains($0) }
                    view.automaticDetailIDs.removeAll { ids.contains($0) }
                    analysisFailures = analysisFailures.filter { !ids.contains($0.key) }
                    analysisWarning = nil
                    view.automaticRunIDs = items.map(\.id)
                    // Clearing the derived similarity evidence must not navigate away
                    // from the photo/pair the user is currently inspecting.
                    if view.filter == "groups" {
                        view.filter = "all"; view.similarityAnchorID = nil
                    }
                    frozenID = view.selectedAssetID
                    updateGroups()
                    persistView()
                }
                // Cancellation prevents old reports being saved. Draining also ensures
                // no old evidence can refill the cache after it has been cleared.
                await previousWorker?.value
                await inspector.clearAnalysisEvidence(assetIDs: ids)
                guard analysisGeneration == token, batch?.id == batchID else { return }
                view.automaticAnalysisPaused = false; comparisonPaused = false
                persistView()
                notice = "已清除 \(ids.count) 项素材的自动分析信息，将从头分析。"
                isResettingAnalysis = false
                try await reloadSelection(); startGrouping(); startAutomaticAnalysis()
            } catch {
                self.error = "清除自动分析信息失败：\(error.localizedDescription)"
                self.view.automaticAnalysisPaused = true; self.persistView()
            }
        }
    }

    func restoreAutomaticGrade() {
        guard !isBusy, let batchID = batch?.id else { return }
        let items = selectedItems.filter { $0.hasManualGrade }
        guard !items.isEmpty else { return }
        isBusy = true
        Task {
            let saved = await mutate(batchID: batchID, reserved: true) { store, id in
                try await store.resetManualGrade(batchID: id, targets: self.targets(items, verify: true))
            }
            if saved { notice = "已对 \(items.count) 项使用自动评级。" }
        }
    }

    func reviewSelectedDetails() {
        guard !isResettingAnalysis else { return }
        let ids = detailReviewItems.map(\.id)
        guard !ids.isEmpty else { return }
        stopAnalysisTask()
        view.automaticDetailIDs = Array(Set(view.automaticDetailIDs).union(ids)).sorted()
        if let scope = view.automaticRunIDs { view.automaticRunIDs = Array(Set(scope).union(ids)).sorted() }
        analysisFailures = analysisFailures.filter { !ids.contains($0.key) }
        view.automaticAnalysisPaused = false; analysisWarning = nil
        persistView(); startAutomaticAnalysis()
    }

    func needsInitialAnalysis(_ item: CullingItem) -> Bool {
        resultFreshness(item) != .current
    }

    func needsDetailAnalysis(_ item: CullingItem) -> Bool {
        guard item.asset.mediaKind == .image, isInitialAnalysisComplete(item) else { return false }
        // Older builds queued every 4/5-star photo with an informational marker.
        // Those markers are not evidence of a technical doubt.
        return view.automaticDetailIDs.contains(item.id) || hasPendingTechnicalReview(item)
    }

    private func hasPendingTechnicalReview(_ item: CullingItem) -> Bool {
        item.currentAutoReport?.issues.contains { $0.code == "detail_review_pending" && $0.severity != "info" } == true
    }

    func isRunnable(_ item: CullingItem) -> Bool {
        item.isAvailable && failureMessage(item) == nil && (needsInitialAnalysis(item) || needsDetailAnalysis(item))
    }

    struct AnalysisWork: Equatable {
        var ids: [String]
        var details: Bool
    }

    // Mutating even an empty array publishes a full view-state change.
    func clearAnalysisRequests(for id: String) {
        if view.automaticReanalysisIDs.contains(id) { view.automaticReanalysisIDs.removeAll { $0 == id } }
        if view.automaticDetailIDs.contains(id) { view.automaticDetailIDs.removeAll { $0 == id } }
    }

    func nextAnalysisWork(preferDetails: Bool) -> AnalysisWork? {
        // Maintain only the next batch. Preserve explicit detail priority,
        // active-item priority and the original order of all remaining photos.
        var first: CullingItem?, active: CullingItem?
        var firstDetail: String?, activeDetail: String?
        var photos = [String]()
        let explicit = Set(view.automaticDetailIDs)
        for item in analysisScopeItems where item.isAvailable && failureMessage(item) == nil {
            if needsInitialAnalysis(item) {
                if first == nil { first = item }
                if item.id == view.selectedAssetID { active = item }
                if item.asset.mediaKind == .image, photos.count < CullingAutoAnalyzer.photoBatchSize { photos.append(item.id) }
            } else if item.asset.mediaKind == .image {
                if explicit.contains(item.id) { return AnalysisWork(ids: [item.id], details: true) }
                guard hasPendingTechnicalReview(item) else { continue }
                if firstDetail == nil { firstDetail = item.id }
                if item.id == view.selectedAssetID { activeDetail = item.id }
            }
        }
        if preferDetails || first == nil, let id = activeDetail ?? firstDetail { return AnalysisWork(ids: [id], details: true) }
        guard let item = active ?? first else { return nil }
        if item.asset.mediaKind == .video { return AnalysisWork(ids: [item.id], details: false) }
        let rest = photos.filter { $0 != item.id }.prefix(CullingAutoAnalyzer.photoBatchSize - 1)
        return AnalysisWork(ids: [item.id] + rest, details: false)
    }

    func startAutomaticAnalysis() {
        guard !isResettingAnalysis, analysisTask == nil, !view.automaticAnalysisPaused,
              comparisonTask == nil, groupingTask == nil, importTask == nil, groupingSnapshot != nil,
              let store, let batch, let app, app.isCullingPresented else { return }
        guard nextAnalysisWork(preferDetails: false) != nil else { startComparisonDriver(); return }
        let batchID = batch.id
        let token = UUID(); analysisGeneration = token
        let endpoint = app.configuration?.description
        analysisTask = cullingTask("culling_analysis") { [weak self] in
            guard let self else { return }
            defer {
                if self.analysisGeneration == token {
                    self.analysisTask = nil; self.analysisProgress = nil
                    self.analyzingAssetIDs = []; self.isReviewingDetails = false
                    self.startComparisonDriver()
                }
            }
            do {
                let credentials = try await Task.detached(priority: .utility) {
                    try ModelCredentialStore.loadStoredModelCredentials(for: [.description])
                }.value
                try Task.checkCancellation()
                try await self.refresh(analysisToken: token, expectedBatchID: batchID)
                try Task.checkCancellation()
                guard self.analysisGeneration == token, self.batch?.id == batchID else { return }
                let analyzer = CullingAutoAnalyzer(endpoint: endpoint, apiKey: credentials.description)
                var consecutiveFailures = 0
                var preferDetails = false
                while !Task.isCancelled, self.analysisGeneration == token, self.batch?.id == batchID {
                    guard !self.view.automaticAnalysisPaused, self.importTask == nil, self.groupingTask == nil else { break }
                    // Grouping establishes the scope first. A group's initial
                    // comparison supplies its missing scores in the same call.
                    // Explicit single-photo detail requests still take priority.
                    let explicitDetail = self.analysisScopeItems.contains {
                        self.view.automaticDetailIDs.contains($0.id) && self.isRunnable($0)
                    }
                    if !explicitDetail, await self.performComparisonStep() { continue }
                    guard !self.view.automaticAnalysisPaused else { break }
                    guard let work = self.nextAnalysisWork(preferDetails: preferDetails) else { break }
                    let items = work.ids.compactMap { id in self.batch?.items.first { $0.id == id } }
                    guard let first = items.first else { break }
                    let detailWork = work.details
                    let photoBatch = first.asset.mediaKind == .image && !detailWork
                    preferDetails = !detailWork
                    self.analyzingAssetIDs = Set(items.map(\.id)); self.isReviewingDetails = detailWork
                    self.analysisProgress = detailWork ? "正在核对主体细节 · \(first.asset.filename)"
                        : "正在生成建议 · \(items.count) 项"
                    do {
                        var inputs: [CullingAnalysisInput] = []
                        var writeContexts: [String: CullingAnalysisWriteContext] = [:]
                        for item in items {
                            do {
                                let (asset, url) = try await self.authorized(item)
                                inputs.append(CullingAnalysisInput(asset: asset, url: url))
                                writeContexts[item.id] = try await store.analysisWriteContext(assetID: item.id)
                            } catch is CancellationError { throw CancellationError() }
                            catch {
                                guard !Task.isCancelled, self.analysisGeneration == token, self.batch?.id == batchID else { throw CancellationError() }
                                self.analysisFailures[item.id] = error.localizedDescription; consecutiveFailures += 1
                            }
                        }
                        try Task.checkCancellation()
                        guard self.analysisGeneration == token, self.batch?.id == batchID else { break }
                        if !inputs.isEmpty {
                            let results: [CullingAnalysisResult]
                            if photoBatch { results = try await analyzer.analyzePhotos(inputs, purpose: batch.purpose) }
                            else {
                                let input = inputs[0]
                                let suggestion: CullingSuggestion
                                if detailWork, let previous = first.suggestion {
                                    suggestion = try await analyzer.reviewPhotoDetails(asset: input.asset, url: input.url,
                                        purpose: batch.purpose, previous: previous)
                                } else {
                                    suggestion = try await analyzer.analyze(asset: input.asset, url: input.url, purpose: batch.purpose)
                                }
                                results = [CullingAnalysisResult(assetID: input.asset.id, suggestion: suggestion, failure: nil)]
                            }
                            try Task.checkCancellation()
                            guard self.analysisGeneration == token, self.batch?.id == batchID else { break }
                            for result in results {
                                try Task.checkCancellation()
                                guard self.analysisGeneration == token, self.batch?.id == batchID else { break }
                                guard let suggestion = result.suggestion, let input = inputs.first(where: { $0.asset.id == result.assetID }) else {
                                    self.analysisFailures[result.assetID] = result.failure ?? "未取得有效评分。"
                                    consecutiveFailures += 1; continue
                                }
                                do {
                                    try await PipelineTiming.measure("culling_score_commit", id: PipelineTiming.cullingID) {
                                        try await store.saveAutomaticSuggestion(assetID: result.assetID, suggestion: suggestion,
                                            verifiedSourceFingerprint: input.asset.fingerprint, writeContext: writeContexts[result.assetID])
                                    }
                                    try Task.checkCancellation()
                                    guard self.analysisGeneration == token, self.batch?.id == batchID else { break }
                                    if self.current?.id == result.assetID { self.frozenID = result.assetID }
                                    self.clearAnalysisRequests(for: result.assetID)
                                    self.analyzingAssetIDs.remove(result.assetID)
                                    consecutiveFailures = 0
                                } catch is CancellationError { throw CancellationError() }
                                catch {
                                    guard !Task.isCancelled, self.analysisGeneration == token, self.batch?.id == batchID else { throw CancellationError() }
                                    self.analysisFailures[result.assetID] = error.localizedDescription; consecutiveFailures += 1
                                }
                            }
                            self.persistView()
                            try await self.refresh(analysisToken: token, expectedBatchID: batchID)
                            try Task.checkCancellation()
                            guard self.analysisGeneration == token, self.batch?.id == batchID else { break }
                            if self.mode == "grid", !self.view.selectedAssetIDs.isEmpty {
                                let visible = Set(self.visibleItems.map(\.id))
                                if self.view.selectedAssetIDs.contains(where: { !visible.contains($0) }) {
                                    self.view.selectedAssetIDs.removeAll { !visible.contains($0) }
                                }
                            }
                        }
                        self.persistView()
                        if consecutiveFailures >= 3 {
                            self.analysisWarning = "多项素材未能分析，已暂停；可检查问题后重试。已有结果均已保存。"
                            self.view.automaticAnalysisPaused = true; self.persistView(); break
                        }
                    } catch is CancellationError { break }
                    catch {
                        guard self.analysisGeneration == token else { break }
                        for item in items { self.analysisFailures[item.id] = error.localizedDescription }
                        consecutiveFailures += items.count
                        self.persistView()
                        if (error as? CullingAutoAnalysisError)?.isServiceFailure == true || consecutiveFailures >= 3 {
                            self.analysisWarning = "自动分析已暂停：\(error.localizedDescription)"
                            self.view.automaticAnalysisPaused = true; self.persistView(); break
                        }
                    }
                }
                if self.analysisGeneration == token, !self.analysisFailures.isEmpty, self.analysisWarning == nil {
                    self.persistView()
                }
            } catch is CancellationError { }
            catch {
                guard self.analysisGeneration == token else { return }
                self.analysisWarning = error.localizedDescription
                self.view.automaticAnalysisPaused = true; self.persistView()
            }
        }
    }

    static func gradeLabel(_ grade: Int?) -> String {
        switch grade {
        case -1: "删除候选"
        case 1: "1 星 · 留存"
        case 2: "2 星 · 备选"
        case 3: "3 星 · 可用"
        case 4: "4 星 · 优选"
        case 5: "5 星 · 精选"
        default: "未评级"
        }
    }
}
