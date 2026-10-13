import Foundation
import MediaMemoryCore
import XCTest

final class MediaScannerConcurrencyTests: XCTestCase {
    @MainActor
    func testCancelledEnumerationFromMainActorStopsBeforeFilesystemAccess() async {
        let task = Task {
            try await MediaScanner().enumerateRoot(
                rootURL: URL(fileURLWithPath: "/not-a-media-memory-root", isDirectory: true)
            )
        }
        // This task cannot start on the main actor until the test yields. The
        // concurrent enumeration must inherit cancellation across the hop.
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("已取消的目录枚举不应继续")
        } catch is CancellationError {
            // A filesystem error would mean cancellation was lost.
        } catch {
            XCTFail("应在读取目录前响应取消，实际：\(error)")
        }
    }
}
