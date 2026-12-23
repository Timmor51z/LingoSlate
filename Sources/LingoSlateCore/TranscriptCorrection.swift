import Foundation

/// A literal, whole-word replacement learned from a user's edit.
struct PhraseCorrection: Sendable {
    let heard: String
    private let expression: NSRegularExpression
    private let template: String

    init?(heard: String, corrected: String) {
        let heard = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !corrected.isEmpty,
              let expression = TranscriptTermNormalizer.wholePhraseExpression(heard) else {
            return nil
        }
        self.heard = heard
        self.expression = expression
        template = NSRegularExpression.escapedTemplate(for: corrected)
    }

    func apply(to text: String) -> String {
        expression.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..<text.endIndex, in: text),
            withTemplate: template
        )
    }
}

/// Reduces an edited sentence to the misheard term worth reusing.
///
/// Most edits fix one sentence and must not affect later ones: changing "Friday" to
/// "Monday" says nothing about the next deadline. A phrase is learned only when the
/// corrected words look like a technical term or name, and it keeps one neighbouring
/// word on each side so that common words are not replaced everywhere.
public enum TranscriptCorrectionLearner {
    private static let maximumChangedWords = 4
    private static let surroundingPunctuation = CharacterSet(
        charactersIn: ".,!?;:\"'()[]…，。！？；：“”‘’"
    )
    private static let calendarWords: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
    ]

    /// `term` is the corrected wording alone, without the neighbouring words.
    public static func learnablePhrase(
        heard: String,
        corrected: String,
        courseTerms: [String] = []
    ) -> (heard: String, corrected: String, term: String)? {
        let heard = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        let corrected = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        let heardWords = heard.split(whereSeparator: \.isWhitespace).map(String.init)
        let correctedWords = corrected.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !heardWords.isEmpty, !correctedWords.isEmpty,
              heard.caseInsensitiveCompare(corrected) != .orderedSame else { return nil }

        // A short fragment without sentence punctuation is already a phrase.
        if (3...4).contains(heardWords.count),
           correctedWords.count <= 4,
           let last = heard.last, !".!?。！？".contains(last) {
            return (heard, corrected, corrected)
        }

        let heardKeys = heardWords.map(comparisonKey)
        let correctedKeys = correctedWords.map(comparisonKey)
        let sharedLimit = min(heardKeys.count, correctedKeys.count)
        var prefix = 0
        while prefix < sharedLimit, heardKeys[prefix] == correctedKeys[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < sharedLimit - prefix,
              heardKeys[heardKeys.count - 1 - suffix]
                == correctedKeys[correctedKeys.count - 1 - suffix] {
            suffix += 1
        }

        let changedHeard = Array(heardWords[prefix..<(heardWords.count - suffix)])
        let changedCorrected = Array(correctedWords[prefix..<(correctedWords.count - suffix)])
        guard (1...maximumChangedWords).contains(changedHeard.count),
              (1...maximumChangedWords).contains(changedCorrected.count),
              isTerm(
                  changedCorrected,
                  replacing: changedHeard,
                  startsSentence: prefix == 0,
                  courseTerms: courseTerms
              ) else { return nil }

        let start = max(0, prefix - 1)
        let trailing = min(1, suffix)
        return (
            phrase(heardWords[start..<(heardWords.count - suffix + trailing)]),
            phrase(correctedWords[start..<(correctedWords.count - suffix + trailing)]),
            phrase(changedCorrected[...])
        )
    }

    private static func isTerm(
        _ words: [String],
        replacing heard: [String],
        startsSentence: Bool,
        courseTerms: [String]
    ) -> Bool {
        let joined = words.map(comparisonKey).joined()
        if courseTerms.contains(where: {
            $0.split(whereSeparator: \.isWhitespace)
                .map { comparisonKey(String($0)) }
                .joined() == joined
        }) {
            return true
        }

        let heardHasName = heard.contains { word in
            word.contains(where: \.isUppercase) || word.contains(where: \.isNumber)
        }
        return words.enumerated().contains { index, word in
            let word = word.trimmingCharacters(in: surroundingPunctuation)
            let uppercaseCount = word.filter(\.isUppercase).count
            if uppercaseCount >= 2 { return true }
            if word.contains(where: \.isLetter), word.contains(where: \.isNumber) { return true }
            if word.dropFirst().contains(where: \.isUppercase) { return true }
            guard word.first?.isUppercase == true, word.count > 1 else { return false }
            return !(startsSentence && index == 0)
                && !heardHasName
                && !calendarWords.contains(word.lowercased())
        }
    }

    private static func comparisonKey(_ word: String) -> String {
        word.trimmingCharacters(in: surroundingPunctuation).lowercased()
    }

    private static func phrase(_ words: ArraySlice<String>) -> String {
        words.joined(separator: " ").trimmingCharacters(in: surroundingPunctuation)
    }
}
