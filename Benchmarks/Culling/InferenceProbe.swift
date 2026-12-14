// Build with the three culling view model files as described in inference-2026-12-14.md.
// The shell only supplies model configuration. Library imports and exports are disabled.
import AppKit
import CryptoKit
@testable import MediaMemoryCore

@MainActor
final class AppModel {
    var configuration: ModelConfiguration?
    var isCullingPresented = false
    var assets: [MediaAssetRecord] = []

    func authorizedCullingSource(assetID: String) async throws -> (MediaAssetRecord, URL) {
        throw CullingStoreError.sourceUnavailable(assetID)
    }

    func libraryExporter() -> CullingExporter { CullingExporter() }
    func importCullingExport(_ url: URL) -> Bool { false }
}

@main @MainActor
struct InferenceProbe {
    struct Manifest: Decodable {
        struct Item: Decodable { let id: String, sha256: String }
        let items: [Item]
    }
    enum Failure: Error { case input, endpoint, workflow, incomplete }

    static func main() async {
        do { try await measure() }
        catch {
            // Do not log the user's configuration, credentials or model output.
            print("Probe failed", error as? Failure ?? .workflow)
            exit(1)
        }
    }

    static func measure() async throws {
        let singletons = CommandLine.arguments.count == 3 && CommandLine.arguments[2] == "--singletons"
        guard CommandLine.arguments.count == 2 || singletons else { throw Failure.input }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let images = root.appendingPathComponent("public")
        try files.createDirectory(at: images, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let source = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let spec = URL(fileURLWithPath: "Benchmarks/Culling/aadb-holdout-v6.json")
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: spec))
        let sizes = singletons ? Array(repeating: 1, count: 16) : [2, 6, 8]
        for (offset, row) in manifest.items.prefix(sizes.reduce(0, +)).enumerated() {
            let data = try Data(contentsOf: source.appendingPathComponent(row.id))
            guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == row.sha256 else {
                throw Failure.input
            }
            try data.write(to: images.appendingPathComponent(String(format: "P%03d.jpg", offset + 1)))
        }
        let app = AppModel()
        app.configuration = try ModelConfiguration.load(from: files.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MediaMemory/models.json"))
        guard app.configuration?.description.endpointURL?.isLoopbackHost == true else { throw Failure.endpoint }
        let vm = CullingViewModel()
        vm.app = app
        let store = try CullingStore(url: root.appendingPathComponent("test.sqlite"))
        vm.store = store
        vm.sources = try CullingSourceCatalog(url: root.appendingPathComponent("sources.json"))
        let start = ContinuousClock.now
        vm.openSources([images], append: false)
        await vm.importTask?.value
        guard let batch = vm.batch, batch.items.count == sizes.reduce(0, +), vm.error == nil else { throw Failure.input }
        let items = batch.items.sorted { $0.asset.filename < $1.asset.filename }
        let ids = items.map(\.id)
        var partitions: [CullingFixedPartition] = []
        var cursor = 0
        for size in sizes {
            let members = items[cursor..<(cursor + size)].map { ($0.id, $0.asset.fingerprint) }
            cursor += size
            partitions.append(.init(id: "group-\(cursor)", members: Dictionary(uniqueKeysWithValues: members)))
        }
        _ = try await store.saveFixedPartitions(batchID: batch.id, partitions: partitions, expectedRevision: 0)
        try await vm.reloadSelection()
        app.isCullingPresented = true
        vm.startGrouping()
        try await finish(vm, ids: ids, start: start, phase: "fresh", expectedSizes: sizes)
        if singletons { return }

        vm.view.selectedAssetID = ids[0]
        vm.view.selectedAssetIDs = [ids[0]]
        vm.exportSnapshot = nil
        let split = ContinuousClock.now
        vm.splitCurrentGroup()
        guard vm.isBusy else { throw Failure.workflow }
        while vm.isBusy { try await Task.sleep(for: .milliseconds(1)) }
        try await finish(vm, ids: ids, start: split, phase: "split", expectedSizes: [1, 1, 6, 8])
    }

    static func finish(_ vm: CullingViewModel, ids: [String], start: ContinuousClock.Instant,
                       phase: String, expectedSizes: [Int]) async throws {
        while let task = vm.groupingTask ?? vm.comparisonTask ?? vm.analysisTask {
            await task.value
        }
        await vm.viewSaveTask?.value
        try await vm.refresh()
        vm.prepareExport()
        let elapsed = start.duration(to: .now).components
        let runs = vm.comparisonRuns.compactMap(vm.comparisonRun)
        let grades = ids.compactMap { vm.itemIndex[$0]?.suggestion?.grade }
        let selected = vm.exportSnapshot?.items.compactMap { ids.firstIndex(of: $0.id) } ?? []
        let result: [String: Any] = [
            "phase": phase, "ms": Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15,
            "usedRequestsToDate": vm.selectionState?.control.usedRequests ?? -1,
            "grades": grades, "selected": selected, "attention": ids.indices.filter { vm.attentionIDs.contains(ids[$0]) },
            "winners": runs.map { run in run.primaryCandidates.compactMap { ids.firstIndex(of: $0) } },
            "status": runs.map { $0.status.rawValue }, "review": runs.map(\.awaitsUserChoice),
            "records": runs.map { $0.records.count }, "failures": vm.analysisFailures.count
        ]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: .sortedKeys), as: UTF8.self))
        guard grades.count == ids.count, vm.error == nil, vm.analysisFailures.isEmpty, vm.pendingAnalysisCount == 0,
              !vm.view.automaticAnalysisPaused, vm.analysisWarning == nil,
              vm.groupingSnapshot?.groups.map({ $0.memberIDs.count }).sorted() == expectedSizes,
              runs.count == expectedSizes.filter({ $0 > 1 }).count,
              runs.allSatisfy({ ($0.status == .completed && $0.searchComplete) || $0.awaitsUserChoice }) else {
            throw Failure.incomplete
        }
    }
}
