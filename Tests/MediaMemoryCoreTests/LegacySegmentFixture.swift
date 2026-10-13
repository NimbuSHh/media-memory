import Foundation
@testable import MediaMemoryCore

extension MediaDatabase {
    /// Explicitly model a library written by the historical fixed-range
    /// segmenter. Production scans no longer create these rows. Migration,
    /// rollback, and isolated evidence tests use this fixture deliberately.
    func seedLegacySegmentsForTesting() throws {
        try connection.inTransaction {
            let query = try connection.prepare(
                """
                SELECT a.id, a.duration_ms
                FROM media_asset a
                WHERE a.media_kind = 'video' AND a.status = 'ready'
                  AND a.invalidated_at IS NULL AND a.is_excluded = 0
                  AND a.duration_ms > 0
                  AND NOT EXISTS (SELECT 1 FROM segment s WHERE s.asset_id = a.id)
                  AND NOT EXISTS (
                    SELECT 1 FROM job j WHERE j.asset_id = a.id AND j.kind = 'segment_asset'
                  )
                ORDER BY a.id
                """
            )
            var assets: [(String, Int64)] = []
            while try query.step(), let id = query.text(at: 0) {
                assets.append((id, query.integer(at: 1)))
            }
            for (assetID, durationMS) in assets {
                for (ordinal, startMS) in stride(from: Int64(0), to: durationMS, by: 20_000).enumerated() {
                    let insert = try connection.prepare(
                        """
                        INSERT INTO segment (
                            id, asset_id, ordinal, start_ms, end_ms,
                            segmentation_version, segmentation_run_id, is_active
                        ) VALUES (?, ?, ?, ?, ?, 1, NULL, 1)
                        """
                    )
                    try insert.bind(.text("\(assetID):v1:\(ordinal)"), at: 1)
                    try insert.bind(.text(assetID), at: 2)
                    try insert.bind(.integer(Int64(ordinal)), at: 3)
                    try insert.bind(.integer(startMS), at: 4)
                    try insert.bind(.integer(min(startMS + 20_000, durationMS)), at: 5)
                    _ = try insert.step()
                }
            }
        }
    }
}
