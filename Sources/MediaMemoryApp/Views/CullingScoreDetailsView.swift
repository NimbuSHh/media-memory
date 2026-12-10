import SwiftUI
import MediaMemoryCore

/// Historical results retain their mean; learned results separate the total
/// from the observations that explain the assessment.
struct CullingScoreDetailsView: View {
    let dimensions: [Double]
    let overallScore: Double?
    let isPhoto: Bool
    var scoringVersion: String = CullingScoring.version
    var totalScore: Double? = nil
    var learnedMean: Double? = nil

    private var isLearned: Bool { scoringVersion == CullingScoring.learnedVersion }
    private var dimensionLabels: [String] { CullingScoring.dimensionLabels(for: scoringVersion) }
    private var learnedScore: Double? {
        guard let learnedMean, learnedMean.isFinite, (0...1).contains(learnedMean) else { return nil }
        return learnedMean * 5
    }

    var body: some View {
        VStack(spacing: 9) {
            if isLearned {
                Text("分项解释").fontWeight(.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if dimensions.count == dimensionLabels.count {
                ForEach(Array(zip(dimensionLabels, dimensions)), id: \.0) { label, score in
                    scoreRow(label, score: score)
                }
            } else if isLearned {
                Text("子维度解释未取得").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if isLearned {
                learnedDetails
            } else {
                meanDetails
            }
        }
    }

    private var learnedDetails: some View {
        VStack(spacing: 9) {
            Text("分项说明画面优缺点，均为 0～5 分。")
                .font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            if isPhoto {
                scoreRow("整体审美预测", score: learnedScore)
                scoreRow("整体观感参考", score: overallScore)
            }
            HStack(alignment: .firstTextBaseline) {
                Text("综合总分").fontWeight(.medium)
                Spacer()
                if let score = displayableScore(totalScore) {
                    Text(score.formatted(.number.precision(.fractionLength(2))) + " / 5")
                        .fontWeight(.semibold).monospacedDigit()
                } else {
                    Text("未取得").foregroundStyle(.secondary)
                }
            }.padding(.top, 3)
            Text("总分结合整体画面与分项信息，并按人工整体评价校准。分项用于解释，不等权平均。")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            gradeExplanation
        }
    }

    private var meanDetails: some View {
        VStack(spacing: 9) {
            if isPhoto {
                if let overallScore {
                    scoreRow("整体观感", score: overallScore)
                } else {
                    HStack {
                        Text("整体观感").frame(width: 56, alignment: .leading)
                        Spacer()
                        Text("未取得 · 不计入平均").foregroundStyle(.secondary)
                    }
                }
            }
            Text("子分与总分均为 0～5 分，每项等权。")
                .font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let breakdown = try? CullingScoring.breakdown(for: dimensions, overallScore: overallScore, scoringVersion: scoringVersion) {
                Divider()
                Text("总分 = \(breakdown.values.count) 项子分的平均值")
                    .fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading)
                Text("（" + breakdown.values.map { $0.formatted(.number.precision(.fractionLength(0...1))) }.joined(separator: " + ")
                     + "）÷ \(breakdown.values.count) = " + breakdown.score.formatted(.number.precision(.fractionLength(2))))
                    .monospacedDigit().fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                gradeExplanation
            }
        }
    }

    private var gradeExplanation: some View {
        Text("总分保留两位小数；建议星级按总分四舍五入，最低1星。删除候选另看严重缺陷证据。")
            .font(.caption2).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func displayableScore(_ score: Double?) -> Double? {
        guard let score, score.isFinite, (0...5).contains(score) else { return nil }
        return score
    }

    private func scoreRow(_ label: String, score: Double?) -> some View {
        HStack(spacing: 8) {
            Text(label).frame(width: isLearned ? 84 : 56, alignment: .leading)
            if let score = displayableScore(score) {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.12))
                        Capsule().fill(Color.orange)
                            .frame(width: geometry.size.width * (score / 5))
                    }
                }.frame(height: 6).accessibilityHidden(true)
                Text(score.formatted(.number.precision(.fractionLength(0...1))))
                    .monospacedDigit().frame(width: 24, alignment: .trailing)
            } else {
                Spacer()
                Text("未取得").foregroundStyle(.secondary)
            }
        }
    }
}
