import Dispatch
import Foundation

enum PipelineOptions {
    enum Transfer: String { case off, verify, reuse }
    static let audio = Transfer(rawValue: ProcessInfo.processInfo.environment["MEDIA_MEMORY_AUDIO_HANDOFF"] ?? "") ?? .off
    static let frames = Transfer(rawValue: ProcessInfo.processInfo.environment["MEDIA_MEMORY_FRAME_HANDOFF"] ?? "") ?? .off
    static let sharedModelGate = ProcessInfo.processInfo.environment["MEDIA_MEMORY_SHARED_MODEL_GATE"] == "1"
    static let sourcePrefetch = ProcessInfo.processInfo.environment["MEDIA_MEMORY_SOURCE_PREFETCH"] == "1"
    static let evidenceReuse = ProcessInfo.processInfo.environment["MEDIA_MEMORY_EVIDENCE_REUSE"] == "1"
}

/// Opt-in wall-clock measurements. One stderr record per attempted operation;
/// media contents, paths, prompts and credentials never enter the trace.
enum PipelineTiming {
    static let enabled = ProcessInfo.processInfo.environment["MEDIA_MEMORY_PIPELINE_TIMINGS"] == "1"

    static func mark(_ stage: String, id: String) {
        guard enabled else { return }
        let now = DispatchTime.now().uptimeNanoseconds / 1_000
        let record = "pipeline_timing stage=\(stage) id=\(id) start_us=\(now) us=0 outcome=ok\n"
        try? FileHandle.standardError.write(contentsOf: Data(record.utf8))
    }

    static func measure<T: Sendable>(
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
