import Foundation
@testable import MediaMemoryCore
import XCTest

final class SentenceTimingTests: XCTestCase {
    func testOmittedPunctuationDoesNotConsumeTheFollowingSentence() {
        let result = aggregate(tokens: [
            AlignedToken(text: "你好", startMS: 100, endMS: 500),
            AlignedToken(text: "出发", startMS: 900, endMS: 1_300)
        ])

        XCTAssertEqual(result.map(\.text), ["你好。", "出发！"])
        XCTAssertEqual(result.map(\.startMS), [20_100, 20_900])
        XCTAssertEqual(result.map(\.endMS), [20_500, 21_300])
        XCTAssertTrue(result.allSatisfy { $0.timingSource == "forced_alignment_sentence" })
    }

    func testPartialOrMismatchedAlignmentRetainsAllASRTextAsBlock() {
        for tokens in [
            [AlignedToken(text: "你好", startMS: 100, endMS: 500)],
            [AlignedToken(text: "错误内容", startMS: 100, endMS: 500)],
            []
        ] {
            assertCompleteBlock(aggregate(tokens: tokens))
        }
    }

    func testTokenSpanningSentencesFallsBackWithoutInventingBoundary() {
        assertCompleteBlock(aggregate(tokens: [
            AlignedToken(text: "你好出发", startMS: 100, endMS: 1_300)
        ]))
    }

    func testInvalidOrOutOfOrderTimestampsRetainFullBlock() {
        let tokenPairs: [[AlignedToken]] = [
            [AlignedToken(text: "你好", startMS: Int64.min, endMS: 500),
             AlignedToken(text: "出发", startMS: 900, endMS: 1_300)],
            [AlignedToken(text: "你好", startMS: Int64.max, endMS: Int64.max),
             AlignedToken(text: "出发", startMS: Int64.max, endMS: Int64.max)],
            [AlignedToken(text: "你好", startMS: 800, endMS: 500),
             AlignedToken(text: "出发", startMS: 900, endMS: 1_300)],
            [AlignedToken(text: "你好", startMS: 900, endMS: 1_300),
             AlignedToken(text: "出发", startMS: 100, endMS: 500)]
        ]
        for tokens in tokenPairs { assertCompleteBlock(aggregate(tokens: tokens)) }
    }

    func testClampingHappensBeforeAddingSourceOffset() {
        let result = SentenceTiming.aggregate(
            transcript: "你好。",
            language: "zh",
            tokens: [AlignedToken(text: "你好", startMS: 100, endMS: Int64.max)],
            blockStartMS: Int64.max - 2_000,
            blockEndMS: Int64.max
        )

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.startMS, Int64.max - 1_900)
        XCTAssertEqual(result.first?.endMS, Int64.max)
        XCTAssertEqual(result.first?.timingSource, "forced_alignment_sentence")
    }

    private func aggregate(tokens: [AlignedToken]) -> [TranscriptSentenceDraft] {
        SentenceTiming.aggregate(
            transcript: "你好。出发！",
            language: "zh",
            tokens: tokens,
            blockStartMS: 20_000,
            blockEndMS: 22_000
        )
    }

    private func assertCompleteBlock(
        _ result: [TranscriptSentenceDraft],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(result.count, 1, file: file, line: line)
        XCTAssertEqual(result.first?.text, "你好。出发！", file: file, line: line)
        XCTAssertEqual(result.first?.startMS, 20_000, file: file, line: line)
        XCTAssertEqual(result.first?.endMS, 22_000, file: file, line: line)
        XCTAssertEqual(result.first?.timingSource, "asr_block", file: file, line: line)
    }
}
