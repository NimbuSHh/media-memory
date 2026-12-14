import AVFoundation
import Foundation
import ImageIO
@testable import MediaMemoryCore
import XCTest

/// Labels are separate from media paths. A known target is not the only possible match.
struct RetrievalTasks: Decodable {
    struct Task: Decodable {
        let query: String
        let source: Int?
        let segment: Int?
        let windowMS: [Int]?
    }
    let durationsMS: [Int]
    let tasks: [Task]

    static func load() throws -> Self {
        guard let path = ProcessInfo.processInfo.environment["MEDIA_MEMORY_TASK_CASES"] else {
            throw XCTSkip("需显式指定事先标注的检索任务")
        }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    func check(_ durations: [Int]) throws {
        guard !tasks.isEmpty, !durationsMS.isEmpty, durations.starts(with: durationsMS),
              tasks.allSatisfy({ task in
                  guard !task.query.isEmpty else { return false }
                  guard let id = task.source else { return task.segment == nil && task.windowMS == nil }
                  guard id > 0, id <= durationsMS.count, let segment = task.segment, segment >= 0 else { return false }
                  guard let window = task.windowMS else { return true }
                  return window.count == 2 && 0 <= window[0] && window[0] <= window[1] && window[1] < durationsMS[id-1]
              }) else { throw CocoaError(.fileReadCorruptFile) }
    }
    /// File rank, playable segment and literal access are different user outcomes.
    func evaluate(_ search: SearchService, sources: [String: Int], phase: String) async throws {
        let start = ContinuousClock.now
        var top = 0, topThree = 0, literals = 0, located = 0, positive = 0, timed = 0
        for (i, task) in tasks.enumerated() {
            let literal = try await search.literalSearch(task.query)
            let hits = try await search.search(task.query)
            guard hits.contains(where: { $0.semanticScore != nil }) else {
                throw XCTSkip("语义检索不可用，不能把字面降级当作混合检索")
            }
            guard let target = task.source else {
                print("task_negative query=\(i+1) literal=\(literal.count) hybrid=\(hits.count)")
                continue
            }
            positive += 1
            let rank = hits.firstIndex { sources[$0.asset.id] == target }.map { $0+1 }
            let literalRank = literal.firstIndex { sources[$0.asset.id] == target }.map { $0+1 }
            if rank == 1 { top += 1 }
            if let rank, rank <= 3 { topThree += 1 }
            if literalRank != nil { literals += 1 }
            var covers = false
            if let window = task.windowMS {
                timed += 1
                if rank == 1, let first = hits.first, first.segment.ordinal == task.segment,
                   first.playbackStartMS <= window[1], first.playbackEndMS > window[0] {
                    located += 1
                    covers = true
                }
            }
            print("task query=\(i+1) rank=\(rank ?? 0) literal=\(literalRank ?? 0) covers=\(covers)")
        }
        print("task phase=\(phase) positives=\(positive) hit1=\(top) hit3=\(topThree) literal=\(literals) located=\(located)/\(timed) elapsed=\(start.duration(to: .now))")
    }

}

/// Deliberately incomplete cost probe. No scan, fingerprint, transcript, index commit or captions.
/// Rank by the first available frame. Only localize a time query inside its actual top result.
final class VisualRoutingTests: XCTestCase, @unchecked Sendable {
    private func imageVector(_ generator: AVAssetImageGenerator, at ms: Int, jpeg: URL,
                             runtime: LocalModelRuntime) async throws -> StoredEmbedding {
        let time = CMTime(value: Int64(ms), timescale: 1000)
        let (image, actual) = try await generator.image(at: time)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            jpeg as CFURL, "public.jpeg" as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        let vector = try await runtime.embed(
            text: "", imageURLs: [jpeg], instruction: "Represent this image for semantic retrieval."
        )
        return StoredEmbedding(segmentID: String(Int((actual.seconds * 1000).rounded())), values: vector.values)
    }

    func testRoutingOnLocalOriginals() async throws {
        let labels = try RetrievalTasks.load()
        let env = ProcessInfo.processInfo.environment
        guard let manifest = env["MEDIA_MEMORY_DESCRIPTION_FIXTURES"] else { throw XCTSkip("需显式指定原片") }
        let paths = try String(contentsOfFile: manifest, encoding: .utf8).split(separator: "\n").map(String.init)
        let config = try ModelConfiguration.load(from: ApplicationPaths.modelConfigurationURL())
        if config.embedding.transport.requiresEndpoint {
            let host = try XCTUnwrap(config.embedding.endpointURL?.host)
            guard ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) else { throw XCTSkip("仅允许本机推理") }
        }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let jpeg = root.appending(path: "frame.jpg")
        let credentials = try ModelCredentialStore.loadStoredModelCredentials()
        let start = ContinuousClock.now
        let runtime = try LocalModelRuntime(configuration: config, credentials: credentials, workRoot: root)
        func generator(_ index: Int) -> AVAssetImageGenerator {
            let source = AVURLAsset(url: URL(fileURLWithPath: paths[index]))
            let result = AVAssetImageGenerator(asset: source)
            result.appliesPreferredTrackTransform = true
            result.maximumSize = CGSize(width: 512, height: 512)
            return result
        }
        do {
            var records = [StoredEmbedding]()
            var durations = [Int]()
            for i in paths.indices {
                let sample = generator(i)
                let seconds = try await sample.asset.load(.duration).seconds
                guard seconds.isFinite, seconds > 0, seconds < 1e9 else { throw CocoaError(.fileReadCorruptFile) }
                durations.append(Int((seconds * 1000).rounded()))
                let v = try await imageVector(sample, at: 0, jpeg: jpeg, runtime: runtime)
                records.append(.init(segmentID: String(i + 1), values: v.values))
            }
            try labels.check(durations)
            let index = SemanticVectorIndex(records: records)
            XCTAssertEqual(index.segmentIDs.count, paths.count)
            print("route_build n=\(records.count) elapsed=\(start.duration(to: .now))")
            var targets = [Int: [(Int, [Float])]]()
            for (i, task) in labels.tasks.enumerated() {
                let vector = try await runtime.embedQuery(
                    text: task.query, instruction: "Represent this text query for retrieving a matching video moment."
                )
                let hits = index.ranked(query: vector.values)
                let top = try XCTUnwrap(hits.first)
                let rank = hits.firstIndex { $0.segmentID == task.source.map(String.init) }
                print("route query=\(i+1) top=\(top.segmentID) rank=\(rank.map { $0+1 } ?? 0) score=\(top.score)")
                if task.windowMS != nil, let source = Int(top.segmentID) {
                    targets[source-1, default: []].append((i, vector.values))
                }
            }
            print("route_search_total elapsed=\(start.duration(to: .now))")
            for i in targets.keys.sorted() {
                let item = ContinuousClock.now
                let sample = generator(i)
                sample.requestedTimeToleranceBefore = .zero
                sample.requestedTimeToleranceAfter = .zero
                let end = max(0, durations[i] - 180)
                let times = Array(stride(from: 0, to: end, by: max(2000, (end + 62) / 63))) + [end]
                var frames = [StoredEmbedding]()
                for time in times {
                    frames.append(try await imageVector(sample, at: time, jpeg: jpeg, runtime: runtime))
                }
                let local = SemanticVectorIndex(records: frames)
                for (query, values) in targets[i, default: []] {
                    let top = local.ranked(query: values, limit: 3).map(\.segmentID)
                    print("localize query=\(query+1) source=\(i+1) time_ms=\(top)")
                }
                print("localize n=\(frames.count) elapsed=\(item.duration(to: .now))")
            }
        } catch {
            await runtime.stopDirectModels()
            throw error
        }
        await runtime.stopDirectModels()
    }
}
