import Foundation
@testable import MediaMemoryCore
import XCTest

final class ConcurrencyTests: XCTestCase {
    func testBackgroundCullingTimeoutStartsAfterSharedModelBecomesFree() async throws {
        try await CullingAutoAnalyzer.gate.acquire()
        let queued = Task {
            try await CullingAutoAnalyzer.withBackgroundGate("选片", stage: "test", timeout: .milliseconds(100)) { 42 }
        }
        try await Task.sleep(for: .milliseconds(200))
        await CullingAutoAnalyzer.gate.release()
        let value = try await queued.value
        XCTAssertEqual(value, 42)

        do {
            try await CullingAutoAnalyzer.withBackgroundGate("选片", stage: "test", timeout: .milliseconds(50)) {
                try await Task.sleep(for: .seconds(5))
            }
            XCTFail("Active analysis must still time out")
        } catch is AsyncTimeoutError {}
        try await AsyncTimeout.run(for: .seconds(2), operationName: "等待释放") {
            try await CullingAutoAnalyzer.gate.withPermit { }
        }
    }

    func testAsyncTimeoutReturnsAndCancelsSlowOperation() async throws {
        let started = ContinuousClock.now
        do {
            _ = try await AsyncTimeout.run(for: .milliseconds(80), operationName: "测试操作") {
                try await Task.sleep(for: .seconds(30))
                return 1
            }
            XCTFail("Slow operation unexpectedly completed")
        } catch let error as AsyncTimeoutError {
            XCTAssertEqual(error.operationName, "测试操作")
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
    }

    func testAsyncTimeoutDoesNotWaitForNonCooperativeOperation() async throws {
        let started = ContinuousClock.now
        do {
            _ = try await AsyncTimeout.run(for: .milliseconds(50), operationName: "非协作操作") {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) {
                        continuation.resume(returning: 1)
                    }
                }
            }
            XCTFail("Non-cooperative operation unexpectedly completed")
        } catch let error as AsyncTimeoutError {
            XCTAssertEqual(error.operationName, "非协作操作")
        }
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(300))
    }

    func testCancelledGateWaiterReturnsWithoutWaitingForCurrentOwner() async throws {
        let gate = AsyncOperationGate()
        try await gate.acquire()

        let waiter = Task {
            try await gate.acquire()
            await gate.release()
        }
        try await Task.sleep(for: .milliseconds(30))
        let started = ContinuousClock.now
        waiter.cancel()

        do {
            try await waiter.value
            XCTFail("Cancelled waiter unexpectedly acquired the gate")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))

        await gate.release()
        try await gate.acquire()
        await gate.release()
    }

    func testGateGrowthAdmitsWaiterAndShrinkWaitsForExistingOwners() async throws {
        let gate = AsyncOperationGate()
        try await gate.acquire()
        let second = Task { try await gate.acquire() }
        await gate.setCapacity(2)
        try await second.value
        await gate.setCapacity(1)
        let events = GateEventRecorder()
        let last = Task {
            try await gate.acquire()
            await events.append("last")
            await gate.release()
        }
        await gate.release()
        try await Task.sleep(for: .milliseconds(20))
        let early = await events.values
        XCTAssertTrue(early.isEmpty)
        await gate.release()
        try await last.value
        let final = await events.values
        XCTAssertEqual(final, ["last"])
    }

    func testTwoSlotsPreserveCapacityWhenQueuedRequestIsCancelled() async throws {
        let gate = AsyncOperationGate(capacity: 2)
        try await gate.acquire()
        try await gate.acquire()
        let waiter = Task { try await gate.acquire() }
        try await Task.sleep(for: .milliseconds(25))
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("A third request exceeded the limit")
        } catch is CancellationError {}
        await gate.release()
        try await gate.acquire()
        await gate.release()
        await gate.release()
    }

    func testForegroundGateWaiterRunsBeforeQueuedBackgroundWaiter() async throws {
        let gate = AsyncOperationGate()
        let events = GateEventRecorder()
        try await gate.acquire()

        let background = Task {
            try await gate.acquire(priority: .background)
            await events.append("background")
            await gate.release()
        }
        try await Task.sleep(for: .milliseconds(30))
        let foreground = Task {
            try await gate.acquire(priority: .foreground)
            await events.append("foreground")
            await gate.release()
        }
        try await Task.sleep(for: .milliseconds(30))

        await gate.release()
        try await foreground.value
        try await background.value
        let values = await events.values
        XCTAssertEqual(values, ["foreground", "background"])
    }

    func testCancelledForegroundWaiterDoesNotBlockBackgroundWaiter() async throws {
        let gate = AsyncOperationGate()
        try await gate.acquire()

        let background = Task {
            try await gate.acquire(priority: .background)
            await gate.release()
        }
        try await Task.sleep(for: .milliseconds(30))
        let foreground = Task {
            try await gate.acquire(priority: .foreground)
            await gate.release()
        }
        try await Task.sleep(for: .milliseconds(30))
        foreground.cancel()
        do {
            try await foreground.value
            XCTFail("Cancelled foreground waiter unexpectedly acquired the gate")
        } catch is CancellationError {
            // Expected.
        }

        await gate.release()
        try await background.value
    }

    func testWorkerTimesOutAndTerminatesAStuckProcess() async throws {
        let fixture = try HangingWorkerFixture()
        let worker = try MLXWorker(
            configuration: fixture.configuration,
            workRoot: fixture.root,
            operationTimeout: .milliseconds(120)
        )
        let started = ContinuousClock.now

        do {
            try await worker.ping()
            XCTFail("Hanging worker unexpectedly replied")
        } catch let error as MLXWorkerError {
            guard case .timedOut = error else {
                return XCTFail("Expected timedOut, got \(error)")
            }
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
    }

    func testCancellingWorkerRequestReturnsPromptly() async throws {
        let fixture = try HangingWorkerFixture()
        let worker = try MLXWorker(
            configuration: fixture.configuration,
            workRoot: fixture.root,
            operationTimeout: .seconds(30)
        )
        let request = Task { try await worker.ping() }
        try await Task.sleep(for: .milliseconds(80))
        let started = ContinuousClock.now
        request.cancel()

        do {
            try await request.value
            XCTFail("Cancelled worker unexpectedly replied")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
    }

    func testWorkerReassemblesLargeSplitResponseInOrder() async throws {
        let fixture = try ChunkedWorkerFixture()
        let worker = try MLXWorker(
            configuration: fixture.configuration,
            workRoot: fixture.root,
            operationTimeout: .seconds(5)
        )

        try await worker.ping()
        await worker.stop()
    }

    func testPauseNeverStartsOrInterruptsAQueryWorkerAndRetainsWarmSearch() async throws {
        let fixture = try ReusableEmbeddingWorkerFixture()
        let config = ModelConfiguration(
            schemaVersion: 1, omlx: .init(baseURL: URL(string: "http://127.0.0.1:8000/v1")!,
                                        asrModelID: "asr", descriptionModelID: "vlm"),
            worker: fixture.configuration
        )
        let runtime = try ModelRuntime(configuration: config, apiKey: "", workRoot: fixture.root)
        await runtime.trimPausedModels()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.operations.path))
        let query = Task { try await runtime.embedQuery(text: "query", instruction: "search") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !FileManager.default.fileExists(atPath: fixture.operations.path) {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(5))
        }
        await runtime.trimPausedModels()
        await runtime.handlePressure(critical: true)
        let value = try await query.value
        XCTAssertEqual(value.values, [1, 0])
        await runtime.trimPausedModels()
        _ = try await runtime.embedQuery(text: "again", instruction: "search")
        XCTAssertEqual(try fixture.processStartCount(), 1)
        let operations = try String(contentsOf: fixture.operations, encoding: .utf8)
        XCTAssertEqual(operations.split(separator: "\n"), ["embed", "idle", "embed"])
        await runtime.handlePressure(critical: true, now: .now.advanced(by: .seconds(31)))
        await runtime.handlePressure(critical: false, normal: true)
        let restarted = try await runtime.embedQuery(text: "after eviction", instruction: "search")
        XCTAssertEqual(restarted.values, [1, 0])
        XCTAssertEqual(try fixture.processStartCount(), 2)
        await runtime.stopDirectModels()
        await runtime.trimPausedModels()
        XCTAssertEqual(try fixture.processStartCount(), 2)
    }

    func testSharedPermitIsReturnedOnFailureAndHonorsExplicitConcurrency() async throws {
        if ProcessInfo.processInfo.environment["MEDIA_MEMORY_SHARED_MODEL_GATE"] == nil {
            let local = URL(string: "http://127.0.0.1:8000/chat")
            XCTAssertTrue(PipelineOptions.sharesCullingGate(endpoint: local, width: 1))
            XCTAssertFalse(PipelineOptions.sharesCullingGate(endpoint: local, width: 2))
            XCTAssertFalse(PipelineOptions.sharesCullingGate(endpoint: URL(string: "https://example.org"), width: 1))
        }
        let gate = AsyncOperationGate()
        do {
            try await gate.withPermit { throw CancellationError() }
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        let idle = await gate.acquireIfIdle()
        XCTAssertTrue(idle)
        if idle { await gate.release() }
    }

    func testCancellingQueryRequestPreservesWorkerUntilExplicitStop() async throws {
        let fixture = try ReusableEmbeddingWorkerFixture()
        let worker = try MLXWorker(
            configuration: fixture.configuration,
            workRoot: fixture.root,
            operationTimeout: .seconds(5)
        )
        let request = Task {
            try await worker.embed(
                text: "cancel me",
                imageURLs: [],
                instruction: "query",
                cancellationBehavior: .preserveProcess
            )
        }
        try await Task.sleep(for: .milliseconds(50))
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("Cancelled query unexpectedly returned a vector")
        } catch is CancellationError {
            // The atomic request drained, then the cancelled result was discarded.
        }

        let reused = try await worker.embed(
            text: "background",
            imageURLs: [],
            instruction: "index"
        )
        XCTAssertEqual(reused.values, [1, 0])
        XCTAssertEqual(try fixture.processStartCount(), 1)

        await worker.stop()
        _ = try await worker.embed(text: "restart", imageURLs: [], instruction: "index")
        XCTAssertEqual(try fixture.processStartCount(), 2)
        await worker.stop()
    }
}

private actor GateEventRecorder {
    private(set) var values: [String] = []

    func append(_ value: String) {
        values.append(value)
    }
}

private final class HangingWorkerFixture: @unchecked Sendable {
    let root: URL
    let configuration: ModelConfiguration.Worker

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "media-memory-hanging-worker-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let models = root.appending(path: "models", directoryHint: .isDirectory)
        let executable = root.appending(path: "hang.sh")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexec /bin/sleep 30\n".utf8).write(to: executable, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executable.path
        )
        configuration = ModelConfiguration.Worker(
            forcedAlignerModelID: "unused-aligner",
            embeddingModelID: "unused-embedding",
            pythonLauncherPath: executable.path,
            modelRootPath: models.path
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }
}

private final class ChunkedWorkerFixture: @unchecked Sendable {
    let root: URL
    let configuration: ModelConfiguration.Worker

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "media-memory-chunked-worker-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let models = root.appending(path: "models", directoryHint: .isDirectory)
        let executable = root.appending(path: "chunked.py")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        let script = """
        #!/usr/bin/python3
        import json
        import sys

        for _ in sys.stdin:
            payload = json.dumps({"ok": True, "result": {"status": "ready", "padding": "x" * 200000}})
            for index in range(0, len(payload), 137):
                sys.stdout.write(payload[index:index + 137])
                sys.stdout.flush()
            sys.stdout.write("\\n")
            sys.stdout.flush()
        """
        try Data(script.utf8).write(to: executable, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executable.path
        )
        configuration = ModelConfiguration.Worker(
            forcedAlignerModelID: "unused-aligner",
            embeddingModelID: "unused-embedding",
            pythonLauncherPath: executable.path,
            modelRootPath: models.path
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }
}

final class ReusableEmbeddingWorkerFixture: @unchecked Sendable {
    let root: URL
    let configuration: ModelConfiguration.Worker
    private let startsURL: URL
    var operations: URL { root.appending(path: "operations.txt") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "media-memory-reusable-worker-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let models = root.appending(path: "models", directoryHint: .isDirectory)
        let aligner = models.appending(path: "unused-aligner", directoryHint: .isDirectory)
        let embedding = models.appending(path: "unused-embedding", directoryHint: .isDirectory)
        let executable = root.appending(path: "reusable.py")
        startsURL = root.appending(path: "process-starts.txt")
        try FileManager.default.createDirectory(at: aligner, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: embedding, withIntermediateDirectories: true)
        let script = """
        #!/usr/bin/python3
        import json
        import os
        import sys
        import time

        starts = os.path.join(os.environ["MEDIA_MEMORY_WORK_ROOT"], "process-starts.txt")
        with open(starts, "a", encoding="utf-8") as handle:
            handle.write("start\\n")
        for line in sys.stdin:
            request = json.loads(line)
            with open(os.path.join(os.environ["MEDIA_MEMORY_WORK_ROOT"], "operations.txt"), "a") as handle:
                handle.write(request["operation"] + "\\n")
            if request.get("operation") == "embed":
                time.sleep(0.15)
                result = {"dimension": 2, "vector": [1.0, 0.0], "norm": 1.0}
            elif request.get("operation") in ("idle", "trim"):
                result = {"status": "trimmed"}
            else:
                result = {"status": "ready"}
            sys.stdout.write(json.dumps({"ok": True, "result": result}) + "\\n")
            sys.stdout.flush()
        """
        try Data(script.utf8).write(to: executable, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executable.path
        )
        configuration = ModelConfiguration.Worker(
            forcedAlignerModelID: "unused-aligner",
            embeddingModelID: "unused-embedding",
            pythonLauncherPath: executable.path,
            modelRootPath: models.path
        )
    }

    func processStartCount() throws -> Int {
        let text = try String(contentsOf: startsURL, encoding: .utf8)
        return text.split(whereSeparator: \.isNewline).count
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }
}
