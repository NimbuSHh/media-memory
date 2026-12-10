import Foundation

/// Rebuildable visual groups. File order, rather than an opaque asset identifier
/// or a changing score, determines each representative and the group's position.
/// A member must match the representative; similarity is not transitive.
public enum CullingSimilarity {
    public static func groups(in items: [CullingItem]) -> [[String]] {
        let candidates = items.filter {
            $0.asset.mediaKind == .image && $0.currentAutoReport?.perceptualHash != nil
                && ($0.currentAutoReport?.luminanceVariance ?? 0) > 0.002
        }.sorted(by: fileOrder)
        var groups: [[CullingItem]] = []
        for item in candidates {
            let hash = item.currentAutoReport!.perceptualHash!
            let aspect = Double(max(1, item.asset.pixelWidth)) / Double(max(1, item.asset.pixelHeight))
            if let index = groups.firstIndex(where: { group in
                let reference = group[0]
                let otherAspect = Double(max(1, reference.asset.pixelWidth)) / Double(max(1, reference.asset.pixelHeight))
                return abs(log(aspect / otherAspect)) < 0.08
                    && (hash ^ reference.currentAutoReport!.perceptualHash!).nonzeroBitCount <= 6
            }) { groups[index].append(item) }
            else { groups.append([item]) }
        }
        return groups.filter { $0.count > 1 }.map { group in
            group.sorted {
                let lhs = $0.currentAutoReport?.comparableScore ?? -1
                let rhs = $1.currentAutoReport?.comparableScore ?? -1
                return lhs == rhs ? fileOrder($0, $1) : lhs > rhs
            }.map(\.id)
        }
    }

    private static func fileOrder(_ lhs: CullingItem, _ rhs: CullingItem) -> Bool {
        let order = lhs.asset.standardizedPath.localizedStandardCompare(rhs.asset.standardizedPath)
        return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
    }
}
