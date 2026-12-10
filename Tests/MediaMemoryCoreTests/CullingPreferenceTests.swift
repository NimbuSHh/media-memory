import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingPreferenceTests: XCTestCase, @unchecked Sendable {
    func testOptInPersistenceDeduplicationRetractionAndClear() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("preferences.json")
        let store = try CullingPreferenceStore(url: url)
        let event = pair(0, batch: "b1", time: 1)
        let disabled = try await store.record(event)
        XCTAssertTrue(disabled.events.isEmpty)
        _ = try await store.setEnabled(true)
        _ = try await store.record(event)
        let duplicate = try await store.record(event)
        XCTAssertEqual(duplicate.events.count, 1)
        let reopened = try CullingPreferenceStore(url: url)
        let restored = await reopened.load()
        XCTAssertEqual(restored.events[0].exposure, .shown)
        let retracted = try await reopened.retract(eventID: event.id)
        XCTAssertTrue(retracted.usableEvents.isEmpty)
        let cleared = try await reopened.clear()
        XCTAssertFalse(cleared.enabled); XCTAssertTrue(cleared.events.isEmpty); XCTAssertNil(cleared.candidate)
    }

    func testTrainingRequiresDistinctInformationAndFutureIndependentValidation() {
        var state = CullingPreferenceState(); state.enabled = true
        state.events = (0..<12).map { pair($0, batch: $0 < 6 ? "train-a" : "train-b", time: 1) }
        state.trainIfReady(at: Date(timeIntervalSince1970: 10))
        XCTAssertNotNil(state.candidate); XCTAssertFalse(state.isActive)
        // Reusing an image/source from training or the same event cannot count as a new independent observation.
        state.events += (0..<6).map { pair($0, batch: "new", time: 20) }
        XCTAssertEqual(state.validation.groups, 0)
        state.events += (20..<26).map { pair($0, batch: "future", time: 20) }
        XCTAssertEqual(state.validation.groups, 6)
        XCTAssertEqual(state.validation.modelCorrect, 6)
        XCTAssertEqual(state.validation.baselineCorrect, 0)
        XCTAssertTrue(state.isActive)
        state.enabled = false
        XCTAssertFalse(state.isActive)
    }

    func testEqualFeaturesDoNotProduceModelAndBurstPairsCannotInflateValidation() {
        var state = CullingPreferenceState(); state.enabled = true
        state.events = (0..<12).map { pair($0, batch: $0 < 6 ? "a" : "b", time: 1, equal: true) }
        state.trainIfReady(at: Date(timeIntervalSince1970: 10))
        XCTAssertNil(state.candidate)
        state.events = (0..<12).map { pair($0, batch: $0 < 6 ? "a" : "b", time: 1) }
        state.trainIfReady(at: Date(timeIntervalSince1970: 10))
        state.events += (20..<30).map { pair($0, batch: "future", time: 20, scope: "same-burst") }
        XCTAssertEqual(state.validation.groups, 1)
        XCTAssertFalse(state.isActive)
    }

    func testMissingFeatureMaskAndInputRangeAreExplicit() {
        XCTAssertNil(CullingPreferenceFeatures(values: [.nan, 0, 0, 0, 1, 1, 1, 0]))
        XCTAssertNil(CullingPreferenceFeatures(values: [-0.1, 0, 0, 0, 1, 1, 1, 0]))
        XCTAssertNil(CullingPreferenceFeatures(values: [0, 0]))
        let missing = CullingPreferenceFeatures(values: [0.5, 0.5, 0.5, 0, 1, 1, 1, 0])
        let present = CullingPreferenceFeatures(values: [0.5, 0.5, 0.5, 0, 1, 1, 1, 1])
        XCTAssertNotEqual(missing, present)
    }

    private func pair(_ n: Int, batch: String, time: TimeInterval, equal: Bool = false, scope: String? = nil) -> CullingPreferenceEvent {
        let a = "a\(n)", b = "b\(n)"
        return .init(batchID: batch, scopeID: scope ?? "scope\(n)", shownIDs: [a, b], fingerprints: [a: "va\(n)", b: "vb\(n)"],
            preferredID: a, features: [a: .init(values: [0.9, 0.7, 0.8, 0.8, 1, 1, 1, 1])!,
                b: .init(values: [equal ? 0.9 : 0.2, 0.7, 0.8, 0.8, 1, 1, 1, 1])!],
            baselinePreferredID: b, exposure: .shown, suggestionRevision: "comparison-v1", createdAt: Date(timeIntervalSince1970: time))
    }
}
