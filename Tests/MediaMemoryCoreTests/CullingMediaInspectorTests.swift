@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import MediaMemoryCore
import XCTest

final class CullingMediaInspectorTests: XCTestCase, @unchecked Sendable {
    /// Explicit local inputs only; never starts a model or opens a production
    /// database. Output contains timings and dimensions, not paths or pixels.
    func testProfileExplicitPhotoEvidence() async throws {
        guard let path = ProcessInfo.processInfo.environment["MEDIA_MEMORY_CULLING_PROFILE_INPUT"] else {
            throw XCTSkip("Set MEDIA_MEMORY_CULLING_PROFILE_INPUT to explicitly prepared asset snapshots")
        }
        let assets = try JSONDecoder().decode([CullingAssetSnapshot].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let inspector = CullingMediaInspector()
        for (index, snapshot) in assets.prefix(3).enumerated() {
            let asset = snapshot.mediaAsset
            let url = URL(fileURLWithPath: asset.standardizedPath)
            let before = try FileFingerprint.snapshot(for: url)
            var start = ProcessInfo.processInfo.systemUptime
            let overview = try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .overview)
            let overviewSeconds = ProcessInfo.processInfo.systemUptime - start
            start = ProcessInfo.processInfo.systemUptime
            let cached = try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .overview)
            let cachedSeconds = ProcessInfo.processInfo.systemUptime - start
            start = ProcessInfo.processInfo.systemUptime
            let native = try await inspector.autoPhotoEvidence(asset: asset, url: url,
                mode: .nativeReview(regions: [[0.25, 0.25, 0.5, 0.5]]))
            let nativeSeconds = ProcessInfo.processInfo.systemUptime - start
            XCTAssertTrue(overview.details.isEmpty)
            XCTAssertTrue(overview.overview === cached.overview)
            XCTAssertEqual(native.details.count, 1)
            XCTAssertTrue(native.details.allSatisfy(\.sourcePixelDetail))
            XCTAssertEqual(try FileFingerprint.snapshot(for: url), before)
            let sizes = native.details.map { "\($0.image.width)x\($0.image.height)" }.joined(separator: ",")
            print("Evidence sample \(index + 1): overview=\(overviewSeconds)s cached=\(cachedSeconds)s nativeReview=\(nativeSeconds)s overviewSize=\(overview.overview.width)x\(overview.overview.height) nativeSize=\(native.metadata.displayWidth)x\(native.metadata.displayHeight) cropSizes=\(sizes)")
        }
    }

    func testOverviewRemainsPreviewAndNativeReviewUsesRequestedSourcePixels() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "large.png")
        try writeImage(url: url, width: 2_400, height: 1_800)
        let original = try Data(contentsOf: url)
        let asset = try makeAsset(url)
        let inspector = CullingMediaInspector()
        let overview = try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .overview)
        XCTAssertEqual(overview.overview.width, 1_600)
        XCTAssertEqual(overview.overview.height, 1_200)
        XCTAssertTrue(overview.details.isEmpty)
        XCTAssertTrue(overview.faces.isEmpty)
        XCTAssertNil(overview.aestheticScore)
        XCTAssertTrue(overview.limitations.contains { $0.contains("仅检查预览") })
        let again = try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .overview)
        XCTAssertTrue(overview.overview === again.overview, "A version-checked cache hit should share its independent bitmap")
        let review = try await inspector.autoPhotoEvidence(asset: asset, url: url,
            mode: .nativeReview(regions: [[0, 0, 0.1, 0.1], [0.45, 0.45, 0.1, 0.1]]))
        XCTAssertEqual(review.details.count, 2)
        XCTAssertTrue(review.faces.isEmpty)
        XCTAssertNil(review.aestheticScore)
        XCTAssertTrue(review.details.allSatisfy(\.sourcePixelDetail))
        for detail in review.details {
            XCTAssertEqual(Double(detail.image.width), detail.region[2] * 2_400, accuracy: 0.001)
            XCTAssertEqual(Double(detail.image.height), detail.region[3] * 1_800, accuracy: 0.001)
            XCTAssertLessThanOrEqual(max(detail.image.width, detail.image.height), 1_024)
        }
        XCTAssertGreaterThan(review.details[1].metrics.meanLuminance, review.details[0].metrics.meanLuminance + 0.2)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testEvidenceCacheStillRejectsChangedSourceWithSameSizeAndTimestamp() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "cached.png")
        try writeImage(url: url)
        let asset = try makeAsset(url)
        let inspector = CullingMediaInspector()
        _ = try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .overview)
        var changed = try Data(contentsOf: url)
        changed[changed.count - 1] ^= 0xff
        try changed.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: asset.modificationDate], ofItemAtPath: url.path)
        do {
            _ = try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .overview)
            XCTFail("Cached pixels cannot bypass source-version validation")
        } catch { XCTAssertEqual(error as? CullingInspectionError, .sourceChanged) }
        let usage = await inspector.evidenceCacheUsage
        XCTAssertEqual(usage.entries, 0)
        XCTAssertEqual(usage.bytes, 0)
    }

    func testExplicitResetClearsAllEvidenceModesOnlyForSelectedAssets() async throws {
        let directory = try InspectionTestDirectory()
        let firstURL = directory.url.appending(path: "selected.png")
        let otherURL = directory.url.appending(path: "unselected.png")
        try writeImage(url: firstURL)
        try writeImage(url: otherURL)
        let first = try makeAsset(firstURL), other = try makeAsset(otherURL)
        let inspector = CullingMediaInspector()
        let overview = try await inspector.autoPhotoEvidence(asset: first, url: firstURL, mode: .overview)
        _ = try await inspector.autoPhotoEvidence(asset: first, url: firstURL,
            mode: .nativeReview(regions: [[0, 0, 0.5, 0.5]]))
        let retained = try await inspector.autoPhotoEvidence(asset: other, url: otherURL, mode: .overview)
        let before = await inspector.evidenceCacheUsage
        XCTAssertEqual(before.entries, 3)
        await inspector.clearAnalysisEvidence(assetIDs: [first.id])
        let after = await inspector.evidenceCacheUsage
        XCTAssertEqual(after.entries, 1)
        XCTAssertLessThan(after.bytes, before.bytes)
        let unchanged = try await inspector.autoPhotoEvidence(asset: other, url: otherURL, mode: .overview)
        XCTAssertTrue(retained.overview === unchanged.overview)
        let fresh = try await inspector.autoPhotoEvidence(asset: first, url: firstURL, mode: .overview)
        XCTAssertFalse(overview.overview === fresh.overview)
        await inspector.clearAnalysisEvidence(assetIDs: [first.id, other.id])
        let empty = await inspector.evidenceCacheUsage
        XCTAssertEqual(empty.entries, 0)
        XCTAssertEqual(empty.bytes, 0)
    }

    func testCachedEvidenceCannotBypassMediaKindPathOrCancellation() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "guarded.png")
        try writeImage(url: url)
        let asset = try makeAsset(url)
        let inspector = CullingMediaInspector()
        _ = try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .overview)
        var video = CullingAssetSnapshot(asset)
        video.mediaKind = .video
        do {
            _ = try await inspector.autoPhotoEvidence(asset: video.mediaAsset, url: url, mode: .overview)
            XCTFail("A cached image cannot change the media-kind contract")
        } catch { XCTAssertEqual(error as? CullingInspectionError, .wrongMediaKind) }
        var moved = CullingAssetSnapshot(asset)
        moved.standardizedPath = directory.url.appending(path: "another.png").path
        do {
            _ = try await inspector.autoPhotoEvidence(asset: moved.mediaAsset, url: url, mode: .overview)
            XCTFail("Cached evidence does not authorize a different source path")
        } catch { XCTAssertEqual(error as? CullingInspectionError, .sourcePathMismatch) }
        _ = try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .overview)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .overview)
        }
        do { _ = try await cancelled.value; XCTFail("A cache hit must honor cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testComparisonJPEGUsesSamePixelsAndExistingBudget() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "comparison.png")
        try writeImage(url: url)
        let asset = try makeAsset(url)
        let inspector = CullingMediaInspector(evidenceCacheByteLimit: 1_024 * 1_024, evidenceCacheEntryLimit: 2)
        let evidence = try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .overview)
        let start = await inspector.evidenceCacheUsage
        let first = try await inspector.comparisonOverview(evidence)
        let again = try await inspector.comparisonOverview(evidence)
        let end = await inspector.evidenceCacheUsage
        XCTAssertEqual(first, try CullingComparisonService.encode(evidence.overview, maximumDimension: 768))
        XCTAssertEqual(first, again)
        XCTAssertEqual(end.bytes, start.bytes + first.count)
        await inspector.clearAnalysisEvidence(assetIDs: [asset.id])
        let empty = await inspector.evidenceCacheUsage
        XCTAssertEqual(empty.bytes, 0)
    }

    func testEvidenceCacheEvictsByMemoryAndEntryLimits() async throws {
        let directory = try InspectionTestDirectory()
        let byteLimit = 160 * 120 * 4 * 2
        let inspector = CullingMediaInspector(evidenceCacheByteLimit: byteLimit, evidenceCacheEntryLimit: 2)
        var firstAsset: MediaAssetRecord?
        var firstURL: URL?
        var firstImage: CGImage?
        for index in 0..<3 {
            let url = directory.url.appending(path: "cache-\(index).png")
            try writeImage(url: url)
            let asset = try makeAsset(url)
            let evidence = try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .overview)
            if index == 0 { firstAsset = asset; firstURL = url; firstImage = evidence.overview }
            let usage = await inspector.evidenceCacheUsage
            XCTAssertLessThanOrEqual(usage.entries, 2)
            XCTAssertLessThanOrEqual(usage.bytes, byteLimit)
        }
        let refreshed = try await inspector.autoPhotoEvidence(asset: XCTUnwrap(firstAsset), url: XCTUnwrap(firstURL), mode: .overview)
        XCTAssertFalse(refreshed.overview === firstImage, "Oldest entry must be evicted rather than accumulating native providers")
        let disabled = CullingMediaInspector(evidenceCacheByteLimit: 1, evidenceCacheEntryLimit: 2)
        _ = try await disabled.autoPhotoEvidence(asset: XCTUnwrap(firstAsset), url: XCTUnwrap(firstURL), mode: .overview)
        let usage = await disabled.evidenceCacheUsage
        XCTAssertEqual(usage.entries, 0)
        XCTAssertEqual(usage.bytes, 0)
    }

    func testNativeReviewRejectsInvalidRegionsBeforeDecoding() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "regions.png")
        try writeImage(url: url)
        let asset = try makeAsset(url)
        let inspector = CullingMediaInspector()
        for regions in [[[Double.nan, 0, 0.2, 0.2]], [[0.9, 0, 0.2, 0.2]], [[0, 0, 0, 0.2]],
                        [[0, 0, 1]], Array(repeating: [0.1, 0.1, 0.2, 0.2], count: 4)] {
            do {
                _ = try await inspector.autoPhotoEvidence(asset: asset, url: url, mode: .nativeReview(regions: regions))
                XCTFail("Malformed regions cannot become source-pixel evidence")
            } catch { XCTAssertEqual(error as? CullingInspectionError, .invalidEvidenceRegions) }
        }
    }

    func testRawNamedOverviewNeverInventsNativeDetailAndRequiresReliablePixels() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "preview-only.dng")
        try writeImage(url: url, type: .tiff)
        let evidence = try await CullingMediaInspector().autoPhotoEvidence(asset: makeAsset(url), url: url, mode: .overview)
        XCTAssertTrue(evidence.metadata.isRaw)
        XCTAssertTrue(evidence.details.isEmpty)
        XCTAssertTrue(evidence.limitations.contains { $0.contains("仅检查预览") })
    }

    func testPixelMetricsDistinguishTextureAndExtremeDisplayLuminance() throws {
        func image(_ values: [UInt8]) throws -> CGImage {
            let data = Data(values)
            let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
            return try XCTUnwrap(CGImage(width: 64, height: 64, bitsPerComponent: 8, bitsPerPixel: 8,
                bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        }
        let black = try CullingMediaInspector.pixelMetrics(image([UInt8](repeating: 0, count: 64 * 64)))
        let white = try CullingMediaInspector.pixelMetrics(image([UInt8](repeating: 255, count: 64 * 64)))
        let flat = try CullingMediaInspector.pixelMetrics(image([UInt8](repeating: 128, count: 64 * 64)))
        let checker = (0..<(64 * 64)).map { index -> UInt8 in ((index / 64 / 4) + (index % 64 / 4)) % 2 == 0 ? 0 : 255 }
        let detailed = try CullingMediaInspector.pixelMetrics(image(checker))
        XCTAssertEqual(black.shadowFraction, 1)
        XCTAssertEqual(white.highlightFraction, 1)
        XCTAssertEqual(flat.laplacianVariance, 0, accuracy: 0.001)
        XCTAssertGreaterThan(detailed.laplacianVariance, flat.laplacianVariance + 1_000)
        XCTAssertGreaterThan(detailed.edgeDensity, flat.edgeDensity)
        XCTAssertEqual(detailed.measuredWidth, 64)
    }

    func testBlackRawPreviewIsEvidenceFailureRatherThanAutomaticBlackFrameVerdict() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "black-preview.dng")
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8,
            bytesPerRow: 64 * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = try XCTUnwrap(context.makeImage())
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        for mode in [CullingPhotoEvidenceMode.overview, .nativeReview(regions: [])] {
            do {
                _ = try await CullingMediaInspector().autoPhotoEvidence(asset: makeAsset(url), url: url, mode: mode)
                XCTFail("An all-black RAW decode cannot silently become a rejection recommendation")
            } catch {
                XCTAssertEqual(error as? CullingInspectionError, .unreliableRawDecode)
            }
        }
    }

    func testPreviewAndFullResolutionAreReadOnlyAndDistinct() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "photo.png")
        try writeImage(url: url, width: 320, height: 240)
        let original = try Data(contentsOf: url)
        let asset = try makeAsset(url)
        let inspector = CullingMediaInspector()
        let preview = try await inspector.photoPreview(asset: asset, url: url, maximumPixelSize: 80)
        XCTAssertEqual(preview.image.width, 80)
        XCTAssertEqual(preview.image.height, 60)
        XCTAssertFalse(preview.isFullResolution)
        let full = try await inspector.photoFullResolution(asset: asset, url: url)
        XCTAssertEqual(full.image.width, 320)
        XCTAssertEqual(full.image.height, 240)
        XCTAssertTrue(full.isFullResolution)
        XCTAssertEqual(full.metadata.pixelWidth, 320)
        XCTAssertEqual(full.sourceToken.assetID, asset.id)
        XCTAssertEqual(full.sourceToken.fingerprint, asset.fingerprint)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testMetadataAndOrientationDescribeTheDisplayedImage() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "oriented.tiff")
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2025:02:03 04:05:06",
                kCGImagePropertyExifOffsetTimeOriginal: "+08:00"
            ],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Test", kCGImagePropertyTIFFModel: "Camera"]
        ]
        try writeImage(url: url, width: 120, height: 80, type: .tiff, properties: properties)
        let image = try await CullingMediaInspector().photoFullResolution(asset: makeAsset(url), url: url)
        XCTAssertEqual(image.metadata.orientation, 6)
        XCTAssertEqual(image.image.width, 80)
        XCTAssertEqual(image.image.height, 120)
        XCTAssertEqual(image.metadata.displayWidth, 80)
        XCTAssertEqual(image.metadata.camera, "Test Camera")
        XCTAssertEqual(image.metadata.captureDate, ISO8601DateFormatter().date(from: "2025-02-02T20:05:06Z"))
    }

    func testSourceVerificationRejectsChangesEvenWithSameSizeAndTimestamp() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "source.bin")
        try Data(repeating: 41, count: 200_000).write(to: url)
        let asset = try makeAsset(url)
        let inspector = CullingMediaInspector()
        let token = try await inspector.verifySource(asset: asset, url: url)
        XCTAssertEqual(token.fingerprint, asset.fingerprint)
        try Data(repeating: 42, count: 200_000).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: asset.modificationDate], ofItemAtPath: url.path)
        do {
            _ = try await inspector.verifySource(asset: asset, url: url)
            XCTFail("A changed source must not receive a current-source token")
        } catch {
            XCTAssertEqual(error as? CullingInspectionError, .sourceChanged)
        }
    }

    func testAuthorizedURLCannotBeReplacedWithAnotherFile() async throws {
        let directory = try InspectionTestDirectory()
        let first = directory.url.appending(path: "first.png")
        let second = directory.url.appending(path: "second.png")
        try writeImage(url: first)
        try FileManager.default.copyItem(at: first, to: second)
        do {
            _ = try await CullingMediaInspector().photoPreview(asset: makeAsset(first), url: second)
            XCTFail("The supplied URL must match the selected asset")
        } catch {
            XCTAssertEqual(error as? CullingInspectionError, .sourcePathMismatch)
        }
    }

    func testOversizedImageHeaderIsRejectedBeforePixelDecode() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "oversized.tiff")
        // A sparse TIFF with a valid dimension directory. No large pixel
        // buffer is allocated just to exercise the decode budget.
        var bytes = Data([0x49, 0x49])
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        }
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        }
        append16(42); append32(8); append16(9)
        let entries: [(UInt16, UInt16, UInt32)] = [
            (256, 4, 8_001), (257, 4, 8_000), (258, 3, 8), (259, 3, 1),
            (262, 3, 1), (273, 4, 122), (277, 3, 1), (278, 4, 8_000), (279, 4, 64_008_000)
        ]
        for (tag, type, value) in entries { append16(tag); append16(type); append32(1); append32(value) }
        append32(0); bytes.append(0)
        try bytes.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 122 + 64_008_000)
        try handle.close()
        do {
            _ = try await CullingMediaInspector().photoFullResolution(asset: makeAsset(url), url: url)
            XCTFail("The source dimension budget must be checked before decoding")
        } catch {
            XCTAssertEqual(error as? CullingInspectionError, .fullResolutionLimit)
        }
    }

    func testRawNamedPreviewCannotMasqueradeAsRawFullResolution() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "preview-only.dng")
        try writeImage(url: url, type: .tiff)
        let asset = try makeAsset(url)
        let inspector = CullingMediaInspector()
        let preview = try await inspector.photoPreview(asset: asset, url: url)
        XCTAssertTrue(preview.metadata.isRaw)
        XCTAssertFalse(preview.isFullResolution)
        do {
            _ = try await inspector.photoFullResolution(asset: asset, url: url)
            XCTFail("A non-RAW TIFF renamed DNG must not be accepted as a raw sensor decode")
        } catch {
            XCTAssertEqual(error as? CullingInspectionError, .rawFullResolutionUnavailable)
        }
    }

    func testCancellationDoesNotReturnAValidatedImage() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "photo.png")
        try writeImage(url: url)
        let asset = try makeAsset(url)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await CullingMediaInspector().photoFullResolution(asset: asset, url: url)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled inspection must not return a result")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testLocalAnalysisProducesReferencesWithoutInventingMissingScores() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "pattern.png")
        try writeImage(url: url, width: 320, height: 240)
        let asset = try makeAsset(url)
        let analysis = try await CullingMediaInspector().analyzePhoto(asset: asset, url: url)
        XCTAssertEqual(analysis.sourceToken.fingerprint, asset.fingerprint)
        XCTAssertNotNil(analysis.perceptualHash)
        XCTAssertGreaterThan(analysis.luminanceVariance, 20)
        if let score = analysis.aestheticScore {
            XCTAssertTrue((-1...1).contains(score))
        } else {
            XCTAssertTrue(analysis.limitations.contains { $0.contains("审美分析") })
        }
        XCTAssertTrue(analysis.limitations.contains { $0.contains("不代表") })
    }

    func testSimilarityGroupsExcludeUniformImagesAndTransitiveChains() {
        let metadata = CullingPhotoMetadata(pixelWidth: 400, pixelHeight: 300, orientation: 1,
            captureDate: nil, camera: nil, format: "public.png", isRaw: false, limitations: [])
        func analysis(_ hash: UInt64?, variance: Double = 100) -> CullingPhotoAnalysis {
            CullingPhotoAnalysis(sourceToken: CullingSourceToken(assetID: "asset", fingerprint: "fp", verifiedAt: Date()),
                metadata: metadata, aestheticScore: nil, isUtility: nil,
                perceptualHash: hash, luminanceVariance: variance, limitations: [])
        }
        let groups = CullingMediaInspector.similarityGroups(analyses: [
            "a": analysis(0), "b": analysis(0b111111), "c": analysis(0b111111111111),
            "flat": analysis(0, variance: 0), "failed": analysis(nil)
        ])
        XCTAssertEqual(groups, [["a", "b"]])
    }

    func testVideoThumbnailUsesActualTimeAndPreferredTransform() async throws {
        let directory = try InspectionTestDirectory()
        let url = directory.url.appending(path: "rotated.mov")
        try await writeVideo(url: url)
        let asset = try makeAsset(url, kind: .video)
        let thumbnail = try await CullingMediaInspector().videoThumbnail(asset: asset, url: url,
            timeMS: 350, maximumPixelSize: 80)
        XCTAssertEqual(thumbnail.requestedTimeMS, 350)
        XCTAssertTrue([0, 200, 400, 600, 800].contains(thumbnail.actualTimeMS))
        XCTAssertNotEqual(thumbnail.actualTimeMS, thumbnail.requestedTimeMS)
        XCTAssertLessThanOrEqual(max(thumbnail.image.width, thumbnail.image.height), 80)
        XCTAssertLessThan(thumbnail.image.width, thumbnail.image.height)
        XCTAssertEqual(thumbnail.sourceToken.fingerprint, asset.fingerprint)
    }

    func testSequentialVideoSamplingPreservesActualTimesPixelsAndChecksEveryFrame() async throws {
        let directory = try InspectionTestDirectory(), url = directory.url.appending(path: "rotated.mov")
        try await writeVideo(url: url)
        let asset = try makeAsset(url, kind: .video)
        let inspector = CullingMediaInspector()
        let times = CullingAutoAnalyzer.sampleTimes(durationMS: asset.durationMS)
        var expected = [Data](), actual = [Data]()
        var referenceTimes = [Int64](), actualTimes = [Int64]()
        for ms in times {
            let frame = try await inspector.videoThumbnail(asset: asset, url: url, timeMS: ms, maximumPixelSize: 960)
            expected.append(try CullingAutoAnalyzer.jpeg(frame.image))
            referenceTimes.append(frame.actualTimeMS)
        }
        try await inspector.sampleVideo(asset: asset, url: url, times: times, maximumPixelSize: 960, reuse: true) { frame in
            actual.append(try CullingAutoAnalyzer.jpeg(frame.image))
            actualTimes.append(frame.actualTimeMS)
        }
        XCTAssertEqual(actualTimes, referenceTimes)
        XCTAssertEqual(actual, expected)
        var delivered = 0
        do {
            try await inspector.sampleVideo(asset: asset, url: url, times: times, maximumPixelSize: 960, reuse: true) { _ in
                delivered += 1
                if delivered == 1 { try Data([0, 1, 2]).write(to: url, options: .atomic) }
            }
            XCTFail("A retained decoder cannot serve a replaced source")
        } catch CullingInspectionError.sourceChanged { }
        XCTAssertEqual(delivered, 1)
    }

    private func makeAsset(_ url: URL, kind: MediaKind = .image) throws -> MediaAssetRecord {
        let snapshot = try FileFingerprint.snapshot(for: url)
        return MediaAssetRecord(id: UUID().uuidString, rootID: "synthetic-test", relativePath: url.lastPathComponent,
            standardizedPath: url.standardizedFileURL.path, fileSize: snapshot.fileSize,
            modificationDate: snapshot.modificationDate, durationMS: 1_000,
            videoTrackCount: kind == .video ? 1 : 0, audioTrackCount: 0, isPlayable: true,
            fingerprint: try FileFingerprint.lightFingerprint(for: url, snapshot: snapshot),
            status: .ready, errorMessage: nil, firstSeenAt: Date(), lastSeenAt: Date(), mediaKind: kind)
    }

    private func writeImage(url: URL, width: Int = 160, height: Int = 120,
        type: UTType = .png, properties: [CFString: Any] = [:]) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 0.7, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: width / 3, y: height / 3, width: width / 2, height: height / 2))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func writeVideo(url: URL) async throws {
        let width = 160, height = 90
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        XCTAssertTrue(writer.startWriting(), writer.error?.localizedDescription ?? "")
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<5 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            let pool = try XCTUnwrap(adaptor.pixelBufferPool)
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer), kCVReturnSuccess)
            let pixelBuffer = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer))
            memset(base, Int32(frame * 40), CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            XCTAssertTrue(adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 5)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
    }
}

private final class InspectionTestDirectory {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "culling-inspector-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}
