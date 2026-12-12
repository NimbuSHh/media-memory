import Foundation
import ImageIO
@testable import MediaMemoryCore
import XCTest

/// 通过只读备份包含 WAL 中已提交的记录。迁移、删除和回滚只在临时副本内发生。
final class PipelineBenchmarkTests: XCTestCase, @unchecked Sendable {
    private func replayInputs() throws -> (source: URL, ids: [String]) {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["MEDIA_MEMORY_PERF_SOURCE"],
              let manifest = environment["MEDIA_MEMORY_PERF_IDS"] else {
            throw XCTSkip("需要显式提供只读基线库和样本标识清单")
        }
        let ids = try String(contentsOfFile: manifest, encoding: .utf8).split(separator: "\n").map(String.init)
        guard !ids.isEmpty, Set(ids).count == ids.count else { throw CocoaError(.fileReadCorruptFile) }
        return (URL(fileURLWithPath: path), ids)
    }

    // 测试进程的 ImportantUsage 容量可能为 0，按文件系统实际剩余空间计算。
    // 保留生产环境的 10 GiB 预留及单文件比例与绝对上限。
    private static func replayCache(workRoot: URL) -> LocalSourceCache {
        LocalSourceCache(workRoot: workRoot, availableCapacity: { url in
            let attributes = try FileManager.default.attributesOfFileSystem(forPath: url.path)
            return (attributes[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        })
    }

    /// 整批目标给复制与校验的绝对时间预算。超限后停止，避免继续占用网络。
    func testVerifiedSourceBudget() async throws {
        let (source, ids) = try replayInputs()
        let database = try MediaDatabase(readOnlyURL: source)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = Self.replayCache(workRoot: folder)
        let seconds = ProcessInfo.processInfo.environment["MEDIA_MEMORY_PERF_BUDGET_S"].flatMap(Double.init) ?? 35.96795221
        var transferred: Int64 = 0
        var elapsed: Double = 0
        var completed = 0
        for id in ids {
            let value = try await database.asset(id: id)
            let asset = try XCTUnwrap(value)
            let start = DispatchTime.now().uptimeNanoseconds
            _ = try await cache.localURL(for: asset)
            elapsed += Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            transferred += asset.fileSize
            completed += 1
            try await cache.remove(assetID: id)
            if elapsed > seconds { break }
        }
        print("performance source_count=\(completed) total=\(ids.count) bytes=\(transferred) source_s=\(elapsed) budget_s=\(seconds) exceeded=\(elapsed > seconds)")
    }

    private func prepareReplay(source: URL, ids: [String], folder: URL) throws -> MediaDatabase {
        let copy = folder.appending(path: "replay.sqlite")
        try SQLiteConnection(url: source, readOnly: true).backup(to: copy)
        let database = try MediaDatabase(url: copy)
        let db = try SQLiteConnection(url: copy)
        try db.execute("PRAGMA foreign_keys=ON")
        try db.inTransaction {
            try db.execute("CREATE TEMP TABLE replay_ids (id TEXT PRIMARY KEY)")
            for id in ids {
                let insert = try db.prepare("INSERT INTO replay_ids VALUES (?)")
                try insert.bind(.text(id), at: 1)
                _ = try insert.step()
            }
            let check = try db.prepare("""
                SELECT count(*) FROM media_asset WHERE id IN replay_ids
                  AND status = 'ready' AND invalidated_at IS NULL AND is_excluded = 0
                """)
            guard try check.step(), check.integer(at: 0) == Int64(ids.count) else { throw CocoaError(.fileReadCorruptFile) }
            // Only the private copy is writable. Never open source frames or the production work directory.
            try db.execute("""
                UPDATE media_asset SET is_excluded=1 WHERE id NOT IN replay_ids;
                DELETE FROM job;
                DELETE FROM segment WHERE asset_id IN replay_ids;
                DELETE FROM derivation_run WHERE asset_id IN replay_ids;
                """)
        }
        return database
    }

    func testIsolatedReplayQueue() async throws {
        let (source, ids) = try replayInputs()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try prepareReplay(source: source, ids: ids, folder: folder)
        let segmenter = ContentSegmenter(database: db, sourceCache: Self.replayCache(workRoot: folder))
        let progress = try await segmenter.prepareQueue()
        XCTAssertEqual(progress.pending, ids.count)
        let first = try await db.activeProcessingAssetID()
        XCTAssertEqual(first, ids.first)
        print("performance baseline_pending=\(progress.pending)")
    }

    /// 两个独立请求交错抵达同一台本机服务。只观察服务端是否从调度中获益。
    /// 不拼接不同素材，不改变生产并发度，不把模拟输出当作质量证据。
    func testIndependentDescriptionPair() async throws {
        guard let path = ProcessInfo.processInfo.environment["MEDIA_MEMORY_PERF_PAIR"],
              ProcessInfo.processInfo.environment["MEDIA_MEMORY_PERF_MODELS"] == "1" else {
            throw XCTSkip("需要本地对照帧和显式模型回放开关")
        }
        let configuration = try ModelConfigurationStore.load()
        guard let endpoint = configuration.description.endpointURL, let host = endpoint.host,
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) else {
            throw XCTSkip("描述对照只使用本机模型")
        }
        let credentials = try ModelCredentialStore.loadStoredModelCredentials(for: [.description])
        let folder = URL(fileURLWithPath: path)
        struct Pair: Decodable { let kind: MediaKind; let timesMS: [Int64]; let evidenceText: String }
        let pair = try JSONDecoder().decode(Pair.self, from: Data(contentsOf: folder.appending(path: "pair.json")))
        guard (1...8).contains(pair.timesMS.count), pair.kind == .video || pair.timesMS == [0] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        func pictures(_ prefix: String) -> [TimedImageInput] {
            pair.timesMS.enumerated().map { .init(timeMS: $0.element, url: folder.appending(path: "\(prefix)-\($0.offset).jpg")) }
        }
        func size(_ url: URL) throws -> [Int] {
            guard let image = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
                  let w = properties[kCGImagePropertyPixelWidth] as? Int,
                  let h = properties[kCGImagePropertyPixelHeight] as? Int,
                  min(w, h) > 0, max(w, h) <= 1_280 else { throw CocoaError(.fileReadCorruptFile) }
            return [w, h]
        }
        let first = pictures("a"), second = pictures("b")
        for (a, b) in zip(first, second) {
            guard try size(a.url) == size(b.url) else { throw CocoaError(.fileReadCorruptFile) }
        }
        let client = HTTPModelClient()
        @Sendable func submit(_ images: [TimedImageInput]) async throws -> VerifiedDescription {
            try await client.verifiedDescription(
                endpointURL: endpoint, apiKey: credentials.description, kind: pair.kind, images: images,
                evidenceText: pair.evidenceText, modelID: configuration.description.modelID, candidate: nil, verify: true
            )
        }
        var reference: [VerifiedDescription]?
        for iteration in 0..<5 {
            for parallel in [!iteration.isMultiple(of: 2), iteration.isMultiple(of: 2)] {
                let start = DispatchTime.now().uptimeNanoseconds
                let replies: [VerifiedDescription]
                if parallel {
                    async let a = submit(first)
                    async let b = submit(second)
                    replies = try await [a, b]
                } else {
                    replies = try await [submit(first), submit(second)]
                }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
                if let reference {
                    for (expected, actual) in zip(reference, replies) {
                        XCTAssertNotNil(actual.requestDigest)
                        XCTAssertEqual(expected.requestDigest, actual.requestDigest)
                        XCTAssertTrue(expected.value == actual.value, "独立请求的结果发生变化，停止放行")
                    }
                } else {
                    reference = replies
                }
                print("performance pair=\(iteration) parallel=\(parallel) wall_s=\(elapsed)")
            }
        }
    }

    func testIsolatedModelReplay() async throws {
        guard ProcessInfo.processInfo.environment["MEDIA_MEMORY_PERF_MODELS"] == "1" else {
            throw XCTSkip("需显式启用本机模型回放")
        }
        let (source, ids) = try replayInputs()
        let configuration = try ModelConfiguration.load(from: source.deletingLastPathComponent().appending(path: "models.json"))
        for endpoint in [configuration.asr, configuration.aligner, configuration.embedding, configuration.description]
        where endpoint.transport.requiresEndpoint {
            guard let host = endpoint.endpointURL?.host, ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
            else { throw XCTSkip("此基准只使用本机模型") }
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try prepareReplay(source: source, ids: ids, folder: folder)
        let work = folder.appending(path: "Work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let cache = Self.replayCache(workRoot: work)
        let runtime = try LocalModelRuntime(configuration: configuration,
            credentials: ModelCredentialStore.loadStoredModelCredentials(), workRoot: work)
        let segmenter = ContentSegmenter(database: database, sourceCache: cache)
        let indexer = SegmentIndexer(database: database, configuration: configuration, runtime: runtime,
                                     sourceCache: cache, workRoot: work)
        let service = DescriptionService(database: database, configuration: configuration, runtime: runtime,
                                         sourceCache: cache, workRoot: work)
        let descriptions = DescriptionQueue(database: database, descriptionService: service, sourceCache: cache)
        do {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = try await segmenter.prepareQueue()
            _ = try await indexer.prepareQueue()
            _ = try await descriptions.prepareQueue()
            var seen = Set<String>()
            var complete = 0
            while let id = try await database.activeProcessingAssetID() {
                guard ids.contains(id), seen.insert(id).inserted else { throw CocoaError(.fileReadCorruptFile) }
                let itemStart = DispatchTime.now().uptimeNanoseconds
                _ = try await segmenter.runPreparedQueue()
                // One bounded notification stream per source, mirroring the app's successor wake-ups.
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
                let removed = try await cache.removeIfUnused(assetID: id) {
                    try await !database.hasActiveProcessingWork(assetID: id, requiresEvidence: true, requiresDescriptions: true)
                }
                if !removed, await cache.cachedAssetID() != nil { throw CocoaError(.fileReadCorruptFile) }
                let segments = try await database.segments(assetID: id)
                let values = try await service.latestDescriptions(assetID: id)
                let success = !segments.isEmpty && segments.allSatisfy { values[$0.id] != nil }
                if success { complete += 1 }
                let seconds = Double(DispatchTime.now().uptimeNanoseconds - itemStart) / 1e9
                print("performance sample=\((ids.firstIndex(of: id) ?? -1) + 1) success=\(success) item_s=\(seconds)")
            }
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            print("performance processed=\(seen.count) complete=\(complete) total=\(ids.count) wall_s=\(seconds)")
            XCTAssertEqual(seen.count, ids.count)
            XCTAssertEqual(complete, ids.count, "失败样本必须单独复核")
        } catch {
            await runtime.stopDirectModels()
            throw error
        }
        await runtime.stopDirectModels()
    }

    func testIsolatedLibraryReplay() async throws {
        guard let path = ProcessInfo.processInfo.environment["MEDIA_MEMORY_PERF_SOURCE"] else {
            throw XCTSkip("需要显式提供只读基线库")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appending(path: "snapshot.sqlite")
        try SQLiteConnection(url: URL(fileURLWithPath: path), readOnly: true).backup(to: copy)
        let connection = try SQLiteConnection(url: copy)
        try connection.execute("PRAGMA foreign_keys = ON")
        func count(_ sql: String) throws -> Int64 {
            let result = try connection.prepare(sql)
            _ = try result.step()
            return result.integer(at: 0)
        }
        func median(_ samples: [Double]) -> Double {
            let sorted = samples.sorted()
            return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
        }
        func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
        let mostText = try connection.prepare(
            "SELECT segment_id, count(*) FROM ocr_observation GROUP BY segment_id ORDER BY 2 DESC LIMIT 1"
        )
        guard try mostText.step(), let id = mostText.text(at: 0) else { throw XCTSkip("缺少文字识别样本") }
        let observations = mostText.integer(at: 1)
        _ = try mostText.step()
        let total = try count("SELECT count(*) FROM evidence_fts")
        func deletion(asset: Bool) throws -> Double {
            var samples: [Double] = []
            for _ in 0..<5 {
                try connection.execute("BEGIN IMMEDIATE")
                let statement = try connection.prepare(asset
                    ? "DELETE FROM media_asset WHERE id = (SELECT asset_id FROM segment WHERE id = ?)"
                    : "DELETE FROM segment WHERE id = ?")
                try statement.bind(.text(id), at: 1)
                let start = now()
                _ = try statement.step()
                samples.append(now() - start)
                let verify = try connection.prepare("SELECT count(*) FROM evidence_fts WHERE segment_id = ?")
                try verify.bind(.text(id), at: 1)
                _ = try verify.step()
                XCTAssertEqual(verify.integer(at: 0), 0)
                try connection.execute("ROLLBACK")
                XCTAssertEqual(try count("SELECT count(*) FROM evidence_fts"), total)
            }
            return median(samples)
        }

        let originalTrigger = try count("SELECT count(*) FROM sqlite_master WHERE name='segment_delete_fts'")
        let before = try deletion(asset: false)
        let assetBefore = try deletion(asset: true)
        let database = try MediaDatabase(url: copy)
        let after = try deletion(asset: false)
        let assetAfter = try deletion(asset: true)
        print("performance asset_delete old_ms=\(assetBefore) new_ms=\(assetAfter)")
        print("performance delete rows=\(observations) already_migrated=\(originalTrigger) old_ms=\(before) new_ms=\(after)")
        let all = try connection.prepare("SELECT id FROM segment ORDER BY id")
        var ids = Set<String>()
        while try all.step() { if let id = all.text(at: 0) { ids.insert(id) } }
        let batch = try await database.searchCandidates(query: "无此关键词", limit: 400, semanticIDs: ids)
        for id in ids {
            let old = try await database.searchContext(segmentID: id)
            guard old?.asset == batch.contexts[id]?.asset, old?.segment == batch.contexts[id]?.segment else {
                return XCTFail("可见性或播放上下文有差异")
            }
        }
        print("performance verified_segments=\(ids.count)")
        for query in ["天空", "海", "人", "旅行", "建筑", "白色", "镜头", "不太可能命中的完整词组"] {
            var old: [Double] = [], new: [Double] = []
            let reference = try await database.literalSearchSnapshot(query: query, limit: 400)
            for iteration in 0..<10 {
                for baseline in [iteration.isMultiple(of: 2), !iteration.isMultiple(of: 2)] {
                    let start = now()
                    if baseline {
                        let result = try await database.literalSearchSnapshot(query: query, limit: 400)
                        old.append(now() - start)
                        XCTAssertTrue(result.matches == reference.matches)
                    } else {
                        let result = try await database.searchCandidates(query: query, limit: 400)
                        new.append(now() - start)
                        XCTAssertTrue(result.matches == reference.matches)
                        XCTAssertEqual(result.contexts.count, reference.contexts.count)
                        for (key, value) in result.contexts {
                            XCTAssertTrue(reference.contexts[key]?.asset == value.asset)
                            XCTAssertTrue(reference.contexts[key]?.segment == value.segment)
                        }
                    }
                }
            }
            print("performance query=\(query) hits=\(reference.matches.count) segments=\(reference.contexts.count) old_ms=\(median(old)) new_ms=\(median(new))")
        }
    }
}
