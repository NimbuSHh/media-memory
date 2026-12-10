import MediaMemoryCore
import SwiftUI

struct CullingComparisonSummaryView: View {
    @ObservedObject var model: CullingViewModel
    @State private var showsEvidence = false
    var body: some View {
        if let run = model.activeComparisonRun {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(run.searchComplete ? (model.comparisonWindows.count > 1 ? "这部分照片中的推荐" : "组内推荐")
                         : run.awaitsUserChoice ? "可先看这些照片 · 取舍由你决定" : "已有推荐 · 分析尚未完成").font(.callout.weight(.medium))
                    Spacer()
                    if run.status == .stale { Text("原片或比较条件已变化").foregroundStyle(.orange) }
                    if model.mode == "compare" {
                        Button(showsEvidence ? "收起比较依据" : "展开比较依据") { showsEvidence.toggle() }
                    }
                }
                if model.mode == "compare", !showsEvidence {
                    Text(run.primaryCandidates.isEmpty ? "尚未取得有依据的首选，可先手动比较。" :
                        run.primaryCandidates.compactMap { model.itemIndex[$0]?.asset.filename }.joined(separator: "、"))
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                } else {
                    if !run.primaryCandidates.isEmpty {
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(run.primaryCandidates, id: \.self) { id in
                                    if let item = model.itemIndex[id] {
                                        Button {
                                            model.select(id)
                                            model.setMode("single")
                                        } label: {
                                            VStack(alignment: .leading, spacing: 4) {
                                                CullingThumbnail(item: item, model: model).frame(width: 100, height: 70).clipped()
                                                Label(item.asset.filename, systemImage: model.isSelectedForUse(item) ? "checkmark.circle.fill" : "photo")
                                                    .lineLimit(1).truncationMode(.middle).frame(width: 140, alignment: .leading)
                                            }
                                        }.buttonStyle(.plain).help("查看模型候选；不会改变本次选用")
                                    }
                                }
                            }
                        }
                    } else { Text("尚未取得有依据的首选，可先手动选用。").foregroundStyle(.secondary) }
                    if !run.distinctMomentIDs.isEmpty {
                        Text("另有 \(run.distinctMomentIDs.count) 张包含不同瞬间，可共同保留。")
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(run.distinctMomentIDs.filter { !run.primaryCandidates.contains($0) }, id: \.self) { id in
                                    if let item = model.itemIndex[id] {
                                        Button(item.asset.filename) { model.select(id); model.setMode("single") }
                                    }
                                }
                            }
                        }
                    }
                    if let a = model.current?.id, let b = model.comparison?.id,
                       let record = run.records.reversed().first(where: { record in record.response.relations.contains { Set([$0.a, $0.b]) == Set([a, b]) } }),
                       let relation = record.response.relations.first(where: { Set([$0.a, $0.b]) == Set([a, b]) }) {
                        Text("\(model.itemIndex[relation.a]?.asset.filename ?? "照片") ↔ \(model.itemIndex[relation.b]?.asset.filename ?? "照片")：\(relation.reason)")
                            .textSelection(.enabled)
                        Text(record.request.images.contains(where: \.sourcePixelDetail) ? "本次判断包含原尺寸区域证据" : "整体预览判断；微焦与细小眼部状态尚不能据此确认")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if let reason = run.reason, !reason.isEmpty, !run.searchComplete {
                        Text(reasonText(reason)).foregroundStyle(.secondary)
                    }
                }
            }.font(.caption).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary)
                .onChange(of: run.id) { _, _ in showsEvidence = false }
        }
    }
    private func reasonText(_ reason: String) -> String {
        switch reason {
        case "budgetExhausted": "本轮比较额度已用完，可继续这一组或手动决定。"
        case "interrupted": "上次比较被中断，已完成步骤和耗用均保留。"
        case "unverifiable": "部分原片或细节无法核实，未把它们当作落选。"
        case "paused": "比较已暂停。"
        case "comparisonDisabled": "自动比较已关闭，人工选择保留。"
        default: reason
        }
    }
}
