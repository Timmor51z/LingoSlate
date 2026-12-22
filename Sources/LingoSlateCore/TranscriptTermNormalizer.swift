import Foundation

public struct TranscriptTermNormalizer: Sendable {
    private struct ContextualAlias: Sendable {
        var canonical: String
        var expression: NSRegularExpression
        var requiredCues: Set<String>
    }

    private struct PreferredTerm: Sendable {
        var canonical: String
        var normalized: String
        var expectedWordCount: Int
        var minimumSimilarity: Double

        var allowsFuzzyMatching: Bool {
            normalized.count >= 6
        }
    }

    private struct WordToken {
        var text: String
        var range: NSRange
    }

    private static let wordExpression = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}]+"#
    )
    private static let embeddedCurrencyExpression = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}$])([0-9])\s*\$\s*(0|,[0-9]{3}(?:,[0-9]{3})*)(?![\p{L}\p{N}])"#
    )
    private static let suffixCurrencyExpression = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}$])([0-9][0-9,]*(?:\.[0-9]+)?)\s+\$(?![\p{L}\p{N}])"#
    )

    private let terms: [PreferredTerm]
    private let contextualAliases: [ContextualAlias]
    private let allowsFuzzyMatching: Bool

    public init(course: Course) {
        self.init(
            preferredTerms: course.recognitionTerms ?? [],
            conservativeTerms: Self.courseNameTerms(course.name)
        )
    }

    /// Pass `allowsFuzzyMatching: false` when the recognizer already received the terms:
    /// guessing again would change the source text but not its finished translation.
    public init(
        course: Course,
        approvedTerms: [GlossaryTerm],
        allowsFuzzyMatching: Bool = true
    ) {
        let preferred = (course.recognitionTerms ?? []).flatMap { term in
            [(canonical: term, match: term, minimumSimilarity: 0.84)]
                + Self.exactCourseAliases(for: term).map {
                    (canonical: term, match: $0, minimumSimilarity: 1.0)
                }
        }
        let glossary = approvedTerms.filter(\.isApproved).flatMap { term in
            [(canonical: term.source, match: term.source, minimumSimilarity: 0.84)]
                + term.aliases.map {
                    (canonical: term.source, match: $0, minimumSimilarity: 0.92)
                }
        }
        let conservative = Self.courseNameTerms(course.name).map {
            (canonical: $0, match: $0, minimumSimilarity: 0.92)
        }
        self.init(
            weightedTerms: preferred + glossary + conservative,
            contextualAliases: Self.contextualAliases(
                course: course,
                enabledTerms: (course.recognitionTerms ?? [])
                    + approvedTerms.filter(\.isApproved).map(\.source)
            ),
            allowsFuzzyMatching: allowsFuzzyMatching
        )
    }

    public init(
        preferredTerms: [String],
        conservativeTerms: [String] = []
    ) {
        let weightedTerms = preferredTerms.map {
            (canonical: $0, match: $0, minimumSimilarity: 0.84)
        } + conservativeTerms.map {
            (canonical: $0, match: $0, minimumSimilarity: 0.92)
        }
        self.init(weightedTerms: weightedTerms, contextualAliases: [])
    }

    private init(
        weightedTerms: [(canonical: String, match: String, minimumSimilarity: Double)],
        contextualAliases: [ContextualAlias] = [],
        allowsFuzzyMatching: Bool = true
    ) {
        var seen: Set<String> = []
        var prepared: [PreferredTerm] = []

        for weightedTerm in weightedTerms {
            let canonical = weightedTerm.canonical
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let match = weightedTerm.match
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = Self.normalizedTerm(match)
            let deduplicationKey = "\(normalized)\u{0}\(canonical.lowercased())"
            guard normalized.count >= 2,
                  !canonical.isEmpty,
                  seen.insert(deduplicationKey).inserted else { continue }
            prepared.append(
                PreferredTerm(
                    canonical: canonical,
                    normalized: normalized,
                    expectedWordCount: max(1, Self.words(in: match).count),
                    minimumSimilarity: weightedTerm.minimumSimilarity
                )
            )
        }

        terms = prepared.sorted { lhs, rhs in
            lhs.normalized.count > rhs.normalized.count
        }
        self.contextualAliases = contextualAliases
        self.allowsFuzzyMatching = allowsFuzzyMatching
    }

    public func normalize(_ text: String) -> String {
        var result = Self.repairCurrencySymbols(in: text)
        // Tokenizing is the expensive part, so only repeat it after a replacement.
        var tokens = Self.words(in: result)
        for term in terms {
            guard let replaced = replacingMatches(for: term, in: result, tokens: tokens) else {
                continue
            }
            result = replaced
            tokens = Self.words(in: result)
        }
        for alias in contextualAliases where Self.hasContext(result, cues: alias.requiredCues) {
            result = alias.expression.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..<result.endIndex, in: result),
                withTemplate: NSRegularExpression.escapedTemplate(for: alias.canonical)
            )
        }
        return result
    }

    private static func repairCurrencySymbols(in text: String) -> String {
        var result = replacingCurrencyMatches(
            expression: embeddedCurrencyExpression,
            in: text,
            joinsCapturedGroups: true
        )
        result = replacingCurrencyMatches(
            expression: suffixCurrencyExpression,
            in: result,
            joinsCapturedGroups: false
        )
        return result
    }

    private static func replacingCurrencyMatches(
        expression: NSRegularExpression,
        in text: String,
        joinsCapturedGroups: Bool
    ) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = expression.matches(in: text, range: range)
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let first = mutable.substring(with: match.range(at: 1))
            let second = joinsCapturedGroups ? mutable.substring(with: match.range(at: 2)) : ""
            mutable.replaceCharacters(in: match.range, with: "$\(first)\(second)")
        }
        return mutable as String
    }

    private func replacingMatches(
        for term: PreferredTerm,
        in text: String,
        tokens: [WordToken]
    ) -> String? {
        guard !tokens.isEmpty else { return nil }

        var replacements: [(range: NSRange, text: String)] = []
        var tokenIndex = 0
        while tokenIndex < tokens.count {
            var bestMatch: (endIndex: Int, range: NSRange, similarity: Double)?
            let maximumWordCount = min(
                tokens.count - tokenIndex,
                term.expectedWordCount + 2
            )

            for wordCount in 1...maximumWordCount {
                let endIndex = tokenIndex + wordCount
                let candidateTokens = tokens[tokenIndex..<endIndex]
                let candidate = candidateTokens.map(\.text).joined()
                let normalizedCandidate = Self.normalizedTerm(candidate)
                guard let firstCandidate = normalizedCandidate.first,
                      let firstTerm = term.normalized.first,
                      firstCandidate == firstTerm else { continue }

                let similarity: Double
                if normalizedCandidate == term.normalized {
                    // Joining separate words into a short acronym is only safe when the
                    // recognizer spelled it out ("E C 2"); otherwise "I am" becomes "IAM".
                    guard wordCount <= term.expectedWordCount
                            || term.allowsFuzzyMatching
                            || Self.isSpelledOut(candidateTokens) else { continue }
                    similarity = 1
                } else {
                    guard allowsFuzzyMatching,
                          term.allowsFuzzyMatching,
                          !Self.differsOnlyByPlural(
                              normalizedCandidate,
                              term.normalized
                          ) else { continue }
                    similarity = Self.similarity(
                        normalizedCandidate,
                        term.normalized
                    )
                    guard similarity >= term.minimumSimilarity else { continue }
                }

                guard let startRange = candidateTokens.first?.range,
                      let endRange = candidateTokens.last?.range else { continue }
                let range = NSRange(
                    location: startRange.location,
                    length: NSMaxRange(endRange) - startRange.location
                )
                if similarity > (bestMatch?.similarity ?? -.infinity) {
                    bestMatch = (endIndex, range, similarity)
                }
            }

            if let bestMatch {
                replacements.append((bestMatch.range, term.canonical))
                tokenIndex = bestMatch.endIndex
            } else {
                tokenIndex += 1
            }
        }

        guard !replacements.isEmpty else { return nil }
        let mutableText = NSMutableString(string: text)
        for replacement in replacements.reversed() {
            mutableText.replaceCharacters(in: replacement.range, with: replacement.text)
        }
        return mutableText as String
    }

    private static func courseNameTerms(_ courseName: String) -> [String] {
        let courseName = courseName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !courseName.isEmpty else { return [] }

        var separated = courseName
        for separator in [" and ", " & ", "/", ",", ":"] {
            separated = separated.replacingOccurrences(
                of: separator,
                with: "|",
                options: .caseInsensitive
            )
        }

        let parts = separated.split(separator: "|").map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { normalizedTerm($0).count >= 6 }
        return [courseName] + parts
    }

    private static func words(in text: String) -> [WordToken] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return wordExpression.matches(in: text, range: range).compactMap { match in
            guard let swiftRange = Range(match.range, in: text) else { return nil }
            return WordToken(text: String(text[swiftRange]), range: match.range)
        }
    }

    private static func normalizedTerm(_ text: String) -> String {
        text.lowercased().unicodeScalars.compactMap { scalar in
            CharacterSet.alphanumerics.contains(scalar) ? String(scalar) : nil
        }.joined()
    }

    private static func exactCourseAliases(for term: String) -> [String] {
        switch normalizedTerm(term) {
        case "iaas":
            return ["infrastructure as a service", "infrastructure as the service"]
        case "paas":
            return ["platform as a service", "platform as the service"]
        case "saas":
            return ["software as a service", "software as the service"]
        case "nist":
            return ["N I S T"]
        case "ec2":
            return ["E C two", "EC two"]
        case "s3":
            return ["S three"]
        default:
            return []
        }
    }

    private static func contextualAliases(
        course: Course,
        enabledTerms: [String]
    ) -> [ContextualAlias] {
        guard course.lecturerAccent == .indianEnglish else { return [] }
        let enabled = Set(enabledTerms.map(normalizedTerm))
        let aliases: [(String, [String], Set<String>)] = [
            ("NIST", ["NISC", "nest"], ["framework", "guidance", "security", "standard"]),
            ("IaaS", ["eye as", "IELTS"], ["infrastructure", "service", "services"]),
            ("PaaS", ["pay as", "pass"], ["platform", "service", "services"]),
            ("SaaS", ["sass", "SAS"], ["software", "service", "services"]),
            ("CloudTrail", ["cloud trail", "cloud trails"], ["audit", "aws", "logs", "logging"]),
        ]
        return aliases.flatMap { pair -> [ContextualAlias] in
            let (canonical, variants, requiredCues) = pair
            guard enabled.contains(normalizedTerm(canonical)) else { return [] }
            return variants.compactMap { variant -> ContextualAlias? in
                guard let expression = wholePhraseExpression(variant) else { return nil }
                return ContextualAlias(
                    canonical: canonical,
                    expression: expression,
                    requiredCues: requiredCues
                )
            }
        }
    }

    private static func hasContext(_ text: String, cues: Set<String>) -> Bool {
        let normalizedWords = Set(words(in: text).map { $0.text.lowercased() })
        return !normalizedWords.isDisjoint(with: cues)
    }

    static func wholePhraseExpression(_ phrase: String) -> NSRegularExpression? {
        let words = phrase.split(whereSeparator: \.isWhitespace).map {
            NSRegularExpression.escapedPattern(for: String($0))
        }
        guard !words.isEmpty else { return nil }
        let pattern = "(?<![\\p{L}\\p{N}])"
            + words.joined(separator: "\\s+")
            + "(?![\\p{L}\\p{N}])"
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static func isSpelledOut(_ tokens: ArraySlice<WordToken>) -> Bool {
        tokens.allSatisfy { token in
            token.text.allSatisfy { $0.isUppercase || $0.isNumber }
        }
    }

    private static func differsOnlyByPlural(_ lhs: String, _ rhs: String) -> Bool {
        let (shorter, longer) = lhs.count < rhs.count ? (lhs, rhs) : (rhs, lhs)
        return longer == shorter + "s" || longer == shorter + "es"
    }

    private static func similarity(_ lhs: String, _ rhs: String) -> Double {
        let lhsCharacters = Array(lhs)
        let rhsCharacters = Array(rhs)
        let denominator = max(lhsCharacters.count, rhsCharacters.count)
        guard denominator > 0 else { return 1 }

        var previous = Array(0...rhsCharacters.count)
        var current = [Int](repeating: 0, count: rhsCharacters.count + 1)
        for lhsIndex in lhsCharacters.indices {
            current[0] = lhsIndex + 1
            for rhsIndex in rhsCharacters.indices {
                if lhsCharacters[lhsIndex] == rhsCharacters[rhsIndex] {
                    current[rhsIndex + 1] = previous[rhsIndex]
                } else {
                    current[rhsIndex + 1] = min(
                        previous[rhsIndex],
                        previous[rhsIndex + 1],
                        current[rhsIndex]
                    ) + 1
                }
            }
            swap(&previous, &current)
        }
        return 1 - Double(previous[rhsCharacters.count]) / Double(denominator)
    }
}
