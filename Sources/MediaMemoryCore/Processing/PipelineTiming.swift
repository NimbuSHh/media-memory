import Dispatch
import Foundation

enum PipelineOptions {
    enum Transfer: String { case off, verify, reuse }
    static let overlapRawCalibration = ProcessInfo.processInfo.environment["MEDIA_MEMORY_CULLING_RAW_OVERLAP"] == "1"
    static let reuseVideoGenerator = ProcessInfo.processInfo.environment["MEDIA_MEMORY_CULLING_VIDEO_REUSE"] == "1"
    static let audio = Transfer(rawValue: ProcessInfo.processInfo.environment["MEDIA_MEMORY_AUDIO_HANDOFF"] ?? "reuse") ?? .off
    private static let frameOverride = ProcessInfo.processInfo.environment["MEDIA_MEMORY_FRAME_HANDOFF"]
    static func frames(for kind: MediaKind) -> Transfer {
        if let frameOverride { return Transfer(rawValue: frameOverride) ?? .off }
        return kind == .image ? .reuse : .off
    }
    private static let gateOverride = ProcessInfo.processInfo.environment["MEDIA_MEMORY_SHARED_MODEL_GATE"]
    static let sharedModelGate = gateOverride == "1"
    static func sharesCullingGate(endpoint: URL?, width: Int) -> Bool {
        sharedModelGate || (gateOverride == nil && width == 1 && endpoint?.isLoopbackHost == true)
    }
    static let sourcePrefetch = ProcessInfo.processInfo.environment["MEDIA_MEMORY_SOURCE_PREFETCH"].map { $0 == "1" }
    private static let reuseOverride = ProcessInfo.processInfo.environment["MEDIA_MEMORY_EVIDENCE_REUSE"]
    // Vision's OS build and OCR recipe participate in the proof. A server
    // model name alone does not certify which weights performed recognition.
    static func reuseRecognition(for asset: MediaAssetRecord) -> Bool {
        if let reuseOverride { return reuseOverride == "1" }
        return asset.audioTrackCount == 0
    }
    static let reuseGeneration = reuseOverride == "1"
    static let verifyLocalDescriptions = reuseOverride == nil
}

/// Opt-in wall-clock measurements. One stderr record per attempted operation;
/// media contents, paths, prompts and credentials never enter the trace.
package enum PipelineTiming {
    static let enabled = ProcessInfo.processInfo.environment["MEDIA_MEMORY_PIPELINE_TIMINGS"] == "1"

    // A random trace ID lasts for a single operation, never derived from a source or batch key.
    @TaskLocal package static var cullingID: String = "culling"
    package static func newID() -> String { enabled ? UUID().uuidString : "culling" }

    package static func mark(_ stage: String, id: String) {
        guard enabled else { return }
        let now = DispatchTime.now().uptimeNanoseconds / 1_000
        let record = "pipeline_timing stage=\(stage) id=\(id) start_us=\(now) us=0 outcome=ok\n"
        try? FileHandle.standardError.write(contentsOf: Data(record.utf8))
    }

    package static func measure<T: Sendable>(
        _ stage: String, id: String,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> T
    ) async rethrows -> T {
        guard enabled else { return try await operation() }
        let start = DispatchTime.now().uptimeNanoseconds
        var outcome = "error"
        defer {
            let microseconds = (DispatchTime.now().uptimeNanoseconds - start) / 1_000
            let record = "pipeline_timing stage=\(stage) id=\(id) start_us=\(start / 1_000) us=\(microseconds) outcome=\(outcome)\n"
            try? FileHandle.standardError.write(contentsOf: Data(record.utf8))
        }
        do {
            let result = try await operation()
            outcome = "ok"
            return result
        } catch {
            if error is CancellationError { outcome = "cancelled" }
            throw error
        }
    }
}
