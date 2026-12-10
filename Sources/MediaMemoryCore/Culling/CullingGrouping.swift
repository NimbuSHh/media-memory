import Foundation

/// Rebuildable grouping uses its own fixed overview features, not a changing score.
/// A display group is not a deletion decision and a burst scope need not be a display group.
public enum CullingGrouping {
    public static let version = "grouping-scene-v2"

    private struct Entry {
        var item: CullingItem
        var feature: CullingGroupingFeature?
        var number: UInt64?
        var prefix: String
        var sourceKey: String
        var partitionID: String?
        var hasStaleConstraint: Bool
        var orderingAmbiguous: Bool = false
        var scene: [Float]? = nil
        var time: CullingCaptureTime? {
            guard let time = feature?.captureTime, time.isReliable else { return nil }
            return time
        }
    }

    public static func build(batchID: String, items: [CullingItem],
                             features: [CullingGroupingFeature],
                             fixedPartitions: [CullingFixedPartition] = [],
                             previous: CullingGroupingSnapshot? = nil) -> CullingGroupingSnapshot {
        let constraints = constraintDigest(fixedPartitions)
        let itemMap = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var currentFeatures: [String: CullingGroupingFeature] = [:]
        for feature in features where [CullingGroupingFeature.currentVersion, CullingGroupingFeature.legacyVersion].contains(feature.featureVersion)
            && feature.renderingVersion == CullingGroupingFeature.currentRenderingVersion {
            guard let item = itemMap[feature.assetID], item.asset.fingerprint == feature.sourceFingerprint else { continue }
            guard feature.captureTime.map(\.isReliable) ?? true,
                  feature.normalizedLuminanceVariance.map({ $0.isFinite && (0...1).contains($0) }) ?? true else { continue }
            if currentFeatures[feature.assetID]?.featureVersion == CullingGroupingFeature.currentVersion,
               feature.featureVersion == CullingGroupingFeature.legacyVersion { continue }
            currentFeatures[feature.assetID] = feature
        }
        var claims: [String: [(String, String)]] = [:]
        for partition in fixedPartitions.sorted(by: { byteLess($0.id, $1.id) }) {
            for (id, fingerprint) in partition.members {
                claims[id, default: []].append((partition.id, fingerprint))
            }
        }
        var entries: [Entry] = itemMap.values.map { item in
            let feature = currentFeatures[item.id]
            let sequence = filenameSequence(item.asset.filename)
            let directory = (item.asset.standardizedPath as NSString).deletingLastPathComponent
            let serial = feature?.cameraSerial?.trimmingCharacters(in: .whitespacesAndNewlines)
            let camera = serial.flatMap { $0.isEmpty ? nil : $0 }
            // Without a camera serial, unlike prefixes are not evidence of one source sequence.
            let source = CullingGroupingDigest.of([item.asset.rootID, directory, camera ?? "", camera == nil ? sequence.prefix : ""])
            let matching = claims[item.id] ?? []
            let partition = matching.count == 1 && matching[0].1 == item.asset.fingerprint ? matching[0].0 : nil
            return Entry(item: item, feature: feature, number: sequence.number, prefix: sequence.prefix,
                sourceKey: source, partitionID: partition,
                hasStaleConstraint: !matching.isEmpty && partition == nil,
                scene: feature.flatMap { value in
                    guard value.state == .ready, (value.normalizedLuminanceVariance ?? 0) > 0.002,
                          value.sceneDescriptor?.isValid == true else { return nil }
                    return value.sceneDescriptor?.values
                })
        }
        entries.sort { entryFileLess($0, $1) }
        var numberClaims: [String: [Int]] = [:]
        for i in entries.indices where entries[i].item.asset.mediaKind == .image {
            if let number = entries[i].number {
                let key = CullingGroupingDigest.of([entries[i].sourceKey, entries[i].prefix, String(number)])
                numberClaims[key, default: []].append(i)
            }
        }
        for indices in numberClaims.values where indices.count > 1 {
            for i in indices { entries[i].orderingAmbiguous = true }
        }
        var allSourceOrder: [String] = []
        var allSources: [String: [Entry]] = [:]
        for entry in entries {
            if allSources[entry.sourceKey] == nil { allSourceOrder.append(entry.sourceKey) }
            allSources[entry.sourceKey, default: []].append(entry)
        }
        let orderedEntries = allSourceOrder.flatMap { chronologySegments(allSources[$0] ?? []).flatMap { $0 } }
        let position = Dictionary(uniqueKeysWithValues: orderedEntries.enumerated().map { ($0.element.item.id, $0.offset) })
        var used: Set<String> = []
        var drafts: [CullingPhotoGroup] = []
        var scopes: [CullingGroupingScope] = []
        var ordered: [String] = []

        // A fixed partition never absorbs new arrivals. A stale/ambiguous member
        // becomes a visible singleton while all unaffected constraints stay fixed.
        let fixedIDs = Set(entries.compactMap(\.partitionID))
        for id in fixedIDs.sorted(by: byteLess) {
            let members = entries.filter { $0.partitionID == id }
            used.formUnion(members.map { $0.item.id })
            drafts.append(makeGroup(batchID: batchID, entries: members, fixedID: id, wide: []))
        }
        for entry in entries where entry.hasStaleConstraint || entry.item.asset.mediaKind != .image {
            used.insert(entry.item.id)
            drafts.append(makeGroup(batchID: batchID, entries: [entry], fixedID: nil, wide: []))
        }

        // Fixed members remain in the source sequence as barriers. Removing them
        // first would let free members on either side silently bridge a manual split.
        let free = entries.filter { $0.item.asset.mediaKind == .image }
        var sourceOrder: [String] = []
        var sources: [String: [Entry]] = [:]
        for entry in free {
            if sources[entry.sourceKey] == nil { sourceOrder.append(entry.sourceKey) }
            sources[entry.sourceKey, default: []].append(entry)
        }
        for source in sourceOrder {
            let segments = chronologySegments(sources[source] ?? []).flatMap { segment in
                segment.split(whereSeparator: { used.contains($0.item.id) }).map(Array.init)
            }
            for segment in segments {
                ordered.append(contentsOf: segment.map { $0.item.id })
                var current: [Entry] = []
                var wide: [String] = []
                var burst: [Entry] = []
                var sceneContext = SceneContext()
                func finishGroup() {
                    guard !current.isEmpty else { return }
                    drafts.append(makeGroup(batchID: batchID, entries: current, fixedID: nil, wide: wide))
                    current = []; wide = []; sceneContext = SceneContext()
                }
                func finishBurst() {
                    if burst.count >= 7 {
                        scopes.append(makeScope(batchID: batchID, entries: burst, kind: .burst,
                                                constraintRevision: constraints))
                    }
                    burst = []
                }
                var previousEntry: Entry?
                for entry in segment {
                    let adjacentBurst = previousEntry.map { reliableBurst($0, entry) } ?? false
                    if !adjacentBurst { finishBurst() }
                    burst.append(entry)
                    if let representative = current.first, let last = current.last {
                        let gapAllows = permitsSameSegment(last, entry)
                        let threshold = reliableBurst(last, entry) ? 10 : 6
                        let sceneDecision = sceneContinuation(last, entry, context: sceneContext)
                        var matches = sceneDecision ?? (gapAllows
                            && visualMatch(representative, entry, threshold: threshold)
                            && visualMatch(last, entry, threshold: threshold))
                        if sceneDecision == nil, let scene = entry.scene, !sceneContext.sum.isEmpty {
                            matches = matches && sceneContext.permits(scene)
                        }
                        if matches {
                            if !visualMatch(representative, entry, threshold: 6)
                                || !visualMatch(last, entry, threshold: 6) { wide.append(entry.item.id) }
                            current.append(entry)
                        } else {
                            finishGroup(); current = [entry]
                        }
                    } else { current = [entry] }
                    if let scene = entry.scene { sceneContext.append(scene) }
                    previousEntry = entry
                }
                finishGroup(); finishBurst()
            }
        }
        // Use one total order rather than a pair-dependent capture/file comparator,
        // which could become non-transitive for interleaved camera sequences.
        drafts.sort { lhs, rhs in
            guard let a = lhs.memberIDs.first, let b = rhs.memberIDs.first else { return lhs.memberIDs.count > rhs.memberIDs.count }
            return (position[a] ?? .max) < (position[b] ?? .max)
        }
        var oldGroups = previous?.groups ?? []
        for i in drafts.indices {
            let candidate = drafts[i]
            let oldIndex: Int?
            if candidate.isFixed {
                oldIndex = oldGroups.firstIndex { $0.id == candidate.id }
            } else {
                oldIndex = oldGroups.firstIndex { old in
                    !old.isFixed && old.memberIDs.first.map(candidate.memberIDs.contains) == true
                }
            }
            if let oldIndex {
                let old = oldGroups.remove(at: oldIndex)
                drafts[i].id = old.id
                drafts[i].revision = old.signature == candidate.signature ? old.revision
                    : (old.revision < .max ? old.revision + 1 : .max)
            }
        }
        ordered = drafts.flatMap(\.memberIDs)
        return CullingGroupingSnapshot(groups: drafts, burstScopes: scopes, orderedAssetIDs: ordered,
            constraintRevision: constraints,
            staleFixedMemberIDs: entries.filter(\.hasStaleConstraint).map { $0.item.id })
    }

    private struct SceneContext {
        var sum: [Double] = []
        var representatives: [[Float]] = []

        mutating func append(_ scene: [Float]) {
            if sum.isEmpty { sum = scene.map(Double.init) }
            else { for i in sum.indices { sum[i] += Double(scene[i]) } }
            if representatives.isEmpty || (representatives.count < 8
                && representatives.allSatisfy({ CullingSceneDescriptor.distance($0, scene) > 0.25 })) {
                representatives.append(scene)
            }
        }

        func permits(_ scene: [Float]) -> Bool {
            guard sum.count == scene.count, !representatives.isEmpty else { return false }
            let norm = sqrt(sum.reduce(0) { $0 + $1 * $1 })
            guard norm > 0.000_001 else { return false }
            var squared = 0.0
            for i in sum.indices { let d = Double(scene[i]) - sum[i] / norm; squared += d * d }
            return squared <= 0.55 * 0.55
                && representatives.allSatisfy { CullingSceneDescriptor.distance($0, scene) <= 0.85 }
        }
    }

    /// nil means unavailable scene evidence; false is an actual scene boundary
    /// and must never be overturned by an accidental hash collision.
    private static func sceneContinuation(_ a: Entry, _ b: Entry, context: SceneContext) -> Bool? {
        guard let x = a.scene, let y = b.scene, a.sourceKey == b.sourceKey,
              !a.orderingAmbiguous, !b.orderingAmbiguous,
              let at = a.time, let bt = b.time, let gap = at.interval(to: bt) else { return nil }
        guard gap.upper <= 120 else { return false }
        return CullingSceneDescriptor.distance(x, y) <= (gap.upper <= 30 ? 0.60 : 0.40)
            && context.permits(y)
    }

    public static func manualScope(batchID: String, items: [CullingItem]) throws -> CullingGroupingScope {
        guard (2...60).contains(items.count), Set(items.map(\.id)).count == items.count,
              items.allSatisfy({ $0.asset.mediaKind == .image }) else { throw CullingGroupingError.invalidManualRange }
        let sorted = items.sorted { itemFileLess($0, $1) }
        let members = sorted.map(\.id)
        let fingerprints = Dictionary(uniqueKeysWithValues: sorted.map { ($0.id, $0.asset.fingerprint) })
        return CullingGroupingScope(id: "manual-" + CullingGroupingDigest.of([batchID] + members),
            memberIDs: members, sourceFingerprints: fingerprints,
            revision: CullingGroupingDigest.of(fingerprints), kind: .manual)
    }

    /// The one scope planner shared by scheduling, persistence and the UI.
    /// Scene groups take priority; old hash-only burst evidence remains a fallback.
    public static func comparisonScopes(in snapshot: CullingGroupingSnapshot, includingSuppressed: Bool = false) -> [CullingGroupingScope] {
        let sceneIDs = Set(snapshot.groups.filter { $0.sceneFeatureBased == true || $0.isFixed }.flatMap(\.memberIDs))
        let fallbackBursts = snapshot.burstScopes.filter {
            $0.memberIDs.count >= 7 && (includingSuppressed || sceneIDs.isDisjoint(with: $0.memberIDs))
        }
        let burstIDs = Set(fallbackBursts.flatMap(\.memberIDs))
        var result = snapshot.groups.filter { $0.memberIDs.count >= 2 }
            .filter { group in
                // A partially intersecting burst must not suppress the rest of a group.
                includingSuppressed || !Set(group.memberIDs).isSubset(of: burstIDs)
            }.flatMap { comparisonScopes(for: $0, constraintRevision: snapshot.constraintRevision) }
        for burst in fallbackBursts { result += windows(of: burst) }
        return result
    }

    public static func comparisonScopes(for group: CullingPhotoGroup, constraintRevision: String) -> [CullingGroupingScope] {
        guard group.memberIDs.count >= 2 else { return [] }
        return windows(of: CullingGroupingScope(id: group.id, memberIDs: group.memberIDs,
            sourceFingerprints: group.sourceFingerprints, revision: group.signature, kind: .group,
            constraintRevision: constraintRevision))
    }

    public static func windows(of scope: CullingGroupingScope) -> [CullingGroupingScope] {
        guard scope.memberIDs.count >= 2 else { return [] }
        if scope.memberIDs.count <= 60 { return [scope] }
        var result: [CullingGroupingScope] = []
        var start = 0
        while start < scope.memberIDs.count {
            let end = min(start + 60, scope.memberIDs.count)
            let members = Array(scope.memberIDs[start..<end])
            let fingerprints = Dictionary(uniqueKeysWithValues: members.compactMap { id in
                scope.sourceFingerprints[id].map { (id, $0) }
            })
            let id = "window-" + CullingGroupingDigest.of([scope.id, members[0]])
            // No whole-group signature: an append cannot invalidate unchanged earlier windows.
            let revision = CullingGroupingDigest.of([version, scope.constraintRevision] + members
                + members.map { fingerprints[$0] ?? "missing" })
            result.append(.init(id: id, memberIDs: members, sourceFingerprints: fingerprints,
                revision: revision, kind: .sceneWindow, constraintRevision: scope.constraintRevision))
            if end == scope.memberIDs.count { break }
            start = end - 2
        }
        return result
    }

    public static func merging(groupIDs: Set<String>, snapshot: CullingGroupingSnapshot,
                               items: [CullingItem], existing: [CullingFixedPartition] = []) throws -> [CullingFixedPartition] {
        let groups = snapshot.groups.filter { groupIDs.contains($0.id) }
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let members = groups.flatMap(\.memberIDs)
        guard groupIDs.count >= 2, groups.count == groupIDs.count,
              !members.isEmpty, Set(members).count == members.count,
              members.allSatisfy({ byID[$0]?.asset.mediaKind == .image }) else { throw CullingGroupingError.invalidPartition }
        let union = CullingPhotoGroup(id: "merge", memberIDs: members,
            sourceFingerprints: Dictionary(groups.flatMap { $0.sourceFingerprints.map { ($0.key, $0.value) } },
                uniquingKeysWith: { first, _ in first }))
        return try fixing(group: union, memberGroups: [members], items: items, existing: existing)
    }

    /// Splits exactly the current visible group, or freezes it as one partition.
    /// No omitted, duplicated, stale, or newly added member can be changed silently.
    public static func fixing(group: CullingPhotoGroup, memberGroups: [[String]], items: [CullingItem],
                              existing: [CullingFixedPartition] = []) throws -> [CullingFixedPartition] {
        let flat = memberGroups.flatMap { $0 }
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard !memberGroups.isEmpty, memberGroups.allSatisfy({ !$0.isEmpty }),
              Set(flat).count == flat.count, Set(flat) == Set(group.memberIDs),
              flat.allSatisfy({ byID[$0]?.asset.fingerprint == group.sourceFingerprints[$0] }) else {
            throw CullingGroupingError.invalidPartition
        }
        let changed = Set(flat)
        var result = existing.compactMap { partition -> CullingFixedPartition? in
            let retained = partition.members.filter { !changed.contains($0.key) }
            return retained.isEmpty ? nil : CullingFixedPartition(id: partition.id, members: retained)
        }
        for members in memberGroups {
            result.append(CullingFixedPartition(members: Dictionary(uniqueKeysWithValues: members.map {
                ($0, byID[$0]!.asset.fingerprint)
            })))
        }
        return result
    }

    public static func constraintDigest(_ partitions: [CullingFixedPartition]) -> String {
        CullingGroupingDigest.of(partitions.sorted { byteLess($0.id, $1.id) })
    }

    public static func stableFileOrder(_ items: [CullingItem]) -> [CullingItem] {
        items.sorted(by: itemFileLess)
    }

    private static func chronologySegments(_ values: [Entry]) -> [[Entry]] {
        guard !values.isEmpty else { return [] }
        let numbered = values.compactMap(\.number)
        let trustworthyNumbers = numbered.count == values.count && Set(numbered).count == numbered.count
            && Set(values.map(\.prefix)).count == 1
        var segments: [[Entry]] = []
        for entry in values {
            var split = segments.isEmpty
            if let previous = segments.last?.last {
                if (previous.time == nil) != (entry.time == nil) { split = true }
                if let a = previous.time, let b = entry.time {
                    if a.clockDomain != b.clockDomain { split = true }
                    if trustworthyNumbers && b.lowerBound < a.lowerBound && b.upperBound <= a.lowerBound { split = true }
                }
                if let a = previous.number, let b = entry.number, previous.prefix == entry.prefix,
                   b > a, b - a > 20 { split = true }
            }
            if split { segments.append([entry]) } else { segments[segments.count - 1].append(entry) }
        }
        return segments.map { segment in
            segment.sorted { a, b in
                if let x = a.time, let y = b.time, x.clockDomain == y.clockDomain,
                   x.lowerBound != y.lowerBound { return x.lowerBound < y.lowerBound }
                return entryFileLess(a, b)
            }
        }
    }

    private static func reliableBurst(_ a: Entry, _ b: Entry) -> Bool {
        guard a.sourceKey == b.sourceKey, !a.hasStaleConstraint, !b.hasStaleConstraint,
              !a.orderingAmbiguous, !b.orderingAmbiguous,
              a.partitionID == b.partitionID, let x = a.time, let y = b.time,
              let gap = x.interval(to: y) else { return false }
        if let i = a.number, let j = b.number, a.prefix == b.prefix, j > i, j - i > 20 { return false }
        return gap.upper <= 1.5
    }

    private static func permitsSameSegment(_ a: Entry, _ b: Entry) -> Bool {
        guard a.sourceKey == b.sourceKey else { return false }
        if let x = a.time, let y = b.time, let gap = x.interval(to: y) {
            if gap.lower > 8 { return false }
            return reliableBurst(a, b) || visualMatch(a, b, threshold: 6)
        }
        guard a.time == nil, b.time == nil, a.prefix == b.prefix,
              let i = a.number, let j = b.number, i < .max, j == i + 1 else { return false }
        return visualMatch(a, b, threshold: 6)
    }

    private static func visualMatch(_ a: Entry, _ b: Entry, threshold: Int) -> Bool {
        guard let x = a.feature, let y = b.feature, x.state == .ready, y.state == .ready,
              let hx = x.perceptualHash, let hy = y.perceptualHash,
              let vx = x.normalizedLuminanceVariance, let vy = y.normalizedLuminanceVariance,
              vx.isFinite, vy.isFinite, vx > 0.002, vy > 0.002,
              x.displayWidth > 0, x.displayHeight > 0, y.displayWidth > 0, y.displayHeight > 0 else { return false }
        let aspectA = Double(x.displayWidth) / Double(x.displayHeight)
        let aspectB = Double(y.displayWidth) / Double(y.displayHeight)
        return abs(log(aspectA / aspectB)) < 0.08 && (hx ^ hy).nonzeroBitCount <= threshold
    }

    private static func makeGroup(batchID: String, entries: [Entry], fixedID: String?,
                                  wide: [String]) -> CullingPhotoGroup {
        let ids = entries.map { $0.item.id }
        let fingerprints = Dictionary(uniqueKeysWithValues: entries.map { ($0.item.id, $0.item.asset.fingerprint) })
        let featureDigests = entries.map { $0.feature.map(CullingGroupingDigest.of) ?? "unavailable" }
        let signature = CullingGroupingDigest.of([version, fixedID ?? "automatic"] + ids
            + entries.map { $0.item.asset.fingerprint } + featureDigests + wide)
        let id = fixedID.map { "fixed-" + $0 }
            ?? "group-" + CullingGroupingDigest.of([batchID, ids.first ?? "empty"])
        return CullingPhotoGroup(id: id, memberIDs: ids, isFixed: fixedID != nil, wideCandidateIDs: wide,
                                 sourceFingerprints: fingerprints, signature: signature,
                                 sceneFeatureBased: entries.contains { $0.scene != nil })
    }

    private static func makeScope(batchID: String, entries: [Entry], kind: CullingGroupingScopeKind,
                                  constraintRevision: String) -> CullingGroupingScope {
        let ids = entries.map { $0.item.id }
        let fingerprints = Dictionary(uniqueKeysWithValues: entries.map { ($0.item.id, $0.item.asset.fingerprint) })
        let identity = CullingGroupingDigest.of([batchID, kind.rawValue, ids.first ?? "empty"])
        let revision = CullingGroupingDigest.of([version, constraintRevision] + ids
            + entries.map { $0.item.asset.fingerprint }
            + entries.map { $0.feature.map(CullingGroupingDigest.of) ?? "unavailable" })
        return CullingGroupingScope(id: kind.rawValue + "-" + identity, memberIDs: ids,
            sourceFingerprints: fingerprints, revision: revision, kind: kind,
            constraintRevision: constraintRevision)
    }

    private static func filenameSequence(_ filename: String) -> (prefix: String, number: UInt64?) {
        let stem = (filename as NSString).deletingPathExtension
        let bytes = Array(stem.utf8)
        var end = bytes.count
        while end > 0, (48...57).contains(bytes[end - 1]) { end -= 1 }
        guard end < bytes.count else { return (stem, nil) }
        return (String(decoding: bytes[..<end], as: UTF8.self),
                UInt64(String(decoding: bytes[end...], as: UTF8.self)))
    }

    private static func itemFileLess(_ a: CullingItem, _ b: CullingItem) -> Bool {
        if a.asset.standardizedPath != b.asset.standardizedPath {
            return naturalLess(a.asset.standardizedPath, b.asset.standardizedPath)
        }
        return byteLess(a.id, b.id)
    }
    private static func entryFileLess(_ a: Entry, _ b: Entry) -> Bool { itemFileLess(a.item, b.item) }
    private static func byteLess(_ a: String, _ b: String) -> Bool {
        a.utf8.lexicographicallyPrecedes(b.utf8)
    }

    /// Locale-independent numeric byte ordering. Leading zeros are a stable tie break.
    private static func naturalLess(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var i = 0, j = 0
        while i < x.count && j < y.count {
            if (48...57).contains(x[i]), (48...57).contains(y[j]) {
                let startI = i, startJ = j
                while i < x.count && (48...57).contains(x[i]) { i += 1 }
                while j < y.count && (48...57).contains(y[j]) { j += 1 }
                var significantI = startI, significantJ = startJ
                while significantI < i - 1 && x[significantI] == 48 { significantI += 1 }
                while significantJ < j - 1 && y[significantJ] == 48 { significantJ += 1 }
                if i - significantI != j - significantJ { return i - significantI < j - significantJ }
                let lhs = x[significantI..<i], rhs = y[significantJ..<j]
                if lhs != rhs { return lhs.lexicographicallyPrecedes(rhs) }
                if i - startI != j - startJ { return i - startI < j - startJ }
            } else {
                if x[i] != y[j] { return x[i] < y[j] }
                i += 1; j += 1
            }
        }
        return x.count < y.count
    }
}
