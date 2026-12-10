import Foundation

public enum CullingPreferenceExposure: String, Codable, Sendable { case shown, hidden, unknown }

public struct CullingPreferenceFeatures: Codable, Equatable, Sendable {
    public static let version = "culling-preference-features-v1"
    /// Four values followed by four availability indicators. Missing is not a quality judgment.
    public let values: [Double]
    public init?(item: CullingItem) {
        guard item.asset.mediaKind == .image, let report = item.currentAutoReport,
              report.scoringVersion == CullingScoring.learnedVersion,
              let dimensions = report.dimensionScores, dimensions.count == 3 else { return nil }
        let raw: [Double?] = dimensions.map { $0 / 5 } + [report.learnedAesthetic?.predictedMean]
        guard raw.compactMap({ $0 }).allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return nil }
        values = raw.map { $0 ?? 0 } + raw.map { $0 == nil ? 0 : 1 }
    }
    public init?(values: [Double]) {
        guard values.count == 8, values.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return nil }
        self.values = values
    }
}

public struct CullingPreferenceEvent: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public let batchID: String
    public let scopeID: String
    public let shownIDs: [String]
    public let fingerprints: [String: String]
    public let preferredID: String
    public let features: [String: CullingPreferenceFeatures]
    public let baselinePreferredID: String?
    public let exposure: CullingPreferenceExposure
    public let suggestionRevision: String?
    public let createdAt: Date
    public var retracted: Bool

    public init(id: String = UUID().uuidString, batchID: String, scopeID: String, shownIDs: [String],
                fingerprints: [String: String], preferredID: String,
                features: [String: CullingPreferenceFeatures], baselinePreferredID: String?,
                exposure: CullingPreferenceExposure, suggestionRevision: String?, createdAt: Date = Date()) {
        self.id = id; self.batchID = batchID; self.scopeID = scopeID; self.shownIDs = shownIDs
        self.fingerprints = fingerprints; self.preferredID = preferredID; self.features = features
        self.baselinePreferredID = baselinePreferredID; self.exposure = exposure
        self.suggestionRevision = suggestionRevision; self.createdAt = createdAt; retracted = false
    }

    public var isValid: Bool {
        shownIDs.count == 2 && Set(shownIDs).count == 2 && shownIDs.contains(preferredID)
            && shownIDs.allSatisfy { fingerprints[$0]?.isEmpty == false && features[$0]?.values.count == 8 }
            && (baselinePreferredID == nil || shownIDs.contains(baselinePreferredID!))
    }
    var difference: [Double]? {
        guard isValid, let other = shownIDs.first(where: { $0 != preferredID }),
              let a = features[preferredID]?.values, let b = features[other]?.values else { return nil }
        return zip(a, b).map { $0.0 - $0.1 }
    }
    var identity: String { shownIDs.sorted().map { $0 + ":" + (fingerprints[$0] ?? "") }.joined(separator: "\u{0}") }
}

public struct CullingPreferenceModel: Codable, Equatable, Sendable {
    public let id: String
    public let featureVersion: String
    public let weights: [Double]
    public let trainedAt: Date
    public let trainingBatchIDs: [String]
    public let trainingSourceKeys: [String]
    public let trainingEventIDs: [String]

    public func value(_ feature: CullingPreferenceFeatures) -> Double {
        guard featureVersion == CullingPreferenceFeatures.version, weights.count == feature.values.count else { return 0 }
        return zip(weights, feature.values).reduce(0) { $0 + $1.0 * $1.1 }
    }
}

public struct CullingPreferenceState: Codable, Equatable, Sendable {
    public var schemaVersion = 1
    public var enabled = false
    public var events: [CullingPreferenceEvent] = []
    public var candidate: CullingPreferenceModel?
    public init() {}

    public var usableEvents: [CullingPreferenceEvent] {
        var latest: [String: CullingPreferenceEvent] = [:]
        for event in events where !event.retracted && event.isValid {
            if latest[event.identity].map({ $0.createdAt <= event.createdAt }) ?? true { latest[event.identity] = event }
        }
        return latest.values.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
    }

    public var validation: (groups: Int, modelCorrect: Int, baselineCorrect: Int) {
        guard let candidate else { return (0, 0, 0) }
        let oldSources = Set(candidate.trainingSourceKeys)
        var groups: [String: CullingPreferenceEvent] = [:]
        for event in usableEvents where event.createdAt > candidate.trainedAt
            && !candidate.trainingBatchIDs.contains(event.batchID) && event.baselinePreferredID != nil {
            guard event.shownIDs.allSatisfy({ !oldSources.contains($0 + ":" + (event.fingerprints[$0] ?? "")) }) else { continue }
            // A burst contributes one observation, not all its derived photo pairs.
            groups[event.batchID + ":" + event.scopeID] = event
        }
        var model = 0, baseline = 0
        for event in groups.values {
            let ordered = event.shownIDs.sorted()
            guard let a = event.features[ordered[0]], let b = event.features[ordered[1]] else { continue }
            let prediction = candidate.value(a) >= candidate.value(b) ? ordered[0] : ordered[1]
            if prediction == event.preferredID { model += 1 }
            if event.baselinePreferredID == event.preferredID { baseline += 1 }
        }
        return (groups.count, model, baseline)
    }

    public var isActive: Bool {
        let check = validation
        return enabled && check.groups >= 6 && check.modelCorrect > check.baselineCorrect
    }
    public var statusText: String {
        guard enabled else { return "个人偏好已关闭" }
        guard candidate != nil else { return "已记录 \(usableEvents.count) 次明确偏好；收集不同拍摄中的选择后再学习" }
        let check = validation
        if isActive { return "个人候选顺序已启用（本机有限验证）；不会改星级或自动选用" }
        return "已生成本地候选模型；新拍摄验证 \(check.groups)/6 组，尚未改变建议顺序"
    }

    public mutating func trainIfReady(at date: Date = Date()) {
        guard enabled, candidate == nil else { return }
        let samples = usableEvents.filter { ($0.difference ?? []).contains { abs($0) > 0.000001 } }
        guard Set(samples.map { $0.batchID + ":" + $0.scopeID }).count >= 12,
              Set(samples.map(\.batchID)).count >= 2 else { return }
        var weights = Array(repeating: 0.0, count: 8)
        let counts = Dictionary(grouping: samples, by: { $0.batchID + ":" + $0.scopeID }).mapValues(\.count)
        for _ in 0..<160 {
            var gradient = weights.map { 0.08 * $0 }
            for sample in samples {
                guard let delta = sample.difference else { continue }
                let z = max(-30, min(30, zip(weights, delta).reduce(0) { $0 + $1.0 * $1.1 }))
                let error = 1 / (1 + exp(-z)) - 1
                let scale = 1.0 / Double(max(1, counts[sample.batchID + ":" + sample.scopeID] ?? 1)) / Double(counts.count)
                for i in weights.indices { gradient[i] += error * delta[i] * scale }
            }
            for i in weights.indices { weights[i] -= 0.3 * gradient[i] }
        }
        candidate = CullingPreferenceModel(id: UUID().uuidString, featureVersion: CullingPreferenceFeatures.version,
            weights: weights, trainedAt: date, trainingBatchIDs: Array(Set(samples.map(\.batchID))).sorted(),
            trainingSourceKeys: Array(Set(samples.flatMap { e in e.shownIDs.map { $0 + ":" + (e.fingerprints[$0] ?? "") } })).sorted(),
            trainingEventIDs: samples.map(\.id))
    }
}

/// Opt-in training data is separate from ratings and selection history.
public actor CullingPreferenceStore {
    private let url: URL
    private var state: CullingPreferenceState
    public init(url: URL) throws {
        self.url = url
        if FileManager.default.fileExists(atPath: url.path) {
            state = try JSONDecoder().decode(CullingPreferenceState.self, from: Data(contentsOf: url))
            guard state.schemaVersion == 1 else { throw CocoaError(.fileReadCorruptFile) }
        } else { state = CullingPreferenceState() }
    }
    public func load() -> CullingPreferenceState { state }
    public func setEnabled(_ enabled: Bool) throws -> CullingPreferenceState {
        var next = state; next.enabled = enabled; next.trainIfReady(); try save(next); return state
    }
    public func record(_ event: CullingPreferenceEvent) throws -> CullingPreferenceState {
        guard state.enabled else { return state }
        guard event.isValid else { throw CullingPreferenceError.invalidEvent }
        guard !state.events.contains(where: { $0.id == event.id }) else { return state }
        var next = state; next.events.append(event)
        if next.events.count > 5_000 { next.events.removeFirst(next.events.count - 5_000) }
        next.trainIfReady(); try save(next); return state
    }
    public func retract(eventID: String) throws -> CullingPreferenceState {
        var next = state
        guard let index = next.events.firstIndex(where: { $0.id == eventID }) else { return state }
        next.events[index].retracted = true
        if next.candidate?.trainingEventIDs.contains(eventID) == true { next.candidate = nil }
        try save(next); return state
    }
    public func clear() throws -> CullingPreferenceState {
        let next = CullingPreferenceState(); try save(next); return state
    }
    private func save(_ next: CullingPreferenceState) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(next).write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        state = next
    }
}

public enum CullingPreferenceError: Error { case invalidEvent }
