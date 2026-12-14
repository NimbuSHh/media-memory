import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import MediaMemoryCore
import XCTest

final class MediaProcessingTests: XCTestCase {
    func testAudioAndFramesUseSourceTimeWithoutChangingVideo() async throws {
        let video = try testVideoURL()
        let before = try FileFingerprint.snapshot(for: video)
        let temporary = try ProcessingTemporaryDirectory()
        let audio = temporary.url.appending(path: "sample.wav")
        let framesDirectory = temporary.url.appending(path: "frames", directoryHint: .isDirectory)

        _ = try await AudioSegmentExtractor.extractWAV(
            assetURL: video,
            startMS: 0,
            endMS: 6_000,
            destinationURL: audio
        )
        let frames = try await FrameExtractor.extract(
            assetURL: video,
            startMS: 0,
            endMS: 6_000,
            destinationDirectory: framesDirectory
        )
        let times = frames.map(\.timeMS)
        let original = try await FrameExtractor.extractAtTimes(
            assetURL: video, timesMS: times, destinationDirectory: temporary.url.appending(path: "reference")
        )
        let timed = try await FrameExtractor.descriptionImages(
            assetURL: video, timesMS: times, destinationDirectory: temporary.url.appending(path: "timed")
        )
        XCTAssertEqual(original.map(\.timeMS), timed.map(\.timeMS))
        for (old, new) in zip(original, timed) {
            XCTAssertTrue(FileManager.default.contentsEqual(atPath: old.imageURL.path, andPath: new.url.path))
        }
        let after = try FileFingerprint.snapshot(for: video)

        XCTAssertEqual(after, before)
        XCTAssertGreaterThan(try Data(contentsOf: audio).count, 44)
        XCTAssertFalse(frames.isEmpty)
        XCTAssertTrue(frames.allSatisfy { (0..<6_000).contains($0.timeMS) })
        XCTAssertLessThanOrEqual(FrameExtractor.representatives(from: frames).count, 8)
        _ = try VisionTextRecognizer.recognize(frames: frames)
    }

    private struct DecodedEvidence: Equatable, Sendable {
        var timeline: TimelineFeatureExtractionResult
        var audio = [Data]()
        var frameTimes = [Int64]()
        var frames = [Data]()
        var descriptionTimes = [Int64]()
        var descriptionFrames = [Data]()
    }

    private static func decodeEvidence(
        _ input: MediaInput, in root: URL, segments: [Range<Int64>], checkAudio: Bool
    ) async throws -> DecodedEvidence {
        let timeline = try await TimelineFeatureExtractor.extract(input: input, configuration: .init())
        var result = DecodedEvidence(timeline: timeline)
        for span in segments {
            let directory = root.appending(path: String(span.lowerBound))
            if checkAudio {
                let wav = try await AudioSegmentExtractor.extractWAV(input: input, startMS: span.lowerBound,
                    endMS: span.upperBound, destinationURL: directory.appending(path: "audio.wav"))
                result.audio.append(try Data(contentsOf: wav))
            }
            let frames = try await FrameExtractor.extract(input: input, startMS: span.lowerBound,
                endMS: span.upperBound, destinationDirectory: directory.appending(path: "frames"))
            result.frameTimes += frames.map(\.timeMS)
            result.frames += try frames.map { try Data(contentsOf: $0.imageURL) }
            let times = FrameExtractor.representatives(from: frames).map(\.timeMS)
            let images = try await FrameExtractor.descriptionImages(input: input, timesMS: times,
                destinationDirectory: directory.appending(path: "description"))
            result.descriptionTimes += images.map(\.timeMS)
            result.descriptionFrames += try images.map { try Data(contentsOf: $0.url) }
        }
        return result
    }

    func testRangeInputMatchesFileForTimelineAudioAndBothJPEGPasses() async throws {
        let sample = ProcessInfo.processInfo.environment["MEDIA_MEMORY_RANGE_FIXTURE"]
        let video = try sample.map { URL(fileURLWithPath: $0) } ?? testVideoURL()
        let temporary = try ProcessingTemporaryDirectory()
        let root = temporary.url
        let asset = try assetRecord(id: "movie", source: video)
        // The opt-in camera sample has two known cuts and PCM. The repository
        // DJI sample has AAC, which must fall back before decoding.
        let segments: [Range<Int64>] = sample == nil ? [0..<6000] : [0..<7200, 7200..<17017]
        let card = root.appending(path: "card.mp4")
        func run(ranged: Bool) async throws -> (DecodedEvidence, Duration) {
            let directory = root.appending(path: ranged ? "candidate" : "reference")
            let cache = LocalSourceCache(workRoot: directory, minimumFreeBytes: 0,
                                         rangeReads: ranged ? (sample == nil ? true : nil) : false)
            let start = ContinuousClock.now
            let (evidence, path) = try await cache.withMedia(for: asset) { input in
                let result = try await Self.decodeEvidence(input, in: directory,
                                                          segments: segments, checkAudio: sample != nil)
                if !ranged, sample != nil {
                    // Reuse the test's temporary file as a camera card, never
                    // link to or modify the actual source.
                    try FileManager.default.linkItem(at: input.url, to: card)
                }
                if ranged {
                    let ranges = try XCTUnwrap(input.ranges)
                    print("Read \(ranges.reads.source)/\(asset.fileSize), frames \(result.frames.count), description \(result.descriptionFrames.count), WAV \(result.audio.map(\.count))")
                    if sample == nil {
                        XCTAssertTrue(ranges.isComplete)
                        XCTAssertEqual(ranges.reads.source, asset.fileSize)
                    } else {
                        XCTAssertFalse(ranges.isComplete)
                        XCTAssertGreaterThan(ranges.reads.source, 0)
                        XCTAssertLessThan(ranges.reads.source, asset.fileSize)
                    }
                }
                return (result, input.url)
            }
            try await cache.removeAll(whileIdle: { false })
            XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
            try await cache.removeAll(whileIdle: { true })
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
            return (evidence, start.duration(to: .now))
        }
        let candidateFirst = ProcessInfo.processInfo.environment["MEDIA_MEMORY_RANGE_FIRST"] == "1"
        let first = try await run(ranged: candidateFirst)
        let second = try await run(ranged: !candidateFirst)
        print("Candidate first \(candidateFirst), first \(first.1), second \(second.1)")
        XCTAssertEqual(first.0.timeline, second.0.timeline)
        XCTAssertEqual(first.0.frameTimes, second.0.frameTimes)
        XCTAssertEqual(first.0.frames, second.0.frames)
        XCTAssertEqual(first.0.descriptionTimes, second.0.descriptionTimes)
        XCTAssertEqual(first.0.descriptionFrames, second.0.descriptionFrames)
        XCTAssertEqual(first.0.audio, second.0.audio)

        if sample != nil {
            // Simulate both sides of a card-to-library export in one temporary
            // directory. Only the verified, published output becomes the asset.
            let local = try assetRecord(id: "selection", source: card)
            let item = CullingItem(asset: CullingAssetSnapshot(local),
                annotation: CullingAnnotation(grade: 5, sourceFingerprint: local.fingerprint, revision: 1),
                review: CullingReview(sourceFingerprint: local.fingerprint, annotationRevision: 1),
                suggestion: nil, isAvailable: true)
            let cache = LocalSourceCache(workRoot: root, minimumFreeBytes: 0)
            let package = try await CullingExporter(sourceCache: cache).export(
                sources: [.init(item: item, url: card)], to: root, batchName: "selection")
            let scan = try await MediaScanner().scanExport(directory: package.appending(path: "originals"), in: root)
            XCTAssertEqual(scan.assets.count, 1)
            let output = URL(fileURLWithPath: try XCTUnwrap(scan.assets.first?.standardizedPath))
            let exported = try assetRecord(id: "published", source: output)
            let decoded = try await cache.withMedia(for: exported) { input in
                let ranges = try XCTUnwrap(input.ranges)
                let evidence = try await Self.decodeEvidence(input, in: root.appending(path: "from-card"),
                                                            segments: segments, checkAudio: true)
                print("After export: original \(ranges.reads.original), destination \(ranges.reads.source)")
                XCTAssertGreaterThan(ranges.reads.original, 0)
                XCTAssertEqual(ranges.reads.source, 0)
                return evidence
            }
            XCTAssertEqual(decoded, first.0)
            try await cache.removeAll()
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "SourceCache").path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testRangeInputRejectsMiddleRewriteAndFillsHolesForFileOnlyConsumers() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let source = temporary.url.appending(path: "input.mp4")
        let bytes = Data(repeating: 4, count: 4_194_307)
        try bytes.write(to: source)
        let asset = try assetRecord(id: "video", source: source)
        let file = temporary.url.appending(path: "scratch.mp4")
        let ranges = try RangeMediaSource(url: source, version: SourceVersion(source), cache: file,
                                          rootID: asset.rootID, hint: nil)
        defer { ranges.stop() }
        let input = MediaInput(url: file, ranges: ranges)
        let value = try await input.decode { source -> Data in
            if source.ranges != nil { throw CocoaError(.fileReadUnknown) }
            return try Data(contentsOf: source.url)
        }
        XCTAssertEqual(value, bytes)
        XCTAssertEqual(ranges.reads.source, asset.fileSize)
        try await ranges.complete()
        XCTAssertEqual(ranges.reads.source, asset.fileSize)
        let handle = try FileHandle(forWritingTo: source)
        try handle.seek(toOffset: 900_000)
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: asset.modificationDate], ofItemAtPath: source.path)
        XCTAssertThrowsError(try ranges.validate()) { error in
            guard case LocalSourceCacheError.sourceChanged = error else { return XCTFail("\(error)") }
        }
    }

    func testRangeCacheRejectsScratchChangesAndHonorsCancellation() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let source = temporary.url.appending(path: "input.mp4")
        let file = temporary.url.appending(path: "scratch.mp4")
        try Data(repeating: 3, count: 164_000).write(to: source)
        let ranges = try RangeMediaSource(url: source, version: SourceVersion(source), cache: file,
                                          rootID: "root", hint: nil)
        defer { ranges.stop() }
        let input = MediaInput(url: file, ranges: ranges)
        do {
            try await input.decode { _ in throw CancellationError() }
            XCTFail("Unexpected retry")
        } catch is CancellationError { }
        XCTAssertEqual(ranges.reads.source, 0)
        try await ranges.complete()
        let handle = try FileHandle(forWritingTo: file)
        try handle.seek(toOffset: 80_000)
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        XCTAssertThrowsError(try ranges.validate()) { error in
            guard case LocalSourceCacheError.invalidCachedCopy = error else { return XCTFail("\(error)") }
        }
    }

    func testSentenceAggregationProducesSentenceRanges() {
        let tokens = [
            AlignedToken(text: "你好", startMS: 100, endMS: 500),
            AlignedToken(text: "。", startMS: 500, endMS: 600),
            AlignedToken(text: "出发", startMS: 900, endMS: 1_300),
            AlignedToken(text: "！", startMS: 1_300, endMS: 1_400)
        ]

        let sentences = SentenceTiming.aggregate(
            transcript: "你好。出发！",
            language: "Chinese",
            tokens: tokens,
            blockStartMS: 20_000,
            blockEndMS: 40_000
        )

        XCTAssertEqual(sentences.count, 2)
        XCTAssertEqual(sentences[0].text, "你好。")
        XCTAssertEqual(sentences[0].startMS, 20_100)
        XCTAssertEqual(sentences[0].endMS, 20_600)
        XCTAssertEqual(sentences[1].startMS, 20_900)
        XCTAssertEqual(sentences[1].endMS, 21_400)
    }

    func testPersistentThumbnailIsDecodableAndNeverExceedsFourKiB() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let source = temporary.url.appending(path: "source.jpg")
        try writeSyntheticJPEG(to: source)
        let thumbnail = temporary.url.appending(path: "thumbnail.jpg")
        try FrameExtractor.writePersistentThumbnail(from: source, to: thumbnail)

        let size = try XCTUnwrap(
            thumbnail.resourceValues(forKeys: [.fileSizeKey]).fileSize
        )
        XCTAssertLessThanOrEqual(size, FrameExtractor.persistentThumbnailMaximumBytes)
        XCTAssertNotNil(CGImageSourceCreateWithURL(thumbnail as CFURL, nil))

        let legacy = temporary.url.appending(path: "legacy.jpg")
        try FileManager.default.copyItem(at: source, to: legacy)
        try FrameExtractor.compactPersistentThumbnail(at: legacy)
        let compactedSize = try XCTUnwrap(
            legacy.resourceValues(forKeys: [.fileSizeKey]).fileSize
        )
        XCTAssertLessThanOrEqual(
            compactedSize,
            FrameExtractor.persistentThumbnailMaximumBytes
        )
        XCTAssertNotNil(CGImageSourceCreateWithURL(legacy as CFURL, nil))

        let migrationRoot = temporary.url.appending(path: "migration")
        let goodRelativePath = "Frames/good.jpg"
        let badRelativePath = "Frames/bad.jpg"
        let good = migrationRoot.appending(path: goodRelativePath)
        let bad = migrationRoot.appending(path: badRelativePath)
        try FileManager.default.createDirectory(
            at: good.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: source, to: good)
        try Data("not-an-image".utf8).write(to: bad)
        try ApplicationPaths.compactReferencedFrames(
            in: migrationRoot,
            referencedRelativePaths: [goodRelativePath, badRelativePath]
        )
        let migratedSize = try XCTUnwrap(
            good.resourceValues(forKeys: [.fileSizeKey]).fileSize
        )
        XCTAssertLessThanOrEqual(
            migratedSize,
            FrameExtractor.persistentThumbnailMaximumBytes
        )
        XCTAssertEqual(try Data(contentsOf: bad), Data("not-an-image".utf8))
    }

    func testCombinedFingerprintsPreserveBothOriginalDigests() throws {
        let temporary = try ProcessingTemporaryDirectory()
        let source = temporary.url.appending(path: "source.bin")
        for length in [0, 1, 65_536, 65_537, 131_071, 200_000] {
            try Data(repeating: 35, count: length).write(to: source)
            let snapshot = try FileFingerprint.snapshot(for: source)
            let both = try FileFingerprint.fingerprints(for: source, snapshot: snapshot)
            XCTAssertEqual(both.light, try FileFingerprint.lightFingerprint(for: source, snapshot: snapshot))
            XCTAssertEqual(both.content, try FileFingerprint.sampledContentFingerprint(for: source, snapshot: snapshot))
        }
    }

    func testOneUseTransfersKeepOriginalBytesAndRejectChangedFiles() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let source = temporary.url.appending(path: "source.bin")
        try Data(repeating: 4, count: 400).write(to: source)
        let asset = try assetRecord(id: "a", source: source)
        let cache = LocalSourceCache(workRoot: temporary.url, minimumFreeBytes: 0,
                                     availableCapacity: { _ in Int64.max })
        let local = try await cache.localURL(for: asset)
        let url = temporary.url.appending(path: "input.jpg")
        try writeSyntheticJPEG(to: url)
        let image = FrameSample(timeMS: 1, imageURL: url, perceptualHash: 7)
        let draft = SegmentFrameDraft(timeMS: 1, relativePath: "Frames/1", perceptualHash: 7)
        let record = SegmentFrameRecord(id: "1", segmentID: "s", ordinal: 0,
                                         timeMS: 1, relativePath: draft.relativePath, perceptualHash: 7)
        let dest = temporary.url.appending(path: "handoff")
        func take() async -> [FrameSample]? {
            await cache.takeFrames([record], segmentID: "s", asset: asset, destination: dest)
        }
        let ambiguous = FrameSample(timeMS: 1, imageURL: url, perceptualHash: 7, matchesRequest: false)
        await cache.offerFrames([ambiguous], stored: [draft], segmentID: "s", asset: asset)
        let missing = await take()
        XCTAssertNil(missing)
        await cache.offerFrames([image], stored: [draft], segmentID: "s", asset: asset)
        try Data([1, 3, 7]).write(to: url)
        let rejected = await take()
        XCTAssertNil(rejected)
        try writeSyntheticJPEG(to: url)
        let expected = try Data(contentsOf: url)
        await cache.offerFrames([image], stored: [draft], segmentID: "s", asset: asset)
        try FileManager.default.removeItem(at: url)
        let valid = await take()
        let transferred = try XCTUnwrap(valid?.first?.imageURL)
        let again = await take()
        XCTAssertNil(again)

        let audio = local.deletingLastPathComponent().appending(path: "audio.wav")
        let destination = temporary.url.appending(path: "consumed.wav")
        let target = SegmentIndexTarget(
            job: .init(id: "j", assetID: asset.id, segmentID: "s", status: .running,
                       attemptCount: 1, stage: nil, errorMessage: nil, createdAt: Date(), updatedAt: Date()),
            asset: asset, segment: .init(id: "s", assetID: asset.id, ordinal: 0, startMS: 0,
                                         endMS: asset.durationMS, segmentationVersion: 1),
            descriptionInputRevision: nil
        )
        let bytes = Data(repeating: 1, count: 140)
        try bytes.write(to: audio)
        await cache.offerAudio(audio, for: asset, endMS: asset.durationMS)
        try Data([0]).write(to: audio)
        let damaged = await cache.takeAudio(for: target, destination: destination)
        XCTAssertFalse(damaged)
        try bytes.write(to: audio)
        await cache.offerAudio(audio, for: asset, endMS: asset.durationMS)
        let accepted = await cache.takeAudio(for: target, destination: destination)
        XCTAssertTrue(accepted)
        try await cache.removeAll()
        XCTAssertEqual(try Data(contentsOf: transferred), expected)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    func testCancellingActiveSourcePrefetchReleasesGateAndPreservesOwner() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let url = temporary.url.appending(path: "source.bin")
        try Data(repeating: 1, count: 65_537).write(to: url)
        let first = try assetRecord(id: "first", source: url)
        let next = try assetRecord(id: "next", source: url)
        let (stream, started) = AsyncStream<Void>.makeStream()
        let cache = LocalSourceCache(
            workRoot: temporary.url, minimumFreeBytes: 0, availableCapacity: { _ in Int64.max },
            authorizeSource: { asset in
                if asset.id == next.id {
                    started.yield(())
                    try await Task.sleep(for: .seconds(30))
                }
            }
        )
        _ = try await cache.localURL(for: first)
        await cache.stageNextSource(after: first, next: next)
        try await AsyncTimeout.run(for: .seconds(3), operationName: "预读取消") {
            for await _ in stream { break }
            await cache.cancelStaging()
        }
        started.finish()
        let owner = await cache.cachedAssetID()
        XCTAssertEqual(owner, first.id)
        try await cache.remove(assetID: first.id)
        let restored = try await cache.localURL(for: first)
        XCTAssertEqual(try Data(contentsOf: restored), try Data(contentsOf: url))
    }

    func testStagedSourceDoesNotOwnQueueAndIsRevalidatedBeforeAdoption() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let sourceA = temporary.url.appending(path: "a.bin")
        let sourceB = temporary.url.appending(path: "b.bin")
        try Data(repeating: 0x41, count: 8 * 1_024 * 1_024).write(to: sourceA)
        try Data(repeating: 0x42, count: 48 * 1_024).write(to: sourceB)
        let assetA = try assetRecord(id: "asset-a", source: sourceA)
        let assetB = try assetRecord(id: "asset-b", source: sourceB)
        let cache = LocalSourceCache(
            workRoot: temporary.url,
            minimumFreeBytes: 0,
            availableCapacity: { _ in Int64.max }
        )

        let first = try await cache.localURL(for: assetA)
        await cache.stageNextSource(after: assetA, next: assetB)
        await cache.waitForStaging()
        let owner = await cache.cachedAssetID()
        XCTAssertEqual(owner, assetA.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        let kept = try await cache.removeIfUnused(assetID: assetA.id) { false }
        XCTAssertFalse(kept)
        try await cache.remove(assetID: assetA.id)
        let released = await cache.cachedAssetID()
        XCTAssertNil(released)
        try Data([0x00]).write(to: sourceB)
        do {
            _ = try await cache.localURL(for: assetB)
            XCTFail("不能沿用已被替换的预取源")
        } catch LocalSourceCacheError.sourceChanged {}
        _ = try await cache.localURL(for: assetA)
        let changed = try assetRecord(id: assetB.id, source: sourceB)
        try await cache.withLocalURL(for: assetA) { _ in
            await cache.stageNextSource(after: assetA, next: changed)
            await cache.waitForStaging()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        await cache.stageNextSource(after: assetA, next: changed)
        await cache.waitForStaging()
        try await cache.removeAll()
        let cleared = await cache.cachedAssetID()
        XCTAssertNil(cleared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.url.appending(path: "SourceCache").path))
    }

    func testLocalSourceCacheKeepsOnlyOneVerifiedVideoAndRemovesIt() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let sourceA = temporary.url.appending(path: "a.bin")
        let sourceB = temporary.url.appending(path: "b.bin")
        try Data(repeating: 0x41, count: 8 * 1_024 * 1_024).write(to: sourceA)
        try Data(repeating: 0x42, count: 48 * 1_024).write(to: sourceB)
        let assetA = try assetRecord(id: "asset-a", source: sourceA)
        let assetB = try assetRecord(id: "asset-b", source: sourceB)
        let cache = LocalSourceCache(
            workRoot: temporary.url,
            minimumFreeBytes: 0,
            availableCapacity: { _ in Int64.max }
        )

        async let firstLoad = cache.localURL(for: assetA)
        async let secondLoad = cache.localURL(for: assetA)
        let (firstA, secondA) = try await (firstLoad, secondLoad)
        XCTAssertEqual(firstA, secondA)
        XCTAssertEqual(try Data(contentsOf: firstA), try Data(contentsOf: sourceA))

        let cachedB = try await cache.localURL(for: assetB)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstA.path))
        XCTAssertEqual(try Data(contentsOf: cachedB), try Data(contentsOf: sourceB))
        let cachedAssetID = await cache.cachedAssetID()
        XCTAssertEqual(cachedAssetID, assetB.id)

        try await cache.remove(assetID: assetB.id)
        let removedAssetID = await cache.cachedAssetID()
        XCTAssertNil(removedAssetID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cachedB.path))
    }

    func testLocalSourceAuthorizationIsLazyAndOnlyRunsWhenMaterializing() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let source = temporary.url.appending(path: "authorized.bin")
        try Data(repeating: 0x61, count: 32 * 1_024).write(to: source)
        let asset = try assetRecord(id: "authorized", source: source)
        let recorder = SourceAuthorizationRecorder()
        let cache = LocalSourceCache(
            workRoot: temporary.url,
            minimumFreeBytes: 0,
            availableCapacity: { _ in Int64.max },
            authorizeSource: { asset in await recorder.record(asset.id) }
        )

        let beforeMaterialization = await recorder.assetIDs()
        XCTAssertEqual(beforeMaterialization, [])
        let first = try await cache.localURL(for: asset)
        let afterFirstMaterialization = await recorder.assetIDs()
        XCTAssertEqual(afterFirstMaterialization, [asset.id])
        let second = try await cache.localURL(for: asset)
        XCTAssertEqual(first, second)
        let afterCachedReuse = await recorder.assetIDs()
        XCTAssertEqual(afterCachedReuse, [asset.id])
    }

    func testLocalSourceCacheRefusesCopyWhenReserveWouldBeConsumed() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let source = temporary.url.appending(path: "large.bin")
        try Data(repeating: 0x7F, count: 8 * 1_024).write(to: source)
        let asset = try assetRecord(id: "asset", source: source)
        let cache = LocalSourceCache(
            workRoot: temporary.url,
            minimumFreeBytes: 4 * 1_024,
            availableCapacity: { _ in 10 * 1_024 }
        )

        do {
            _ = try await cache.localURL(for: asset)
            XCTFail("空间不足时不应开始缓存")
        } catch LocalSourceCacheError.insufficientSpace {
            // expected
        }
        let cachedAssetID = await cache.cachedAssetID()
        XCTAssertNil(cachedAssetID)
    }

    func testLocalSourceCacheRejectsASingleOversizedVideo() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let source = temporary.url.appending(path: "oversized.bin")
        try Data(repeating: 0x55, count: 8 * 1_024).write(to: source)
        let asset = try assetRecord(id: "oversized", source: source)
        let cache = LocalSourceCache(
            workRoot: temporary.url,
            minimumFreeBytes: 0,
            maximumSourceBytes: 4 * 1_024,
            availableCapacity: { _ in 1_024 * 1_024 }
        )

        do {
            _ = try await cache.localURL(for: asset)
            XCTFail("单个视频超过缓存上限时不应开始复制")
        } catch LocalSourceCacheError.sourceTooLarge {
            // expected
        }
        let cachedAssetID = await cache.cachedAssetID()
        XCTAssertNil(cachedAssetID)
    }

    func testLocalSourceCacheRemovalWaitsForActualReaderToFinish() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let source = temporary.url.appending(path: "leased.bin")
        try Data(repeating: 0x33, count: 128 * 1_024).write(to: source)
        let asset = try assetRecord(id: "leased", source: source)
        let cache = LocalSourceCache(
            workRoot: temporary.url,
            minimumFreeBytes: 0,
            availableCapacity: { _ in Int64.max }
        )
        let control = SourceLeaseTestControl()
        let reader = Task {
            try await cache.withLocalURL(for: asset) { url in
                await control.hold()
                return url
            }
        }
        await control.waitUntilStarted()
        let cachedURL = try await cache.localURL(for: asset)
        let removal = Task {
            try await cache.removeIfUnused(assetID: asset.id) { false }
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedURL.path))

        await control.finish()
        _ = try await reader.value
        let removedAfterRecheck = try await removal.value
        XCTAssertFalse(removedAfterRecheck)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedURL.path))

        try await cache.remove(assetID: asset.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cachedURL.path))
    }

    func testUnusedCheckDoesNotDeadlockNestedSourceLease() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let source = temporary.url.appending(path: "nested.bin")
        try Data(repeating: 0x22, count: 128 * 1_024).write(to: source)
        let asset = try assetRecord(id: "nested", source: source)
        let cache = LocalSourceCache(
            workRoot: temporary.url,
            minimumFreeBytes: 0,
            availableCapacity: { _ in Int64.max }
        )
        let control = SourceLeaseTestControl()
        let nestedReader = Task {
            try await cache.withLocalURL(for: asset) { _ in
                await control.hold()
                return try await cache.withLocalURL(for: asset) { $0 }
            }
        }
        await control.waitUntilStarted()

        let removed = try await AsyncTimeout.run(
            for: .seconds(1),
            operationName: "检查缓存是否仍在使用"
        ) {
            try await cache.removeIfUnused(assetID: asset.id) { false }
        }
        XCTAssertFalse(removed)

        await control.finish()
        _ = try await nestedReader.value
        try await cache.remove(assetID: asset.id)
    }

    func testActiveLeasePreventsAnotherVideoFromReplacingCache() async throws {
        let temporary = try ProcessingTemporaryDirectory()
        let sourceA = temporary.url.appending(path: "leased-a.bin")
        let sourceB = temporary.url.appending(path: "waiting-b.bin")
        try Data(repeating: 0x41, count: 128 * 1_024).write(to: sourceA)
        try Data(repeating: 0x42, count: 128 * 1_024).write(to: sourceB)
        let assetA = try assetRecord(id: "leased-a", source: sourceA)
        let assetB = try assetRecord(id: "waiting-b", source: sourceB)
        let cache = LocalSourceCache(
            workRoot: temporary.url,
            minimumFreeBytes: 0,
            availableCapacity: { _ in Int64.max }
        )
        let control = SourceLeaseTestControl()
        let reader = Task {
            try await cache.withLocalURL(for: assetA) { url in
                await control.hold()
                return url
            }
        }
        await control.waitUntilStarted()

        let cachedA = try await cache.localURL(for: assetA)
        XCTAssertEqual(try Data(contentsOf: cachedA), try Data(contentsOf: sourceA))
        do {
            _ = try await cache.localURL(for: assetB)
            XCTFail("有读取者时不应切换到另一视频")
        } catch LocalSourceCacheError.cacheInUse {
            // expected
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedA.path))
        XCTAssertEqual(try Data(contentsOf: cachedA), try Data(contentsOf: sourceA))

        await control.finish()
        _ = try await reader.value
        let cachedB = try await cache.localURL(for: assetB)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cachedA.path))
        XCTAssertEqual(try Data(contentsOf: cachedB), try Data(contentsOf: sourceB))
    }

    private func testVideoURL() throws -> URL {
        try TestMediaFixture.videoURL()
    }

    private func assetRecord(id: String, source: URL) throws -> MediaAssetRecord {
        let snapshot = try FileFingerprint.snapshot(for: source)
        return MediaAssetRecord(
            id: id,
            rootID: "root",
            relativePath: source.lastPathComponent,
            standardizedPath: source.path,
            fileSize: snapshot.fileSize,
            modificationDate: snapshot.modificationDate,
            durationMS: 1_000,
            videoTrackCount: 1,
            audioTrackCount: 1,
            isPlayable: true,
            fingerprint: try FileFingerprint.lightFingerprint(for: source, snapshot: snapshot),
            status: .ready,
            errorMessage: nil,
            firstSeenAt: Date(),
            lastSeenAt: Date()
        )
    }

    private func writeSyntheticJPEG(to url: URL) throws {
        let width = 640
        let height = 360
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            pixels[index * 4] = UInt8(truncatingIfNeeded: index &* 31)
            pixels[index * 4 + 1] = UInt8(truncatingIfNeeded: index &* 17)
            pixels[index * 4 + 2] = UInt8(truncatingIfNeeded: index &* 7)
            pixels[index * 4 + 3] = 255
        }
        let image = try pixels.withUnsafeMutableBytes { bytes -> CGImage in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let image = context.makeImage() else {
                throw FrameExtractionError.cannotWriteImage(url.path)
            }
            return image
        }
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw FrameExtractionError.cannotWriteImage(url.path)
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw FrameExtractionError.cannotWriteImage(url.path)
        }
    }
}

private final class ProcessingTemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "media-memory-processing-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

private actor SourceLeaseTestControl {
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var finishContinuation: CheckedContinuation<Void, Never>?

    func hold() async {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { continuation in
            finishContinuation = continuation
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func finish() {
        finishContinuation?.resume()
        finishContinuation = nil
    }
}

private actor SourceAuthorizationRecorder {
    private var recordedAssetIDs: [String] = []

    func record(_ assetID: String) {
        recordedAssetIDs.append(assetID)
    }

    func assetIDs() -> [String] {
        recordedAssetIDs
    }
}
