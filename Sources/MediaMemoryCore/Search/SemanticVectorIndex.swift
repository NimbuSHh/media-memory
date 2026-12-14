import Accelerate
import Foundation

/// 内存中的精确向量索引。排序用点积充当余弦相似度，因此行向量与查询
/// 向量都在这里统一归一化——生产者契约只承诺"非空、有限、范数>0"
/// （见 model-service-api.md），HTTP 服务返回未归一化向量时排序才不会
/// 被向量长度带偏。
struct SemanticVectorIndex: Sendable {
    private(set) var segmentIDs: [String] = []
    private(set) var dimension = 0
    private var matrix: [Float] = []

    init(records: [StoredEmbedding]) {
        self.init(dimension: records.first?.values.count ?? 0, capacity: records.count)
        for record in records { append(record) }
    }

    init(dimension: Int, capacity: Int) {
        self.dimension = dimension
        segmentIDs.reserveCapacity(capacity)
        // Preallocate for normal models. Do not trust the first row in a
        // mixed or damaged database enough to allocate an unbounded matrix.
        if dimension > 0, capacity <= (64 * 1024 * 1024) / dimension {
            matrix.reserveCapacity(capacity * dimension)
        }
    }

    mutating func append(_ record: StoredEmbedding) {
        guard dimension > 0, record.values.count == dimension,
              let norm = Self.norm(record.values) else { return }
        segmentIDs.append(record.segmentID)
        for value in record.values { matrix.append(value / norm) }
    }

    func ranked(query: [Float], limit: Int? = nil) -> [(segmentID: String, score: Double)] {
        let count = min(limit ?? segmentIDs.count, segmentIDs.count)
        guard dimension > 0,
              query.count == dimension,
              count > 0,
              let norm = Self.norm(query) else { return [] }
        let unitQuery = query.map { $0 / norm }
        typealias Match = (segmentID: String, score: Double)
        func precedes(_ lhs: Match, _ rhs: Match) -> Bool {
            lhs.score == rhs.score ? lhs.segmentID < rhs.segmentID : lhs.score > rhs.score
        }
        // Every row still uses the original dot product and tie-break. After
        // pruning, only a candidate ahead of the last retained row can enter.
        var best: [Match] = []
        best.reserveCapacity(min(count * 2, segmentIDs.count))
        var cutoff: Match?
        matrix.withUnsafeBufferPointer { matrixBuffer in
            unitQuery.withUnsafeBufferPointer { queryBuffer in
                guard let matrixBase = matrixBuffer.baseAddress else { return }
                for row in segmentIDs.indices {
                    let vector = UnsafeBufferPointer(
                        start: matrixBase.advanced(by: row * dimension),
                        count: dimension
                    )
                    let score = vDSP.dot(vector, queryBuffer)
                    let match: Match = (segmentIDs[row], Double(min(1, max(-1, score))))
                    if let cutoff, !precedes(match, cutoff) { continue }
                    best.append(match)
                    if best.count == count * 2 {
                        best.sort(by: precedes)
                        best.removeLast(count)
                        cutoff = best.last
                    }
                }
            }
        }
        best.sort(by: precedes)
        if best.count > count { best.removeLast(best.count - count) }
        return best
    }

    private static func norm(_ values: [Float]) -> Float? {
        var squaredNorm: Float = 0
        for value in values {
            squaredNorm += value * value
        }
        let norm = squaredNorm.squareRoot()
        guard norm.isFinite, norm > 0 else { return nil }
        return norm
    }
}
