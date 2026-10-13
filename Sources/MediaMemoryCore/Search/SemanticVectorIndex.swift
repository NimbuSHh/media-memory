import Accelerate
import Foundation

/// 内存中的精确向量索引。排序用点积充当余弦相似度，因此行向量与查询
/// 向量都在这里统一归一化——生产者契约只承诺"非空、有限、范数>0"
/// （见 model-service-api.md），HTTP 服务返回未归一化向量时排序才不会
/// 被向量长度带偏。
struct SemanticVectorIndex: Sendable {
    let segmentIDs: [String]
    let dimension: Int
    private let matrix: [Float]

    init(records: [StoredEmbedding]) {
        let expectedDimension = records.first?.values.count ?? 0
        dimension = expectedDimension
        var ids: [String] = []
        var rows: [[Float]] = []
        rows.reserveCapacity(records.count)
        for record in records {
            guard !record.values.isEmpty, record.values.count == expectedDimension else {
                continue
            }
            guard let unit = Self.unitNorm(record.values) else {
                continue
            }
            ids.append(record.segmentID)
            rows.append(unit)
        }
        segmentIDs = ids
        matrix = rows.flatMap { $0 }
    }

    func ranked(query: [Float]) -> [(segmentID: String, score: Double)] {
        guard dimension > 0,
              query.count == dimension,
              !segmentIDs.isEmpty,
              let unitQuery = Self.unitNorm(query) else { return [] }
        var scores = [Float](repeating: 0, count: segmentIDs.count)
        matrix.withUnsafeBufferPointer { matrixBuffer in
            unitQuery.withUnsafeBufferPointer { queryBuffer in
                guard let matrixBase = matrixBuffer.baseAddress else { return }
                for row in segmentIDs.indices {
                    let vector = UnsafeBufferPointer(
                        start: matrixBase.advanced(by: row * dimension),
                        count: dimension
                    )
                    scores[row] = vDSP.dot(vector, queryBuffer)
                }
            }
        }
        return zip(segmentIDs, scores)
            .map { ($0.0, Double(min(1, max(-1, $0.1)))) }
            .sorted { lhs, rhs in
                if lhs.1 == rhs.1 { return lhs.0 < rhs.0 }
                return lhs.1 > rhs.1
            }
    }

    private static func unitNorm(_ values: [Float]) -> [Float]? {
        var squaredNorm: Float = 0
        for value in values {
            squaredNorm += value * value
        }
        let norm = squaredNorm.squareRoot()
        guard norm.isFinite, norm > 0 else { return nil }
        return values.map { $0 / norm }
    }
}
