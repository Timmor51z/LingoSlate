import Foundation

public struct DeterministicSummaryEngine: SummaryEngine {
    public init() {}

    public func summarize(_ document: SessionDocument) async throws -> SessionSummary {
        Self.makeSummary(for: document)
    }

    public static func makeSummary(for document: SessionDocument) -> SessionSummary {
        let segments = document.segments
            .filter {
                $0.translationExclusionReason == nil
                    && !$0.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .sorted { $0.startTime < $1.startTime }

        guard !segments.isEmpty else {
            return SessionSummary(overview: [], keyConcepts: [], actionItems: [])
        }

        let concepts = keyConcepts(from: segments, course: document.configuration.course)
        return SessionSummary(
            overview: excerpts(from: segments, concepts: concepts),
            keyConcepts: concepts,
            actionItems: actionItems(from: segments, markers: document.markers)
        )
    }

    /// Picks captions spread over the session, preferring ones that mention its concepts.
    private static func excerpts(
        from segments: [TranscriptSegment],
        concepts: [String]
    ) -> [String] {
        let maximumCount = 5
        guard segments.count > maximumCount else {
            return unique(segments.map { displayText(for: $0) }, limit: maximumCount)
        }
        let conceptWords = Set(concepts.flatMap { tokens(in: $0.lowercased()) })
        let radius = segments.count / (maximumCount * 3)
        let excerpts = (0..<maximumCount).map { position -> String in
            let center = Int(
                (Double(position) * Double(segments.count - 1) / Double(maximumCount - 1))
                    .rounded()
            )
            var best = center
            var bestScore = -1
            // Nearest first, so a tie keeps the excerpts evenly spread.
            for distance in 0...radius {
                for index in Set([center - distance, center + distance]).sorted()
                where segments.indices.contains(index) {
                    let words = Set(tokens(in: segments[index].sourceText.lowercased()))
                    let score = words.intersection(conceptWords).count
                    if score > bestScore {
                        best = index
                        bestScore = score
                    }
                }
            }
            return displayText(for: segments[best])
        }
        return unique(excerpts, limit: maximumCount)
    }

    /// Terms the user prepared count only when they were actually said.
    private static func keyConcepts(
        from segments: [TranscriptSegment],
        course: Course
    ) -> [String] {
        let sources = segments.map(\.sourceText)
        let spokenTerms = (course.recognitionTerms ?? []).compactMap { term -> (String, Int)? in
            guard let expression = TranscriptTermNormalizer.wholePhraseExpression(term) else {
                return nil
            }
            let count = sources.reduce(0) { count, text in
                count + expression.numberOfMatches(
                    in: text,
                    range: NSRange(text.startIndex..<text.endIndex, in: text)
                )
            }
            return count > 0 ? (term, count) : nil
        }
        .enumerated()
        .sorted {
            $0.element.1 == $1.element.1
                ? $0.offset < $1.offset
                : $0.element.1 > $1.element.1
        }
        .map(\.element.0)
        var concepts = spokenTerms
        let termWords = Set(spokenTerms.flatMap { tokens(in: $0.lowercased()) })

        var tokenCounts: [String: Int] = [:]
        var tokenForms: [String: String] = [:]
        var tokenOrder: [String: Int] = [:]
        var order = 0
        for source in sources {
            for token in tokens(in: source) {
                let key = token.lowercased()
                guard !stopWords.contains(key),
                      !termWords.contains(key),
                      isConceptCandidate(token) else { continue }
                tokenCounts[key, default: 0] += 1
                tokenForms[key, default: token] = token
                tokenOrder[key, default: order] = order
                order += 1
            }
        }

        let repeatedTokens = tokenCounts.keys
            .filter { tokenCounts[$0, default: 0] >= 2 }
            .sorted { lhs, rhs in
                let leftCount = tokenCounts[lhs, default: 0]
                let rightCount = tokenCounts[rhs, default: 0]
                if leftCount != rightCount { return leftCount > rightCount }
                return tokenOrder[lhs, default: .max] < tokenOrder[rhs, default: .max]
            }
            .compactMap { tokenForms[$0] }

        concepts.append(contentsOf: repeatedTokens)
        if concepts.isEmpty, !course.name.isEmpty {
            concepts.append(course.name)
        }
        return unique(concepts, limit: 8)
    }

    private static func actionItems(
        from segments: [TranscriptSegment],
        markers: [SessionMarker]
    ) -> [String] {
        let marked = MarkerPlacement.markersBySegment(
            markers.filter { $0.kind == .actionItem },
            segments: segments
        )
        // "You should" is common in lectures and must not crowd out a deadline.
        let groups = [
            segments.filter { marked[$0.id] != nil },
            segments.filter { containsCue(actionCues, in: $0.sourceText.lowercased()) },
            segments.filter { containsCue(adviceCues, in: $0.sourceText.lowercased()) },
        ]
        return unique(
            groups.joined().map { timestamped(displayText(for: $0), at: $0.startTime) },
            limit: 8
        )
    }

    private static func displayText(for segment: TranscriptSegment) -> String {
        let translated = segment.translatedText?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let translated, !translated.isEmpty {
            return translated
        }
        return segment.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func timestamped(_ text: String, at timestamp: TimeInterval) -> String {
        let seconds = max(0, Int(timestamp))
        return String(format: "[%02d:%02d] %@", seconds / 60, seconds % 60, text)
    }

    private static func tokens(in text: String) -> [String] {
        text.split { character in
            !character.isLetter && !character.isNumber && character != "-"
        }.map(String.init)
    }

    private static func containsCue(_ cues: [String], in text: String) -> Bool {
        let words = Set(tokens(in: text))
        return cues.contains { cue in
            cue.contains(" ") ? text.contains(cue) : words.contains(cue)
        }
    }

    private static func isConceptCandidate(_ token: String) -> Bool {
        token.count >= 4 || (token.count >= 2 && token == token.uppercased())
    }

    private static func unique(_ values: [String], limit: Int) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for value in values {
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            let key = value.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(value)
            if result.count == limit { break }
        }
        return result
    }

    private static let actionCues = [
        "assignment",
        "deadline",
        "due date",
        "due next",
        "submit",
        "submission",
        "exam date",
        "quiz date",
        "homework",
        "action item",
    ]

    private static let adviceCues = ["remember to", "you need to", "you should"]

    private static let stopWords: Set<String> = [
        "about", "after", "again", "also", "because", "before", "being", "between",
        "could", "course", "during", "every", "first", "from", "have", "into", "just",
        "lecture", "more", "other", "should", "some", "than", "that", "their", "there",
        "these", "they", "this", "those", "through", "today", "using", "very", "what",
        "when", "where", "which", "while", "with", "would", "your",
        "able", "actually", "another", "anything", "around", "back", "basically", "been",
        "come", "different", "does", "doing", "done", "even", "everyone", "everything",
        "example", "give", "going", "gonna", "good", "here", "kind", "know", "like", "look",
        "make", "many", "maybe", "much", "need", "next", "okay", "only", "over", "people",
        "probably", "question", "questions", "really", "right", "said", "says", "something",
        "sort", "take", "thank", "thanks", "them", "then", "thing", "things", "think", "time",
        "want", "week", "well", "were", "will", "work", "yeah", "year",
    ]
}
