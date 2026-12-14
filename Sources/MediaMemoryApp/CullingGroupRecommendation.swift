import Foundation
import MediaMemoryCore

struct CullingGroupRecommendation {
    var title: String
    var detail: String
    var candidateIDs: [String] = []
    var distinctIDs: [String] = []
    var previewIDs: [String] = []
    var completedScopes = 0
    var totalScopes = 1
    var isComplete = false
    var isRunning = false
    var canContinue = false
    var hasRun = false
    var needsUserChoice = false
    var analysisActionTitle: String?
}

extension CullingViewModel {
    func comparisonRun(_ stored: CullingStoredComparisonRun) -> CullingComparisonRun? {
        var run: CullingComparisonRun
        if let cached = decodedComparisonRuns[stored.id], cached.payload == stored.payload {
            run = cached.run
        } else {
            guard let value = try? JSONDecoder().decode(CullingComparisonRun.self, from: stored.payload) else { return nil }
            run = value
            if stored.status != .stale, comparisonRuns.contains(where: { $0.id == stored.id && $0.payload == stored.payload }) {
                decodedComparisonRuns[stored.id] = (stored.payload, value)
            }
        }
        run.status = CullingComparisonStatus(rawValue: stored.status.rawValue) ?? .failed
        run.generation = stored.generation; run.reason = stored.reason ?? run.reason
        run.usedRequests = stored.usedRequests; run.budget = stored.requestLimit
        return run
    }

    func groupRecommendation(in ids: [String]) -> CullingGroupRecommendation {
        let members = ids.compactMap { itemIndex[$0] }
        let eligible: (String) -> Bool = { id in
            guard let item = self.itemIndex[id], item.currentGrade != -1 else { return false }
            return !(self.selectionState?.records[id].map {
                $0.sourceFingerprint == item.asset.fingerprint && $0.override == .exclude
            } ?? false)
        }
        let fallback = members.filter { eligible($0.id) }.sorted { a, b in
            let x = a.currentAutoReport?.comparableScore ?? -1, y = b.currentAutoReport?.comparableScore ?? -1
            return x == y ? (capturePositions[a.id] ?? 0) < (capturePositions[b.id] ?? 0) : x > y
        }
        var summary = CullingGroupRecommendation(title: "尚无组内推荐",
            detail: fallback.contains { $0.currentAutoReport?.comparableScore != nil } ? "缩略图按现有评分先看，尚非组内首选。" : "先按场景分组，再联合比较和评分。",
            previewIDs: Array(fallback.prefix(2).map(\.id)))
        summary.analysisActionTitle = "AI 分析这组"
        if summary.previewIDs.isEmpty { summary.previewIDs = Array(ids.prefix(2)) }
        let membersByID = Set(ids)
        guard let snapshot = groupingSnapshot,
              let group = snapshot.groups.first(where: {
                  $0.memberIDs.count == membersByID.count && membersByID.isSubset(of: $0.memberIDs)
              }) else { return summary }
        let scopes = CullingGrouping.comparisonScopes(for: group, constraintRevision: snapshot.constraintRevision)
        summary.totalScopes = max(1, scopes.count)
        let stored = scopes.compactMap { scope in
            comparisonRuns.reversed().first {
                $0.status != .stale && $0.inputRevision == scope.revision
                    && $0.sourceFingerprints == scope.sourceFingerprints
            }
        }
        let runs = stored.compactMap(comparisonRun)
        summary.hasRun = !stored.isEmpty
        summary.completedScopes = runs.filter { $0.status == .completed && $0.searchComplete }.count
        summary.isComplete = scopes.count == 1 && summary.completedScopes == 1
        summary.isRunning = stored.contains { [.queued, .running].contains($0.status) }
        summary.canContinue = runs.contains { $0.canContinueAnalysis }
        summary.needsUserChoice = runs.contains { $0.awaitsUserChoice }
        summary.analysisActionTitle = summary.isRunning || summary.isComplete ? nil
            : stored.contains(where: { $0.status == .failed }) ? "重试分析"
            : summary.canContinue ? "继续分析"
            : stored.count < scopes.count ? "AI 分析这组" : nil
        var seen = Set<String>()
        summary.candidateIDs = runs.flatMap(\.primaryCandidates).filter { eligible($0) && seen.insert($0).inserted }
        summary.distinctIDs = runs.flatMap(\.distinctMomentIDs).filter { eligible($0) && seen.insert($0).inserted }
        if !summary.candidateIDs.isEmpty { summary.previewIDs = Array(summary.candidateIDs.prefix(3)) }

        if scopes.count > 1, !stored.isEmpty {
            summary.title = "各段候选 · \(summary.candidateIDs.count) 张"
            summary.detail = "\(summary.completedScopes)/\(scopes.count) 段完成；候选分别来自各段，尚无整组首选。"
        } else if summary.isComplete {
            summary.title = summary.candidateIDs.isEmpty ? "分析已完成" : "推荐 · \(summary.candidateIDs.count) 张"
            summary.detail = summary.candidateIDs.isEmpty ? "推荐照片已被你排除或标为删除候选。" : "点击照片放大查看，选用由你决定。"
        } else if !summary.candidateIDs.isEmpty {
            summary.title = "可先看这 \(summary.candidateIDs.count) 张"
            summary.detail = summary.needsUserChoice ? "模型仍有分歧，\(Set(runs.flatMap(\.unresolvedIDs)).count) 张需要你判断；不会反复重算。"
                : stored.contains(where: { $0.status == .failed }) ? "部分分析未成功，已有推荐保留。"
                : "分析尚未完成，已有推荐可先查看。"
        } else if summary.isRunning {
            summary.title = stored.contains { $0.status == .running } ? "AI 正在分析" : "等待 AI 分析"
        } else if let run = stored.last {
            summary.title = summary.needsUserChoice ? "需要你判断" : run.status == .failed ? "分析未成功" : "分析已暂停"
            summary.detail = summary.needsUserChoice ? "模型没有得出可靠取舍，请打开这组自行挑选。"
                : run.status == .failed ? "AI 未能给出完整结果，可重试；已有评分保留。"
                : run.reason == "budgetExhausted" ? "已有结果保留，可继续分析剩余照片。" : "已有结果保留，继续分析不会重新评分。"
        } else if selectionState?.control.automaticSuggestionsEnabled == true {
            summary.title = view.automaticAnalysisPaused ? "分析已暂停" : "等待 AI 分析"
        }
        return summary
    }

    func showGroupRecommendation(_ ids: [String]) {
        guard let first = ids.first else { return }
        openSimilarityGroup(containing: first)
    }

    func showGroupCandidate(_ id: String) {
        guard similarityGroupIndex(containing: id) != nil else { return }
        navigate {
            self.openSimilarityGroup(containing: id)
            self.select(id)
            self.setMode("single")
        }
    }

    func analyzeGroup(_ ids: [String]) {
        guard let snapshot = groupingSnapshot,
              let group = snapshot.groups.first(where: { Set($0.memberIDs) == Set(ids) }) else { return }
        requestComparisonAnalysis(CullingGrouping.comparisonScopes(for: group, constraintRevision: snapshot.constraintRevision))
    }

    func recommendationBadge(for item: CullingItem) -> String? {
        guard let group = similarityGroupIndex(containing: item.id) else { return nil }
        let summary = groupRecommendation(in: similarityGroups[group])
        if summary.candidateIDs.contains(item.id) {
            return summary.isComplete ? "组内首选" : summary.totalScopes > 1 ? "分段候选" : "当前候选"
        }
        return summary.distinctIDs.contains(item.id) ? "不同瞬间 · 可共同保留" : nil
    }
}
