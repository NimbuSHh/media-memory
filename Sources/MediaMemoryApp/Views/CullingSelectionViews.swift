import AppKit
import MediaMemoryCore
import SwiftUI

struct CullingSelectionToolbar: View {
    @ObservedObject var model: CullingViewModel
    @State private var confirmation: CullingScopeConfirmation?
    @State private var showOptions = false
    @State private var showClearPreferences = false
    @State private var preparingConfirmation = false

    private var hasGrouping: Bool {
        guard let id = model.current?.id else { return false }
        return model.groupingSnapshot?.groups.contains { $0.memberIDs.count > 1 && $0.memberIDs.contains(id) } == true
    }

    var body: some View {
        let selected = model.selectedItems
        let scopeItems = model.activeComparisonItems
        let windows = model.comparisonWindows
        let windowIndex = model.comparisonWindowIndex(in: windows)
        let scope = windows.indices.contains(windowIndex) ? windows[windowIndex] : nil
        let activeStoredRun = model.storedComparison(for: scope?.memberIDs ?? scopeItems.map(\.id))
        let activeRun = activeStoredRun.flatMap(model.comparisonRun)
        let canContinueScope = activeRun?.canContinueAnalysis == true
        let scopeAnalysisTitle = activeStoredRun?.status == .failed ? "重试这组分析"
            : canContinueScope ? "继续这组分析" : windows.count > 1 ? "分析这部分照片" : "分析这组照片"
        let canCompareSelection = (2...60).contains(selected.count) && selected.allSatisfy { $0.asset.mediaKind == .image }
        let canCompareScope = scope != nil && scopeItems.allSatisfy { $0.asset.mediaKind == .image }
        let canActOnScope = !scopeItems.isEmpty && model.selectionState != nil
        let hasScopeFocus = scopeItems.contains { $0.id == model.current?.id }
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                sectionButton("initial", title: "初选", symbol: "square.stack.3d.up")
                sectionButton("attention", title: "需要看看", symbol: "eye", count: model.attentionIDs.count)
                sectionButton("selected", title: "本次选用", symbol: "checkmark.circle", count: model.selectedForUseCount)
                sectionButton("all", title: "全部素材", symbol: "square.grid.2x2")
                Spacer(minLength: 8)
                Menu {
                    Button("导出本次选用…") { model.prepareExport(mode: "selected") }
                    Button("仅导出本次手动选用…") { model.prepareExport(mode: "manual") }
                } label: { Label("导出本次选用…", systemImage: "square.and.arrow.up") }
                    .fixedSize()
                    .disabled(model.selectedForUseCount == 0 || model.exportProgress != nil)
            }
            HStack(spacing: 8) {
                if !selected.isEmpty {
                    Text("勾选 \(selected.count) 项")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Button("选用", systemImage: "checkmark.circle") { model.setSelection(.include) }
                    .disabled(selected.isEmpty)
                Button("暂不选用", systemImage: "minus.circle") { model.setSelection(.exclude) }
                    .disabled(selected.isEmpty)
                Menu {
                    Button("恢复本次选用建议") { model.setSelection(.inherit) }
                        .disabled(selected.isEmpty)
                    Divider()
                    Button("采用这组建议…") { confirm(.acceptSuggestion) }.disabled(!canActOnScope)
                    Button("本组只用这张…") { confirm(.onlyCurrent) }.disabled(!canActOnScope || !hasScopeFocus)
                    Button("本组都不选…") { confirm(.excludeAll) }.disabled(!canActOnScope)
                    Button("稍后决定", action: model.deferCurrentComparison).disabled(activeRun == nil)
                    Divider()
                    Button("合并所选分组…") { confirm(.mergeGroups) }
                        .disabled(model.groupsForMerge.count < 2 || model.groupingProgress != nil)
                        .help("合并被勾选照片所在组的全部成员；不会改变评级或本次选用。")
                    Button("将当前照片移出本组…") { confirm(.splitGroup) }.disabled(!hasGrouping)
                    Button("恢复此范围自动分组…") { confirm(.restoreGrouping) }.disabled(!canActOnScope)
                } label: { Text("选用与分组") }
                    .fixedSize()
                Spacer(minLength: 8)
                Button("并排查看勾选照片", systemImage: "rectangle.split.2x1") { model.startManualComparison() }
                    .disabled(!canCompareSelection)
                    .help("只打开照片浏览，不调用模型；可在下方逐张切换。")
                Menu {
                    Button(scopeAnalysisTitle, action: model.compareCurrentScope)
                        .disabled(!canCompareScope || model.groupingProgress != nil
                            || (activeStoredRun != nil && !canContinueScope))
                    if activeRun?.awaitsUserChoice == true {
                        Text("模型有分歧，请查看已有推荐并自行选择")
                    }
                    Divider()
                    Button("继续剩余组的分析", action: model.continueBatchComparisons)
                        .disabled(model.comparisonProgress != nil || model.analysisProgress != nil)
                    Button("暂停 AI 分析", action: model.pauseComparisons)
                        .disabled(model.comparisonProgress == nil)
                } label: { Label("AI 分析", systemImage: "sparkles") }
                    .help("模型分析与照片浏览独立；查看照片不会追加分析。")
                Button { showOptions.toggle() } label: { Image(systemName: "slider.horizontal.3") }
                    .help("比较与个人偏好设置")
                    .popover(isPresented: $showOptions, arrowEdge: .bottom) { options }
            }
            if let progress = model.groupingProgress {
                HStack(spacing: 7) { ProgressView().controlSize(.mini); Text(progress) }
                    .font(.caption).foregroundStyle(.secondary)
            }
            if windows.count > 1 {
                HStack(spacing: 8) {
                    Text("本组 \(scopeItems.count) 张 · 第 \(windowIndex + 1)/\(windows.count) 段")
                    Text("本段 \(scope?.memberIDs.count ?? 0) 张；候选仅代表本段")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("上一段") { model.moveComparisonWindow(-1) }.disabled(windowIndex == 0)
                    Button("下一段") { model.moveComparisonWindow(1) }
                        .disabled(windowIndex + 1 >= windows.count)
                }.font(.caption)
            }
            if model.comparisonProgress != nil || activeRun != nil {
                comparisonStatus(activeStoredRun, run: activeRun, title: scopeAnalysisTitle)
            }
            if model.preferenceState.enabled, model.mode == "compare", let current = model.current,
               let other = model.comparison, current.id != other.id {
                HStack(spacing: 8) {
                    Text("这次更喜欢").font(.caption).foregroundStyle(.secondary)
                    Button(current.asset.filename) { model.recordPreference(preferredID: current.id) }.lineLimit(1)
                    Button(other.asset.filename) { model.recordPreference(preferredID: other.id) }.lineLimit(1)
                    Text("仅记录明确偏好").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.background.secondary)
        .disabled(model.isBusy || model.batch == nil || preparingConfirmation)
        .sheet(item: $confirmation) { value in
            CullingScopeConfirmationSheet(model: model, confirmation: value)
        }
    }

    private func sectionButton(_ section: String, title: String, symbol: String, count: Int? = nil) -> some View {
        Button { model.showSelectionSection(section) } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                Text(title)
                if let count { Text(count.formatted()).monospacedDigit().foregroundStyle(.secondary) }
            }
        }
        .buttonStyle(.bordered)
        .tint(model.view.filter == section ? .accentColor : nil)
        .accessibilityValue(model.view.filter == section ? "当前页面" : "")
    }

    private func comparisonStatus(_ activeStoredRun: CullingStoredComparisonRun?, run: CullingComparisonRun?, title: String) -> some View {
        HStack(spacing: 8) {
            if let progress = model.comparisonProgress {
                ProgressView().controlSize(.mini)
                Text(progress).lineLimit(2)
            } else if let run {
                Image(systemName: run.searchComplete ? "checkmark.circle" : "circle.dashed")
                Text(run.searchComplete ? "推荐已就绪，选用由你决定"
                     : run.awaitsUserChoice ? "模型仍有分歧，请查看已有推荐并选择"
                     : run.status == .failed ? "部分分析未成功，已有结果保留"
                     : "分析尚未完成，已有结果可先查看")
            }
            Spacer(minLength: 8)
            if model.comparisonProgress != nil || activeStoredRun.map({ [.queued, .running].contains($0.status) }) == true {
                Button("暂停 AI 分析", action: model.pauseComparisons)
            } else if run?.canContinueAnalysis == true {
                Button(title, action: model.continueComparisons)
            }
        }.font(.caption)
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("AI 分析与个人偏好").font(.headline)
            Toggle("自动评分并寻找组内推荐", isOn: Binding(
                get: { model.selectionState?.control.automaticSuggestionsEnabled ?? false },
                set: { model.setComparisonOptions(suggestions: $0, alternatives: $0 && (model.selectionState?.control.automaticAlternativesEnabled ?? false)) }))
            Toggle("自动置为相似备选（未验证试用）", isOn: Binding(
                get: { model.selectionState?.control.automaticAlternativesEnabled ?? false },
                set: { model.setComparisonOptions(suggestions: true, alternatives: $0) }))
                .disabled(model.selectionState?.control.automaticSuggestionsEnabled != true)
            Text("先本地分组，再用同一次看图生成缺少的评分和组内候选。已有评分复用；相对首选不提高星级。自动减少选用仍默认关闭，人工决定始终优先。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let control = model.selectionState?.control {
                Text("本轮后台已用 \(control.usedRequests)/\(control.requestLimit) 次请求")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Button("继续剩余组的分析", action: model.continueBatchComparisons)
                    .disabled(model.comparisonProgress != nil || model.analysisProgress != nil)
                    .help("只继续尚有待处理工作的组；已完成和需要你判断的结果保留。")
            }
            Divider()
            Toggle("根据我的选择改进建议", isOn: Binding(
                get: { model.preferenceState.enabled }, set: { model.setPreferenceEnabled($0) }))
            Text(model.preferenceState.statusText).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("偏好记录与训练留在本机，只调整候选显示顺序。")
                .font(.caption).foregroundStyle(.secondary)
            Button("清除偏好模型与训练数据…", role: .destructive) { showClearPreferences = true }
                .disabled(model.preferenceState.events.isEmpty && model.preferenceState.candidate == nil)
        }
        .toggleStyle(.switch)
        .padding(18).frame(width: 350)
        .confirmationDialog("清除个人偏好数据？", isPresented: $showClearPreferences) {
            Button("清除偏好数据", role: .destructive, action: model.clearPreferences)
            Button("取消", role: .cancel) { }
        } message: { Text("将关闭偏好学习并移除本机偏好模型与训练记录。人工评级和本次选用保留。") }
    }

    private func confirm(_ action: CullingScopeAction) {
        guard action == .restoreGrouping else {
            confirmation = CullingScopeConfirmation(action: action, model: model); return
        }
        guard let store = model.store, let batch = model.batch else { return }
        let requested = CullingScopeConfirmation(action: action, model: model)
        let scopeIDs = Set(model.activeComparisonItems.map(\.id))
        preparingConfirmation = true
        Task {
            defer { preparingConfirmation = false }
            do {
                let fixed = try await store.loadFixedPartitions(batchID: batch.id)
                guard requested.isCurrent(model), fixed.revision == model.selectionState?.control.constraintRevision else {
                    model.error = "分组范围已变化，请重新发起操作。"; return
                }
                let affected = Set(fixed.partitions.filter { !Set($0.members.keys).isDisjoint(with: scopeIDs) }.flatMap { $0.members.keys })
                guard !affected.isEmpty else { model.notice = "此范围没有需要恢复的人工固定分组。"; return }
                let items = (model.batch?.items ?? []).filter { affected.contains($0.id) }
                guard items.count == affected.count else { model.error = "无法完整加载受影响分区，请刷新批次后重试。"; return }
                confirmation = CullingScopeConfirmation(action: action, model: model, affectedItems: items)
            } catch { model.error = error.localizedDescription }
        }
    }
}

private enum CullingScopeAction: Equatable {
    case acceptSuggestion, onlyCurrent, excludeAll, splitGroup, restoreGrouping, mergeGroups
    var title: String {
        switch self {
        case .acceptSuggestion: "采用这组建议"
        case .onlyCurrent: "本组只用这张"
        case .excludeAll: "本组都不选"
        case .splitGroup: "将当前照片移出本组"
        case .restoreGrouping: "恢复此范围自动分组"
        case .mergeGroups: "合并所选分组"
        }
    }
    var detail: String {
        switch self {
        case .acceptSuggestion: "把下列明确建议保存为本次人工选择。现有人工决定保持，未决项继续保留当前状态。"
        case .onlyCurrent: "只选用当前照片，并将下列其他成员设为本次暂不选用。"
        case .excludeAll: "将下列完整范围设为本次暂不选用。"
        case .splitGroup: "当前照片成为单独一组，其他成员保留在原组。后续追加照片不会自动并回人工分区。"
        case .restoreGrouping: "撤销此范围触及的固定分组约束，重新按来源、时间与相似性分组。"
        case .mergeGroups: "将所选照片所在组的全部成员合成一个固定组，包含被筛选隐藏的成员。评级和本次选用保持；后续追加照片不会自动并入。"
        }
    }
}

@MainActor
private struct CullingScopeConfirmation: Identifiable {
    let id = UUID()
    let action: CullingScopeAction
    let batchID: String?
    let items: [CullingItem]
    let scopeIDs: [String]
    let scopeFingerprints: [String]
    let focusID: String?
    let selectedIDs: [String]
    let filter: String
    let controlRevision: Int64?
    let constraintRevision: Int64?
    let evaluationRevision: String
    let groupingSignatures: [String: String]
    let evaluation: CullingSelectionEvaluation
    let records: [String: CullingSelectionRecord]
    let alternativesEnabled: Bool

    init(action: CullingScopeAction, model: CullingViewModel, affectedItems: [CullingItem]? = nil) {
        self.action = action; batchID = model.batch?.id
        scopeIDs = model.activeComparisonItems.map(\.id)
        scopeFingerprints = model.activeComparisonItems.map(\.asset.fingerprint)
        if let affectedItems { items = affectedItems }
        else if action == .mergeGroups { items = model.mergeGroupItems }
        else if action == .splitGroup, let current = model.current,
           let group = model.groupingSnapshot?.groups.first(where: { $0.memberIDs.contains(current.id) }) {
            let byID = Dictionary((model.batch?.items ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            items = group.memberIDs.compactMap { byID[$0] }
        } else { items = model.activeComparisonItems }
        focusID = model.current?.id; selectedIDs = model.view.selectedAssetIDs; filter = model.view.filter
        controlRevision = model.selectionState?.control.revision
        constraintRevision = model.selectionState?.control.constraintRevision
        evaluationRevision = model.selectionEvaluation.revision; evaluation = model.selectionEvaluation
        records = model.selectionState?.records ?? [:]
        alternativesEnabled = model.selectionState?.control.automaticAlternativesEnabled ?? false
        groupingSignatures = Self.groupingSignatures(model.groupingSnapshot, memberIDs: Set(items.map(\.id)))
    }

    func isCurrent(_ model: CullingViewModel) -> Bool {
        let byID = Dictionary((model.batch?.items ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let affected = action == .restoreGrouping ? items.compactMap { byID[$0.id] } : nil
        let now = CullingScopeConfirmation(action: action, model: model, affectedItems: affected)
        return scopeIDs == now.scopeIDs && scopeFingerprints == now.scopeFingerprints && batchID == now.batchID && focusID == now.focusID && selectedIDs == now.selectedIDs && filter == now.filter
            && items.map(\.id) == now.items.map(\.id)
            && items.map(\.asset.fingerprint) == now.items.map(\.asset.fingerprint)
            && controlRevision == now.controlRevision && constraintRevision == now.constraintRevision
            && evaluationRevision == now.evaluationRevision && groupingSignatures == now.groupingSignatures
    }

    func effect(for item: CullingItem) -> String {
        switch action {
        case .onlyCurrent: return item.id == focusID ? "将选用这张" : "将暂不选用"
        case .excludeAll: return "将暂不选用"
        case .splitGroup: return item.id == focusID ? "单独成为一组" : "保留在原组"
        case .restoreGrouping: return "恢复自动分组；本次选择保留"
        case .mergeGroups: return "并入同一固定组；本次选择保留"
        case .acceptSuggestion:
            if let record = records[item.id], record.sourceFingerprint == item.asset.fingerprint, record.override != .inherit {
                return record.override == .include ? "保留已有人工选用" : "保留已有人工排除"
            }
            if evaluation.selectedSet.contains(item.id) { return "将保存为本次手动选用" }
            if alternativesEnabled, evaluation.replacementByID[item.id] != nil { return "将保存为本次暂不选用" }
            return "未有明确替代结论，保持当前状态"
        }
    }

    private static func groupingSignatures(_ snapshot: CullingGroupingSnapshot?, memberIDs: Set<String>) -> [String: String] {
        var values: [String: String] = [:]
        for group in snapshot?.groups ?? [] where !memberIDs.isDisjoint(with: group.memberIDs) {
            values[group.id] = "\(group.revision):\(group.signature)"
        }
        for scope in snapshot?.burstScopes ?? [] where !memberIDs.isDisjoint(with: scope.memberIDs) {
            values[scope.id] = scope.revision
        }
        return values
    }
}

private struct CullingScopeConfirmationSheet: View {
    @ObservedObject var model: CullingViewModel
    let confirmation: CullingScopeConfirmation
    @Environment(\.dismiss) private var dismiss
    private var isStale: Bool { !confirmation.isCurrent(model) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(confirmation.action.title).font(.title2.bold())
            Text(confirmation.action.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Label("完整作用范围：\(confirmation.items.count) 项", systemImage: "rectangle.stack")
                Spacer()
                Text("可撤销 · 星级保持不变").foregroundStyle(.secondary)
            }.font(.caption)
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(confirmation.items) { item in
                        HStack(spacing: 12) {
                            CullingSelectionThumbnail(item: item, model: model).frame(width: 94, height: 64).clipShape(RoundedRectangle(cornerRadius: 5))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.asset.filename).font(.body.weight(item.id == confirmation.focusID ? .semibold : .regular)).lineLimit(2)
                                Text(confirmation.effect(for: item)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if item.id == confirmation.focusID { Text("当前照片").font(.caption).foregroundStyle(.tint) }
                        }.padding(7).background(.background.secondary, in: RoundedRectangle(cornerRadius: 7))
                    }
                }
            }.frame(minHeight: 180, maxHeight: 430)
            if isStale {
                Label("范围、来源或建议已变化。请关闭此面板，重新核对后操作。", systemImage: "arrow.triangle.2.circlepath")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认\(confirmation.action.title)") { commit() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(isStale || model.isBusy || confirmation.items.isEmpty)
            }
        }.padding(22).frame(width: 630)
    }

    private func commit() {
        guard !isStale else { return }
        switch confirmation.action {
        case .acceptSuggestion: model.acceptCurrentSuggestion()
        case .onlyCurrent: model.selectOnlyCurrentInScope()
        case .excludeAll: model.excludeCurrentScope()
        case .splitGroup: model.splitCurrentGroup()
        case .restoreGrouping: model.restoreAutomaticGrouping()
        case .mergeGroups: model.mergeSelectedGroups()
        }
        dismiss()
    }
}

struct CullingExportSnapshotSheet: View {
    @State private var addToLibrary = false
    @ObservedObject var model: CullingViewModel
    let snapshot: CullingExportSnapshot
    private var frozen: CullingExportSnapshot { model.exportSnapshot ?? snapshot }
    private var humanOrSourceChanges: Bool {
        guard model.batch?.id == frozen.metadata.batchID else { return true }
        return frozen.hasHumanOrSourceChanges(items: model.batch?.items ?? [],
            manualRevisions: model.selectionState?.records.mapValues(\.manualRevision) ?? [:],
            constraintRevision: String(model.selectionState?.control.constraintRevision ?? 0))
    }
    private var newSuggestions: Bool { !humanOrSourceChanges && frozen.metadata.evaluationRevision != model.selectionEvaluation.revision }
    private var unavailableCount: Int {
        let byID = Dictionary((model.batch?.items ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return frozen.items.filter { byID[$0.id]?.isAvailable != true }.count
    }
    private var unresolvedCount: Int { frozen.items.filter { frozen.contexts[$0.id]?.unresolved == true }.count }
    private var sourceCounts: [(String, Int)] {
        let known = Set(["explicitManual", "manualRating", "comparison", "automaticRating"])
        let counts = Dictionary(grouping: frozen.items, by: { item in
            let source = frozen.contexts[item.id]?.source ?? "other"
            return known.contains(source) ? source : "other"
        }).mapValues(\.count)
        return ["explicitManual", "manualRating", "comparison", "automaticRating", "other"].compactMap { source in
            guard let count = counts[source], count > 0 else { return nil }; return (source, count)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("导出原片清单").font(.title2.bold())
                    Text("\(frozen.batchName) · \(frozen.items.count) 项")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(frozen.metadata.frozenAt.formatted(date: .omitted, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 15) {
                ForEach(sourceCounts, id: \.0) { source, count in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(count.formatted()).font(.title3.weight(.semibold)).monospacedDigit()
                        Text(selectionSourceTitle(source)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if unresolvedCount > 0 {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(unresolvedCount.formatted()).font(.title3.weight(.semibold)).monospacedDigit()
                        Text("尚有未决核对").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.padding(12).background(.background.secondary, in: RoundedRectangle(cornerRadius: 9))
            Text("将复制下面列出的原片，并附带评级、选择来源和视频片段记录。")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 142, maximum: 180), spacing: 12)], spacing: 14) {
                    ForEach(frozen.items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            CullingSelectionThumbnail(item: item, model: model)
                                .aspectRatio(1.3, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 6))
                            Text(item.asset.filename).font(.caption.weight(.medium)).lineLimit(2)
                            Text(selectionSourceTitle(frozen.contexts[item.id]?.source ?? "other"))
                                .font(.caption2).foregroundStyle(.secondary)
                            if frozen.contexts[item.id]?.unresolved == true {
                                Label("尚有未决核对", systemImage: "circle.dashed").font(.caption2).foregroundStyle(.secondary)
                            }
                            if item.currentGrade == -1 {
                                Label("选用与删除评级并存", systemImage: "exclamationmark.circle").font(.caption2).foregroundStyle(.orange)
                            }
                        }.frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
            }.frame(minHeight: 220, maxHeight: 430)
            if humanOrSourceChanges {
                Label("人工选择、评级、片段或原片已变化，请刷新清单后确认。", systemImage: "arrow.triangle.2.circlepath")
                    .font(.callout).foregroundStyle(.orange)
            } else if newSuggestions {
                Label("已有新建议。当前清单保持冻结，可刷新后重新核对。", systemImage: "sparkles")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if unavailableCount > 0 {
                Label("\(unavailableCount) 项原片当前不可读取，请恢复来源或返回调整选用。", systemImage: "externaldrive.badge.exclamationmark")
                    .font(.callout).foregroundStyle(.orange)
            }
            Toggle("导出成功后将这批原片加入媒体库", isOn: $addToLibrary)
            if addToLibrary {
                Text("以导出位置为准。建库时可从仍连接的源卡读取已校验的内容，处理结束后清理临时缓存。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("刷新清单", systemImage: "arrow.clockwise", action: model.refreshExportSnapshot)
                    .disabled(model.isBusy || model.exportProgress != nil)
                Spacer()
                Button("关闭", role: .cancel) { model.exportSnapshot = nil }.keyboardShortcut(.cancelAction)
                Button("确认导出 \(frozen.items.count) 项原片…") { model.exportFrozenSnapshot(frozen, addToLibrary: addToLibrary) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(frozen.items.isEmpty || humanOrSourceChanges || unavailableCount > 0 || model.isBusy || model.exportProgress != nil)
            }
        }.padding(22).frame(width: 760)
    }
}

private func selectionSourceTitle(_ source: String) -> String {
    switch source {
    case "explicitManual": "本次手动选用"
    case "manualRating": "人工星级起点"
    case "comparison": "比较建议"
    case "automaticRating": "自动星级起点"
    default: "明确导出范围"
    }
}

private struct CullingSelectionThumbnail: View {
    let item: CullingItem
    @ObservedObject var model: CullingViewModel
    @State private var image: CGImage?
    @State private var loading = true

    var body: some View {
        Color(nsColor: CullingImageView.canvasColor)
            .overlay {
                if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
                else if loading { ProgressView().controlSize(.mini).colorScheme(.dark) }
                else { Image(systemName: item.asset.mediaKind == .image ? "photo" : "film").foregroundStyle(.white.opacity(0.55)) }
            }
            .task(id: "\(item.id)|\(item.asset.fingerprint)|\(item.isAvailable)|\(model.sourceAccessRevision[item.id, default: 0])") {
                image = nil; loading = true
                let result = await model.thumbnail(item)
                guard !Task.isCancelled else { return }
                image = result; loading = false
            }
            .onDisappear { image = nil }
            .accessibilityLabel(item.asset.filename)
    }
}
