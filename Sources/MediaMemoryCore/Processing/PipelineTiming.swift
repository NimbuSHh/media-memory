import Dispatch
import Foundation

/// Opt-in wall-clock measurements. One stderr record per attempted operation;
/// media contents, paths, prompts and credentials never enter the trace.
enum PipelineTiming {
    static let enabled = ProcessInfo.processInfo.environment["MEDIA_MEMORY_PIPELINE_TIMINGS"] == "1"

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
