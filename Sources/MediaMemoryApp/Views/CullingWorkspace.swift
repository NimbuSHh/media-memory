@preconcurrency import AppKit
import MediaMemoryCore
import SwiftUI

struct CullingWorkspace: View {
    @ObservedObject var model: CullingViewModel
    @ObservedObject var app: AppModel
    @State private var showNewBatch = false
    @State private var showSummary = false
    @State private var isDropTarget = false
    @State private var exportScope = "top"
    @State private var showIssueRegions = true
    @State private var showInspector = true
    @StateObject private var keys = CullingKeyMonitor()

    var body: some View {
        VStack(spacing: 0) {
            header
            if let batch = model.batch { analysisSummary(batch) }
            if let warning = model.analysisWarning {
                HStack {
                    Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("模型设置") { model.cancelAnalysis(); app.openSettings() }
                    Button("重试分析", action: model.resumeAnalysis)
                }.padding(.horizontal, 16).padding(.bottom, 9)
            }
            if let progress = model.importProgress {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress).font(.caption)
                    Spacer()
                    Button("停止添加", action: model.cancelImport)
                }.padding(.horizontal, 16).padding(.bottom, 10)
            }
            if let progress = model.exportProgress {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress).font(.caption)
                    Spacer()
                    Button("取消导出", action: model.cancelExport)
                }.padding(.horizontal, 16).padding(.bottom, 10)
            }
            Divider()
            if let batch = model.batch {
                HSplitView {
                    if model.mode == "grid", model.activeSimilarityGroupIndex == nil {
                        ScrollView {
                            sidebar(batch).frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(minWidth: 170, idealWidth: 190, maxWidth: 225)
                    }
                    VStack(spacing: 0) {
                        CullingSelectionToolbar(model: model)
                        filters
                        Divider()
                        if model.mode == "grid" { grid }
                        else { inspection }
                        Divider()
                        if model.isSimilarityGroupList {
                            Text("打开一组后，可比较原片并调整星级。")
                                .font(.caption).foregroundStyle(.secondary).padding(12)
                        } else { gradingBar }
                    }.frame(minWidth: 650)
                }
            } else {
                VStack(spacing: 20) {
                    Image(systemName: "photo.stack").font(.system(size: 46)).foregroundStyle(.orange)
                    Text("从这次拍摄开始").font(.largeTitle.bold())
                    Text("打开拍摄文件夹，或把照片和视频拖到这里。")
                        .foregroundStyle(.secondary)
                    Button("打开文件夹或照片、视频…", systemImage: "folder.badge.plus") {
                        model.chooseSources(append: false)
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(model.importProgress != nil)
                    Button("从已有媒体库选取…") { showNewBatch = true }
                        .buttonStyle(.link).disabled(app.assets.isEmpty || model.importProgress != nil)
                    HStack(spacing: 30) {
                        Label("分析：自动评分与提示", systemImage: "1.circle")
                        Label("挑选：查看并调整星级", systemImage: "2.circle")
                        Label("导出：复制选中的原片", systemImage: "3.circle")
                    }.font(.callout).padding(.top, 16)
                    Text("添加后自动分析 · 评级自动保存 · 原片保留在原处").font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let notice = model.notice {
                HStack {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if notice.hasPrefix("已导出"), let url = model.lastExportURL {
                        Button("在访达中查看") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                    Button { model.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }.padding(.horizontal, 16).padding(.vertical, 7)
            }
            if !model.importIssues.isEmpty {
                DisclosureGroup("\(model.importIssues.count) 条读取提示") {
                    ScrollView { Text(model.importIssues.joined(separator: "\n")).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 110)
                }.padding(.horizontal, 16).padding(.bottom, 8)
            }
        }
        .overlay { if isDropTarget { RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor, lineWidth: 3).allowsHitTesting(false) } }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isBusy, model.importProgress == nil, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            model.navigate { model.openSources(urls, append: model.batch != nil) }
            return true
        } isTargeted: { isDropTarget = $0 }
        .navigationTitle("Media Memory · 选片")
        .task { await model.start(app: app) }
        .onChange(of: model.mode) { _, mode in showInspector = mode != "compare" }
        .onChange(of: app.assets) { _, _ in Task { await model.synchronize() } }
        .onAppear { keys.start(model: model) }
        .onDisappear { keys.stop(); model.stop() }
        .sheet(isPresented: $showNewBatch) { CullingNewBatchSheet(model: model, app: app) }
        .sheet(isPresented: $showSummary) { summary }
        .sheet(item: $model.exportSnapshot) { snapshot in CullingExportSnapshotSheet(model: model, snapshot: snapshot) }
        .alert("选片", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("好", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .confirmationDialog("片段标记尚未保存", isPresented: $model.showUnsavedRange) {
            Button("保存标记并继续") { model.resolveUnsaved(save: true) }
            Button("不保存这次标记", role: .destructive) { model.resolveUnsaved(save: false) }
            Button("取消", role: .cancel) { model.cancelNavigation() }
        } message: { Text("这是对有用片段的标记，不会裁剪视频。") }
        .confirmationDialog("视频中还有已标记的片段", isPresented: Binding(get: { !model.rejectConflicts.isEmpty }, set: { if !$0 { model.rejectConflicts = [] } })) {
            Button("仍标为删除候选", role: .destructive) { model.confirmReject() }
            Button("取消", role: .cancel) { model.rejectConflicts = [] }
        } message: {
            Text(model.rejectConflicts.map { "\($0.asset.filename)：\($0.currentRanges.count) 个已标记片段" }.joined(separator: "\n") + "\n这些片段仍会保留在记录中。标为删除候选不会删除视频。")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "star.circle.fill").font(.title2).foregroundStyle(.orange)
            if let batch = model.batch {
                VStack(alignment: .leading, spacing: 3) {
                    Text(batch.name).font(.headline)
                    Text("共 \(batch.items.count) 项素材")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else { Text("选片").font(.headline) }
            Spacer()
            if model.isBusy { ProgressView().controlSize(.small) }
            if model.analysisProgress != nil || model.comparisonProgress != nil {
                Button("暂停分析", systemImage: "pause.circle", action: model.cancelAnalysis)
            } else if model.groupingProgress != nil {
                Label("正在整理分组", systemImage: "square.stack").font(.caption).foregroundStyle(.secondary)
            } else if model.batch != nil, model.view.automaticAnalysisPaused {
                Button("继续分析", systemImage: "play.circle", action: model.resumeAnalysis)
            } else if model.batch != nil, model.pendingAnalysisCount == 0 {
                Label(model.unfinishedComparisonCount > 0 ? "已有结果可查看" : model.comparisonChoiceCount > 0 ? "有照片待你判断" : "结果已就绪",
                    systemImage: model.unfinishedComparisonCount > 0 ? "circle.dashed" : "checkmark.circle").font(.caption).foregroundStyle(.secondary)
            } else if model.batch != nil {
                Label("等待分析", systemImage: "hourglass").font(.caption).foregroundStyle(.secondary)
            }
            Button(model.batch == nil ? "打开素材…" : "添加素材…", systemImage: "folder.badge.plus") {
                model.chooseSources(append: model.batch != nil)
            }.buttonStyle(.borderedProminent).keyboardShortcut("o", modifiers: .command)
                .disabled(model.importProgress != nil)
            Menu {
                Button("重新分析所选素材", action: model.reanalyzeSelected).disabled(model.isBusy || model.selectedItems.isEmpty)
                Button("模型设置") { model.cancelAnalysis(); app.openSettings() }
                Divider()
                Button("打开另一组拍摄素材…") { model.chooseSources(append: false) }
                Button("从已有媒体库选取…") { model.navigate { showNewBatch = true } }
                    .disabled(app.assets.isEmpty)
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize().disabled(model.importProgress != nil)
            Button("导出本次选用…", systemImage: "square.and.arrow.up") { model.navigate { model.prepareExport() } }.disabled(model.batch == nil || model.selectedForUseCount == 0)
            Menu {
                Button("仅导出本次手动选用…") { model.prepareExport(mode: "manual") }
                Button("按星级或勾选范围导出…") { model.navigate { showSummary = true } }
            } label: { Image(systemName: "chevron.down") }.menuStyle(.borderlessButton).fixedSize()
        }.padding(14).fixedSize(horizontal: false, vertical: true).disabled(model.isBusy)
    }

    private func analysisSummary(_ batch: CullingBatch) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 14) {
                Text(model.analysisSummaryTitle).font(.callout.weight(.medium)).monospacedDigit()
                Spacer(minLength: 8)
                if model.scopeDetailCount > 0 {
                    Button("\(model.scopeDetailCount) 项细节待核对") { model.showAnalysisItems("waitingDetails") }
                        .buttonStyle(.link)
                }
                if model.scopeFailureCount > 0 {
                    Button("\(model.scopeFailureCount) 项未成功") { model.showAnalysisItems("analysisFailures") }
                        .buttonStyle(.link).foregroundStyle(.orange)
                    Button("重试失败项", action: model.resumeAnalysis).disabled(model.analysisProgress != nil)
                }
                if model.scopeUnverifiableCount > 0 {
                    Button("\(model.scopeUnverifiableCount) 项未能核实") { model.showAnalysisItems("unverifiable") }
                        .buttonStyle(.link)
                }
            }
            if model.showsSuggestionProgress {
                ProgressView(value: Double(model.scopeSuggestionCount), total: Double(max(1, model.analysisScopeItems.count)))
                    .tint(.orange)
            }
            Text(model.analysisSummaryDetail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }.font(.caption).padding(.horizontal, 16).padding(.bottom, 12)
    }

    private func sidebar(_ batch: CullingBatch) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("拍摄", selection: Binding(get: { batch.id }, set: model.chooseBatch)) {
                ForEach(model.batches) { Text($0.name).tag($0.id) }
            }.labelsHidden().disabled(model.importProgress != nil)
            Text("先看自动建议，再按需要调整。").font(.caption).foregroundStyle(.secondary)
            VStack(spacing: 3) {
                category("all", "全部", "square.grid.2x2", batch.items.count)
                category("unanalyzed", "尚无本轮建议", "hourglass", model.missingResultCount)
                category("issues", "注意事项", "exclamationmark.bubble", batch.items.filter { !model.visibleIssues($0).isEmpty }.count)
                category("suggestedReview", "建议查看", "eye", model.suggestedReviewCount)
                VStack(spacing: 3) {
                    category("initial", "拍摄分组", "square.stack.3d.up", model.groupingCounts.total, suffix: "项")
                        .help("成组与独立素材合计；每个多张组计一项，每个独立素材计一项。")
                    VStack(spacing: 3) {
                        category("groups", "成组", "square.on.square", model.groupingCounts.grouped, suffix: "组")
                            .help("每组至少两张照片，适合一起挑选；不表示互相替代。")
                        category("independent", "独立", "square", model.groupingCounts.independent, suffix: "项")
                            .help("尚未归入多张组的素材；视频也独立展示。")
                    }.padding(.leading, 20)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(.quaternary).frame(width: 1).padding(.leading, 13).padding(.vertical, 5)
                        }
                }
                category("best", "精选", "star.fill", batch.items.filter { $0.currentGrade == 5 }.count)
                category("reject", "删除候选", "xmark.circle", batch.items.filter { $0.currentGrade == -1 }.count)
                category("manual", "手动调整", "hand.draw", batch.items.filter { $0.hasManualGrade }.count)
            }
            Divider()
            Text("评级标准").font(.caption.bold())
            VStack(alignment: .leading, spacing: 9) {
                Text("5  精选 · 优先展示或分享")
                Text("4  优选 · 值得重点编辑")
                Text("3  可用 · 常规使用")
                Text("2  备选 · 替代或有限用途")
                Text("1  留存 · 通常不选用，可自行保留")
                Text("X  删除候选 · 需人工核对")
            }.font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text("评级自动保存，手动调整优先。\n下次打开可接着选。")
                .font(.caption).foregroundStyle(.secondary)
            Text("原片不会因评级被改动或删除。")
                .font(.caption2).foregroundStyle(.tertiary)
        }.padding(14).disabled(model.isBusy)
    }

    private func category(_ id: String, _ name: String, _ symbol: String, _ count: Int, suffix: String = "") -> some View {
        Button {
            if id == "groups" { model.showSimilarityGroups(); return }
            if id == "initial" || id == "independent" { model.showSelectionSection(id); return }
            model.navigate {
                model.view.similarityAnchorID = nil
                model.view.filter = id
                model.setMode("grid")
                model.filtersChanged()
            }
        } label: {
            HStack {
                Label(name, systemImage: symbol)
                Spacer()
                Text("\(count)\(suffix)").monospacedDigit().foregroundStyle(.secondary)
            }.padding(.horizontal, 8).padding(.vertical, 8)
                .background(model.view.filter == id ? Color.accentColor.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var modePicker: some View {
        Picker("显示方式", selection: Binding(get: { model.mode }, set: model.setMode)) {
            Text("总览").tag("grid")
            Text("单张").tag("single")
            Text("并排对比").tag("compare")
        }.pickerStyle(.segmented).labelsHidden().frame(width: 220)
            .help("只切换照片显示方式，不启动 AI 分析")
    }

    private var inspectorToggle: some View {
        Button(showInspector ? "收起信息" : "显示信息", systemImage: "sidebar.right") { showInspector.toggle() }
            .help("显示或收起评分、说明和片段标记")
    }

    private var filters: some View {
        HStack(spacing: 9) {
            if let index = model.activeSimilarityGroupIndex {
                Button("所有拍摄组", systemImage: "chevron.left", action: model.showSimilarityGroups)
                Divider().frame(height: 20)
                Text("第 \(index + 1) / \(model.similarityGroups.count) 组").font(.callout.weight(.medium)).monospacedDigit()
                Text("\(model.similarityGroups[index].count) 张").font(.caption).foregroundStyle(.secondary)
                Button("上一组", systemImage: "chevron.left") { model.moveSimilarityGroup(-1) }
                    .disabled(index == 0).help("上一组")
                Button("下一组", systemImage: "chevron.right") { model.moveSimilarityGroup(1) }
                    .disabled(index + 1 == model.similarityGroups.count).help("下一组")
                Spacer()
                modePicker
                if model.mode != "grid" { inspectorToggle }
            } else if model.isSimilarityGroupList {
                Label("拍摄分组", systemImage: "square.on.square").font(.headline)
                Text("\(model.matchingSimilarityGroupIndices.count) 组").font(.caption).foregroundStyle(.secondary)
                TextField("搜索组内文件名", text: Binding(get: { model.view.search }, set: { value in
                    model.updateFilters { $0.search = value }
                })).textFieldStyle(.roundedBorder).frame(minWidth: 120, maxWidth: 260)
                if !model.view.search.isEmpty { Button("清除搜索") { model.updateFilters { $0.search = "" } } }
                Spacer()
                Text("按文件顺序分组").font(.caption).foregroundStyle(.secondary)
            } else {
                modePicker
                if model.mode == "grid" {
                    TextField("搜索这组素材的文件名", text: Binding(get: { model.view.search }, set: { value in
                        model.updateFilters { $0.search = value }
                    })).textFieldStyle(.roundedBorder).frame(minWidth: 120, maxWidth: 220)
                    Picker("类型", selection: Binding(get: { model.view.mediaFilter }, set: { value in
                        model.updateFilters { $0.mediaFilter = value }
                    })) {
                        Text("全部类型").tag("all"); Text("照片").tag("image"); Text("视频").tag("video")
                    }.labelsHidden().frame(width: 90)
                    Picker("星级", selection: Binding(get: { model.view.starFilter ?? -2 }, set: { value in
                        model.updateFilters { $0.starFilter = value == -2 ? nil : value }
                    })) {
                        Text("全部星级").tag(-2); Text("未评级").tag(0); Text("删除候选").tag(-1)
                        ForEach(1...5, id: \.self) { Text("\($0) 星").tag($0) }
                    }.labelsHidden().frame(width: 90)
                    Spacer(minLength: 0)
                    Picker("排序", selection: $model.view.sort) {
                        Text("拍摄顺序").tag("capture"); Text("文件顺序").tag("name"); Text("星级从高到低").tag("grade")
                        Text("评分从高到低").tag("score"); Text("拍摄分组相邻").tag("group")
                    }.labelsHidden().frame(width: 125).onChange(of: model.view.sort) { model.view.ascending = true; model.persistView() }
                    if !model.view.search.isEmpty || !model.view.grades.isEmpty || model.view.mediaKind != nil {
                        Button("清除筛选", action: model.clearFilters)
                    }
                } else {
                    Text("\(model.visibleItems.count) 项素材").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if model.mode == "single", model.current?.asset.mediaKind == .image {
                        Toggle("改完星级自动下一张", isOn: $model.view.autoAdvance)
                            .toggleStyle(.checkbox).font(.caption)
                            .onChange(of: model.view.autoAdvance) { model.persistView() }
                    }
                    inspectorToggle
                }
            }
        }.padding(.horizontal, 14).padding(.vertical, 10).disabled(model.isBusy)
    }

    private var cardColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 190, maximum: 300), spacing: 12, alignment: .top)]
    }

    private func itemCard(_ item: CullingItem, inGroupList: Bool = false) -> some View {
        CullingCard(item: item, selected: model.view.selectedAssetIDs.contains(item.id), model: model,
                    showsGroupShortcut: !inGroupList && model.activeSimilarityGroupIndex == nil,
                    openPhoto: {
                        if inGroupList { model.openSimilarityGroup(containing: item.id) }
                        model.select(item.id); model.setMode("single")
                    })
            .id(item.id)
            .contextMenu {
                Button("查看详情") {
                    if inGroupList { model.openSimilarityGroup(containing: item.id) }
                    else { model.select(item.id) }
                    model.setMode("single")
                }
                if model.similarityGroupIndex(containing: item.id) != nil {
                    Button("查看拍摄分组") { model.openSimilarityGroup(containing: item.id) }
                    Button("对比同组照片") { model.openSimilarityGroup(containing: item.id, compare: true) }
                } else if item.asset.mediaKind == .image, model.visibleItems.filter({ $0.asset.mediaKind == .image }).count >= 2 {
                    Button("与当前照片对比") { model.setMode("compare"); model.setComparison(item.id) }
                }
            }
    }

    private var grid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if model.visibleItems.isEmpty {
                    ContentUnavailableView {
                        Label(model.isSimilarityGroupList ? "没有匹配的拍摄组" : "没有符合筛选的素材", systemImage: "line.3.horizontal.decrease.circle")
                    } description: {
                        Text(model.view.filter == "waitingDetails" ? "当前没有等待核对的细节；需要时会自动加入。" : model.view.filter == "analysisFailures" ? "当前没有未成功的项目。" : model.view.filter == "unverifiable" ? "当前没有未能核实的项目。" : model.view.filter == "groups" ? (model.view.search.isEmpty ? "暂未找到可合并的拍摄组。可勾选照片所在组手动合并。" : "没有拍摄组包含这个文件名。试试清除搜索。") : "试试其他星级或文件名，也可以返回全部素材。")
                    } actions: {
                        if model.isSimilarityGroupList, !model.view.search.isEmpty {
                            Button("查看所有拍摄组", action: model.showSimilarityGroups)
                        } else { Button("查看全部素材", action: model.clearFilters) }
                    }.padding(30)
                }
                if model.isSimilarityGroupList {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        if !model.matchingSimilarityGroupIndices.isEmpty {
                            Text("点击照片放大查看，打开这组可浏览所有成员。AI 分析与照片浏览独立。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 280, maximum: 440), spacing: 14)], spacing: 14) {
                            ForEach(model.matchingSimilarityGroupIndices, id: \.self) { index in
                                similarityGroupTile(index)
                            }
                        }
                    }.padding(14)
                } else {
                    if model.activeSimilarityGroupIndex != nil {
                        CullingComparisonSummaryView(model: model)
                        HStack {
                            Text("全部成员均可查看。选用与星级分别保存。")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button(model.selectedItems.count == 2 ? "对比选中的两张" : "开始逐张对比", systemImage: "rectangle.split.2x1") {
                                model.setMode("compare")
                            }
                        }.padding(.horizontal, 14).padding(.top, 12)
                    }
                    LazyVGrid(columns: cardColumns, alignment: .leading, spacing: 12) {
                        ForEach(model.view.filter == "initial" ? model.initialCardItems : model.visibleItems) { item in
                            if model.view.filter == "initial", let index = model.similarityGroupIndex(containing: item.id) {
                                similarityGroupTile(index)
                            } else { itemCard(item) }
                        }
                    }.padding(14)
                }
            }
            .onAppear { if let id = model.view.selectedAssetID { proxy.scrollTo(id, anchor: .center) } }
            .onChange(of: model.view.selectedAssetID) { _, id in if let id { proxy.scrollTo(id, anchor: .center) } }
        }
    }

    private func similarityGroupTile(_ index: Int) -> some View {
        let members = model.items(inSimilarityGroup: index)
        let recommendation = model.groupRecommendation(in: members.map(\.id))
        let selectedIDs = Set(model.view.selectedAssetIDs)
        let selected = members.allSatisfy { selectedIDs.contains($0.id) }
        return VStack(alignment: .leading, spacing: 0) {
            CullingGroupMarker(index: index, memberCount: members.count, selected: selected,
                toggleSelection: { model.toggleGroupSelection(members.map(\.id)) },
                partiallySelected: members.contains { selectedIDs.contains($0.id) })
            VStack(alignment: .leading, spacing: 5) {
                Text(recommendation.title).font(.callout.weight(.semibold))
                    .foregroundStyle(recommendation.isComplete ? Color.accentColor : .primary)
                Text(recommendation.detail).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).help(recommendation.detail)
            }.padding(10)
            HStack(spacing: 2) {
                ForEach(recommendation.previewIDs, id: \.self) { id in
                    if let item = model.itemIndex[id] {
                        Button { model.showGroupCandidate(id) } label: {
                            VStack(spacing: 4) {
                                CullingThumbnail(item: item, model: model).aspectRatio(1.15, contentMode: .fit).clipped()
                                Text(item.asset.filename).font(.caption2).lineLimit(1).truncationMode(.middle)
                            }
                        }.buttonStyle(.plain)
                            .help("查看 \(item.asset.filename)；不会改变本次选用")
                    }
                }
            }
            /* Each thumbnail is explicitly labelled by the state above. A file
               order representative is never presented as a comparison winner. */
            VStack(alignment: .leading, spacing: 9) {
                if !recommendation.distinctIDs.isEmpty {
                    Text("另有 \(recommendation.distinctIDs.count) 张不同瞬间，可共同保留")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Label("已选用 \(members.filter { model.isSelectedForUse($0) }.count) 张", systemImage: "checkmark.circle")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 3)
                    if model.importProgress != nil { Text("暂定").font(.caption2).foregroundStyle(.secondary) }
                }
                HStack {
                    if !members.isEmpty {
                        Button("打开这组") { model.showGroupRecommendation(members.map(\.id)) }
                            .buttonStyle(.borderedProminent)
                        Spacer()
                        if let title = recommendation.analysisActionTitle {
                            Button(title, systemImage: "sparkles") { model.analyzeGroup(members.map(\.id)) }
                                .disabled(model.groupingProgress != nil)
                                .help("调用模型分析这组，保留已有结果；不切换照片页面")
                        }
                    }
                }.controlSize(.small)
            }.padding(10)
        }.modifier(CullingGroupCardChrome(index: index, selected: selected))
    }

    private var inspection: some View {
        VStack(spacing: 0) {
            if let item = model.current {
                HStack {
                    Button { model.move(-1) } label: { Image(systemName: "chevron.left") }.help("上一项 · ←")
                    Button { model.move(1) } label: { Image(systemName: "chevron.right") }.help("下一项 · →")
                    Text(item.asset.filename).font(.headline).lineLimit(1).help(item.asset.standardizedPath)
                    Text(CullingViewModel.gradeLabel(item.currentGrade)).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if item.asset.mediaKind == .image {
                        Button(model.zoom == 0 ? "放大至 100%" : "查看全图") { model.setZoom(model.zoom == 0 ? 1 : 0) }
                            .disabled(model.isLoadingPreview)
                        if model.mode == "compare" {
                            Toggle("同步移动", isOn: $model.synchronizedPanning).toggleStyle(.checkbox).font(.caption)
                        }
                        if model.mode == "compare", model.activeSimilarityGroupIndex == nil {
                            Picker("对比照片", selection: Binding(get: { model.compareID ?? "" }, set: { model.setComparison($0.isEmpty ? nil : $0) })) {
                                Text("选择照片").tag("")
                                ForEach(model.comparisonCandidates) {
                                    Text($0.asset.filename).tag($0.id)
                                }
                            }.frame(maxWidth: 250)
                        }
                    }
                }.padding(12)
                Divider()
                if model.mode == "compare" { CullingComparisonSummaryView(model: model) }
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        HStack(spacing: 1) {
                            preview(item: item, image: model.photo, isComparison: false)
                            if model.mode == "compare", item.asset.mediaKind == .image {
                                if let other = model.comparison { preview(item: other, image: model.comparisonPhoto, isComparison: true) }
                                else { ContentUnavailableView("选择第二张照片", systemImage: "photo.on.rectangle") }
                            }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        if let message = model.previewError {
                            Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).padding(10)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if showInspector {
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 18) {
                                photoDetails(item)
                                Divider()
                                if item.asset.mediaKind == .video {
                                    videoRanges(item)
                                    Divider()
                                }
                                automaticDetails(item)
                            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(width: 300)
                            .background(Color(nsColor: .controlBackgroundColor))
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.mode == "compare", model.activeComparisonItems.count >= 2 {
                    Divider()
                    groupComparisonStrip
                }
            } else {
                ContentUnavailableView("选择素材", systemImage: "photo")
            }
        }
    }

    private var groupComparisonStrip: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Text("左侧为对比基准，评分只修改左侧。点缩略图更换右侧。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("候选 \((model.comparisonCandidateIndex ?? 0) + 1) / \(model.comparisonCandidates.count)")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Button { model.moveComparison(-1) } label: { Image(systemName: "chevron.left") }
                    .disabled((model.comparisonCandidateIndex ?? 0) == 0).help("上一张候选")
                Button { model.moveComparison(1) } label: { Image(systemName: "chevron.right") }
                    .disabled((model.comparisonCandidateIndex ?? 0) + 1 >= model.comparisonCandidates.count).help("下一张候选")
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(model.comparisonCandidates) { item in
                            Button { model.setComparison(item.id) } label: {
                                HStack(spacing: 7) {
                                    CullingThumbnail(item: item, model: model).frame(width: 72, height: 48).clipped()
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.asset.filename).lineLimit(1).truncationMode(.middle)
                                        Text(model.scoreText(item)).foregroundStyle(.secondary)
                                    }.font(.caption2).frame(width: 95, alignment: .leading)
                                }.padding(5)
                                    .background(model.compareID == item.id ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(model.compareID == item.id ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: 1))
                            }.buttonStyle(.plain).help("在右侧查看 \(item.asset.filename)").id(item.id)
                        }
                    }
                }
                .onChange(of: model.compareID) { _, id in if let id { proxy.scrollTo(id, anchor: .center) } }
            }
        }.padding(.horizontal, 12).padding(.vertical, 9)
    }

    private func preview(item: CullingItem, image: CullingPhotoImage?, isComparison: Bool) -> some View {
        VStack(spacing: 0) {
            if model.mode == "compare" {
                Text("\(isComparison ? "右侧" : "左侧") · \(item.asset.filename) · \(CullingViewModel.gradeLabel(item.currentGrade))")
                    .font(.caption).lineLimit(1).padding(.top, 8).foregroundStyle(.white.opacity(0.85))
                CullingResultBadge(item: item, model: model).padding(6)
            }
            ZStack {
                Color(nsColor: CullingImageView.canvasColor)
                if let image {
                    CullingImageView(image: image.image, zoom: model.zoom, center: isComparison && !model.synchronizedPanning ? $model.comparisonCenter : $model.center)
                        .overlay {
                            if showIssueRegions, model.zoom == 0 {
                                issueRegions(item, width: image.image.width, height: image.image.height)
                            }
                        }
                } else if item.asset.mediaKind == .video, let player = model.player {
                    CullingVideoView(player: player)
                } else if model.isLoadingPreview { ProgressView("读取原片…").colorScheme(.dark) }
                else { Image(systemName: item.asset.mediaKind == .image ? "photo" : "film").font(.largeTitle).foregroundStyle(.white.opacity(0.55)) }
            }.clipped()
            if model.mode == "compare" {
                HStack {
                    Text(model.selectionLabel(item)).font(.caption).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                    Spacer()
                    Button(model.isSelectedForUse(item) ? "暂不选用" : "选用这张") {
                        model.setSelection(model.isSelectedForUse(item) ? .exclude : .include, items: [item])
                    }.disabled(model.isBusy)
                }.padding(.horizontal, 10).padding(.top, 8)
                Button(isComparison ? (model.activeSimilarityGroupIndex != nil ? "以右图为对比基准" : "改为调整右侧照片") : "正在调整左侧照片") {
                    model.focusComparison()
                }.disabled(!isComparison)
                    .help("将右图移到左侧，之后评分只修改它。此操作不会改变星级。")
                    .padding(8).colorScheme(.dark)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: CullingImageView.canvasColor))
    }

    private func photoDetails(_ item: CullingItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("当前评级").font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline) {
                Text(CullingViewModel.gradeLabel(item.currentGrade)).font(.title3.weight(.semibold))
                    .foregroundStyle(item.currentGrade == 5 ? Color.orange : .primary)
                Spacer()
                Text(item.hasManualGrade ? "手动调整" : "自动建议").foregroundStyle(.secondary)
            }
            Text(item.asset.filename).font(.caption).textSelection(.enabled)
            if let image = model.photo, item.asset.mediaKind == .image {
                Text("\(image.metadata.displayWidth) × \(image.metadata.displayHeight) · \(image.isFullResolution ? "原始像素" : "预览")")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            if model.mode == "compare" {
                Text("正在调整左侧照片 · 两侧同步缩放").foregroundStyle(.secondary)
            }
            if !item.isAnnotationCurrent, item.annotation.grade != nil {
                Text("原片已修改，请重新查看。修改前的评级：\(CullingViewModel.gradeLabel(item.annotation.grade))").foregroundStyle(.orange)
            }
            if let source = item.annotation.sourceBatchID, source != model.batch?.id {
                Text("沿用“\(model.batches.first { $0.id == source }?.name ?? "另一组选片")”中的评级；这里改星级后，其他组选片中的同一素材也会更新。")
                    .foregroundStyle(.secondary)
            }
            if let metadata = model.photo?.metadata, !metadata.limitations.isEmpty {
                DisclosureGroup("预览显示说明") {
                    Text(metadata.limitations.joined(separator: " ")).foregroundStyle(.secondary)
                }
            }
        }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func automaticDetails(_ item: CullingItem) -> some View {
        Group {
            if let report = item.currentAutoReport, let suggestion = item.suggestion {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .firstTextBaseline) {
                        Label(model.scoreLabel(item), systemImage: "sparkles").font(.callout.weight(.semibold))
                        Spacer()
                        if CullingScoring.isFivePointVersion(report.scoringVersion) {
                            Text(report.score.formatted(.number.precision(.fractionLength(2))))
                                .font(.title2.weight(.semibold)).monospacedDigit()
                            Text("/ 5").foregroundStyle(.secondary)
                        } else {
                            Text("旧评分待重新分析").foregroundStyle(.secondary)
                        }
                    }
                    Text("建议评级：\(CullingViewModel.gradeLabel(suggestion.grade))").foregroundStyle(.secondary)
                    CullingResultBadge(item: item, model: model)
                    if let failure = model.failureMessage(item) {
                        Text(failure).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                    if model.needsDetailAnalysis(item) {
                        Text("已有建议可用于选片。主体细节核对可能修正技术评分，手动星级保持不变。")
                            .foregroundStyle(.secondary)
                    }
                    if model.resultFreshness(item) != .current {
                        Text("这是之前的分析结果，等待更新；选择“重新分析所选素材”会先清除自动结果。手动评级不会被覆盖。")
                            .foregroundStyle(.secondary)
                    }
                    if let version = report.scoringVersion, CullingScoring.isFivePointVersion(version),
                       version == CullingScoring.learnedVersion
                        || report.dimensionScores?.count == CullingScoring.dimensionLabels(for: version).count {
                        CullingScoreDetailsView(dimensions: report.dimensionScores ?? [],
                            overallScore: report.overallScore, isPhoto: item.asset.mediaKind == .image,
                            scoringVersion: version, totalScore: report.score,
                            learnedMean: report.learnedAesthetic?.predictedMean)
                    }
                    if let label = assessmentLabel(report.assessmentMode, hasAudio: item.asset.audioTrackCount > 0) {
                        Text(label).foregroundStyle(.secondary)
                    }
                    Text((report.issues.contains { $0.code == "detail_review_confirmed" || $0.code == "detail_review_inconclusive" }
                        ? "整体观察（核对前）：" : "") + suggestion.reason)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if item.automaticGradeConflict {
                        Text("自动建议不选这段视频，但你标记了有用片段。请选择最终星级。").foregroundStyle(.orange)
                    }
                    if !model.visibleIssues(item).isEmpty {
                        VStack(alignment: .leading, spacing: 9) {
                            HStack {
                                Text("注意事项").fontWeight(.semibold)
                                Spacer()
                                if model.needsHumanReview(item) { Text("建议查看").foregroundStyle(.orange) }
                            }
                            ForEach(Array(model.visibleIssues(item).enumerated()), id: \.offset) { _, issue in
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: issue.severity == "severe" ? "exclamationmark.triangle.fill" : "exclamationmark.circle")
                                        .foregroundStyle(issue.severity == "info" ? Color.secondary : .orange)
                                    Text(issue.cullingDetailText).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                    if let timeMS = issue.timeMS { Button(time(timeMS)) { model.seek(timeMS) } }
                                }
                            }
                            if item.asset.mediaKind == .image, report.issues.contains(where: { $0.region != nil }) {
                                Toggle("在照片上显示问题位置", isOn: $showIssueRegions).toggleStyle(.checkbox)
                            }
                        }
                    }
                    DisclosureGroup("评分依据与查看范围") {
                        VStack(alignment: .leading, spacing: 8) {
                            if !report.strengths.isEmpty { Text("优点：" + report.strengths.joined(separator: " · ")) }
                            Text(report.coverage)
                        }.foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else if let failure = model.analysisFailures[item.id] {
                Label("分析未成功：" + failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                Label(model.view.automaticAnalysisPaused ? "自动分析已暂停" : "等待自动分析，结果会自动出现", systemImage: "sparkles")
                    .foregroundStyle(.secondary)
            }
        }.font(.caption)
    }

    private func assessmentLabel(_ mode: String?, hasAudio: Bool) -> String? {
        switch mode {
        case "overview": "根据整体画面评分"
        case "native": "已查看放大细节，结论见下方说明"
        case "video": hasAudio ? "已检查部分画面 · 声音需播放确认" : "已检查部分画面 · 此视频没有声音"
        default: nil
        }
    }

    private func issueRegions(_ item: CullingItem, width: Int, height: Int) -> some View {
        GeometryReader { geometry in
            let scale = min(geometry.size.width / Double(width), geometry.size.height / Double(height))
            let w = Double(width) * scale, h = Double(height) * scale
            let left = (geometry.size.width - w) / 2, top = (geometry.size.height - h) / 2
            ForEach(Array((item.currentAutoReport?.issues ?? []).enumerated()), id: \.offset) { index, issue in
                if let region = issue.region, region.count == 4 {
                    Rectangle().stroke(.orange, lineWidth: 2)
                        .frame(width: region[2] * w, height: region[3] * h)
                        .overlay(alignment: .topLeading) {
                            Text("注意 \(index + 1)").font(.caption2).padding(3).background(.black.opacity(0.7)).foregroundStyle(.white).fixedSize()
                        }
                        .position(x: left + (region[0] + region[2] / 2) * w,
                                  y: top + (region[1] + region[3] / 2) * h)
                }
            }
        }.allowsHitTesting(false)
    }

    private func videoRanges(_ item: CullingItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("标记片段").font(.callout.weight(.semibold))
            HStack {
                Button(model.isPlaying ? "暂停" : "播放", action: model.togglePlayback).help("空格键播放或暂停")
                Spacer()
                Text("\(time(model.playbackMS)) / \(time(item.asset.durationMS))").monospacedDigit()
            }
            Text(item.asset.audioTrackCount == 0 ? "此视频没有声音" : "自动评分只看抽样画面；声音需播放确认").foregroundStyle(.secondary)
            HStack {
                Text("开始")
                TextField("秒数", text: Binding(get: { model.rangeStart }, set: { model.rangeStart = $0; model.rangeEdited() }))
                Button("I 设为当前") { model.markRangeBoundary(start: true) }
            }
            HStack {
                Text("结束")
                TextField("秒数", text: Binding(get: { model.rangeEnd }, set: { model.rangeEnd = $0; model.rangeEdited() }))
                Button("O 设为当前") { model.markRangeBoundary(start: false) }
            }
            HStack {
                Picker("用途", selection: Binding(get: { model.rangeUse }, set: { model.rangeUse = $0; model.rangeEdited() })) {
                    Text("画面").tag(CullingRangeUse.visual)
                    if item.asset.audioTrackCount > 0 {
                        Text("画面与声音").tag(CullingRangeUse.both); Text("声音").tag(CullingRangeUse.audio)
                    }
                }
                Button("添加标记") { Task { _ = await model.saveRange() } }.disabled(!model.rangeDirty || model.isBusy)
            }
            Text("起止时间以秒计。标记只写入清单，导出时仍复制完整视频。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !item.currentRanges.isEmpty {
                Text(item.hasManualRanges ? "你标记的片段" : "自动建议的片段 · 可播放确认")
                    .foregroundStyle(.secondary)
                ForEach(item.currentRanges) { range in
                    HStack(spacing: 5) {
                        Button("\(time(range.startMS))–\(time(range.endMS)) · \(range.use == .both ? "画面与声音" : range.use == .visual ? "画面" : "声音")") { model.seek(range.startMS) }
                        Spacer(minLength: 0)
                        Button { model.removeRange(range) } label: { Image(systemName: "xmark.circle") }.buttonStyle(.plain).help("移除此标记，不删除视频")
                    }.padding(7).background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }.font(.caption).textFieldStyle(.roundedBorder).disabled(model.isBusy)
    }

    private var gradingBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Text("已选 \(model.selectedItems.count) 项").font(.caption).frame(minWidth: 72, alignment: .leading)
                ForEach(1...5, id: \.self) { value in
                    Button("\(value) ★") { model.grade(value) }
                        .disabled(model.selectedItems.isEmpty)
                        .tint(model.selectedItems.count == 1 && model.current?.currentGrade == value ? .orange : nil)
                        .help(CullingViewModel.gradeLabel(value))
                }
                Button("X 删除候选") { model.grade(-1) }.disabled(model.selectedItems.isEmpty).help("只保存候选标记，不删除文件")
                Button("清除评级") { model.grade(nil) }.disabled(model.selectedItems.isEmpty)
                    .help("按 0 将选中素材设为未评级；不会删除原片，也不会立即恢复自动星级。")
                Button("使用自动评级", action: model.restoreAutomaticGrade)
                    .disabled(!model.canRestoreAutomaticGrade)
                    .help("取消选中素材的手动星级，重新采用自动建议；自动分析尚未完成时先显示未评级。")
                Button("检查细节", action: model.reviewSelectedDetails)
                    .help("让应用优先核对选中照片的主体细节；已有明确疑点会自动安排，无需重复点击。")
                    .disabled(model.detailReviewItems.isEmpty)
                Spacer(minLength: 3)
                Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }.disabled(!model.canUndo).help("撤销最近一步 · ⌘Z")
                Button { model.undo(redo: true) } label: { Image(systemName: "arrow.uturn.forward") }.disabled(!model.canRedo).help("重做最近一步 · ⇧⌘Z")
            }
            HStack {
                Text("1–5 评级 · X 删除候选 · 0 清除评级 · ⌘点击多选").foregroundStyle(.secondary)
                Spacer()
                Button("确认评级", action: model.confirmExisting)
                    .help("可选：记录哪些评级已由你确认，不影响导出。手动改星级也会记录为已确认。")
                    .disabled(model.selectedItems.isEmpty || model.selectedItems.contains { $0.currentGrade == nil }
                        || model.selectedItems.allSatisfy { $0.isReviewed })
            }.font(.caption)
        }.padding(12).disabled(model.isBusy)
    }

    private var exportCandidateItems: [CullingItem] {
        model.view.filter == "groups" ? model.visibleItems : model.batch?.items ?? []
    }

    private var exportItems: [CullingItem] {
        switch exportScope {
        case "selected": return model.selectedItems
        case "visible": return model.visibleItems
        case "best": return exportCandidateItems.filter { $0.currentGrade == 5 }
        default: return exportCandidateItems.filter { ($0.currentGrade ?? 0) >= 4 }
        }
    }

    private var exportScopeName: String {
        if model.activeSimilarityGroupIndex != nil { return "当前拍摄组" }
        return model.isSimilarityGroupList ? "显示的拍摄组" : "本次选片"
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("导出原片").font(.title2.bold())
            if let batch = model.batch {
                Text("\(batch.name) · \(exportScopeName)共 \(exportCandidateItems.count) 项").foregroundStyle(.secondary)
                ForEach([5, 4, 3, 2, 1, -1, 0], id: \.self) { grade in
                    HStack {
                        Text(CullingViewModel.gradeLabel(grade == 0 ? nil : grade))
                        Spacer()
                        Text("\(exportCandidateItems.filter { ($0.currentGrade ?? 0) == grade }.count)").monospacedDigit()
                        if model.view.filter != "groups" {
                            Button("查看") {
                                model.clearFilters(); model.view.starFilter = grade
                                model.filtersChanged(); model.setMode("grid"); showSummary = false
                            }
                        }
                    }
                }
                Divider()
                Picker("导出范围", selection: $exportScope) {
                    Text("\(exportScopeName)中的所有 4–5 星").tag("top")
                    Text("\(exportScopeName)中的所有 5 星").tag("best")
                    Text("选中的 \(model.selectedItems.count) 项").tag("selected")
                    Text(model.isSimilarityGroupList ? "显示的拍摄组内全部 \(model.visibleItems.count) 项" : "当前显示的 \(model.visibleItems.count) 项").tag("visible")
                }
                Text("将复制 \(exportItems.count) 个原文件，并附星级、分析说明和视频片段标记清单。")
                    .font(.callout)
                if exportItems.isEmpty {
                    Text("这个范围内还没有素材。可更换导出范围，或返回调整星级。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    let failed = exportItems.filter { model.failureMessage($0) != nil }.count
                    let uncertain = exportItems.filter { model.failureMessage($0) == nil && model.isUnverifiable($0) }.count
                    let missing = exportItems.filter { model.failureMessage($0) == nil && $0.isAvailable && !model.isInitialAnalysisComplete($0) }.count
                    let checking = exportItems.filter { model.failureMessage($0) == nil && $0.isAvailable && model.needsDetailAnalysis($0) }.count
                    let notes = [(failed, "项分析未成功"), (uncertain, "项细节未能核实"),
                                 (missing, "项尚无本轮建议"), (checking, "项细节待核对")]
                        .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: "；")
                    let rejects = exportItems.filter { $0.currentGrade == -1 }.count
                    let unavailable = exportItems.filter { !$0.isAvailable }.count
                    if !notes.isEmpty {
                        Text("\(notes)。将按当前显示的评级导出。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if rejects > 0 {
                        Text("所选范围包含 \(rejects) 项删除候选，也会复制。")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if unavailable > 0 {
                        Text("\(unavailable) 项原片暂不可读取，请连接原硬盘或重新添加素材后再导出。")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                Text("原文件留在原处；视频会完整复制，不按标记裁剪。同名 RAW、JPEG 和 XMP 不会自动附带。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("评级已自动保存，无需逐张确认后再导出。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("返回选片") { showSummary = false }
                    Spacer()
                    Button("选择位置并导出…", systemImage: "square.and.arrow.up") {
                        let captured = exportItems
                        showSummary = false
                        model.exportOriginals(captured)
                    }.buttonStyle(.borderedProminent)
                        .disabled(exportItems.isEmpty || exportItems.contains { !$0.isAvailable } || model.isBusy)
                }
            }
        }.padding(26).frame(width: 500)
    }

    private func time(_ ms: Int64) -> String { String(format: "%02d:%02d.%01d", ms / 60_000, ms / 1_000 % 60, ms / 100 % 10) }
}

private extension CullingIssue {
    func qualified(_ text: String) -> String {
        confidence < 0.7 && !text.hasPrefix("疑似") ? "疑似 · " + text : text
    }
    var displayTitle: String {
        switch code {
        case "sparse_video_coverage": "只检查了部分画面"
        case "audio_not_evaluated": "声音需播放确认"
        case "native_detail_unavailable": "细节尚无法确认"
        default: title
        }
    }
    var cullingCardText: String { qualified(code == "editorial_limitation" ? detail : displayTitle) }
    var cullingDetailText: String {
        if code == "sparse_video_coverage" { return "自动分析只查看了部分画面，请播放确认动作和镜头是否连贯。" }
        if code == "audio_not_evaluated" { return "本次自动分析没有听取声音，请播放确认。" }
        if code == "editorial_limitation" || title == detail { return qualified(detail) }
        return qualified("\(displayTitle)：\(detail)")
    }
}

private struct CullingResultBadge: View {
    let item: CullingItem
    @ObservedObject var model: CullingViewModel
    private var color: Color {
        if model.analyzingAssetIDs.contains(item.id) { return .accentColor }
        if model.failureMessage(item) != nil || model.isUnverifiable(item) { return .orange }
        return model.isAnalysisComplete(item) ? .green : .secondary
    }
    var body: some View {
        Label(model.resultLabel(item), systemImage: model.analyzingAssetIDs.contains(item.id) ? "arrow.triangle.2.circlepath" : model.failureMessage(item) != nil || model.isUnverifiable(item) ? "exclamationmark.circle" : model.isAnalysisComplete(item) ? "checkmark.circle" : "clock")
            .font(.caption2.weight(.semibold)).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
    }
}

struct CullingThumbnail: View {
    let item: CullingItem
    @ObservedObject var model: CullingViewModel
    @State private var thumbnail: CGImage?
    @State private var isLoading = true

    var body: some View {
        Color(nsColor: CullingImageView.canvasColor)
            .overlay {
                if let thumbnail { Image(decorative: thumbnail, scale: 1).resizable().scaledToFit() }
                else if isLoading { ProgressView().controlSize(.small).colorScheme(.dark) }
                else { Image(systemName: item.asset.mediaKind == .image ? "photo" : "film").foregroundStyle(.white.opacity(0.55)) }
            }
            .task(id: "\(item.id)|\(item.asset.fingerprint)|\(item.asset.standardizedPath)|\(item.isAvailable)|\(model.sourceAccessRevision[item.id, default: 0])") {
                thumbnail = nil; isLoading = true
                let result = await model.thumbnail(item)
                guard !Task.isCancelled else { return }
                thumbnail = result; isLoading = false
            }
            .onDisappear { thumbnail = nil }
    }
}

private struct CullingCard: View {
    let item: CullingItem
    let selected: Bool
    @ObservedObject var model: CullingViewModel
    var showsGroupShortcut = true
    var openPhoto: () -> Void

    private var groupIndex: Int? { model.similarityGroupIndex(containing: item.id) }
    private var groupAction: (() -> Void)? {
        guard showsGroupShortcut, groupIndex != nil else { return nil }
        return { model.openSimilarityGroup(containing: item.id) }
    }

    private var summary: String {
        if !item.isAvailable { return "原片暂不可用" }
        if let failure = model.analysisFailures[item.id] { return failure }
        if let issue = model.visibleIssues(item).first { return issue.cullingCardText }
        if model.needsDetailAnalysis(item) { return "主体细节待核对；已有建议可先用于选片" }
        if let reason = item.suggestion?.reason, item.isSuggestionCurrent, !reason.isEmpty { return reason }
        return model.resultLabel(item)
    }
    private var gradeText: String {
        guard let grade = item.currentGrade else { return "未评级" }
        return grade == -1 ? "删除候选" : "\(grade) ★"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CullingGroupMarker(index: groupIndex,
                memberCount: groupIndex.map { model.similarityGroups[$0].count } ?? 1,
                selected: selected, openGroup: groupAction)
            CullingThumbnail(item: item, model: model).aspectRatio(1.5, contentMode: .fit)
                .overlay(alignment: .bottomTrailing) {
                    if item.asset.mediaKind == .video {
                        Text(String(format: "%d:%02d", item.asset.durationMS / 60_000, item.asset.durationMS / 1_000 % 60))
                            .font(.caption.monospacedDigit()).padding(4).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3)).foregroundStyle(.white).padding(6)
                    }
                }.overlay(alignment: .topLeading) {
                    if item.currentAutoReport == nil || model.analysisFailures[item.id] != nil {
                        CullingResultBadge(item: item, model: model).padding(6)
                    }
                }.clipped()
                .contentShape(Rectangle())
                .gesture(TapGesture().modifiers(.command).exclusively(before: TapGesture()).onEnded { action in
                    switch action {
                    case .first: model.select(item.id, extending: true)
                    case .second: openPhoto()
                    }
                })
                .accessibilityLabel("查看 \(item.asset.filename)")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { openPhoto() }
            VStack(alignment: .leading, spacing: 6) {
                if let badge = model.recommendationBadge(for: item) {
                    Label(badge, systemImage: "sparkles").font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
                }
                HStack(spacing: 6) {
                    Text(item.asset.filename).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Label(item.asset.mediaKind == .video ? "视频" : "图片", systemImage: item.asset.mediaKind == .video ? "film" : "photo")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize()
                }.help(item.asset.standardizedPath)
                HStack(spacing: 8) {
                    Text(gradeText).fontWeight(.medium).foregroundStyle(item.currentGrade == 5 ? Color.orange : .primary)
                    if item.currentAutoReport != nil {
                        Text(model.scoreText(item)).foregroundStyle(.secondary)
                            .help("自动分析评分；手动修改星级不会改写这个分数。")
                    } else { Text("待评分").foregroundStyle(.tertiary) }
                    Spacer(minLength: 0)
                    Text(item.hasManualGrade ? "手动" : "自动").foregroundStyle(.secondary)
                    if item.isReviewed { Image(systemName: "checkmark.circle").foregroundStyle(.secondary).help("你已确认此评级") }
                }.font(.caption).lineLimit(1)
                HStack(spacing: 5) {
                    Button(model.isSelectedForUse(item) ? "暂不选用" : "选用") {
                        model.setSelection(model.isSelectedForUse(item) ? .exclude : .include, items: [item])
                    }.buttonStyle(.bordered).controlSize(.small).disabled(model.isBusy)
                    Text(model.selectionLabel(item)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(summary).font(.caption).foregroundStyle(item.isAvailable ? Color.secondary : .orange)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).help(summary)
            }.frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 90, alignment: .topLeading).padding(10)
        }
        .modifier(CullingGroupCardChrome(index: groupIndex, selected: selected))
        .contentShape(Rectangle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct CullingNewBatchSheet: View {
    @ObservedObject var model: CullingViewModel
    @ObservedObject var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = "选片 \(Date().formatted(date: .numeric, time: .omitted))"
    @State private var purpose = ""
    @State private var scope = "visible"
    private var assets: [MediaAssetRecord] {
        (scope == "visible" ? app.visibleAssetItems.map(\.asset) : app.assets).filter { $0.status == .ready && $0.isPlayable }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("从已有媒体库开始选片").font(.title2.bold())
            TextField("这组选片的名称", text: $name)
            TextField("选片用途，例如旅行分享（可选）", text: $purpose)
            Picker("范围", selection: $scope) {
                Text("当前浏览范围").tag("visible")
                Text("整个媒体库").tag("all")
            }.pickerStyle(.radioGroup)
            Text("加入 \(assets.count) 项可读媒体。之后可用“添加素材”补充。已有手动星级会沿用，无需重新评级。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("开始选片") {
                    let captured = assets
                    Task {
                        if await model.createBatch(name: name.trimmingCharacters(in: .whitespacesAndNewlines), purpose: purpose, assets: captured) { dismiss() }
                    }
                }.buttonStyle(.borderedProminent).disabled(assets.isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isBusy)
            }
        }.textFieldStyle(.roundedBorder).padding(26).frame(width: 450)
    }
}

@MainActor
private final class CullingKeyMonitor: ObservableObject {
    private var monitor: Any?
    func start(model: CullingViewModel) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
                guard let model, let window = event.window, window.isKeyWindow,
                      window === NSApp.mainWindow, window.sheetParent == nil,
                      window.attachedSheet == nil, !model.isBusy,
                      !(window.firstResponder is NSTextView), !(window.firstResponder is NSTextField) else { return event }
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
                if event.isARepeat && (["1", "2", "3", "4", "5", "x", "0", " ", "i", "o"].contains(key) || flags.contains(.command)) { return nil }
                if flags.contains(.command) {
                    if key == "z" { model.undo(redo: flags.contains(.shift)); return nil }
                    if key == "a" { model.selectAllVisible(); return nil }
                    return event
                }
                guard flags.intersection([.control, .option]).isEmpty else { return event }
                if let grade = Int(key), (1...5).contains(grade) { model.grade(grade); return nil }
                switch key {
                case "x": model.grade(-1)
                case "0": model.grade(nil)
                case " ": if !event.isARepeat { model.togglePlayback() }
                case "i" where model.current?.asset.mediaKind == .video: model.markRangeBoundary(start: true)
                case "o" where model.current?.asset.mediaKind == .video: model.markRangeBoundary(start: false)
                default:
                    if event.keyCode == 123 { model.move(-1) }
                    else if event.keyCode == 124 { model.move(1) }
                    else { return event }
                }
                return nil
        }
    }
    func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
}
