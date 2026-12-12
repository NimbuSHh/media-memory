import CryptoKit
import Foundation

struct MediaFileSnapshot: Equatable, Sendable {
    let fileSize: Int64
    let modificationDate: Date
    let fileIdentifier: String?
}

enum FileFingerprint {
    private static let sampleSize = 64 * 1_024

    static func snapshot(for url: URL) throws -> MediaFileSnapshot {
        // URL retains resource values, including values prefetched by directory
        // enumeration. Every stability check must read the filesystem again.
        var freshURL = url
        freshURL.removeAllCachedResourceValues()
        let values = try freshURL.resourceValues(forKeys: [
            .fileSizeKey,
            .contentModificationDateKey,
            .fileResourceIdentifierKey,
            .isRegularFileKey
        ])
        guard values.isRegularFile == true,
              let fileSize = values.fileSize,
              let modificationDate = values.contentModificationDate else {
            throw MediaScanError.invalidRegularFile(url.path)
        }
        return MediaFileSnapshot(
            fileSize: Int64(fileSize),
            modificationDate: modificationDate,
            fileIdentifier: values.fileResourceIdentifier.map { String(describing: $0) }
        )
    }

    static func lightFingerprint(for url: URL, snapshot: MediaFileSnapshot) throws -> String {
        var input = metadata(snapshot: snapshot)
        input.append(try sampledBytes(for: url, snapshot: snapshot))
        return digest(input)
    }

    /// Identifies the copied bytes without depending on filesystem timestamp
    /// precision, which can differ between NAS and local volumes.
    static func sampledContentFingerprint(
        for url: URL,
        snapshot: MediaFileSnapshot
    ) throws -> String {
        var input = Data("\(snapshot.fileSize)|".utf8)
        input.append(try sampledBytes(for: url, snapshot: snapshot))
        return digest(input)
    }

    /// 两种摘要使用完全相同的首尾字节。在同一校验点只打开一次源文件，
    /// 复制后的独立取样与本地全量回读仍分别执行。
    static func fingerprints(
        for url: URL, snapshot: MediaFileSnapshot
    ) throws -> (light: String, content: String) {
        let bytes = try sampledBytes(for: url, snapshot: snapshot)
        let light = digest(metadata(snapshot: snapshot) + bytes)
        let content = digest(Data("\(snapshot.fileSize)|".utf8) + bytes)
        return (light, content)
    }

    private static func sampledBytes(
        for url: URL,
        snapshot: MediaFileSnapshot
    ) throws -> Data {
        var input = Data()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        if let prefix = try handle.read(upToCount: sampleSize) {
            input.append(prefix)
        }
        if snapshot.fileSize > Int64(sampleSize) {
            let offset = UInt64(max(0, snapshot.fileSize - Int64(sampleSize)))
            try handle.seek(toOffset: offset)
            if let suffix = try handle.read(upToCount: sampleSize) {
                input.append(suffix)
            }
        }
        return input
    }

    private static func metadata(snapshot: MediaFileSnapshot) -> Data {
        Data(
            "\(snapshot.fileSize)|\(snapshot.modificationDate.timeIntervalSince1970)"
                .utf8
        )
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
