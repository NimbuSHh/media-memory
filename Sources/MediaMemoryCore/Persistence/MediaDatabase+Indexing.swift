import Foundation

public enum MediaDatabaseDerivationError: Error, LocalizedError, Sendable {
    case missingTarget
    case sourceChanged
    case invalidVector
    case staleClaim
    case descriptionInputChanged
    case evidenceInputChanged

    public var errorDescription: String? {
        switch self {
        case .missingTarget:
            "待处理片段已经不存在。"
        case .sourceChanged:
            "处理期间源视频发生了变化；结果已丢弃，请重新扫描。"
        case .invalidVector:
            "数据库中的向量数据无效。"
        case .staleClaim:
            "任务认领已经失效；陈旧执行结果已丢弃。"
        case .evidenceInputChanged:
            "处理期间可复用的旧证据发生变化，请从当前版本重新处理。"
        case .descriptionInputChanged:
            "描述生成期间片段证据发生了变化；旧描述已丢弃。"
        }
    }
}

extension MediaDatabase {
    /// Shared eligibility for background work. A retained rollback generation
    /// stays readable, but must never own the processing queue again.
    /// Queries using this expression must name their segment alias `s`.
    static let processableSegmentSQL = """
        (
            s.is_active = 1
            OR EXISTS (
                SELECT 1 FROM derivation_run sr
                WHERE sr.id = s.segmentation_run_id
                  AND sr.kind = 'segmentation' AND sr.status = 'running'
            )
        )
        AND NOT (
            s.segmentation_run_id IS NULL
            AND EXISTS (
                SELECT 1 FROM job sj
                WHERE sj.asset_id = s.asset_id AND sj.kind = 'segment_asset'
            )
        )
        """

    /// Asset jobs have no segment. Segment jobs use the same generation gate
    /// for scheduling, claiming, retries, and cache retention.
    /// Queries using this expression must name their job alias `j`.
    static let processableJobSQL = """
        (
            j.kind = 'segment_asset'
            OR EXISTS (
                SELECT 1 FROM segment s
                WHERE s.id = j.segment_id AND (\(processableSegmentSQL))
            )
        )
        """

    /// Also repairs queues left by older builds. Cancelling a running job
    /// invalidates its claim without discarding its previously committed data.
    func retireUnprocessableSegmentJobs(assetID: String? = nil, now: Date) throws {
        let statement = try connection.prepare(
            """
            UPDATE job AS j
            SET status = 'cancelled', checkpoint_json = ?,
                error_message = NULL, updated_at = ?
            WHERE j.kind IN ('index_segment', 'describe_segment')
              AND j.status IN ('pending', 'running')
              \(assetID == nil ? "" : "AND j.asset_id = ?")
              AND NOT (\(Self.processableJobSQL))
            """
        )
        try statement.bind(.text(checkpoint(stage: "generation_retired")), at: 1)
        try statement.bind(.real(now.timeIntervalSince1970), at: 2)
        if let assetID { try statement.bind(.text(assetID), at: 3) }
        _ = try statement.step()
    }

    // A description with private frame files is still a running, revision-checked
    // job. Only source scheduling may ignore it. Recovery resets its checkpoint.
    static let framesReadyStage = "description_frames_ready"

    /// One asset owns the original-media slot at a time. A running
    /// asset remains sticky; otherwise the pending asset from the first
    /// library in processing order wins (library_root.processing_rank, then
    /// path order as tie-break within a library).
    func activeProcessingAssetID() throws -> String? {
        let running = try connection.prepare(
            """
            SELECT j.asset_id
            FROM job j
            LEFT JOIN media_asset a ON a.id = j.asset_id
            WHERE j.asset_id IS NOT NULL
              AND j.kind IN ('segment_asset', 'index_segment', 'describe_segment')
              AND j.status = 'running'
              AND (j.kind <> 'describe_segment' OR j.checkpoint_json IS NOT ?)
              AND \(Self.processableJobSQL)
            ORDER BY coalesce(a.relative_path, '') COLLATE NOCASE,
                     coalesce(a.standardized_path, '') COLLATE NOCASE,
                     j.asset_id
            LIMIT 1
            """
        )
        try running.bind(.text(checkpoint(stage: Self.framesReadyStage)), at: 1)
        if try running.step() {
            return running.text(at: 0)
        }

        return try nextPendingAssetID()
    }

    /// 预取不认领任务，也不跨库唤醒离线源。只在最后一个描述已经脱离原片后
    /// 允许覆盖本地副本。实际认领时仍按当时的队列顺序选择。
    func nextSourceForPrefetch(after target: SegmentIndexTarget) throws -> MediaAssetRecord? {
        try connection.inReadTransaction {
            let check = try connection.prepare(
                """
                SELECT j.id, j.attempt_count, j.segment_id, j.status, j.kind
                FROM job j WHERE j.asset_id = ? AND j.status IN ('pending', 'running')
                  AND j.kind IN ('segment_asset','index_segment','describe_segment')
                  AND \(Self.processableJobSQL)
                LIMIT 2
                """
            )
            try check.bind(.text(target.asset.id), at: 1)
            guard try check.step(),
                  check.text(at: 0) == target.job.id,
                  check.integer(at: 1) == Int64(target.job.attemptCount),
                  check.text(at: 2) == target.segment.id,
                  check.text(at: 3) == "running", check.text(at: 4) == "describe_segment",
                  try !check.step(),
                  let next = try nextPendingAssetID(), next != target.asset.id,
                  let asset = try asset(id: next), asset.rootID == target.asset.rootID else { return nil }
            let pending = try connection.prepare(
                "SELECT 1 FROM job WHERE asset_id = ? AND kind = 'segment_asset' AND status = 'pending'"
            )
            try pending.bind(.text(next), at: 1)
            return try pending.step() ? asset : nil
        }
    }

    private func nextPendingAssetID() throws -> String? {
        let pending = try connection.prepare(
            """
            SELECT a.id
            FROM media_asset a
            JOIN library_root r ON r.id = a.root_id
            WHERE a.status = 'ready'
              AND a.invalidated_at IS NULL
              AND a.is_excluded = 0
              AND a.id IN (
                  SELECT j.asset_id FROM job j
                  WHERE j.kind IN ('segment_asset', 'index_segment', 'describe_segment')
                    AND j.status = 'pending'
                    AND \(Self.processableJobSQL)
              )
            ORDER BY r.processing_rank,
                     a.relative_path COLLATE NOCASE,
                     a.standardized_path COLLATE NOCASE,
                     a.id
            LIMIT 1
            """
        )
        guard try pending.step() else { return nil }
        return pending.text(at: 0)
    }

    public func hasActiveProcessingWork(
        assetID: String,
        requiresEvidence: Bool,
        requiresDescriptions: Bool,
        sourceOnly: Bool = false
    ) throws -> Bool {
        let detached: SQLiteValue = sourceOnly ? .text(checkpoint(stage: Self.framesReadyStage)) : .null
        let statement = try connection.prepare(
            """
            SELECT 1
            FROM job j
            WHERE j.asset_id = ?
              AND j.kind IN ('segment_asset', 'index_segment', 'describe_segment')
              AND j.status = 'running'
              AND (?2 IS NULL OR j.kind <> 'describe_segment' OR j.checkpoint_json IS NOT ?2)
              AND \(Self.processableJobSQL)
            LIMIT 1
            """
        )
        try statement.bind(.text(assetID), at: 1)
        try statement.bind(detached, at: 2)
        if try statement.step() { return true }

        let asset = try connection.prepare(
            """
            SELECT status = 'ready' AND invalidated_at IS NULL AND is_excluded = 0
            FROM media_asset
            WHERE id = ?
            LIMIT 1
            """
        )
        try asset.bind(.text(assetID), at: 1)
        guard try asset.step(), asset.integer(at: 0) != 0 else {
            // An unavailable source cannot make progress. A running reader was
            // handled above; once it exits, retaining the cache has no benefit.
            return false
        }

        let pending = try connection.prepare(
            """
            SELECT 1
            FROM job j
            WHERE j.asset_id = ?
              AND j.kind IN ('segment_asset', 'index_segment', 'describe_segment')
              AND j.status = 'pending'
              AND \(Self.processableJobSQL)
            LIMIT 1
            """
        )
        try pending.bind(.text(assetID), at: 1)
        if try pending.step() { return true }

        let segmentation = try connection.prepare(
            """
            SELECT status
            FROM job
            WHERE asset_id = ? AND kind = 'segment_asset'
            LIMIT 1
            """
        )
        try segmentation.bind(.text(assetID), at: 1)
        guard try segmentation.step(),
              let statusText = segmentation.text(at: 0),
              let status = JobStatus(rawValue: statusText) else {
            return false
        }
        switch status {
        case .pending, .running:
            return true
        case .failed, .cancelled:
            return false
        case .succeeded:
            break
        }
        guard requiresEvidence else { return false }

        // A temporarily missing downstream job means reconciliation has not
        // finished, not that the video is complete. Failed evidence is terminal
        // and intentionally does not require a description.
        let incomplete = try connection.prepare(
            """
            SELECT 1
            FROM segment s
            LEFT JOIN job evidence
              ON evidence.segment_id = s.id AND evidence.kind = 'index_segment'
            LEFT JOIN job description
              ON description.segment_id = s.id AND description.kind = 'describe_segment'
            WHERE s.asset_id = ?
              AND (\(Self.processableSegmentSQL))
              AND (
                evidence.id IS NULL
                OR evidence.status IN ('pending', 'running')
                OR (
                    evidence.status = 'succeeded'
                    AND ? = 1
                    AND (
                        description.id IS NULL
                        OR description.status = 'pending'
                        OR (description.status = 'running'
                            AND (?3 IS NULL OR description.checkpoint_json IS NOT ?3))
                    )
                )
              )
            LIMIT 1
            """
        )
        try incomplete.bind(.text(assetID), at: 1)
        try incomplete.bind(.integer(requiresDescriptions ? 1 : 0), at: 2)
        try incomplete.bind(detached, at: 3)
        return try incomplete.step()
    }

    /// 仅 reconcile 视频配方的兼容入口：图片资产存在的库必须走
    /// `inputVersionByKind:` 全量入口，否则图片向量会被永久判旧。
    public func reconcileIndexJobs(
        embeddingModelID: String,
        inputVersion: String,
        now: Date = Date()
    ) throws {
        try reconcileIndexJobs(
            embeddingModelID: embeddingModelID,
            inputVersionByKind: [.video: inputVersion],
            now: now
        )
    }

    /// 每种媒体类型按各自的建库配方身份 reconcile：图片配方不含 ASR/
    /// 对齐模型，视频配方变更不影响图片向量，反之亦然。
    /// 每个类型一个事务，互相独立提交。
    public func reconcileIndexJobs(
        embeddingModelID: String,
        inputVersionByKind: [MediaKind: String],
        now: Date = Date()
    ) throws {
        for kind in MediaKind.allCases {
            guard let inputVersion = inputVersionByKind[kind] else { continue }
            try reconcileIndexJobs(
                forKind: kind,
                embeddingModelID: embeddingModelID,
                inputVersion: inputVersion,
                now: now
            )
        }
    }

    private func reconcileIndexJobs(
        forKind kind: MediaKind,
        embeddingModelID: String,
        inputVersion: String,
        now: Date
    ) throws {
        try connection.inTransaction {
            try retireUnprocessableSegmentJobs(now: now)
            let invalidate = try connection.prepare(
                """
                UPDATE job
                SET status = 'pending', checkpoint_json = ?, error_message = NULL, updated_at = ?
                WHERE kind = 'index_segment'
                  AND status <> 'running'
                  AND segment_id IN (
                      SELECT e.segment_id
                      FROM segment_embedding e
                      JOIN segment s ON s.id = e.segment_id
                      JOIN media_asset a ON a.id = s.asset_id
                      WHERE a.media_kind = ?
                        AND (e.model_id <> ? OR e.input_version <> ?)
                        AND (\(Self.processableSegmentSQL))
                  )
                """
            )
            try invalidate.bind(.text(checkpoint(stage: "model_changed")), at: 1)
            try invalidate.bind(.real(now.timeIntervalSince1970), at: 2)
            try invalidate.bind(.text(kind.rawValue), at: 3)
            try invalidate.bind(.text(embeddingModelID), at: 4)
            try invalidate.bind(.text(inputVersion), at: 5)
            _ = try invalidate.step()

            let enqueue = try connection.prepare(
                """
                INSERT INTO job (
                    id, asset_id, segment_id, kind, status, attempt_count,
                    checkpoint_json, error_message, created_at, updated_at
                )
                SELECT lower(hex(randomblob(16))), s.asset_id, s.id,
                       'index_segment', 'pending', 0, ?, NULL, ?, ?
                FROM segment s
                JOIN media_asset a ON a.id = s.asset_id
                LEFT JOIN segment_embedding e
                    ON e.segment_id = s.id
                   AND e.model_id = ?
                   AND e.input_version = ?
                LEFT JOIN job j
                    ON j.segment_id = s.id AND j.kind = 'index_segment'
                WHERE a.status = 'ready'
                  AND a.invalidated_at IS NULL
                  AND a.is_excluded = 0
                  AND a.media_kind = ?
                  AND (\(Self.processableSegmentSQL))
                  AND e.segment_id IS NULL
                  AND j.id IS NULL
                """
            )
            try enqueue.bind(.text(checkpoint(stage: "queued")), at: 1)
            try enqueue.bind(.real(now.timeIntervalSince1970), at: 2)
            try enqueue.bind(.real(now.timeIntervalSince1970), at: 3)
            try enqueue.bind(.text(embeddingModelID), at: 4)
            try enqueue.bind(.text(inputVersion), at: 5)
            try enqueue.bind(.text(kind.rawValue), at: 6)
            _ = try enqueue.step()
        }
    }

    /// 应用级后台协调器在确认旧进程已不存在后显式调用一次。
    /// 在线 reconcile 永远不会回收仍在运行的任务。
    public func recoverInterruptedJobs(kind: JobKind, now: Date = Date()) throws {
        let statement = try connection.prepare(
            """
            UPDATE job
            SET status = 'pending', checkpoint_json = ?, error_message = NULL, updated_at = ?
            WHERE kind = ? AND status = 'running'
            """
        )
        try statement.bind(.text(checkpoint(stage: "recovered")), at: 1)
        try statement.bind(.real(now.timeIntervalSince1970), at: 2)
        try statement.bind(.text(kind.rawValue), at: 3)
        _ = try statement.step()
    }

    /// Checks whether a claimed target is still eligible for background input
    /// reads. Used after a filesystem read fails to distinguish a concurrently
    /// confirmed missing/deleted asset from a genuine processing failure.
    public func isIndexTargetAvailable(
        assetID: String,
        sourceFingerprint: String
    ) throws -> Bool {
        let statement = try connection.prepare(
            """
            SELECT 1 FROM media_asset
            WHERE id = ? AND fingerprint = ? AND status = 'ready'
              AND invalidated_at IS NULL AND is_excluded = 0
            """
        )
        try statement.bind(.text(assetID), at: 1)
        try statement.bind(.text(sourceFingerprint), at: 2)
        return try statement.step()
    }

    /// Changes whenever another SQLite connection commits. Search uses this to
    /// reject multi-phase semantic reads that crossed a writer commit.
    public func dataVersion() throws -> Int64 {
        let statement = try connection.prepare("PRAGMA data_version")
        guard try statement.step() else { return 0 }
        return statement.integer(at: 0)
    }

    /// Literal candidates and their playback/evidence context must come from one
    /// WAL snapshot; otherwise a rescan could bind old evidence to a new source.
    public func literalSearchSnapshot(
        query: String,
        limit: Int
    ) throws -> LiteralSearchSnapshot {
        try connection.inReadTransaction {
            let matches = try literalSearch(query: query, limit: limit)
            var contexts: [String: SegmentSearchContext] = [:]
            for segmentID in Set(matches.map(\.segmentID)) {
                contexts[segmentID] = try searchContext(segmentID: segmentID)
            }
            return LiteralSearchSnapshot(matches: matches, contexts: contexts)
        }
    }

    public func claimNextIndexJob(
        restrictToAssetID: String? = nil,
        now: Date = Date()
    ) throws -> JobClaim {
        try claimNextJob(
            kind: .indexSegment,
            requiresEmbedding: false,
            restrictToAssetID: restrictToAssetID,
            now: now
        )
    }

    /// 描述车道的任务认领；只处理当前仍有有效向量的片段。
    public func claimNextDescribeJob(
        restrictToAssetID: String? = nil,
        now: Date = Date()
    ) throws -> JobClaim {
        try claimNextJob(
            kind: .describeSegment,
            requiresEmbedding: true,
            restrictToAssetID: restrictToAssetID,
            now: now
        )
    }

    /// 供证据车道按全局队列顺序预读下一个任务，不改变任务状态，
    /// 也不认领任务或影响描述车道。
    public func peekNextIndexJob(restrictToAssetID: String? = nil) throws -> SegmentIndexTarget? {
        guard let activeAssetID = try restrictToAssetID ?? activeProcessingAssetID() else {
            return nil
        }
        guard let row = try selectNextJob(
            kind: "index_segment",
            requiresEmbedding: false,
            restrictAssetID: activeAssetID
        ) else { return nil }
        return SegmentIndexTarget(
            job: IndexJobRecord(
                id: row.jobID,
                assetID: row.assetID,
                segmentID: row.segmentID,
                status: .pending,
                attemptCount: row.attemptCount,
                stage: nil,
                errorMessage: nil,
                createdAt: row.createdAt,
                updatedAt: row.createdAt
            ),
            asset: row.asset,
            segment: row.segment,
            descriptionInputRevision: nil
        )
    }

    private struct NextJobRow {
        let jobID: String
        let assetID: String
        let segmentID: String
        let attemptCount: Int
        let createdAt: Date
        let asset: MediaAssetRecord
        let segment: SegmentRecord
        let descriptionInputRevision: String?
    }

    /// 两条业务车道各自只认领自己的任务。共享资源由模型运行时仲裁，
    /// 不通过任务状态或视频门互相阻塞。
    private func claimNextJob(
        kind: JobKind,
        requiresEmbedding: Bool,
        restrictToAssetID: String?,
        now: Date
    ) throws -> JobClaim {
        try connection.inTransaction {
            guard let activeAssetID = try restrictToAssetID ?? activeProcessingAssetID() else {
                return .idle
            }
            guard let row = try selectNextJob(
                kind: kind.rawValue,
                requiresEmbedding: requiresEmbedding,
                restrictAssetID: activeAssetID
            ) else {
                return .idle
            }
            return .target(try startJob(row, now: now))
        }
    }

    private func startJob(_ row: NextJobRow, now: Date) throws -> SegmentIndexTarget {
        let attempt = row.attemptCount + 1
        let update = try connection.prepare(
            """
            UPDATE job
            SET status = 'running', attempt_count = ?, checkpoint_json = ?,
                error_message = NULL, updated_at = ?
            WHERE id = ? AND status = 'pending'
            RETURNING id
            """
        )
        try update.bind(.integer(Int64(attempt)), at: 1)
        try update.bind(.text(checkpoint(stage: "starting")), at: 2)
        try update.bind(.real(now.timeIntervalSince1970), at: 3)
        try update.bind(.text(row.jobID), at: 4)
        guard try update.step() else { throw MediaDatabaseDerivationError.staleClaim }

        return SegmentIndexTarget(
            job: IndexJobRecord(
                id: row.jobID,
                assetID: row.assetID,
                segmentID: row.segmentID,
                status: .running,
                attemptCount: attempt,
                stage: "starting",
                errorMessage: nil,
                createdAt: row.createdAt,
                updatedAt: now
            ),
            asset: row.asset,
            segment: row.segment,
            descriptionInputRevision: row.descriptionInputRevision
        )
    }

    private func selectNextJob(
        kind: String,
        requiresEmbedding: Bool,
        restrictAssetID: String?
    ) throws -> NextJobRow? {
        let embeddingJoin = requiresEmbedding
            ? "JOIN segment_embedding e ON e.segment_id = s.id"
            : ""
        let assetFilter = restrictAssetID != nil ? "AND a.id = ?" : ""
        let segmentEligibility = """
            AND NOT EXISTS (
                SELECT 1 FROM job segmentation_job
                WHERE segmentation_job.asset_id = a.id
                  AND segmentation_job.kind = 'segment_asset'
                  AND segmentation_job.status IN ('pending', 'running')
            )
            AND (\(Self.processableSegmentSQL))
            """
        let query = try connection.prepare(
            """
            SELECT j.id, j.asset_id, j.segment_id, j.status, j.attempt_count,
                   j.checkpoint_json, j.error_message, j.created_at, j.updated_at,
                   a.id, a.root_id, a.relative_path, a.standardized_path,
                   a.file_size, a.modification_time, a.duration_ms,
                   a.video_track_count, a.audio_track_count, a.is_playable,
                   a.fingerprint, a.status, a.error_message,
                   a.first_seen_at, a.last_seen_at,
                   a.media_kind, a.pixel_width, a.pixel_height,
                   s.id, s.asset_id, s.ordinal, s.start_ms, s.end_ms,
                   s.segmentation_version,
                   \(requiresEmbedding ? "e.derivation_run_id" : "NULL")
            FROM job j
            JOIN media_asset a ON a.id = j.asset_id
            JOIN segment s ON s.id = j.segment_id
            \(embeddingJoin)
            WHERE j.kind = ?
              AND j.status = 'pending'
              AND a.status = 'ready'
              AND a.invalidated_at IS NULL
              AND a.is_excluded = 0
              \(segmentEligibility)
              \(assetFilter)
            ORDER BY a.relative_path COLLATE NOCASE, s.ordinal
            LIMIT 1
            """
        )
        try query.bind(.text(kind), at: 1)
        if let restrictAssetID {
            try query.bind(.text(restrictAssetID), at: 2)
        }
        guard try query.step(),
              let jobID = query.text(at: 0),
              let assetID = query.text(at: 1),
              let segmentID = query.text(at: 2),
              let asset = assetRecord(from: query, offset: 9),
              let segment = segmentRecord(from: query, offset: 27) else {
            return nil
        }
        return NextJobRow(
            jobID: jobID,
            assetID: assetID,
            segmentID: segmentID,
            attemptCount: Int(query.integer(at: 4)),
            createdAt: Date(timeIntervalSince1970: query.real(at: 7)),
            asset: asset,
            segment: segment,
            descriptionInputRevision: query.text(at: 33)
        )
    }

    /// 描述车道：过期描述重新入队、新片段入队。启动恢复由协调器显式调用。
    /// 一个片段需要描述当且仅当：已有当前版本的向量，且
    /// 不存在描述或描述记录的证据 revision 与当前向量 revision 不同。
    /// prompt/模型变更属于配置性失效：不自动重跑，由界面标记旧版并手动触发。
    public func reconcileDescribeJobs(now: Date = Date()) throws {
        try connection.inTransaction {
            try retireUnprocessableSegmentJobs(now: now)
            // Descriptions created before evidence revisions were persisted are
            // still valid when the old invariant proves they were generated
            // after the current evidence commit and from the same source file.
            // Adopt that current immutable revision once instead of treating a
            // missing legacy field as evidence change and requeueing forever.
            let adoptLegacyRevision = try connection.prepare(
                """
                UPDATE derivation_run
                SET parameters_json = json_set(
                    parameters_json,
                    '$.input_revision',
                    (
                        SELECT e.derivation_run_id
                        FROM segment_description d
                        JOIN segment_embedding e ON e.segment_id = d.segment_id
                        JOIN segment s ON s.id = d.segment_id
                        JOIN media_asset a ON a.id = s.asset_id
                        WHERE d.derivation_run_id = derivation_run.id
                          AND a.status = 'ready'
                          AND a.invalidated_at IS NULL
                          AND a.is_excluded = 0
                          AND derivation_run.source_fingerprint = a.fingerprint
                          AND d.created_at >= e.created_at
                        LIMIT 1
                    )
                )
                WHERE kind = 'description'
                  AND status = 'succeeded'
                  AND json_valid(parameters_json)
                  AND json_extract(parameters_json, '$.input_revision') IS NULL
                  AND EXISTS (
                      SELECT 1
                      FROM segment_description d
                      JOIN segment_embedding e ON e.segment_id = d.segment_id
                      JOIN segment s ON s.id = d.segment_id
                      JOIN media_asset a ON a.id = s.asset_id
                      WHERE d.derivation_run_id = derivation_run.id
                        AND a.status = 'ready'
                        AND a.invalidated_at IS NULL
                        AND a.is_excluded = 0
                        AND derivation_run.source_fingerprint = a.fingerprint
                        AND d.created_at >= e.created_at
                  )
                """
            )
            _ = try adoptLegacyRevision.step()

            // A previous build may already have changed these jobs to pending.
            // If the saved cache now proves it belongs to the current evidence
            // revision, restore completion without invoking the model.
            let restoreCurrentCache = try connection.prepare(
                """
                UPDATE job
                SET status = 'succeeded', checkpoint_json = ?,
                    error_message = NULL, updated_at = ?
                WHERE kind = 'describe_segment'
                  AND status <> 'succeeded'
                  AND segment_id IN (
                      SELECT d.segment_id
                      FROM segment_description d
                      JOIN derivation_run dr ON dr.id = d.derivation_run_id
                      JOIN segment_embedding e ON e.segment_id = d.segment_id
                      JOIN segment s ON s.id = d.segment_id
                      JOIN media_asset a ON a.id = s.asset_id
                      WHERE a.status = 'ready'
                        AND a.invalidated_at IS NULL
                        AND a.is_excluded = 0
                        AND json_extract(
                            dr.parameters_json,
                            '$.input_revision'
                        ) = e.derivation_run_id
                  )
                """
            )
            try restoreCurrentCache.bind(.text(checkpoint(stage: "complete")), at: 1)
            try restoreCurrentCache.bind(.real(now.timeIntervalSince1970), at: 2)
            _ = try restoreCurrentCache.step()

            let stale = try connection.prepare(
                """
                UPDATE job
                SET status = 'pending', checkpoint_json = ?, error_message = NULL, updated_at = ?
                WHERE kind = 'describe_segment'
                  AND status IN ('succeeded', 'failed', 'cancelled')
                  AND segment_id IN (
                      SELECT s.id
                      FROM segment s
                      JOIN media_asset a ON a.id = s.asset_id
                      JOIN segment_description d ON d.segment_id = s.id
                      JOIN segment_embedding e ON e.segment_id = s.id
                      LEFT JOIN derivation_run dr ON dr.id = d.derivation_run_id
                      WHERE a.status = 'ready' AND a.invalidated_at IS NULL AND a.is_excluded = 0
                        AND (\(Self.processableSegmentSQL))
                        AND coalesce(
                            json_extract(dr.parameters_json, '$.input_revision'),
                            ''
                        ) <> e.derivation_run_id
                  )
                """
            )
            try stale.bind(.text(checkpoint(stage: "description_outdated")), at: 1)
            try stale.bind(.real(now.timeIntervalSince1970), at: 2)
            _ = try stale.step()

            let enqueue = try connection.prepare(
                """
                INSERT INTO job (
                    id, asset_id, segment_id, kind, status, attempt_count,
                    checkpoint_json, error_message, created_at, updated_at
                )
                SELECT lower(hex(randomblob(16))), s.asset_id, s.id,
                       'describe_segment', 'pending', 0, ?, NULL, ?, ?
                FROM segment s
                JOIN segment_embedding e ON e.segment_id = s.id
                JOIN media_asset a ON a.id = s.asset_id
                LEFT JOIN segment_description d ON d.segment_id = s.id
                LEFT JOIN derivation_run dr ON dr.id = d.derivation_run_id
                LEFT JOIN job j
                    ON j.segment_id = s.id AND j.kind = 'describe_segment'
                WHERE a.status = 'ready'
                  AND a.invalidated_at IS NULL
                  AND a.is_excluded = 0
                  AND (\(Self.processableSegmentSQL))
                  AND (
                      d.segment_id IS NULL
                      OR coalesce(
                          json_extract(dr.parameters_json, '$.input_revision'),
                          ''
                      ) <> e.derivation_run_id
                  )
                  AND j.id IS NULL
                """
            )
            try enqueue.bind(.text(checkpoint(stage: "queued")), at: 1)
            try enqueue.bind(.real(now.timeIntervalSince1970), at: 2)
            try enqueue.bind(.real(now.timeIntervalSince1970), at: 3)
            _ = try enqueue.step()
        }
    }

    /// 失败任务摘要（带资产名、片段序号与错误原因），供界面展示。
    public func failedJobSummaries(limit: Int = 100) throws -> [FailedJobSummary] {
        let statement = try connection.prepare(
            """
            SELECT j.id, a.relative_path, s.ordinal, j.kind,
                   coalesce(j.error_message, '未知错误'), j.updated_at
            FROM job j
            JOIN media_asset a ON a.id = j.asset_id
            LEFT JOIN segment s ON s.id = j.segment_id
            WHERE j.status IN ('failed', 'cancelled')
              AND (
                j.kind = 'segment_asset'
                OR s.is_active = 1
                OR EXISTS (
                    SELECT 1 FROM derivation_run sr
                    WHERE sr.id = s.segmentation_run_id
                      AND sr.kind = 'segmentation' AND sr.status = 'running'
                )
              )
              AND (
                j.kind = 'segment_asset'
                OR j.status = 'running'
                OR NOT (
                    s.segmentation_run_id IS NULL
                    AND EXISTS (
                        SELECT 1 FROM job sj
                        WHERE sj.asset_id = s.asset_id
                          AND sj.kind = 'segment_asset'
                    )
                )
              )
            ORDER BY j.updated_at DESC
            LIMIT ?
            """
        )
        try statement.bind(.integer(Int64(max(1, limit))), at: 1)
        var summaries: [FailedJobSummary] = []
        while try statement.step(),
              let jobID = statement.text(at: 0),
              let assetName = statement.text(at: 1),
              let kind = statement.text(at: 3),
              let message = statement.text(at: 4) {
            summaries.append(
                FailedJobSummary(
                    jobID: jobID,
                    assetName: (assetName as NSString).lastPathComponent,
                    segmentOrdinal: statement.text(at: 2) == nil
                        ? nil : Int(statement.integer(at: 2)),
                    kind: kind,
                    message: message,
                    updatedAt: Date(timeIntervalSince1970: statement.real(at: 5))
                )
            )
        }
        return summaries
    }

    /// 单一配方版本的兼容入口（等价于两种媒体共用同一期望 prompt）。
    public func staleDescriptionAssetCount(
        descriptionModelID: String,
        promptVersion: String
    ) throws -> Int {
        try staleDescriptionAssetCount(
            descriptionModelID: descriptionModelID,
            videoPromptVersion: promptVersion,
            imagePromptVersion: promptVersion
        )
    }

    /// 配置性过期（prompt 或描述模型变化）的媒体数量；只统计，不重跑。
    /// 计数以媒体为单位（资产里存在任一过期描述即计入），分母与状态面板
    /// 的其余口径一致，片段级条数不上面板。prompt 版本按媒体类型独立
    /// 比较：视频与图片的描述 prompt 各自演进。
    public func staleDescriptionAssetCount(
        descriptionModelID: String,
        videoPromptVersion: String,
        imagePromptVersion: String
    ) throws -> Int {
        let statement = try connection.prepare(
            """
            SELECT count(DISTINCT a.id)
            FROM segment_description d
            JOIN segment s ON s.id = d.segment_id
            JOIN media_asset a ON a.id = s.asset_id
            JOIN derivation_run r ON r.id = d.derivation_run_id
            WHERE a.status = 'ready'
              AND a.invalidated_at IS NULL
              AND a.is_excluded = 0
              AND s.is_active = 1
              AND (
                d.prompt_version <> CASE a.media_kind WHEN 'image' THEN ? ELSE ? END
                OR r.model_id <> ?
              )
            """
        )
        try statement.bind(.text(imagePromptVersion), at: 1)
        try statement.bind(.text(videoPromptVersion), at: 2)
        try statement.bind(.text(descriptionModelID), at: 3)
        guard try statement.step() else { return 0 }
        return Int(statement.integer(at: 0))
    }

    /// 手动重跑整个视频的描述：丢弃缓存并把该视频的描述任务重置。
    public func requeueAssetDescriptions(assetID: String, now: Date = Date()) throws {
        try connection.inTransaction {
            let deleteDescriptions = try connection.prepare(
                """
                DELETE FROM segment_description
                WHERE segment_id IN (
                    SELECT id FROM segment WHERE asset_id = ? AND is_active = 1
                )
                """
            )
            try deleteDescriptions.bind(.text(assetID), at: 1)
            _ = try deleteDescriptions.step()

            let requeue = try connection.prepare(
                """
                UPDATE job
                SET status = 'pending', checkpoint_json = ?, error_message = NULL, updated_at = ?
                WHERE kind = 'describe_segment'
                  AND status IN ('succeeded', 'failed', 'cancelled')
                  AND segment_id IN (
                    SELECT id FROM segment WHERE asset_id = ? AND is_active = 1
                  )
                """
            )
            try requeue.bind(.text(checkpoint(stage: "requeue")), at: 1)
            try requeue.bind(.real(now.timeIntervalSince1970), at: 2)
            try requeue.bind(.text(assetID), at: 3)
            _ = try requeue.step()
        }
    }

    /// 单一配方版本的兼容入口。
    public func requeueStaleDescriptions(
        descriptionModelID: String,
        promptVersion: String,
        now: Date = Date()
    ) throws {
        try requeueStaleDescriptions(
            descriptionModelID: descriptionModelID,
            videoPromptVersion: promptVersion,
            imagePromptVersion: promptVersion,
            now: now
        )
    }

    /// 手动重跑全部配置性过期的描述（prompt/模型变更后的全库刷新入口）。
    public func requeueStaleDescriptions(
        descriptionModelID: String,
        videoPromptVersion: String,
        imagePromptVersion: String,
        now: Date = Date()
    ) throws {
        let stalePredicate = """
            a.status = 'ready'
              AND a.invalidated_at IS NULL
              AND a.is_excluded = 0
              AND s.is_active = 1
              AND (
                d.prompt_version <> CASE a.media_kind WHEN 'image' THEN ? ELSE ? END
                OR r.model_id <> ?
              )
            """
        try connection.inTransaction {
            let requeue = try connection.prepare(
                """
                UPDATE job
                SET status = 'pending', checkpoint_json = ?, error_message = NULL, updated_at = ?
                WHERE kind = 'describe_segment'
                  AND status IN ('succeeded', 'failed', 'cancelled')
                  AND segment_id IN (
                    SELECT s.id
                    FROM segment s
                    JOIN media_asset a ON a.id = s.asset_id
                    JOIN segment_description d ON d.segment_id = s.id
                    JOIN derivation_run r ON r.id = d.derivation_run_id
                    WHERE \(stalePredicate)
                  )
                """
            )
            try requeue.bind(.text(checkpoint(stage: "requeue")), at: 1)
            try requeue.bind(.real(now.timeIntervalSince1970), at: 2)
            try requeue.bind(.text(imagePromptVersion), at: 3)
            try requeue.bind(.text(videoPromptVersion), at: 4)
            try requeue.bind(.text(descriptionModelID), at: 5)
            _ = try requeue.step()

            let deleteDescriptions = try connection.prepare(
                """
                DELETE FROM segment_description
                WHERE segment_id IN (
                    SELECT s.id
                    FROM segment s
                    JOIN media_asset a ON a.id = s.asset_id
                    JOIN segment_description d ON d.segment_id = s.id
                    JOIN derivation_run r ON r.id = d.derivation_run_id
                    WHERE \(stalePredicate)
                )
                """
            )
            try deleteDescriptions.bind(.text(imagePromptVersion), at: 1)
            try deleteDescriptions.bind(.text(videoPromptVersion), at: 2)
            try deleteDescriptions.bind(.text(descriptionModelID), at: 3)
            _ = try deleteDescriptions.step()
        }
    }

    public func completeDescribeJob(
        claim: JobClaimToken,
        expectedInputRevision: String,
        now: Date = Date()
    ) throws {
        try connection.inTransaction {
            guard let segmentID = try requireActiveClaim(
                claim,
                kind: .describeSegment
            ) else { throw MediaDatabaseDerivationError.missingTarget }
            try requireDescriptionInputRevision(segmentID: segmentID, expected: expectedInputRevision)
            try finishJob(claim: claim, now: now)
        }
    }

    public func describeProgress() throws -> IndexingProgress {
        try progress(kind: "describe_segment")
    }

    /// 每个媒体库的处理队列状态：可调度资产上的 pending/running 任务数与
    /// 最后一次任务活动时刻。判定口径与 activeProcessingAssetID 一致，
    /// 供侧栏队列分组与 MCP library_stats 使用。
    public func libraryRootQueueStates() throws -> [String: LibraryRootQueueState] {
        let statement = try connection.prepare(
            """
            SELECT a.root_id,
                   SUM(CASE WHEN j.status IN ('pending', 'running') THEN 1 ELSE 0 END),
                   MAX(j.updated_at)
            FROM media_asset a
            LEFT JOIN job j
              ON j.asset_id = a.id
             AND j.kind IN ('segment_asset', 'index_segment', 'describe_segment')
             AND \(Self.processableJobSQL)
            WHERE a.status = 'ready' AND a.invalidated_at IS NULL AND a.is_excluded = 0
            GROUP BY a.root_id
            """
        )
        var states: [String: LibraryRootQueueState] = [:]
        while try statement.step(),
              let rootID = statement.text(at: 0) {
            let activity = statement.real(at: 2)
            states[rootID] = LibraryRootQueueState(
                pendingJobCount: Int(statement.integer(at: 1)),
                lastJobActivityAt: activity > 0 ? Date(timeIntervalSince1970: activity) : nil
            )
        }
        return states
    }

    /// 一次取回每个视频的处理进度汇总（片段数、向量数、两类任务的
    /// 各状态计数与当前运行环节），供视频卡片与队列总览使用。
    public func assetProcessingSummaries() throws -> [String: AssetProcessingSummary] {
        var segmentationByAsset: [String: (status: JobStatus, stage: String?)] = [:]
        let segmentationStatement = try connection.prepare(
            """
            SELECT j.asset_id, j.status, j.checkpoint_json
            FROM job j
            JOIN media_asset a ON a.id = j.asset_id
            WHERE j.kind = 'segment_asset'
              AND a.status = 'ready' AND a.invalidated_at IS NULL AND a.is_excluded = 0
            """
        )
        while try segmentationStatement.step(),
              let assetID = segmentationStatement.text(at: 0),
              let statusText = segmentationStatement.text(at: 1),
              let status = JobStatus(rawValue: statusText) {
            segmentationByAsset[assetID] = (
                status: status,
                stage: stage(from: segmentationStatement.text(at: 2))
            )
        }

        var segmentCounts: [String: Int] = [:]
        let segmentStatement = try connection.prepare(
            "SELECT asset_id, count(*) FROM segment WHERE is_active = 1 GROUP BY asset_id"
        )
        while try segmentStatement.step(),
              let assetID = segmentStatement.text(at: 0) {
            segmentCounts[assetID] = Int(segmentStatement.integer(at: 1))
        }

        var embeddingCounts: [String: Int] = [:]
        let embeddingStatement = try connection.prepare(
            """
            SELECT s.asset_id, count(*)
            FROM segment_embedding e
            JOIN segment s ON s.id = e.segment_id
            WHERE s.is_active = 1
            GROUP BY s.asset_id
            """
        )
        while try embeddingStatement.step(),
              let assetID = embeddingStatement.text(at: 0) {
            embeddingCounts[assetID] = Int(embeddingStatement.integer(at: 1))
        }

        struct JobCounts {
            var evidenceSucceeded = 0
            var evidencePending = 0
            var evidenceRunning = false
            var evidenceFailed = 0
            var describeSucceeded = 0
            var describePending = 0
            var describeRunning = false
            var describeFailed = 0
        }
        var jobCountsByAsset: [String: JobCounts] = [:]
        let jobStatement = try connection.prepare(
            """
            SELECT a.id, j.kind, j.status, count(*)
            FROM job j
            JOIN media_asset a ON a.id = j.asset_id
            JOIN segment s ON s.id = j.segment_id
            WHERE a.is_excluded = 0
              AND (
                s.is_active = 1
                OR EXISTS (
                    SELECT 1 FROM derivation_run sr
                    WHERE sr.id = s.segmentation_run_id
                      AND sr.kind = 'segmentation' AND sr.status = 'running'
                )
              )
            GROUP BY a.id, j.kind, j.status
            """
        )
        while try jobStatement.step(),
              let assetID = jobStatement.text(at: 0),
              let kind = jobStatement.text(at: 1),
              let statusText = jobStatement.text(at: 2),
              let status = JobStatus(rawValue: statusText) {
            let count = Int(jobStatement.integer(at: 3))
            var counts = jobCountsByAsset[assetID] ?? JobCounts()
            switch kind {
            case "index_segment":
                switch status {
                case .succeeded: counts.evidenceSucceeded += count
                case .pending: counts.evidencePending += count
                case .running: counts.evidenceRunning = true
                case .failed, .cancelled: counts.evidenceFailed += count
                }
            case "describe_segment":
                switch status {
                case .succeeded: counts.describeSucceeded += count
                case .pending: counts.describePending += count
                case .running: counts.describeRunning = true
                case .failed, .cancelled: counts.describeFailed += count
                }
            default:
                break
            }
            jobCountsByAsset[assetID] = counts
        }

        var runningStageByAsset: [String: (stage: String?, ordinal: Int?)] = [:]
        let runningStatement = try connection.prepare(
            """
            SELECT a.id, s.ordinal, j.checkpoint_json
            FROM job j
            JOIN segment s ON s.id = j.segment_id
            JOIN media_asset a ON a.id = j.asset_id
            WHERE j.status = 'running' AND j.kind = 'index_segment'
            """
        )
        while try runningStatement.step(),
              let assetID = runningStatement.text(at: 0) {
            runningStageByAsset[assetID] = (
                stage: stage(from: runningStatement.text(at: 2)),
                ordinal: Int(runningStatement.integer(at: 1))
            )
        }

        var summaries: [String: AssetProcessingSummary] = [:]
        let assetIDs = Set(segmentCounts.keys)
            .union(jobCountsByAsset.keys)
            .union(segmentationByAsset.keys)
        for assetID in assetIDs {
            let counts = jobCountsByAsset[assetID] ?? JobCounts()
            let running = runningStageByAsset[assetID]
            let segmentation = segmentationByAsset[assetID]
            summaries[assetID] = AssetProcessingSummary(
                assetID: assetID,
                segmentationStatus: segmentation?.status,
                segmentationStage: segmentation?.stage,
                totalSegments: segmentCounts[assetID] ?? 0,
                indexedSegments: embeddingCounts[assetID] ?? 0,
                evidenceSucceeded: counts.evidenceSucceeded,
                evidencePending: counts.evidencePending,
                evidenceRunning: counts.evidenceRunning,
                evidenceFailed: counts.evidenceFailed,
                currentStage: running?.stage,
                currentSegmentOrdinal: running?.ordinal,
                describeSucceeded: counts.describeSucceeded,
                describePending: counts.describePending,
                describeRunning: counts.describeRunning,
                describeFailed: counts.describeFailed
            )
        }
        return summaries
    }

    public func processingSnapshot() throws -> [String: AssetProcessingSummary] {
        try connection.inReadTransaction {
            try assetProcessingSummaries()
        }
    }

    /// 单一配方版本的兼容入口（等价于两种媒体共用同一期望 prompt）。
    public func jobDashboardSnapshot(
        descriptionModelID: String?,
        promptVersion: String?
    ) throws -> JobDashboardSnapshot {
        try jobDashboardSnapshot(
            descriptionModelID: descriptionModelID,
            videoPromptVersion: promptVersion,
            imagePromptVersion: promptVersion
        )
    }

    public func jobDashboardSnapshot(
        descriptionModelID: String?,
        videoPromptVersion: String?,
        imagePromptVersion: String?
    ) throws -> JobDashboardSnapshot {
        try connection.inReadTransaction {
            let staleCount: Int
            if let descriptionModelID,
               let videoPromptVersion,
               let imagePromptVersion {
                staleCount = try staleDescriptionAssetCount(
                    descriptionModelID: descriptionModelID,
                    videoPromptVersion: videoPromptVersion,
                    imagePromptVersion: imagePromptVersion
                )
            } else {
                staleCount = 0
            }
            return JobDashboardSnapshot(
                jobs: try indexJobs(),
                failures: try failedJobSummaries(),
                indexingProgress: try indexingProgress(),
                describeProgress: try describeProgress(),
                staleDescriptionAssetCount: staleCount,
                processingSummaries: try assetProcessingSummaries()
            )
        }
    }

    public func updateIndexJob(
        claim: JobClaimToken,
        stage: String,
        now: Date = Date()
    ) throws {
        let statement = try connection.prepare(
            """
            UPDATE job SET checkpoint_json = ?, updated_at = ?
            WHERE id = ? AND status = 'running' AND attempt_count = ?
            RETURNING id
            """
        )
        try statement.bind(.text(checkpoint(stage: stage)), at: 1)
        try statement.bind(.real(now.timeIntervalSince1970), at: 2)
        try statement.bind(.text(claim.jobID), at: 3)
        try statement.bind(.integer(Int64(claim.attemptCount)), at: 4)
        guard try statement.step() else { throw MediaDatabaseDerivationError.staleClaim }
    }

    public func returnIndexJobToQueue(
        claim: JobClaimToken,
        stage: String = "paused",
        now: Date = Date()
    ) throws {
        let statement = try connection.prepare(
            """
            UPDATE job
            SET status = 'pending', checkpoint_json = ?, error_message = NULL, updated_at = ?
            WHERE id = ? AND status = 'running' AND attempt_count = ?
            RETURNING id
            """
        )
        try statement.bind(.text(checkpoint(stage: stage)), at: 1)
        try statement.bind(.real(now.timeIntervalSince1970), at: 2)
        try statement.bind(.text(claim.jobID), at: 3)
        try statement.bind(.integer(Int64(claim.attemptCount)), at: 4)
        guard try statement.step() else { throw MediaDatabaseDerivationError.staleClaim }
    }

    public func failIndexJob(
        claim: JobClaimToken,
        message: String,
        now: Date = Date()
    ) throws {
        let statement = try connection.prepare(
            """
            UPDATE job
            SET status = 'failed', checkpoint_json = ?, error_message = ?, updated_at = ?
            WHERE id = ? AND status = 'running' AND attempt_count = ?
            RETURNING id
            """
        )
        try statement.bind(.text(checkpoint(stage: "failed")), at: 1)
        try statement.bind(.text(String(message.prefix(2_000))), at: 2)
        try statement.bind(.real(now.timeIntervalSince1970), at: 3)
        try statement.bind(.text(claim.jobID), at: 4)
        try statement.bind(.integer(Int64(claim.attemptCount)), at: 5)
        guard try statement.step() else { throw MediaDatabaseDerivationError.staleClaim }
    }

    /// 各车道只重试自己的失败任务。
    public func retryFailedJobs(kind: JobKind, now: Date = Date()) throws {
        let statement = try connection.prepare(
            """
            UPDATE job AS j
            SET status = 'pending', checkpoint_json = ?, error_message = NULL, updated_at = ?
            WHERE j.kind = ? AND j.status IN ('failed', 'cancelled')
              AND \(Self.processableJobSQL)
            """
        )
        try statement.bind(.text(checkpoint(stage: "retry_queued")), at: 1)
        try statement.bind(.real(now.timeIntervalSince1970), at: 2)
        try statement.bind(.text(kind.rawValue), at: 3)
        _ = try statement.step()
    }

    public func indexJobs() throws -> [IndexJobRecord] {
        let statement = try connection.prepare(
            """
            SELECT j.id, j.asset_id, j.segment_id, j.status, j.attempt_count,
                   j.checkpoint_json, j.error_message, j.created_at, j.updated_at
            FROM job j
            JOIN segment s ON s.id = j.segment_id
            WHERE j.kind IN ('index_segment', 'describe_segment')
              AND (
                s.is_active = 1
                OR EXISTS (
                    SELECT 1 FROM derivation_run sr
                    WHERE sr.id = s.segmentation_run_id
                      AND sr.kind = 'segmentation' AND sr.status = 'running'
                )
              )
              AND (
                j.status = 'running'
                OR NOT (
                    s.segmentation_run_id IS NULL
                    AND EXISTS (
                        SELECT 1 FROM job sj
                        WHERE sj.asset_id = s.asset_id
                          AND sj.kind = 'segment_asset'
                    )
                )
              )
            ORDER BY j.created_at
            """
        )
        var jobs: [IndexJobRecord] = []
        while try statement.step() {
            guard let id = statement.text(at: 0),
                  let assetID = statement.text(at: 1),
                  let segmentID = statement.text(at: 2),
                  let statusText = statement.text(at: 3),
                  let status = JobStatus(rawValue: statusText) else {
                continue
            }
            jobs.append(
                IndexJobRecord(
                    id: id,
                    assetID: assetID,
                    segmentID: segmentID,
                    status: status,
                    attemptCount: Int(statement.integer(at: 4)),
                    stage: stage(from: statement.text(at: 5)),
                    errorMessage: statement.text(at: 6),
                    createdAt: Date(timeIntervalSince1970: statement.real(at: 7)),
                    updatedAt: Date(timeIntervalSince1970: statement.real(at: 8))
                )
            )
        }
        return jobs
    }

    public func indexingProgress() throws -> IndexingProgress {
        try progress(kind: "index_segment")
    }

    private func progress(kind: String) throws -> IndexingProgress {
        // 只统计仍可处理资产上的任务：被移除/缺失视频上的僵尸任务
        // 不再占用进度，也不应触发车道重启。
        let statement = try connection.prepare(
            """
            SELECT j.status, count(*)
            FROM job j
            JOIN media_asset a ON a.id = j.asset_id
            JOIN segment s ON s.id = j.segment_id
            WHERE j.kind = ?
              AND a.status = 'ready'
              AND a.invalidated_at IS NULL
              AND a.is_excluded = 0
              AND (
                s.is_active = 1
                OR EXISTS (
                    SELECT 1 FROM derivation_run sr
                    WHERE sr.id = s.segmentation_run_id
                      AND sr.kind = 'segmentation' AND sr.status = 'running'
                )
              )
              AND (
                j.status = 'running'
                OR NOT (
                    s.segmentation_run_id IS NULL
                    AND EXISTS (
                        SELECT 1 FROM job sj
                        WHERE sj.asset_id = s.asset_id
                          AND sj.kind = 'segment_asset'
                    )
                )
              )
            GROUP BY j.status
            """
        )
        try statement.bind(.text(kind), at: 1)
        var counts: [JobStatus: Int] = [:]
        while try statement.step(),
              let raw = statement.text(at: 0),
              let status = JobStatus(rawValue: raw) {
            counts[status] = Int(statement.integer(at: 1))
        }
        let pending = counts[.pending, default: 0]
        let running = counts[.running, default: 0]
        let succeeded = counts[.succeeded, default: 0]
        let failed = counts[.failed, default: 0] + counts[.cancelled, default: 0]
        return IndexingProgress(
            total: pending + running + succeeded + failed,
            pending: pending,
            running: running,
            succeeded: succeeded,
            failed: failed
        )
    }

    private func replaceEvidence(
        assetID: String, segmentID: String, fingerprint: String, hasAudio: Bool,
        output: SegmentIndexOutput, now: Date
    ) throws {
        let deleteFTS = try connection.prepare("DELETE FROM evidence_fts WHERE segment_id = ?")
        try deleteFTS.bind(.text(segmentID), at: 1)
        _ = try deleteFTS.step()
        for table in ["transcript_segment", "ocr_observation", "segment_frame"] {
            let delete = try connection.prepare("DELETE FROM \(table) WHERE segment_id = ?")
            try delete.bind(.text(segmentID), at: 1)
            _ = try delete.step()
        }

        // A silent audio stream still has ASR provenance. A source without
        // any audio stream never ran either model.
        func speechRun(_ kind: String, model: String) throws -> String? {
            guard hasAudio || !output.transcripts.isEmpty else { return nil }
            return try insertRun(assetID: assetID, kind: kind, modelID: model, fingerprint: fingerprint,
                                 runtimeVersion: output.runtimeVersion, now: now)
        }
        let asrRunID = try speechRun("asr", model: output.asrModelID)
        let alignmentRunID = try speechRun("alignment", model: output.alignerModelID)
        let ocrRunID = try insertRun(
            assetID: assetID,
            kind: "ocr",
            modelID: "Apple Vision",
            fingerprint: fingerprint,
            runtimeVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            now: now
        )
        for (index, transcript) in output.transcripts.enumerated() {
            // 数据库约束要求 end_ms > start_ms；跳过聚合产生的零时长句子。
            guard transcript.endMS > transcript.startMS else { continue }
            let evidenceID = "\(segmentID):transcript:\(index)"
            guard let runID = transcript.timingSource == "forced_alignment_sentence"
                ? alignmentRunID : asrRunID else { throw MediaDatabaseDerivationError.evidenceInputChanged }
            let statement = try connection.prepare(
                """
                INSERT INTO transcript_segment (
                    id, segment_id, derivation_run_id, text, language,
                    start_ms, end_ms, timing_source
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """
            )
            let values: [SQLiteValue] = [
                .text(evidenceID), .text(segmentID), .text(runID), .text(transcript.text),
                transcript.language.map(SQLiteValue.text) ?? .null,
                .integer(transcript.startMS), .integer(transcript.endMS),
                .text(transcript.timingSource)
            ]
            try bind(values, to: statement)
            _ = try statement.step()
            try insertFTS(
                segmentID: segmentID,
                type: "transcript",
                evidenceID: evidenceID,
                text: transcript.text
            )
        }

        for (index, observation) in output.ocr.enumerated() {
            let evidenceID = "\(segmentID):ocr:\(index)"
            let statement = try connection.prepare(
                """
                INSERT INTO ocr_observation (
                    id, segment_id, derivation_run_id, text, confidence,
                    box_x, box_y, box_width, box_height, start_ms, end_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """
            )
            let values: [SQLiteValue] = [
                .text(evidenceID), .text(segmentID), .text(ocrRunID), .text(observation.text),
                .real(Double(observation.confidence)), .real(observation.boxX),
                .real(observation.boxY), .real(observation.boxWidth),
                .real(observation.boxHeight), .integer(observation.startMS),
                .integer(observation.endMS)
            ]
            try bind(values, to: statement)
            _ = try statement.step()
            try insertFTS(
                segmentID: segmentID,
                type: "ocr",
                evidenceID: evidenceID,
                text: observation.text
            )
        }

        for (index, frame) in output.frames.enumerated() {
            let statement = try connection.prepare(
                """
                INSERT INTO segment_frame (
                    id, segment_id, ordinal, time_ms, relative_path,
                    perceptual_hash, created_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                """
            )
            let values: [SQLiteValue] = [
                .text("\(segmentID):frame:\(index)"), .text(segmentID),
                .integer(Int64(index)), .integer(frame.timeMS), .text(frame.relativePath),
                .integer(Int64(bitPattern: frame.perceptualHash)),
                .real(now.timeIntervalSince1970)
            ]
            try bind(values, to: statement)
            _ = try statement.step()
        }
    }

    public func commitIndexOutput(
        claim: JobClaimToken,
        segmentID: String,
        output: SegmentIndexOutput,
        inputVersion: String,
        now: Date = Date()
    ) throws {
        try commitVerifiedIndexOutput(
            claim: claim, segmentID: segmentID, output: output, inputVersion: inputVersion,
            evidenceDigest: nil, reuse: nil, now: now
        )
    }

    func commitVerifiedIndexOutput(
        claim: JobClaimToken,
        segmentID: String,
        output: SegmentIndexOutput,
        inputVersion: String,
        evidenceDigest: String?,
        reuse: EvidenceReuse?,
        now: Date = Date()
    ) throws {
        guard output.embedding.dimension > 0 else {
            throw MediaDatabaseDerivationError.invalidVector
        }
        try connection.inTransaction {
            try requireActiveClaim(
                claim,
                kind: .indexSegment,
                expectedSegmentID: segmentID
            )
            let source = try connection.prepare(
                """
                SELECT a.fingerprint, a.audio_track_count
                FROM segment s
                JOIN media_asset a ON a.id = s.asset_id
                WHERE s.id = ? AND a.status = 'ready' AND a.invalidated_at IS NULL AND a.is_excluded = 0
                """
            )
            try source.bind(.text(segmentID), at: 1)
            guard try source.step(), let fingerprint = source.text(at: 0) else {
                throw MediaDatabaseDerivationError.missingTarget
            }
            guard fingerprint == output.sourceFingerprint else {
                throw MediaDatabaseDerivationError.sourceChanged
            }

            let assetID = try assetID(for: segmentID)
            if let reuse {
                let old = try connection.prepare(
                    """
                    SELECT 1 FROM segment_embedding e JOIN derivation_run r ON r.id = e.derivation_run_id
                    WHERE e.segment_id = ? AND e.derivation_run_id = ? AND r.source_fingerprint = ?
                      AND json_extract(r.parameters_json, '$.evidence_sha256') = ?
                    """
                )
                try bind([.text(segmentID), .text(reuse.revision), .text(fingerprint), .text(reuse.digest)], to: old)
                guard evidenceDigest == reuse.digest, try old.step(),
                      output.transcripts == reuse.transcripts, output.ocr == reuse.ocr,
                      output.frames == reuse.thumbnails else {
                    throw MediaDatabaseDerivationError.evidenceInputChanged
                }
            } else {
                try replaceEvidence(assetID: assetID, segmentID: segmentID, fingerprint: fingerprint,
                                    hasAudio: source.integer(at: 1) > 0,
                                    output: output, now: now)
            }
            let parameters = try evidenceDigest.map {
                String(decoding: try JSONEncoder().encode(["evidence_sha256": $0]), as: UTF8.self)
            } ?? "{}"
            let embeddingRunID = try insertRun(
                assetID: assetID,
                kind: "embedding",
                modelID: output.embeddingModelID,
                fingerprint: fingerprint,
                runtimeVersion: output.runtimeVersion,
                parametersJSON: parameters,
                now: now
            )

            let delete = try connection.prepare("DELETE FROM segment_embedding WHERE segment_id = ?")
            try delete.bind(.text(segmentID), at: 1)
            _ = try delete.step()
            let embedding = try connection.prepare(
                """
                INSERT INTO segment_embedding (
                    segment_id, derivation_run_id, dimension, vector,
                    model_id, input_version, created_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                """
            )
            let embeddingValues: [SQLiteValue] = [
                .text(segmentID), .text(embeddingRunID),
                .integer(Int64(output.embedding.dimension)),
                .blob(vectorData(output.embedding.values)),
                .text(output.embeddingModelID), .text(inputVersion),
                .real(now.timeIntervalSince1970)
            ]
            try bind(embeddingValues, to: embedding)
            _ = try embedding.step()

            // A newly committed embedding has a new immutable revision. Preserve
            // live claims (commitDescription checks that revision), explicit
            // retries, and terminal failures without a previous description.
            let enqueueDescription = try connection.prepare(
                """
                INSERT INTO job (id, asset_id, segment_id, kind, status, attempt_count,
                                 checkpoint_json, created_at, updated_at)
                SELECT lower(hex(randomblob(16))), s.asset_id, s.id, 'describe_segment', 'pending', 0, ?, ?, ?
                FROM segment s WHERE s.id = ? AND (\(Self.processableSegmentSQL))
                ON CONFLICT(segment_id, kind) WHERE segment_id IS NOT NULL DO UPDATE
                SET status = 'pending', checkpoint_json = ?, error_message = NULL,
                    updated_at = excluded.updated_at
                WHERE job.status IN ('succeeded', 'failed', 'cancelled')
                  AND EXISTS (SELECT 1 FROM segment_description WHERE segment_id = excluded.segment_id)
                """
            )
            try bind([
                .text(checkpoint(stage: "queued")), .real(now.timeIntervalSince1970),
                .real(now.timeIntervalSince1970), .text(segmentID),
                .text(checkpoint(stage: "description_outdated"))
            ], to: enqueueDescription)
            _ = try enqueueDescription.step()

            let finish = try connection.prepare(
                """
                UPDATE job
                SET status = 'succeeded', checkpoint_json = ?, error_message = NULL, updated_at = ?
                WHERE id = ? AND status = 'running' AND attempt_count = ?
                RETURNING id
                """
            )
            try finish.bind(.text(checkpoint(stage: "complete")), at: 1)
            try finish.bind(.real(now.timeIntervalSince1970), at: 2)
            try finish.bind(.text(claim.jobID), at: 3)
            try finish.bind(.integer(Int64(claim.attemptCount)), at: 4)
            guard try finish.step() else { throw MediaDatabaseDerivationError.staleClaim }
        }
    }

    public func literalSearch(query: String, limit: Int = 50) throws -> [LiteralSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let useFTS = trimmed.count >= 3
        let statement = try connection.prepare(
            """
            SELECT f.segment_id, f.evidence_type, f.evidence_id, f.text,
                   CASE f.evidence_type
                       WHEN 'transcript' THEN t.start_ms
                       WHEN 'ocr' THEN o.start_ms
                       ELSE s.start_ms
                   END,
                   CASE f.evidence_type
                       WHEN 'transcript' THEN t.end_ms
                       WHEN 'ocr' THEN o.end_ms
                       ELSE s.end_ms
                   END,
                   \(useFTS ? "bm25(evidence_fts)" : "0.0")
            FROM evidence_fts f
            JOIN segment s ON s.id = f.segment_id
            JOIN media_asset a ON a.id = s.asset_id
            LEFT JOIN transcript_segment t
                ON f.evidence_type = 'transcript' AND t.id = f.evidence_id
            LEFT JOIN ocr_observation o
                ON f.evidence_type = 'ocr' AND o.id = f.evidence_id
            WHERE a.status = 'ready' AND a.invalidated_at IS NULL AND a.is_excluded = 0
              AND (
                s.is_active = 1
                OR (
                    f.evidence_type = 'visual'
                    AND s.is_active = 0
                    AND s.segmentation_version = (
                        SELECT max(previous.segmentation_version)
                        FROM segment previous
                        JOIN evidence_fts previous_fts
                          ON previous_fts.segment_id = previous.id
                         AND previous_fts.evidence_type = 'visual'
                        WHERE previous.asset_id = s.asset_id
                          AND previous.is_active = 0
                    )
                    AND EXISTS (
                        SELECT 1
                        FROM segment current
                        WHERE current.asset_id = s.asset_id
                          AND current.is_active = 1
                          AND NOT EXISTS (
                            SELECT 1 FROM segment_description current_description
                            WHERE current_description.segment_id = current.id
                          )
                    )
                )
              )
              AND \(useFTS ? "evidence_fts MATCH ?" : "instr(lower(f.text), lower(?)) > 0")
            ORDER BY \(useFTS ? "bm25(evidence_fts)" : "f.rowid DESC")
            LIMIT ?
            """
        )
        let escaped = trimmed.replacingOccurrences(of: "\"", with: "\"\"")
        try statement.bind(.text(useFTS ? "\"\(escaped)\"" : trimmed), at: 1)
        try statement.bind(.integer(Int64(max(1, limit))), at: 2)
        var results: [LiteralSearchMatch] = []
        while try statement.step() {
            guard let segmentID = statement.text(at: 0),
                  let type = statement.text(at: 1),
                  let kind = SearchEvidenceKind(rawValue: type),
                  let evidenceID = statement.text(at: 2),
                  let text = statement.text(at: 3) else {
                continue
            }
            results.append(
                LiteralSearchMatch(
                    segmentID: segmentID,
                    evidence: SearchEvidence(
                        id: evidenceID,
                        kind: kind,
                        text: text,
                        startMS: statement.integer(at: 4),
                        endMS: statement.integer(at: 5)
                    ),
                    rank: statement.real(at: 6)
                )
            )
        }
        return results
    }

    /// 单一配方版本的兼容入口。
    public func storedEmbeddings(modelID: String, inputVersion: String) throws -> [StoredEmbedding] {
        try storedEmbeddings(modelID: modelID, inputVersions: [inputVersion])
    }

    /// 当前配方集合内的全部活跃向量。视频与图片配方各自演进，
    /// 语义索引必须同时装载两种当前版本。
    public func storedEmbeddings(
        modelID: String,
        inputVersions: [String]
    ) throws -> [StoredEmbedding] {
        var records: [StoredEmbedding] = []
        try forEachEmbedding(modelID: modelID, inputVersions: inputVersions) { records.append($0) }
        return records
    }

    /// Build directly from SQLite, keeping only one unnormalized row live.
    /// The revision and rows must describe the same WAL snapshot.
    func updatedVectorIndex(
        modelID: String, inputVersions: [String], cachedRevision: String?
    ) throws -> (revision: String, index: SemanticVectorIndex)? {
        try connection.inReadTransaction {
            let state = try embeddingIndexState(modelID: modelID, inputVersions: inputVersions)
            guard state.revision != cachedRevision else { return nil }
            var index = SemanticVectorIndex(records: [])
            var first = true
            try forEachEmbedding(modelID: modelID, inputVersions: inputVersions) { row in
                if first {
                    index = SemanticVectorIndex(dimension: row.values.count, capacity: state.count)
                    first = false
                }
                index.append(row)
            }
            return (state.revision, index)
        }
    }

    private func forEachEmbedding(
        modelID: String, inputVersions: [String], visit: (StoredEmbedding) -> Void
    ) throws {
        guard !inputVersions.isEmpty else { return }
        let placeholders = inputVersions.map { _ in "?" }.joined(separator: ",")
        let statement = try connection.prepare(
            """
            SELECT e.segment_id, e.dimension, e.vector
            FROM segment_embedding e
            JOIN segment s ON s.id = e.segment_id
            JOIN media_asset a ON a.id = s.asset_id
            WHERE e.model_id = ? AND e.input_version IN (\(placeholders))
              AND a.status = 'ready' AND a.invalidated_at IS NULL AND a.is_excluded = 0
              AND s.is_active = 1
            ORDER BY e.segment_id
            """
        )
        try statement.bind(.text(modelID), at: 1)
        for (index, version) in inputVersions.enumerated() {
            try statement.bind(.text(version), at: Int32(index + 2))
        }
        while try statement.step() {
            try Task.checkCancellation()
            guard let segmentID = statement.text(at: 0),
                  let data = statement.blob(at: 2) else { continue }
            let dimension = Int(statement.integer(at: 1))
            let values = decodeVector(data)
            guard values.count == dimension else {
                throw MediaDatabaseDerivationError.invalidVector
            }
            visit(StoredEmbedding(segmentID: segmentID, values: values))
        }
    }

    /// 单一配方版本的兼容入口。
    public func embeddingIndexRevision(modelID: String, inputVersion: String) throws -> String {
        try embeddingIndexRevision(modelID: modelID, inputVersions: [inputVersion])
    }

    public func embeddingIndexRevision(
        modelID: String,
        inputVersions: [String]
    ) throws -> String {
        try embeddingIndexState(modelID: modelID, inputVersions: inputVersions).revision
    }

    private func embeddingIndexState(
        modelID: String, inputVersions: [String]
    ) throws -> (revision: String, count: Int) {
        guard !inputVersions.isEmpty else { return ("0:0:0", 0) }
        let placeholders = inputVersions.map { _ in "?" }.joined(separator: ",")
        let statement = try connection.prepare(
            """
            SELECT count(*), coalesce(max(e.created_at), 0), coalesce(sum(e.rowid), 0)
            FROM segment_embedding e
            JOIN segment s ON s.id = e.segment_id
            JOIN media_asset a ON a.id = s.asset_id
            WHERE e.model_id = ? AND e.input_version IN (\(placeholders))
              AND a.status = 'ready' AND a.invalidated_at IS NULL AND a.is_excluded = 0
              AND s.is_active = 1
            """
        )
        try statement.bind(.text(modelID), at: 1)
        for (index, version) in inputVersions.enumerated() {
            try statement.bind(.text(version), at: Int32(index + 2))
        }
        guard try statement.step() else { return ("0:0:0", 0) }
        let count = Int(statement.integer(at: 0))
        return ("\(count):\(String(format: "%.17g", statement.real(at: 1))):\(statement.integer(at: 2))", count)
    }

    private static let searchEligibilitySQL = """
                s.is_active = 1
                OR (
                    s.is_active = 0
                    AND EXISTS (
                        SELECT 1 FROM evidence_fts old_visual
                        WHERE old_visual.segment_id = s.id
                          AND old_visual.evidence_type = 'visual'
                    )
                    AND s.segmentation_version = (
                        SELECT max(previous.segmentation_version)
                        FROM segment previous
                        JOIN evidence_fts previous_fts
                          ON previous_fts.segment_id = previous.id
                         AND previous_fts.evidence_type = 'visual'
                        WHERE previous.asset_id = s.asset_id
                          AND previous.is_active = 0
                    )
                    AND EXISTS (
                        SELECT 1
                        FROM segment current
                        WHERE current.asset_id = s.asset_id
                          AND current.is_active = 1
                          AND NOT EXISTS (
                            SELECT 1 FROM segment_description current_description
                            WHERE current_description.segment_id = current.id
                          )
                    )
                )
            """

    public func searchContext(segmentID: String) throws -> SegmentSearchContext? {
        try segmentContext(segmentID: segmentID, eligibility: Self.searchEligibilitySQL)
    }

    /// 单次读事务绑定证据、代表帧和修订号。提交时仍用修订号阻止过期结果覆盖。
    func descriptionInputs(
        segmentID: String, expectedRevision: String?
    ) throws -> (context: SegmentSearchContext, frames: [SegmentFrameRecord], revision: String) {
        try connection.inReadTransaction {
            guard let revision = try descriptionInputRevision(segmentID: segmentID) else {
                throw DescriptionServiceError.missingSegment
            }
            if let expectedRevision, revision != expectedRevision {
                throw MediaDatabaseDerivationError.descriptionInputChanged
            }
            guard let context = try descriptionContext(segmentID: segmentID) else {
                throw DescriptionServiceError.missingSegment
            }
            let frames = try segmentFrames(segmentID: segmentID)
            guard !frames.isEmpty else { throw DescriptionServiceError.missingFrames }
            return (context, frames, revision)
        }
    }

    /// The description lane may consume indexed segments of a staged
    /// generation before search switches to it. Keep this separate from
    /// search visibility so those valid jobs do not look like missing targets.
    func descriptionContext(segmentID: String) throws -> SegmentSearchContext? {
        try segmentContext(segmentID: segmentID, eligibility: Self.processableSegmentSQL)
    }

    private func contextQuery(count: Int, eligibility: String) throws -> SQLiteStatement {
        let placeholders = Array(repeating: "?", count: count).joined(separator: ",")
        return try connection.prepare(
            """
            SELECT a.id, a.root_id, a.relative_path, a.standardized_path,
                   a.file_size, a.modification_time, a.duration_ms,
                   a.video_track_count, a.audio_track_count, a.is_playable,
                   a.fingerprint, a.status, a.error_message,
                   a.first_seen_at, a.last_seen_at,
                   a.media_kind, a.pixel_width, a.pixel_height,
                   s.id, s.asset_id, s.ordinal, s.start_ms, s.end_ms,
                   s.segmentation_version
            FROM segment s
            JOIN media_asset a ON a.id = s.asset_id
            WHERE s.id IN (\(placeholders)) AND (\(eligibility))
              AND a.status = 'ready' AND a.invalidated_at IS NULL AND a.is_excluded = 0
            """
        )
    }

    struct SearchCandidate: Sendable {
        let asset: MediaAssetRecord
        let segment: SegmentRecord
    }

    /// 排序与播放只需要命中的证据。字面与语义候选在同一读事务中批量补全，
    /// 详情接口仍然返回片段的完整证据。
    func searchCandidates(
        query: String, limit: Int, semanticIDs: Set<String> = []
    ) throws -> (matches: [LiteralSearchMatch], contexts: [String: SearchCandidate]) {
        try connection.inReadTransaction {
            let matches = try literalSearch(query: query, limit: limit)
            let ids = Array(semanticIDs.union(matches.map(\.segmentID)))
            var contexts = [String: SearchCandidate]()
            contexts.reserveCapacity(ids.count)
            for start in stride(from: 0, to: ids.count, by: 400) {
                try Task.checkCancellation()
                let batch = ids[start..<min(ids.count, start + 400)]
                let target = try contextQuery(count: batch.count, eligibility: Self.searchEligibilitySQL)
                for (offset, id) in batch.enumerated() {
                    try target.bind(.text(id), at: Int32(offset + 1))
                }
                while try target.step() {
                    if let asset = assetRecord(from: target, offset: 0),
                       let segment = segmentRecord(from: target, offset: 18) {
                        contexts[segment.id] = SearchCandidate(asset: asset, segment: segment)
                    }
                }
            }
            return (matches, contexts)
        }
    }

    private func segmentContext(
        segmentID: String,
        eligibility: String
    ) throws -> SegmentSearchContext? {
        let target = try contextQuery(count: 1, eligibility: eligibility)
        try target.bind(.text(segmentID), at: 1)
        guard try target.step(),
              let asset = assetRecord(from: target, offset: 0),
              let segment = segmentRecord(from: target, offset: 18) else {
            return nil
        }
        return SegmentSearchContext(
            segment: segment,
            asset: asset,
            evidence: try evidence(segmentID: segmentID)
        )
    }

    /// Stable identity lookup for callers that may span several libraries
    /// containing the same relative path.
    public func asset(id: String) throws -> MediaAssetRecord? {
        let statement = try connection.prepare(
            """
            SELECT id, root_id, relative_path, standardized_path,
                   file_size, modification_time, duration_ms,
                   video_track_count, audio_track_count, is_playable,
                   fingerprint, status, error_message,
                   first_seen_at, last_seen_at,
                   media_kind, pixel_width, pixel_height
            FROM media_asset
            WHERE id = ?
              AND status = 'ready' AND invalidated_at IS NULL AND is_excluded = 0
            """
        )
        try statement.bind(.text(id), at: 1)
        guard try statement.step() else { return nil }
        return assetRecord(from: statement, offset: 0)
    }

    /// 只读检索入口：按扫描提交的相对路径取可见就绪资产。
    public func asset(relativePath: String) throws -> MediaAssetRecord? {
        let statement = try connection.prepare(
            """
            SELECT id, root_id, relative_path, standardized_path,
                   file_size, modification_time, duration_ms,
                   video_track_count, audio_track_count, is_playable,
                   fingerprint, status, error_message,
                   first_seen_at, last_seen_at,
                   media_kind, pixel_width, pixel_height
            FROM media_asset
            WHERE relative_path = ?
              AND status = 'ready' AND invalidated_at IS NULL AND is_excluded = 0
            ORDER BY first_seen_at
            LIMIT 1
            """
        )
        try statement.bind(.text(relativePath), at: 1)
        guard try statement.step() else { return nil }
        return assetRecord(from: statement, offset: 0)
    }

    /// 只读概览计数，口径与检索候选一致（可见就绪资产、活动代际片段）。
    public func libraryStatistics() throws -> MediaLibraryStatistics {
        let statement = try connection.prepare(
            """
            SELECT
                (SELECT count(*) FROM media_asset
                 WHERE status = 'ready' AND invalidated_at IS NULL AND is_excluded = 0),
                (SELECT count(*) FROM segment WHERE is_active = 1),
                (SELECT count(*) FROM segment_embedding e
                 JOIN segment s ON s.id = e.segment_id
                 JOIN media_asset a ON a.id = s.asset_id
                 WHERE a.status = 'ready' AND a.invalidated_at IS NULL
                   AND a.is_excluded = 0 AND s.is_active = 1)
            """
        )
        guard try statement.step() else {
            return MediaLibraryStatistics(assetCount: 0, segmentCount: 0, embeddingCount: 0)
        }
        return MediaLibraryStatistics(
            assetCount: Int(statement.integer(at: 0)),
            segmentCount: Int(statement.integer(at: 1)),
            embeddingCount: Int(statement.integer(at: 2))
        )
    }

    public func segmentFrames(segmentID: String) throws -> [SegmentFrameRecord] {
        let statement = try connection.prepare(
            """
            SELECT id, segment_id, ordinal, time_ms, relative_path, perceptual_hash
            FROM segment_frame WHERE segment_id = ? ORDER BY ordinal
            """
        )
        try statement.bind(.text(segmentID), at: 1)
        var frames: [SegmentFrameRecord] = []
        while try statement.step() {
            guard let id = statement.text(at: 0),
                  let storedSegmentID = statement.text(at: 1),
                  let path = statement.text(at: 4) else { continue }
            frames.append(
                SegmentFrameRecord(
                    id: id,
                    segmentID: storedSegmentID,
                    ordinal: Int(statement.integer(at: 2)),
                    timeMS: statement.integer(at: 3),
                    relativePath: path,
                    perceptualHash: UInt64(bitPattern: statement.integer(at: 5))
                )
            )
        }
        return frames
    }

    public func referencedFrameRelativePaths() throws -> Set<String> {
        let statement = try connection.prepare("SELECT relative_path FROM segment_frame")
        var paths = Set<String>()
        while try statement.step() {
            if let path = statement.text(at: 0) { paths.insert(path) }
        }
        return paths
    }

    public func cachedDescription(
        segmentID: String,
        inputVersion: String
    ) throws -> CachedSegmentDescription? {
        let statement = try connection.prepare(
            """
            SELECT description_json, d.input_version, d.created_at, d.prompt_version,
                   coalesce(r.model_id, '')
            FROM segment_description d
            LEFT JOIN derivation_run r ON r.id = d.derivation_run_id
            JOIN segment_embedding e ON e.segment_id = d.segment_id
            WHERE d.segment_id = ? AND d.input_version = ?
              AND coalesce(json_extract(r.parameters_json, '$.input_revision'), e.derivation_run_id)
                  = e.derivation_run_id
            """
        )
        try statement.bind(.text(segmentID), at: 1)
        try statement.bind(.text(inputVersion), at: 2)
        guard try statement.step(), let json = statement.text(at: 0) else { return nil }
        // 单条损坏的缓存 JSON 不抛错：按"无缓存"处理走重新生成，
        // 提交时 upsert 覆盖坏行，实现自愈。
        guard let description = try? JSONDecoder().decode(
            SegmentDescription.self,
            from: Data(json.utf8)
        ) else { return nil }
        return CachedSegmentDescription(
            description: description,
            inputVersion: statement.text(at: 1) ?? inputVersion,
            promptVersion: statement.text(at: 3) ?? "",
            modelID: statement.text(at: 4) ?? "",
            createdAt: Date(timeIntervalSince1970: statement.real(at: 2))
        )
    }

    /// 展示用：片段最新一份缓存描述（无论 input/prompt/模型版本是否当前）。
    /// 附带证据 revision 是否仍与当前向量一致，供界面标记数据性过期。
    public func latestDescription(segmentID: String) throws -> CachedSegmentDescription? {
        let statement = try connection.prepare(
            """
            SELECT description_json, d.input_version, d.created_at, d.prompt_version,
                   coalesce(r.model_id, ''),
                   e.derivation_run_id IS NOT NULL
                   AND coalesce(
                       json_extract(r.parameters_json, '$.input_revision'),
                       e.derivation_run_id
                   ) = e.derivation_run_id
            FROM segment_description d
            LEFT JOIN derivation_run r ON r.id = d.derivation_run_id
            LEFT JOIN segment_embedding e ON e.segment_id = d.segment_id
            WHERE d.segment_id = ?
            ORDER BY d.created_at DESC
            LIMIT 1
            """
        )
        try statement.bind(.text(segmentID), at: 1)
        guard try statement.step(), let json = statement.text(at: 0) else { return nil }
        guard let description = try? JSONDecoder().decode(
            SegmentDescription.self,
            from: Data(json.utf8)
        ) else { return nil }
        return CachedSegmentDescription(
            description: description,
            inputVersion: statement.text(at: 1) ?? "",
            promptVersion: statement.text(at: 3) ?? "",
            modelID: statement.text(at: 4) ?? "",
            createdAt: Date(timeIntervalSince1970: statement.real(at: 2)),
            isEvidenceCurrent: statement.integer(at: 5) != 0
        )
    }

    /// 展示整个视频时一次取回全部片段描述，避免详情页按片段逐条查询。
    /// 单条损坏的 JSON 只跳过该行，不放大为整页失败。
    public func latestDescriptions(assetID: String) throws -> [String: CachedSegmentDescription] {
        let statement = try connection.prepare(
            """
            SELECT d.segment_id, d.description_json, d.input_version, d.created_at,
                   d.prompt_version, coalesce(r.model_id, ''),
                   e.derivation_run_id IS NOT NULL
                   AND coalesce(
                       json_extract(r.parameters_json, '$.input_revision'),
                       e.derivation_run_id
                   ) = e.derivation_run_id
            FROM segment_description d
            JOIN segment s ON s.id = d.segment_id
            LEFT JOIN derivation_run r ON r.id = d.derivation_run_id
            LEFT JOIN segment_embedding e ON e.segment_id = d.segment_id
            WHERE s.asset_id = ? AND s.is_active = 1
            """
        )
        try statement.bind(.text(assetID), at: 1)
        var descriptions: [String: CachedSegmentDescription] = [:]
        while try statement.step() {
            guard let segmentID = statement.text(at: 0),
                  let json = statement.text(at: 1),
                  let description = try? JSONDecoder().decode(
                      SegmentDescription.self,
                      from: Data(json.utf8)
                  ) else { continue }
            descriptions[segmentID] = CachedSegmentDescription(
                description: description,
                inputVersion: statement.text(at: 2) ?? "",
                promptVersion: statement.text(at: 4) ?? "",
                modelID: statement.text(at: 5) ?? "",
                createdAt: Date(timeIntervalSince1970: statement.real(at: 3)),
                isEvidenceCurrent: statement.integer(at: 6) != 0
            )
        }
        return descriptions
    }

    public func saveDescription(
        segmentID: String,
        sourceFingerprint: String,
        expectedInputRevision: String,
        modelID: String,
        runtimeVersion: String,
        promptVersion: String,
        inputVersion: String,
        description: SegmentDescription,
        now: Date = Date()
    ) throws {
        let jsonData = try JSONEncoder().encode(description)
        let json = String(decoding: jsonData, as: UTF8.self)
        try connection.inTransaction {
            try persistDescription(
                segmentID: segmentID,
                sourceFingerprint: sourceFingerprint,
                expectedInputRevision: expectedInputRevision,
                modelID: modelID,
                runtimeVersion: runtimeVersion,
                promptVersion: promptVersion,
                inputVersion: inputVersion,
                description: description,
                json: json,
                now: now
            )
        }
    }

    /// 描述车道的唯一提交入口：校验 claim 与证据 revision 后，
    /// 在同一事务内保存描述并完成任务。
    func descriptionReuseCandidate(
        segmentID: String, fingerprint: String, modelID: String, promptVersion: String
    ) throws -> VerifiedDescription.Candidate? {
        let query = try connection.prepare(
            """
            SELECT r.id, CASE WHEN json_valid(r.parameters_json) THEN json_extract(r.parameters_json, '$.request_sha256') END,
                   d.description_json, CASE WHEN json_valid(r.parameters_json) THEN json_extract(r.parameters_json, '$.description_proof') END
            FROM segment_description d JOIN derivation_run r ON r.id = d.derivation_run_id
            WHERE d.segment_id = ? AND r.source_fingerprint = ? AND r.model_id = ?
              AND d.prompt_version = ? AND r.status = 'succeeded' AND r.kind = 'description'
              AND r.runtime_version = ?
            """
        )
        try bind([.text(segmentID), .text(fingerprint), .text(modelID), .text(promptVersion),
                  .text(SegmentIndexer.runtimeVersion)], to: query)
        guard try query.step(), let run = query.text(at: 0), let digest = query.text(at: 1),
              let json = query.text(at: 2),
              let value = try? JSONDecoder().decode(SegmentDescription.self, from: Data(json.utf8))
        else { return nil }
        return .init(runID: run, digest: digest, value: value, proof: query.text(at: 3))
    }

    public func commitDescription(
        claim: JobClaimToken,
        segmentID: String,
        sourceFingerprint: String,
        expectedInputRevision: String,
        modelID: String,
        runtimeVersion: String,
        promptVersion: String,
        inputVersion: String,
        description: SegmentDescription,
        now: Date = Date()
    ) throws {
        try commitVerifiedDescription(
            claim: claim, segmentID: segmentID, sourceFingerprint: sourceFingerprint,
            expectedInputRevision: expectedInputRevision, modelID: modelID,
            runtimeVersion: runtimeVersion, promptVersion: promptVersion, inputVersion: inputVersion,
            inference: .init(value: description, requestDigest: nil, reusedRunID: nil), now: now
        )
    }

    func commitVerifiedDescription(
        claim: JobClaimToken,
        segmentID: String,
        sourceFingerprint: String,
        expectedInputRevision: String,
        modelID: String,
        runtimeVersion: String,
        promptVersion: String,
        inputVersion: String,
        inference: VerifiedDescription,
        now: Date = Date()
    ) throws {
        let description = inference.value
        let jsonData = try JSONEncoder().encode(description)
        let json = String(decoding: jsonData, as: UTF8.self)
        try connection.inTransaction {
            try requireActiveClaim(
                claim,
                kind: .describeSegment,
                expectedSegmentID: segmentID
            )
            if let runID = inference.reusedRunID {
                guard let candidate = try descriptionReuseCandidate(
                    segmentID: segmentID, fingerprint: sourceFingerprint,
                    modelID: modelID, promptVersion: promptVersion
                ), candidate.runID == runID, candidate.digest == inference.requestDigest,
                   candidate.proof == inference.proof, candidate.value == description else {
                    throw MediaDatabaseDerivationError.descriptionInputChanged
                }
            }
            try persistDescription(
                segmentID: segmentID,
                sourceFingerprint: sourceFingerprint,
                expectedInputRevision: expectedInputRevision,
                modelID: modelID,
                runtimeVersion: runtimeVersion,
                promptVersion: promptVersion,
                inputVersion: inputVersion,
                description: description,
                json: json,
                requestDigest: inference.requestDigest, reusedRunID: inference.reusedRunID, proof: inference.proof,
                now: now
            )
            try finishJob(claim: claim, now: now)
        }
    }

    /// 当前描述输入所对应的原子证据提交 revision。
    public func descriptionInputRevision(segmentID: String) throws -> String? {
        let statement = try connection.prepare(
            """
            SELECT e.derivation_run_id
            FROM segment_embedding e
            JOIN segment s ON s.id = e.segment_id
            JOIN media_asset a ON a.id = s.asset_id
            WHERE s.id = ? AND a.status = 'ready'
              AND a.invalidated_at IS NULL AND a.is_excluded = 0
            """
        )
        try statement.bind(.text(segmentID), at: 1)
        return try statement.step() ? statement.text(at: 0) : nil
    }

    private func persistDescription(
        segmentID: String,
        sourceFingerprint: String,
        expectedInputRevision: String,
        modelID: String,
        runtimeVersion: String,
        promptVersion: String,
        inputVersion: String,
        description: SegmentDescription,
        json: String,
        requestDigest: String? = nil,
        reusedRunID: String? = nil,
        proof: String? = nil,
        now: Date
    ) throws {
        let source = try connection.prepare(
            """
            SELECT a.id, a.fingerprint, e.derivation_run_id, d.description_json
            FROM segment s
            JOIN media_asset a ON a.id = s.asset_id
            JOIN segment_embedding e ON e.segment_id = s.id
            LEFT JOIN segment_description d ON d.segment_id = s.id
            WHERE s.id = ? AND a.status = 'ready'
              AND a.invalidated_at IS NULL AND a.is_excluded = 0
            """
        )
        try source.bind(.text(segmentID), at: 1)
        guard try source.step(),
              let assetID = source.text(at: 0),
              let fingerprint = source.text(at: 1),
              let currentInputRevision = source.text(at: 2) else {
            throw MediaDatabaseDerivationError.missingTarget
        }
        guard fingerprint == sourceFingerprint else {
            throw MediaDatabaseDerivationError.sourceChanged
        }
        guard currentInputRevision == expectedInputRevision else {
            throw MediaDatabaseDerivationError.descriptionInputChanged
        }
        let previousJSON = source.text(at: 3)
        var parameters = ["prompt_version": promptVersion, "input_revision": expectedInputRevision]
        parameters["request_sha256"] = requestDigest
        parameters["reused_from"] = reusedRunID
        parameters["description_proof"] = proof
        let parametersData = try JSONSerialization.data(withJSONObject: parameters)
        let runID = try insertRun(
            assetID: assetID,
            kind: "description",
            modelID: modelID,
            fingerprint: fingerprint,
            runtimeVersion: runtimeVersion,
            parametersJSON: String(decoding: parametersData, as: UTF8.self),
            now: now
        )
        let statement = try connection.prepare(
            """
            INSERT INTO segment_description (
                segment_id, derivation_run_id, description_json,
                prompt_version, input_version, created_at
            ) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(segment_id) DO UPDATE SET
                derivation_run_id = excluded.derivation_run_id,
                description_json = excluded.description_json,
                prompt_version = excluded.prompt_version,
                input_version = excluded.input_version,
                created_at = CASE WHEN ? IS NULL THEN excluded.created_at ELSE segment_description.created_at END
            """
        )
        let values: [SQLiteValue] = [
            .text(segmentID), .text(runID), .text(json), .text(promptVersion),
            .text(inputVersion), .real(now.timeIntervalSince1970), reusedRunID.map(SQLiteValue.text) ?? .null
        ]
        try bind(values, to: statement)
        _ = try statement.step()
        // A new model run still has its own revision and provenance. Keep
        // the search rows only if the entire stored projection is intact.
        if let previousJSON,
           let previous = try? JSONDecoder().decode(SegmentDescription.self, from: Data(previousJSON.utf8)),
           previous.searchableVisualTexts == description.searchableVisualTexts,
           try visualIndexMatches(segmentID: segmentID, texts: description.searchableVisualTexts) {
            return
        }
        try replaceVisualDescriptionFTS(segmentID: segmentID, description: description)
    }

    @discardableResult
    private func requireActiveClaim(
        _ claim: JobClaimToken,
        kind: JobKind,
        expectedSegmentID: String? = nil
    ) throws -> String? {
        let statement = try connection.prepare(
            """
            SELECT segment_id FROM job
            WHERE id = ? AND kind = ? AND status = 'running' AND attempt_count = ?
            """
        )
        try statement.bind(.text(claim.jobID), at: 1)
        try statement.bind(.text(kind.rawValue), at: 2)
        try statement.bind(.integer(Int64(claim.attemptCount)), at: 3)
        guard try statement.step() else {
            throw MediaDatabaseDerivationError.staleClaim
        }
        let segmentID = statement.text(at: 0)
        if let expectedSegmentID, segmentID != expectedSegmentID {
            throw MediaDatabaseDerivationError.staleClaim
        }
        return segmentID
    }

    private func requireDescriptionInputRevision(
        segmentID: String,
        expected: String
    ) throws {
        guard let current = try descriptionInputRevision(segmentID: segmentID) else {
            throw MediaDatabaseDerivationError.missingTarget
        }
        guard current == expected else {
            throw MediaDatabaseDerivationError.descriptionInputChanged
        }
    }

    private func finishJob(claim: JobClaimToken, now: Date) throws {
        let statement = try connection.prepare(
            """
            UPDATE job
            SET status = 'succeeded', checkpoint_json = ?, error_message = NULL, updated_at = ?
            WHERE id = ? AND status = 'running' AND attempt_count = ?
            RETURNING id
            """
        )
        try statement.bind(.text(checkpoint(stage: "complete")), at: 1)
        try statement.bind(.real(now.timeIntervalSince1970), at: 2)
        try statement.bind(.text(claim.jobID), at: 3)
        try statement.bind(.integer(Int64(claim.attemptCount)), at: 4)
        guard try statement.step() else { throw MediaDatabaseDerivationError.staleClaim }
    }

    private func evidence(segmentID: String) throws -> [SearchEvidence] {
        let statement = try connection.prepare(
            """
            SELECT id, 'transcript', text, start_ms, end_ms
            FROM transcript_segment WHERE segment_id = ?
            UNION ALL
            SELECT id, 'ocr', text, start_ms, end_ms
            FROM ocr_observation WHERE segment_id = ?
            ORDER BY 4, 2
            """
        )
        try statement.bind(.text(segmentID), at: 1)
        try statement.bind(.text(segmentID), at: 2)
        var rows: [SearchEvidence] = []
        while try statement.step() {
            guard let id = statement.text(at: 0),
                  let rawKind = statement.text(at: 1),
                  let kind = SearchEvidenceKind(rawValue: rawKind),
                  let text = statement.text(at: 2) else { continue }
            rows.append(
                SearchEvidence(
                    id: id,
                    kind: kind,
                    text: text,
                    startMS: statement.integer(at: 3),
                    endMS: statement.integer(at: 4)
                )
            )
        }
        return rows
    }

    private func visualIndexMatches(segmentID: String, texts: [String]) throws -> Bool {
        let rows = try connection.prepare(
            "SELECT evidence_id, text FROM evidence_fts WHERE segment_id = ? AND evidence_type = 'visual' ORDER BY rowid"
        )
        try rows.bind(.text(segmentID), at: 1)
        for (index, text) in texts.enumerated() {
            guard try rows.step(), rows.text(at: 0) == "\(segmentID):visual:\(index)",
                  let value = rows.text(at: 1), value.utf8.elementsEqual(text.utf8) else { return false }
        }
        return try !rows.step()
    }

    private func replaceVisualDescriptionFTS(
        segmentID: String,
        description: SegmentDescription
    ) throws {
        let delete = try connection.prepare(
            "DELETE FROM evidence_fts WHERE segment_id = ? AND evidence_type = 'visual'"
        )
        try delete.bind(.text(segmentID), at: 1)
        _ = try delete.step()

        for (index, text) in description.searchableVisualTexts.enumerated() {
            try insertFTS(
                segmentID: segmentID,
                type: SearchEvidenceKind.visual.rawValue,
                evidenceID: "\(segmentID):visual:\(index)",
                text: text
            )
        }
    }

    private func insertFTS(
        segmentID: String,
        type: String,
        evidenceID: String,
        text: String
    ) throws {
        let statement = try connection.prepare(
            """
            INSERT INTO evidence_fts (segment_id, evidence_type, evidence_id, text)
            VALUES (?, ?, ?, ?)
            """
        )
        try bind(
            [.text(segmentID), .text(type), .text(evidenceID), .text(text)],
            to: statement
        )
        _ = try statement.step()
    }

    private func insertRun(
        assetID: String,
        kind: String,
        modelID: String,
        fingerprint: String,
        runtimeVersion: String,
        parametersJSON: String = "{}",
        now: Date
    ) throws -> String {
        let id = UUID().uuidString
        let statement = try connection.prepare(
            """
            INSERT INTO derivation_run (
                id, asset_id, kind, model_id, model_sha, runtime_version,
                parameters_json, source_fingerprint, status, started_at,
                completed_at, error_message
            ) VALUES (?, ?, ?, ?, NULL, ?, ?, ?, 'succeeded', ?, ?, NULL)
            """
        )
        let values: [SQLiteValue] = [
            .text(id), .text(assetID), .text(kind), .text(modelID),
            .text(runtimeVersion), .text(parametersJSON), .text(fingerprint),
            .real(now.timeIntervalSince1970), .real(now.timeIntervalSince1970)
        ]
        try bind(values, to: statement)
        _ = try statement.step()
        return id
    }

    private func assetID(for segmentID: String) throws -> String {
        let statement = try connection.prepare("SELECT asset_id FROM segment WHERE id = ?")
        try statement.bind(.text(segmentID), at: 1)
        guard try statement.step(), let assetID = statement.text(at: 0) else {
            throw MediaDatabaseDerivationError.missingTarget
        }
        return assetID
    }

    private func bind(_ values: [SQLiteValue], to statement: SQLiteStatement) throws {
        for (index, value) in values.enumerated() {
            try statement.bind(value, at: Int32(index + 1))
        }
    }

    private func assetRecord(from statement: SQLiteStatement, offset: Int32) -> MediaAssetRecord? {
        guard let id = statement.text(at: offset),
              let rootID = statement.text(at: offset + 1),
              let relativePath = statement.text(at: offset + 2),
              let standardizedPath = statement.text(at: offset + 3),
              let fingerprint = statement.text(at: offset + 10),
              let rawStatus = statement.text(at: offset + 11),
              let status = MediaAssetStatus(rawValue: rawStatus) else { return nil }
        return MediaAssetRecord(
            id: id,
            rootID: rootID,
            relativePath: relativePath,
            standardizedPath: standardizedPath,
            fileSize: statement.integer(at: offset + 4),
            modificationDate: Date(timeIntervalSince1970: statement.real(at: offset + 5)),
            durationMS: statement.integer(at: offset + 6),
            videoTrackCount: Int(statement.integer(at: offset + 7)),
            audioTrackCount: Int(statement.integer(at: offset + 8)),
            isPlayable: statement.integer(at: offset + 9) != 0,
            fingerprint: fingerprint,
            status: status,
            errorMessage: statement.text(at: offset + 12),
            firstSeenAt: Date(timeIntervalSince1970: statement.real(at: offset + 13)),
            lastSeenAt: Date(timeIntervalSince1970: statement.real(at: offset + 14)),
            mediaKind: MediaKind(rawValue: statement.text(at: offset + 15) ?? "") ?? .video,
            pixelWidth: Int(statement.integer(at: offset + 16)),
            pixelHeight: Int(statement.integer(at: offset + 17))
        )
    }

    private func segmentRecord(from statement: SQLiteStatement, offset: Int32) -> SegmentRecord? {
        guard let id = statement.text(at: offset),
              let assetID = statement.text(at: offset + 1) else { return nil }
        return SegmentRecord(
            id: id,
            assetID: assetID,
            ordinal: Int(statement.integer(at: offset + 2)),
            startMS: statement.integer(at: offset + 3),
            endMS: statement.integer(at: offset + 4),
            segmentationVersion: Int(statement.integer(at: offset + 5))
        )
    }

    private func vectorData(_ values: [Float]) -> Data {
        values.withUnsafeBytes { Data($0) }
    }

    private func decodeVector(_ data: Data) -> [Float] {
        guard data.count.isMultiple(of: MemoryLayout<Float>.size) else { return [] }
        var values = [Float](
            repeating: 0,
            count: data.count / MemoryLayout<Float>.size
        )
        _ = values.withUnsafeMutableBytes { destination in
            data.copyBytes(to: destination)
        }
        return values
    }

    func checkpoint(stage: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: ["stage": stage])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private func stage(from checkpoint: String?) -> String? {
        guard let checkpoint,
              let data = checkpoint.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else { return nil }
        return object["stage"]
    }
}
