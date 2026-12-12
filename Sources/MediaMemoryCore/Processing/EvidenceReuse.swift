import CryptoKit
import Foundation

/// 只有向量模型可以变化。旧库、识别配方变更、文件损坏或证据不完整都回到完整建库。
struct EvidenceReuse: Sendable {
    let revision: String
    let digest: String
    let transcripts: [TranscriptSentenceDraft]
    let ocr: [OCRObservationDraft]
    let frames: [SegmentFrameRecord]

    /// 使用可复现的编码，避免文字里的换行、分隔符或数组拼接产生歧义。
    private struct Identity: Encodable {
        struct Image: Encodable {
            let time: Int64
            let hash: UInt64
            let bytes: Data
        }
        let format = "evidence-v1"
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        let source: String
        let segment: String
        let start: Int64
        let end: Int64
        let frames: [Image]
        let thumbnails: [Image]
        let transcripts: [TranscriptSentenceDraft]
        let ocr: [OCRObservationDraft]
    }

    static func digest(
        source: String, segment: SegmentRecord, frames: [FrameSample],
        thumbnails: [SegmentFrameDraft], workRoot: URL,
        transcripts: [TranscriptSentenceDraft], ocr: [OCRObservationDraft]
    ) throws -> String {
        func image(_ time: Int64, _ hash: UInt64, _ url: URL) throws -> Identity.Image {
            try Task.checkCancellation()
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            return .init(time: time, hash: hash, bytes: Data(SHA256.hash(data: data)))
        }
        let identity = Identity(
            source: source, segment: segment.id, start: segment.startMS, end: segment.endMS,
            frames: try frames.map { try image($0.timeMS, $0.perceptualHash, $0.imageURL) },
            thumbnails: try thumbnails.map {
                try image($0.timeMS, $0.perceptualHash, workRoot.appending(path: $0.relativePath))
            },
            transcripts: transcripts, ocr: ocr
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(identity))).base64EncodedString()
    }

    var thumbnails: [SegmentFrameDraft] {
        frames.map { .init(timeMS: $0.timeMS, relativePath: $0.relativePath, perceptualHash: $0.perceptualHash) }
    }
}

extension MediaDatabase {
    func previousEvidence(
        target: SegmentIndexTarget, configuration: ModelConfiguration
    ) throws -> EvidenceReuse? {
        try connection.inReadTransaction {
            let query = try connection.prepare(
                """
                SELECT e.derivation_run_id, e.model_id, e.input_version,
                       json_extract(r.parameters_json, '$.evidence_sha256')
                FROM segment_embedding e JOIN derivation_run r ON r.id = e.derivation_run_id
                WHERE e.segment_id = ? AND r.source_fingerprint = ? AND r.kind = 'embedding'
                  AND r.status = 'succeeded' AND r.model_id = e.model_id AND r.runtime_version = ?
                """
            )
            let segmentID = target.segment.id
            try query.bind(.text(segmentID), at: 1)
            try query.bind(.text(target.asset.fingerprint), at: 2)
            try query.bind(.text(SegmentIndexer.runtimeVersion), at: 3)
            guard try query.step(), let revision = query.text(at: 0), let oldID = query.text(at: 1),
                  oldID != configuration.embedding.derivationID, let digest = query.text(at: 3),
                  query.text(at: 2) == SegmentIndexer.inputVersion(
                    for: configuration, kind: target.asset.mediaKind, embeddingID: oldID
                  ) else { return nil }

            // ID 后缀是插入时的十进制序号。按数值恢复原顺序（10 在 9 之后），
            // 不采用界面展示时按时间和类别混排的顺序。
            let speech = try connection.prepare(
                """
                SELECT text, language, start_ms, end_ms, timing_source
                FROM transcript_segment WHERE segment_id = ? ORDER BY length(id), id
                """
            )
            try speech.bind(.text(segmentID), at: 1)
            var transcripts: [TranscriptSentenceDraft] = []
            while try speech.step() {
                guard let text = speech.text(at: 0), let timing = speech.text(at: 4) else { return nil }
                transcripts.append(.init(text: text, language: speech.text(at: 1), startMS: speech.integer(at: 2),
                                         endMS: speech.integer(at: 3), timingSource: timing))
            }
            let visible = try connection.prepare(
                """
                SELECT text, confidence, box_x, box_y, box_width, box_height, start_ms, end_ms
                FROM ocr_observation WHERE segment_id = ? ORDER BY length(id), id
                """
            )
            try visible.bind(.text(segmentID), at: 1)
            var ocr: [OCRObservationDraft] = []
            while try visible.step() {
                guard let text = visible.text(at: 0) else { return nil }
                ocr.append(.init(text: text, confidence: Float(visible.real(at: 1)),
                                 boxX: visible.real(at: 2), boxY: visible.real(at: 3),
                                 boxWidth: visible.real(at: 4), boxHeight: visible.real(at: 5),
                                 startMS: visible.integer(at: 6), endMS: visible.integer(at: 7)))
            }
            let frames = try segmentFrames(segmentID: segmentID)
            guard !frames.isEmpty else { return nil }
            return EvidenceReuse(revision: revision, digest: digest, transcripts: transcripts, ocr: ocr, frames: frames)
        }
    }
}
