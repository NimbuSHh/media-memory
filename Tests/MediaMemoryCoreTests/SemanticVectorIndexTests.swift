@testable import MediaMemoryCore
import Foundation
import XCTest

final class SemanticVectorIndexTests: XCTestCase {
    func testLimitedRankingMatchesEveryScoreAndTieInFullOrdering() {
        var records: [StoredEmbedding] = []
        for i in (0..<751).reversed() {
            let row: [Float] = [Float(i % 11 - 5), Float(i % 7 - 3)]
            records.append(StoredEmbedding(segmentID: "id-\(i)", values: row))
        }
        let index = SemanticVectorIndex(records: records)
        let all = index.ranked(query: [1, 2])
        for count in [0, 1, 2, 20, 100, 400, 800] {
            let limited = index.ranked(query: [1, 2], limit: count)
            XCTAssertEqual(limited.map(\.segmentID), all.prefix(count).map(\.segmentID))
            XCTAssertEqual(limited.map(\.score), all.prefix(count).map(\.score))
        }
    }

    func testRanksNormalizedVectorsByCosineSimilarity() {
        let index = SemanticVectorIndex(records: [
            StoredEmbedding(segmentID: "unrelated", values: [0, 1]),
            StoredEmbedding(segmentID: "matching", values: [1, 0]),
            StoredEmbedding(segmentID: "partial", values: [0.6, 0.8])
        ])

        let ranked = index.ranked(query: [1, 0])

        XCTAssertEqual(ranked.map(\.segmentID), ["matching", "partial", "unrelated"])
        XCTAssertEqual(ranked[0].score, 1, accuracy: 0.0001)
        XCTAssertEqual(ranked[1].score, 0.6, accuracy: 0.0001)
        XCTAssertEqual(ranked[2].score, 0, accuracy: 0.0001)
    }

    func testRejectsMismatchedQueryDimension() {
        let index = SemanticVectorIndex(records: [
            StoredEmbedding(segmentID: "segment", values: [1, 0])
        ])
        XCTAssertTrue(index.ranked(query: [1]).isEmpty)
    }

    /// 生产者契约只承诺范数>0：HTTP 服务返回未归一化向量时，点积必须
    /// 先归一化再算，排序才等于余弦（否则长向量凭长度压过方向更准的短
    /// 向量）。零范数行直接剔除。
    func testNormalizesNonUnitVectorsBeforeRanking() {
        let alignedShort = StoredEmbedding(segmentID: "aligned-short", values: [0.3, 0])
        let orthogonalLong = StoredEmbedding(segmentID: "orthogonal-long", values: [0, 5])
        let degenerate = StoredEmbedding(segmentID: "degenerate", values: [0, 0])
        let index = SemanticVectorIndex(records: [alignedShort, orthogonalLong, degenerate])

        let query: [Float] = [0.29, 0.1]
        let ranked = index.ranked(query: query)

        XCTAssertEqual(ranked.map(\.segmentID), ["aligned-short", "orthogonal-long"])
        let queryNorm = (0.29 * 0.29 + 0.1 * 0.1).squareRoot()
        XCTAssertEqual(ranked[0].score, 0.29 / queryNorm, accuracy: 0.0001)
        XCTAssertEqual(ranked[1].score, 0.1 / queryNorm, accuracy: 0.0001)
    }

    func testTenThousandVectorHotRankingPerformance() throws {
        guard ProcessInfo.processInfo.environment["MEDIA_MEMORY_RUN_PERFORMANCE_TESTS"] == "1" else {
            throw XCTSkip("设置 MEDIA_MEMORY_RUN_PERFORMANCE_TESTS=1 后运行向量性能测试")
        }
        let dimension = 2_048
        let value = Float(1 / sqrt(Double(dimension)))
        let vector = [Float](repeating: value, count: dimension)
        let records = (0..<10_000).map {
            StoredEmbedding(segmentID: "segment-\($0)", values: vector)
        }
        let index = SemanticVectorIndex(records: records)

        let started = Date()
        let ranked = index.ranked(query: vector)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(ranked.count, records.count)
        XCTAssertLessThan(elapsed, 1.0)
    }
}
