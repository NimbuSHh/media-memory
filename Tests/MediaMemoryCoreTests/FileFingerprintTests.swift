import Foundation
@testable import MediaMemoryCore
import XCTest

final class FileFingerprintTests: XCTestCase {
    func testRepeatedSnapshotUsesCurrentSizeAndModificationDate() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "media-memory-fingerprint-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 1, count: 100).write(to: url)
        let firstDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: firstDate], ofItemAtPath: url.path)
        let before = try FileFingerprint.snapshot(for: url)

        try Data(repeating: 2, count: 200).write(to: url)
        let secondDate = firstDate.addingTimeInterval(60)
        try FileManager.default.setAttributes([.modificationDate: secondDate], ofItemAtPath: url.path)
        let after = try FileFingerprint.snapshot(for: url)

        XCTAssertEqual(before.fileSize, 100)
        XCTAssertEqual(after.fileSize, 200)
        XCTAssertEqual(after.modificationDate, secondDate)
        XCTAssertNotEqual(before, after)
    }

    func testSnapshotDoesNotAcceptDeletedFileFromURLCache() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "media-memory-fingerprint-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([1, 2, 3]).write(to: url)
        _ = try FileFingerprint.snapshot(for: url)
        try FileManager.default.removeItem(at: url)

        XCTAssertThrowsError(try FileFingerprint.snapshot(for: url))
    }
}
