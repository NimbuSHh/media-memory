import CryptoKit
import Foundation
@testable import MediaMemoryCore
import XCTest

/// Explicit opt-in. Only read the selected originals and local configuration. Never open the live library.
final class DescriptionPipelineTests: XCTestCase, @unchecked Sendable {
    private struct Snapshot {
        var rows: [String: [String]] = [:]
        var descriptions: [String: SegmentDescription] = [:]
        var hits: [String] = []
        var reused = 0
        var proofs = 0
        var requestHashes: [String: String] = [:]
    }

    // Fresh imports assign different database IDs. Match the source fingerprint
    // and segment ordinal, including the association of each JPEG and evidence row.
    private func snapshot(_ url: URL, search: SearchService, firstImport: Bool) async throws -> Snapshot {
        var result = Snapshot()
        let db = try SQLiteConnection(url: url, readOnly: true)
        let source = "FROM segment s JOIN media_asset a ON a.id=s.asset_id"
        for (key, fields) in [
            "segment": "s.start_ms,s.end_ms,s.is_active",
            "segment_frame": "t.ordinal,t.time_ms,t.perceptual_hash",
            "segment_embedding": "t.dimension,hex(t.vector),t.model_id,t.input_version",
            "transcript_segment": "t.text,t.language,t.start_ms,t.end_ms,t.timing_source",
            "ocr_observation": "t.text,t.confidence,t.box_x,t.box_y,t.box_width,t.box_height,t.start_ms,t.end_ms",
            "evidence_fts": "t.evidence_type,t.text"
        ] {
            let join = key == "segment" ? "" : "JOIN \(key) t ON t.segment_id=s.id"
            let query = try db.prepare("SELECT json_array(a.fingerprint,s.ordinal,\(fields)) \(source) \(join) ORDER BY 1")
            result.rows[key] = []
            while try query.step() { result.rows[key]?.append(try XCTUnwrap(query.text(at: 0))) }
        }
        let boundaries = try db.prepare("""
            SELECT json_array(a.fingerprint,b.time_ms,b.kind,b.score,b.details_json)
            FROM timeline_boundary_observation b JOIN media_asset a ON a.id=b.asset_id ORDER BY 1
            """)
        result.rows["boundary"] = []
        while try boundaries.step() { result.rows["boundary"]?.append(try XCTUnwrap(boundaries.text(at: 0))) }
        let frames = try db.prepare("""
            SELECT f.relative_path \(source) JOIN segment_frame f ON f.segment_id=s.id
            ORDER BY a.fingerprint,s.ordinal,f.ordinal
            """)
        while try frames.step() {
            let file = url.deletingLastPathComponent().appending(path: "Work").appending(path: try XCTUnwrap(frames.text(at: 0)))
            let hash = try SHA256.hash(data: Data(contentsOf: file))
            result.rows["jpeg", default: []].append(Data(hash).base64EncodedString())
        }
        let query = try db.prepare("""
            SELECT a.fingerprint || '/' || s.ordinal, d.description_json, json_extract(r.parameters_json,'$.reused_from'),
                   json_extract(r.parameters_json,'$.description_proof'),
                   json_extract(r.parameters_json,'$.request_sha256')
            \(source) JOIN segment_description d ON d.segment_id=s.id JOIN derivation_run r ON r.id=d.derivation_run_id
            """)
        while try query.step() {
            let json = try XCTUnwrap(query.text(at: 1))
            let key = try XCTUnwrap(query.text(at: 0))
            result.requestHashes[key] = query.text(at: 4)
            result.descriptions[key] =
                try JSONDecoder().decode(SegmentDescription.self, from: Data(json.utf8))
            if query.text(at: 2) != nil { result.reused += 1 }
            if query.text(at: 3) != nil { result.proofs += 1 }
        }
        XCTAssertEqual(result.rows["segment"]?.count, result.descriptions.count)
        let start = ContinuousClock.now
        var terms = ["人物", "画面", "白色", "背景", "文字", "手", "室内", "天空"]
        if firstImport {
            terms += ["黑色", "建筑", "镜头", "车辆", "树木", "人群", "灯光", "行走",
                      "穿着白色衣服", "有人说话", "室外的场景", "街道上行驶的汽车"]
        }
        for term in terms {
            let literal = try await search.literalSearch(term)
            let hybrid = try await search.search(term)
            XCTAssertTrue(hybrid.contains { $0.semanticScore != nil })
            for rows in [literal, hybrid] {
                let matches = rows.map { hit in
                    let evidence = hit.evidence.map { [$0.kind.rawValue, $0.text, String($0.startMS), String($0.endMS)] }
                    let fields = [hit.asset.fingerprint, String(hit.segment.ordinal), String(hit.playbackStartMS),
                                  String(hit.playbackEndMS), String(hit.combinedScore), String(hit.matchedSegmentCount)]
                    return [fields] + evidence
                }
                result.hits.append(try Self.digest(matches))
            }
        }
        print("queries count=\(result.hits.count) elapsed=\(start.duration(to: .now))")
        return result
    }

    private static func digest<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try Data(SHA256.hash(data: encoder.encode(value))).base64EncodedString()
    }

    private func checkFirstImport(_ result: Snapshot, output: String) throws {
        var summary = try result.rows.mapValues { try Self.digest($0) }
        summary["description"] = try Self.digest(result.descriptions)
        for (i, hit) in result.hits.enumerated() {
            summary["\(i.isMultiple(of: 2) ? "literal" : "hybrid")-\(i / 2)"] = hit
        }
        // Input changes diagnose drift but are allowed when evaluating another model.
        if result.requestHashes.count == result.descriptions.count {
            print("complete_request_set_sha256=\(try Self.digest(result.requestHashes))")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(summary).write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
        if let path = ProcessInfo.processInfo.environment["MEDIA_MEMORY_FIRST_IMPORT_REFERENCE"] {
            let expected = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            let keys = Set(expected.keys).union(summary.keys)
            XCTAssertEqual(keys.filter { expected[$0] != summary[$0] }.sorted(), [], "首次建库结果不一致")
        }
    }

    // This is an isolated replay. The normal scheduler must not forget pending descriptions.
    private func replayTasks(
        _ labels: RetrievalTasks, mode: String, files: [String], start: ContinuousClock.Instant,
        database: MediaDatabase, cache: LocalSourceCache, segmenter: ContentSegmenter,
        indexer: SegmentIndexer, queue: DescriptionQueue, search: SearchService
    ) async throws {
        let records = try await database.mediaAssets()
        let byPath = Dictionary(grouping: records, by: \.standardizedPath)
        let assets = try files.map { path in
            try XCTUnwrap(byPath[URL(fileURLWithPath: path).standardizedFileURL.path]?.first)
        }
        guard assets.count == records.count, Set(assets.map(\.id)).count == records.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try labels.check(assets.map { Int($0.durationMS) })
        let sources = Dictionary(uniqueKeysWithValues: assets.enumerated().map { ($0.element.id, $0.offset+1) })
        // Prime the same exclusive cache used by both queue claimers. This chooses the
        // next source without cancelling a pending description or changing job state.
        for asset in assets {
            try await cache.withMedia(for: asset) { _ in }
            _ = try await segmenter.runPreparedQueue()
            _ = try await indexer.runPreparedQueue()
            try await cache.remove(assetID: asset.id)
        }
        let elapsed = start.duration(to: .now)
        let indexed = try await database.indexingProgress()
        let pending = try await database.describeProgress()
        XCTAssertEqual(indexed.succeeded, indexed.total)
        XCTAssertGreaterThanOrEqual(indexed.succeeded, assets.count)
        XCTAssertEqual(pending.pending, indexed.succeeded)
        XCTAssertEqual(pending.succeeded, 0)
        print("task_ready elapsed=\(elapsed) pending=\(pending.pending)")
        try await labels.evaluate(search, sources: sources, phase: "pending")
        if mode == "complete" {
            let begin = ContinuousClock.now
            // Drain each source once, including every segment of a long recording.
            for asset in assets {
                try await cache.withMedia(for: asset) { _ in }
                _ = try await queue.runPreparedQueue()
                try await cache.remove(assetID: asset.id)
            }
            let done = try await database.describeProgress()
            XCTAssertEqual(done.succeeded, indexed.succeeded)
            XCTAssertEqual(done.pending, 0)
            print("task_complete extra=\(begin.duration(to: .now)) done=\(done.succeeded)")
            try await labels.evaluate(search, sources: sources, phase: "complete")
        }
    }

    func testRealDescriptionReplay() async throws {
        guard let manifest = ProcessInfo.processInfo.environment["MEDIA_MEMORY_DESCRIPTION_FIXTURES"] else {
            throw XCTSkip("需显式指定真实素材路径清单")
        }
        let files = try String(contentsOfFile: manifest, encoding: .utf8).split(separator: "\n")
        XCTAssertFalse(files.isEmpty)
        let config = try ModelConfiguration.load(from: ApplicationPaths.modelConfigurationURL())
        for model in [config.asr, config.aligner, config.embedding, config.description]
        where model.transport.requiresEndpoint {
            guard let host = model.endpointURL?.host, ["127.0.0.1","localhost","::1","[::1]"].contains(host)
            else { throw XCTSkip("仅允许本机推理") }
        }
        let report = ProcessInfo.processInfo.environment["MEDIA_MEMORY_FIRST_IMPORT_REPORT"]
        if report == nil, ProcessInfo.processInfo.environment["MEDIA_MEMORY_FIRST_IMPORT_REFERENCE"] != nil {
            throw XCTSkip("比较空库结果时必须指定独立报告路径")
        }
        let mode = ProcessInfo.processInfo.environment["MEDIA_MEMORY_TASK_MODE"]
        if let mode {
            guard ["pending", "complete"].contains(mode), report == nil,
                  ProcessInfo.processInfo.environment["MEDIA_MEMORY_EXPECT_DESCRIPTION_REUSE"] != "1" else {
                throw XCTSkip("任务评测需单独运行，选择 pending 或 complete")
            }
        }
        let tasks = try mode.map { _ in try RetrievalTasks.load() }
        let requireReuse = report == nil && ProcessInfo.processInfo.environment["MEDIA_MEMORY_EXPECT_DESCRIPTION_REUSE"] == "1"
        if requireReuse {
            _ = try XCTUnwrap(DescriptionProof.local(config), "本机模型部署无法验证")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let url = folder.appending(path: "replay.sqlite")
        let work = folder.appending(path: "Work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try MediaDatabase(url: url)
        let cache = LocalSourceCache(workRoot: work, availableCapacity: { url in
            let attributes = try FileManager.default.attributesOfFileSystem(forPath: url.path)
            return (attributes[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        })
        let runtime = try LocalModelRuntime(configuration: config,
            credentials: ModelCredentialStore.loadStoredModelCredentials(), workRoot: work)
        let segmenter = ContentSegmenter(database: database, sourceCache: cache)
        let indexer = SegmentIndexer(database: database, configuration: config, runtime: runtime,
                                     sourceCache: cache, workRoot: work)
        let service = DescriptionService(database: database, configuration: config, runtime: runtime,
                                         sourceCache: cache, workRoot: work)
        let descriptions = DescriptionQueue(database: database, descriptionService: service, sourceCache: cache)
        var assets: [String] = []
        var first: Snapshot?
        do {
            for pass in report == nil ? ["scan", "reindex", "force"] : ["scan"] {
                let start = ContinuousClock.now
                if pass == "scan" {
                    for file in files {
                        let source = URL(fileURLWithPath: String(file))
                        let scan = try await MediaScanner().scanFile(fileURL: source)
                        let root = try await database.addLibraryRoot(path: source.path, bookmark: Data([1]), kind: .file)
                        try await database.applyScan(rootID: root.id, result: scan)
                    }
                } else {
                    for id in assets {
                        try await database.requeueAssetIndexJobs(assetID: id)
                        if pass == "force" {
                            for segment in try await database.segments(assetID: id) {
                                try await database.requeueDescription(segmentID: segment.id)
                            }
                        }
                    }
                }
                _ = try await segmenter.prepareQueue()
                _ = try await indexer.prepareQueue()
                _ = try await descriptions.prepareQueue()
                if let tasks, let mode {
                    try await replayTasks(
                        tasks, mode: mode, files: files.map(String.init), start: start,
                        database: database, cache: cache, segmenter: segmenter, indexer: indexer,
                        queue: descriptions, search: SearchService(database: database, configuration: config, runtime: runtime)
                    )
                    break
                }
                if report != nil { print("scan_and_prepare elapsed=\(start.duration(to: .now))") }
                var seen = Set<String>()
                while let id = try await database.activeProcessingAssetID() {
                    guard seen.insert(id).inserted else { throw CocoaError(.fileReadCorruptFile) }
                    if pass == "scan" { assets.append(id) }
                    let item = ContinuousClock.now
                    _ = try await segmenter.runPreparedQueue()
                    let (stream, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            defer { wake.finish() }
                            _ = try await indexer.runPreparedQueue { event in
                                if event.stage == "complete" { wake.yield(()) }
                            }
                        }
                        group.addTask {
                            for await _ in stream { _ = try await descriptions.runPreparedQueue() }
                        }
                        try await group.waitForAll()
                    }
                    _ = try await descriptions.runPreparedQueue()
                    _ = try await cache.removeIfUnused(assetID: id) {
                        try await !database.hasActiveProcessingWork(assetID: id, requiresEvidence: true, requiresDescriptions: true)
                    }
                    let cached = await cache.cachedAssetID()
                    XCTAssertNil(cached)
                    print("sample=\(seen.count) pass=\(pass) elapsed=\(item.duration(to: .now))")
                }
                let elapsed = start.duration(to: .now)
                XCTAssertEqual(seen.count, files.count)
                let segmented = try await database.segmentationProgress()
                let indexed = try await database.indexingProgress()
                let described = try await database.describeProgress()
                XCTAssertEqual(segmented.succeeded, files.count)
                XCTAssertEqual(indexed.succeeded, indexed.total)
                XCTAssertEqual(described.succeeded, indexed.total)
                XCTAssertGreaterThanOrEqual(indexed.total, files.count)
                let result = try await snapshot(
                    url, search: SearchService(database: database, configuration: config, runtime: runtime),
                    firstImport: report != nil
                )
                if let report { try checkFirstImport(result, output: report) }
                print("pass=\(pass) elapsed=\(elapsed) segments=\(result.descriptions.count) reused=\(result.reused) rows=\(result.rows.mapValues(\.count))")
                if requireReuse { XCTAssertEqual(result.proofs, result.descriptions.count) }
                if let first {
                    let changed = result.rows.keys.filter { first.rows[$0] != result.rows[$0] }.sorted()
                    let different = result.descriptions.filter { first.descriptions[$0.key] != $0.value }.count
                    let queries = zip(first.hits, result.hits).filter { $0 != $1 }.count
                    print("pass=\(pass) changes=\(changed) different_descriptions=\(different) different_searches=\(queries)")
                    if pass == "reindex", requireReuse { XCTAssertEqual(result.reused, first.descriptions.count) }
                    if (pass == "reindex" && requireReuse) || result.reused == first.descriptions.count {
                        XCTAssertTrue(changed.isEmpty)
                        XCTAssertEqual(different, 0)
                        XCTAssertEqual(queries, 0)
                    }
                } else { first = result }
                if pass != "reindex" { XCTAssertEqual(result.reused, 0) }
            }
        } catch {
            await runtime.stopDirectModels()
            throw error
        }
        await runtime.stopDirectModels()
    }
}
