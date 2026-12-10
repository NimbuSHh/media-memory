import CoreGraphics
import Foundation
import ImageIO
@testable import MediaMemoryCore
import UniformTypeIdentifiers
import XCTest

final class CullingGroupingTests: XCTestCase {
    func testCaptureTimePreservesWallClockPrecisionAndExplicitOffset() throws {
        let wall = try XCTUnwrap(CullingCaptureTime.parse(localTime: "2026:10:29 12:00:00"))
        let precise = try XCTUnwrap(CullingCaptureTime.parse(localTime: "2026:10:29 12:00:00",
                                                             subsecond: "125", offset: "+08:00"))
        XCTAssertEqual(wall.clockDomain, "local-wall")
        XCTAssertEqual(wall.precision, 1)
        XCTAssertEqual(precise.clockDomain, "absolute")
        XCTAssertEqual(precise.precision, 0.001, accuracy: 0.0000001)
        XCTAssertEqual(wall.lowerBound - precise.lowerBound, 28_799.875, accuracy: 0.000001)
        XCTAssertNil(wall.interval(to: precise))
        XCTAssertNil(CullingCaptureTime.parse(localTime: "2026:02:30 12:00:00"))
        XCTAssertNil(CullingCaptureTime.parse(localTime: "2026:10:29 12:00:00", offset: "+25:00"))
        XCTAssertNil(CullingCaptureTime.parse(localTime: "2026:10:29 12:00:00", subsecond: "12x"))
    }

    func testSecondsOnlyBoundaryDoesNotPretendOneSecondMeansBurst() {
        let items = [item("a", number: 1), item("b", number: 2)]
        let seconds = [feature(items[0], hash: 0, time: 0, precision: 1),
                       feature(items[1], hash: 127, time: 1, precision: 1)]
        XCTAssertEqual(build(items, seconds).groups.map(\.memberIDs), [["a"], ["b"]])
        var sameSecond = seconds
        sameSecond[1].captureTime?.lowerBound = 0
        XCTAssertEqual(build(items, sameSecond).groups.map(\.memberIDs), [["a", "b"]])
    }

    func testExactIntervalBoundariesAndWideCandidateEvidence() {
        let items = [item("a", number: 1), item("b", number: 2)]
        var features = [feature(items[0], hash: 0, time: 0),
                        feature(items[1], hash: 1_023, time: 1.5)]
        let boundary = build(items, features)
        XCTAssertEqual(boundary.groups.map(\.memberIDs), [["a", "b"]])
        XCTAssertEqual(boundary.groups.first?.wideCandidateIDs, ["b"])
        features[1].captureTime?.lowerBound = 1.5001
        XCTAssertEqual(build(items, features).groups.count, 2)
        features[1].perceptualHash = 63
        features[1].captureTime?.lowerBound = 8
        XCTAssertEqual(build(items, features).groups.count, 1)
        features[1].captureTime?.lowerBound = 8.0001
        XCTAssertEqual(build(items, features).groups.count, 2)
    }

    func testThirtyFrameBurstSurvivesVisualSplitsAndLowTexture() {
        let items = (0..<30).map { item(String($0), number: $0 + 1) }
        let features = items.enumerated().map { i, item in
            feature(item, hash: i.isMultiple(of: 2) ? 0 : .max,
                    time: Double(i) * 0.1, variance: i == 15 ? 0 : 0.1)
        }
        let result = build(items, features)
        XCTAssertGreaterThan(result.groups.count, 20)
        XCTAssertEqual(result.burstScopes.count, 1)
        XCTAssertEqual(result.burstScopes[0].memberIDs, items.map(\.id))
        XCTAssertTrue(result.burstScopes[0].isAutomaticallyComparable)
    }

    func testBurstOverSixtyIsVisibleButNotAutomaticallyComparable() {
        let items = (0..<61).map { item(String($0), number: $0 + 1) }
        let features = items.enumerated().map { feature($0.element, hash: 0, time: Double($0.offset) * 0.1) }
        let scope = build(items, features).burstScopes.first
        XCTAssertEqual(scope?.memberIDs.count, 61)
        XCTAssertEqual(scope?.requiresManualWindow, true)
        XCTAssertEqual(scope?.isAutomaticallyComparable, false)
    }

    func testRepresentativeAndPreviousMemberBothMustMatch() {
        let items = (1...4).map { item(String($0), number: $0) }
        // Each adjacent pair can be close while the last frame drifts away from the representative.
        let hashes: [UInt64] = [0, 63, 4_095, 4_095]
        let features = zip(items, hashes).map { feature($0.0, hash: $0.1) }
        XCTAssertEqual(build(items, features).groups.map(\.memberIDs), [["1", "2"], ["3", "4"]])
    }

    func testUnknownTimeRequiresConsecutiveNumberAndSamePrefix() {
        let items = [item("a", number: 9), item("b", number: 10), item("c", number: 12),
                     item("d", number: 13, prefix: "OTHER_")]
        let features = items.map { feature($0, hash: 0) }
        XCTAssertEqual(build(items, features).groups.map(\.memberIDs), [["a", "b"], ["c"], ["d"]])
    }

    func testLowTextureAspectAndStaleFeatureCannotAutoGroup() {
        let items = (1...5).map { item(String($0), number: $0) }
        var features = items.map { feature($0, hash: 0, time: 0) }
        features[1].normalizedLuminanceVariance = 0.002
        features[2].displayWidth = 1_000; features[2].displayHeight = 1_500
        features[3].sourceFingerprint = "old"
        features[4].normalizedLuminanceVariance = .nan
        XCTAssertEqual(build(items, features).groups.count, 5)
    }

    func testSourceCameraAndLargeFileJumpAreBoundaries() {
        let items = [item("a", number: 1), item("b", number: 30),
                     item("c", number: 31, root: "other"),
                     item("d", number: 32), item("e", number: 33)]
        var features = items.map { feature($0, hash: 0, time: 0) }
        features[3].cameraSerial = "camera-one"; features[4].cameraSerial = "camera-two"
        XCTAssertEqual(build(items, features).groups.count, 5)
    }

    func testClockResetAndClockDomainChangeAreNotHiddenBySorting() {
        let items = (1...4).map { item(String($0), number: $0) }
        var features = [feature(items[0], hash: 0, time: 20), feature(items[1], hash: 0, time: 21),
                        feature(items[2], hash: 0, time: 1), feature(items[3], hash: 0, time: 2)]
        XCTAssertEqual(build(items, features).groups.map(\.memberIDs), [["1", "2"], ["3", "4"]])
        features[3].captureTime?.clockDomain = "absolute"
        XCTAssertEqual(build(items, features).groups.map(\.memberIDs), [["1", "2"], ["3"], ["4"]])
    }

    func testDuplicateNumbersDoNotEnableWideGrouping() {
        let a = item("a", number: 1)
        var b = item("b", number: 1)
        b.asset.standardizedPath = "/shoot/IMG_1.raw"; b.asset.relativePath = "IMG_1.raw"
        let features = [feature(a, hash: 0, time: 0), feature(b, hash: 127, time: 0)]
        XCTAssertEqual(build([a, b], features).groups.count, 2)
    }

    func testManualSplitDoesNotAbsorbNewFramesAndPreservesUnchangedSources() throws {
        var items = (1...4).map { item(String($0), number: $0) }
        var features = items.map { feature($0, hash: 0, time: 0) }
        let initial = build(items, features)
        let fixed = try CullingGrouping.fixing(group: initial.groups[0],
            memberGroups: [["1"], ["2", "3", "4"]], items: items)
        items.append(item("5", number: 5)); features.append(feature(items[4], hash: 0, time: 0))
        let appended = build(items, features, fixed: fixed, previous: initial)
        XCTAssertEqual(Set(appended.groups.map { Set($0.memberIDs) }), [Set(["1"]), Set(["2", "3", "4"]), Set(["5"])])
        items[1].asset.fingerprint = "v2"
        let changed = build(items, features, fixed: fixed, previous: appended)
        XCTAssertEqual(changed.staleFixedMemberIDs, ["2"])
        XCTAssertTrue(changed.groups.contains { $0.isFixed && $0.memberIDs == ["3", "4"] })
        XCTAssertTrue(changed.groups.contains { $0.memberIDs == ["2"] })
        XCTAssertThrowsError(try CullingGrouping.fixing(group: initial.groups[0],
            memberGroups: [["1"], ["2", "3", "4"]], items: items))
    }

    func testRescoringAndInputPermutationKeepGroupIDsAndRevisions() {
        var items = (1...8).map { item(String($0), number: $0) }
        let features = items.enumerated().map { feature($0.element, hash: 0, time: Double($0.offset) * 0.1) }
        let first = build(items, features)
        items[0].annotation = CullingAnnotation(grade: 5, sourceFingerprint: "v1")
        let again = build(Array(items.reversed()), Array(features.reversed()), previous: first)
        XCTAssertEqual(first, again)
        let addition = item("9", number: 9)
        items.append(addition)
        let appended = build(items, features + [feature(addition, hash: 0, time: 0.8)], previous: again)
        XCTAssertEqual(appended.groups.first?.id, first.groups.first?.id)
        XCTAssertEqual(appended.groups.first?.revision, (first.groups.first?.revision ?? 0) + 1)
        XCTAssertNotEqual(appended.burstScopes.first?.revision, first.burstScopes.first?.revision)
    }

    func testVideoIsStandaloneAndDoesNotBreakBurst() {
        var items = (1...8).map { item(String($0), number: $0) }
        let features = items.enumerated().map { feature($0.element, hash: 0, time: Double($0.offset) * 0.1) }
        var video = item("video", number: 4); video.asset.mediaKind = .video
        items.insert(video, at: 4)
        let result = build(items, features)
        XCTAssertTrue(result.groups.contains { $0.memberIDs == ["video"] })
        XCTAssertEqual(result.burstScopes.first?.memberIDs.count, 8)
    }

    func testManualScopeSupportsSixtyAndRejectsDuplicatesVideoAndOverflow() throws {
        let items = (1...60).map { item(String($0), number: $0) }
        let scope = try CullingGrouping.manualScope(batchID: "batch", items: Array(items.reversed()))
        XCTAssertEqual(scope.memberIDs, items.map(\.id))
        XCTAssertEqual(try JSONDecoder().decode(CullingGroupingScope.self, from: JSONEncoder().encode(scope)), scope)
        XCTAssertThrowsError(try CullingGrouping.manualScope(batchID: "batch", items: [items[0], items[0]]))
        XCTAssertThrowsError(try CullingGrouping.manualScope(batchID: "batch", items: items + [item("61", number: 61)]))
        var video = items[0]; video.asset.mediaKind = .video
        XCTAssertThrowsError(try CullingGrouping.manualScope(batchID: "batch", items: [video, items[1]]))
    }

    func testSnapshotCodableRoundTripAndMetadataFailureHasTerminalState() throws {
        let items = (1...8).map { item(String($0), number: $0) }
        var features = items.enumerated().map { feature($0.element, hash: 0, time: Double($0.offset) * 0.1) }
        features[4].state = .metadataOnly; features[4].perceptualHash = nil
        let snapshot = build(items, features)
        XCTAssertEqual(snapshot.burstScopes.first?.memberIDs.count, 8)
        XCTAssertTrue(snapshot.groups.contains { $0.memberIDs == ["5"] })
        XCTAssertEqual(try JSONDecoder().decode(CullingGroupingSnapshot.self, from: JSONEncoder().encode(snapshot)), snapshot)
    }

    func testInspectorExtractsGroupingWithoutScoreAndUsesNormalizedVariance() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("grouping-feature-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("IMG_1.jpg")
        let context = try XCTUnwrap(CGContext(data: nil, width: 200, height: 120, bitsPerComponent: 8,
            bytesPerRow: 800, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 0, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 100, y: 0, width: 100, height: 120))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:10:29 12:00:00",
                kCGImagePropertyExifSubsecTimeOriginal: "125",
                kCGImagePropertyExifOffsetTimeOriginal: "+08:00",
                kCGImagePropertyExifBodySerialNumber: "fixture-camera"
            ]
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let snapshot = try FileFingerprint.snapshot(for: url)
        let asset = MediaAssetRecord(id: "photo", rootID: "synthetic", relativePath: url.lastPathComponent,
            standardizedPath: url.path, fileSize: snapshot.fileSize, modificationDate: snapshot.modificationDate,
            durationMS: 0, videoTrackCount: 0, audioTrackCount: 0, isPlayable: true,
            fingerprint: try FileFingerprint.lightFingerprint(for: url, snapshot: snapshot), status: .ready,
            errorMessage: nil, firstSeenAt: Date(), lastSeenAt: Date(), mediaKind: .image)
        let feature = try await CullingMediaInspector().groupingFeature(asset: asset, url: url)
        XCTAssertEqual(feature.state, .ready)
        XCTAssertEqual(feature.cameraSerial, "fixture-camera")
        XCTAssertEqual(feature.captureTime?.clockDomain, "absolute")
        XCTAssertEqual(feature.displayWidth, 120); XCTAssertEqual(feature.displayHeight, 200)
        let variance = try XCTUnwrap(feature.normalizedLuminanceVariance)
        XCTAssertGreaterThan(variance, 0.002); XCTAssertLessThanOrEqual(variance, 0.25)
        XCTAssertNotNil(feature.perceptualHash)
        XCTAssertEqual(feature.sourceFingerprint, asset.fingerprint)
    }

    private func build(_ items: [CullingItem], _ features: [CullingGroupingFeature],
                       fixed: [CullingFixedPartition] = [], previous: CullingGroupingSnapshot? = nil) -> CullingGroupingSnapshot {
        CullingGrouping.build(batchID: "batch", items: items, features: features,
                              fixedPartitions: fixed, previous: previous)
    }

    private func item(_ id: String, number: Int, prefix: String = "IMG_", root: String = "root") -> CullingItem {
        let name = "\(prefix)\(number).jpg"
        let asset = MediaAssetRecord(id: id, rootID: root, relativePath: name, standardizedPath: "/shoot/\(name)",
            fileSize: 100, modificationDate: Date(timeIntervalSince1970: 1), durationMS: 0,
            videoTrackCount: 0, audioTrackCount: 0, isPlayable: true, fingerprint: "v1", status: .ready,
            errorMessage: nil, firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1),
            mediaKind: .image, pixelWidth: 1_500, pixelHeight: 1_000)
        return CullingItem(asset: CullingAssetSnapshot(asset), annotation: CullingAnnotation(),
                           review: CullingReview(), suggestion: nil, isAvailable: true)
    }
    private func feature(_ item: CullingItem, hash: UInt64, time: Double? = nil,
                         precision: Double = 0, variance: Double = 0.1) -> CullingGroupingFeature {
        CullingGroupingFeature(assetID: item.id, sourceFingerprint: item.asset.fingerprint,
            captureTime: time.map { CullingCaptureTime(lowerBound: $0, precision: precision) },
            displayWidth: 1_500, displayHeight: 1_000, perceptualHash: hash,
            normalizedLuminanceVariance: variance)
    }
}
