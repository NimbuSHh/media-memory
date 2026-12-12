import Foundation

public struct TranscriptSentenceDraft: Equatable, Sendable, Encodable {
    public let text: String
    public let language: String?
    public let startMS: Int64
    public let endMS: Int64
    public let timingSource: String
}

public enum SentenceTiming {
    private static let supportedLanguages: [String: String] = [
        "zh": "Chinese", "chinese": "Chinese", "mandarin": "Chinese",
        "yue": "Cantonese", "cantonese": "Cantonese",
        "en": "English", "english": "English",
        "fr": "French", "french": "French",
        "de": "German", "german": "German",
        "it": "Italian", "italian": "Italian",
        "ja": "Japanese", "japanese": "Japanese",
        "ko": "Korean", "korean": "Korean",
        "pt": "Portuguese", "portuguese": "Portuguese",
        "ru": "Russian", "russian": "Russian",
        "es": "Spanish", "spanish": "Spanish"
    ]

    public static func alignerLanguage(for detectedLanguage: String?) -> String? {
        guard let detectedLanguage else { return nil }
        return supportedLanguages[detectedLanguage.lowercased()]
    }

    public static func aggregate(
        transcript: String,
        language: String?,
        tokens: [AlignedToken],
        blockStartMS: Int64,
        blockEndMS: Int64
    ) -> [TranscriptSentenceDraft] {
        let sentences = splitSentences(transcript)
        guard !sentences.isEmpty, blockStartMS >= 0, blockEndMS > blockStartMS else { return [] }
        let fallback = [TranscriptSentenceDraft(
            text: transcript.trimmingCharacters(in: .whitespacesAndNewlines),
            language: language,
            startMS: blockStartMS,
            endMS: blockEndMS,
            timingSource: "asr_block"
        )]
        let normalizedSentences = sentences.map(normalizedText)
        let normalizedTokens = tokens.map { normalizedText($0.text) }
        // Aligners may omit punctuation, change token boundaries, or return only
        // a prefix. Timing must never discard ASR text or silently assign another
        // sentence's words to it. Uncertain alignment keeps the complete ASR block.
        guard !tokens.isEmpty,
              normalizedSentences.allSatisfy({ !$0.isEmpty }),
              normalizedTokens.joined() == normalizedSentences.joined(),
              tokens.allSatisfy({ $0.startMS >= 0 && $0.endMS >= $0.startMS }),
              zip(tokens, tokens.dropFirst()).allSatisfy({
                  $0.0.startMS <= $0.1.startMS && $0.0.endMS <= $0.1.endMS
              }) else { return fallback }

        let durationMS = blockEndMS - blockStartMS
        var tokenIndex = 0
        var results: [TranscriptSentenceDraft] = []
        for (sentenceIndex, sentence) in sentences.enumerated() {
            let targetLength = normalizedSentences[sentenceIndex].count
            let firstToken = tokenIndex
            var consumed = 0
            while tokenIndex < tokens.count, consumed < targetLength {
                consumed += normalizedTokens[tokenIndex].count
                tokenIndex += 1
            }
            // A token spanning two sentences has no reliable internal boundary.
            guard consumed == targetLength else { return fallback }
            while tokenIndex < tokens.count, normalizedTokens[tokenIndex].isEmpty {
                tokenIndex += 1
            }
            let localStart = tokens[firstToken].startMS
            guard localStart < durationMS else { return fallback }
            let localEnd = max(localStart + 1, min(durationMS, tokens[tokenIndex - 1].endMS))
            results.append(
                TranscriptSentenceDraft(
                    text: sentence,
                    language: language,
                    startMS: blockStartMS + localStart,
                    endMS: blockStartMS + localEnd,
                    timingSource: "forced_alignment_sentence"
                )
            )
        }
        return results
    }

    private static func splitSentences(_ text: String) -> [String] {
        let terminators: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "\n"]
        var current = ""
        var sentences: [String] = []
        for character in text {
            current.append(character)
            if terminators.contains(character) {
                let value = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { sentences.append(value) }
                current = ""
            }
        }
        let remainder = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty { sentences.append(remainder) }
        return sentences
    }

    private static func normalizedText(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
    }
}
