import AppKit
import SwiftUI
import MediaMemoryCore
@testable import MediaMemoryApp
import XCTest

@MainActor
final class CullingScoreDetailsPreviewTests: XCTestCase {
    func testExplicitScoreDetailsPreview() throws {
        guard let path = ProcessInfo.processInfo.environment["MEDIA_MEMORY_SCORE_PREVIEW"] else {
            throw XCTSkip("Explicit local preview output path required")
        }
        let content = VStack(alignment: .leading, spacing: 28) {
            HStack(alignment: .top, spacing: 24) {
                panel(title: "历史六项 · 总分4.10 / 5", dimensions: [4, 4, 4, 4, 4], signal: 0.89208984375)
                panel(title: "历史四项 · 总分3.53 / 5", dimensions: [3.5, 4.5, 3], signal: 0.525, scoringVersion: CullingScoring.photoVersion)
                panel(title: "历史缺少观感 · 总分3.67 / 5", dimensions: [3.5, 4.5, 3], signal: nil, scoringVersion: CullingScoring.photoVersion)
            }
            HStack(alignment: .top, spacing: 24) {
                panel(title: "整体评分 · 界面示例", dimensions: [3.5, 4.5, 3], signal: 0.525,
                      scoringVersion: CullingScoring.learnedVersion, totalScore: 4.12, learnedMean: 0.78)
                panel(title: "字段未取得 · 不补分", dimensions: [], signal: nil,
                      scoringVersion: CullingScoring.learnedVersion)
            }
        }.padding(24).background(Color.white).environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path))
    }

    private func panel(title: String, dimensions: [Double], signal: Double?,
                       scoringVersion: String = CullingScoring.version,
                       totalScore: Double? = nil, learnedMean: Double? = nil) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(title).font(.headline)
            CullingScoreDetailsView(dimensions: dimensions,
                overallScore: try? CullingScoring.overallScore(from: signal.map { CullingPhotoCalibration(visionScore: $0) }),
                isPhoto: true, scoringVersion: scoringVersion, totalScore: totalScore, learnedMean: learnedMean)
        }.font(.caption).frame(width: 276).fixedSize(horizontal: false, vertical: true)
    }
}
