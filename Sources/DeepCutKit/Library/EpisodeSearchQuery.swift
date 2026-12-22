// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// A search as typed, read the way search fields elsewhere read it. Plain words all have to match
/// (as before), and three optional extras are there for whoever wants them:
///
/// - `"carl tuna"`: an exact phrase, its words together and in order.
/// - `-holiday`: leaves out episodes that mention the word, and those of a show whose name holds
///   it (or `-"phrase"`).
/// - `marlow OR barnaby`: either one. `OR` is uppercase, so a search for the word "or" still works.
///
/// One parse serves every place episodes are searched — find in a list, a saved list's
/// "contains text", and the Recent screens — so the same text finds the same episodes wherever
/// it's typed. Anything the parser doesn't recognise is just a word.
public struct EpisodeSearchQuery: Equatable, Sendable {
    public enum Term: Equatable, Sendable {
        /// One normalized word.
        case word(String)
        /// Normalized words that have to appear together, in order; or one word in a quote
        /// still being typed. The last word matches where a word starts, as a single word does.
        case phrase([String])
        /// A closed quote: the words exactly as typed, the last one whole. "AI" is the word,
        /// not every word that starts with it.
        case exact([String])
    }

    /// Terms joined by `OR`: an episode matches the clause if it matches any of them.
    public struct Clause: Equatable, Sendable {
        var alternatives: [Term]
        /// A `-` clause: matching episodes are left out rather than kept.
        var isExcluded: Bool

        public init(alternatives: [Term], isExcluded: Bool) {
            self.alternatives = alternatives
            self.isExcluded = isExcluded
        }
    }

    var clauses: [Clause]

    /// Clauses past this many are dropped. Each word kept is a term of its own in the database's
    /// query, and a pasted page (about a thousand words) passed SQLite's expression depth limit,
    /// which failed the whole list.
    static let maximumClauses = 64

    /// Typed text with nothing searchable in it (emoji, punctuation): it can't find anything, so
    /// it matches nothing rather than reading as no search at all and keeping every episode.
    public var matchesNothing = false

    public var isEmpty: Bool { clauses.isEmpty }
    var includedClauses: [Clause] { clauses.filter { !$0.isExcluded } }
    var excludedClauses: [Clause] { clauses.filter(\.isExcluded) }

    /// The keyboard's smart punctuation types “curly” quotes; a phrase is the same either way.
    static func straighteningQuotes(_ text: String) -> String {
        text.replacing(/[“”„‟″]/, with: "\"")
    }

    public static func parse(_ text: String) -> EpisodeSearchQuery {
        let text = straighteningQuotes(text)
        var clauses: [Clause] = []
        var isExcluded = false
        var joinsPrevious = false
        var droppedText = false
        var index = text.startIndex

        while index < text.endIndex {
            let character = text[index]

            if character.isWhitespace {
                index = text.index(after: index)
                continue
            }

            // A leading "-" excludes what follows it, as long as something does.
            if character == "-" {
                let next = text.index(after: index)
                if next < text.endIndex, !text[next].isWhitespace {
                    isExcluded = true
                    index = next
                    continue
                }
            }

            let raw: Substring
            let isQuoted = character == "\""
            var isClosed = false
            if isQuoted {
                let start = text.index(after: index)
                // An unclosed quote runs to the end, so a phrase being typed already searches.
                let end = text[start...].firstIndex(of: "\"") ?? text.endIndex
                raw = text[start..<end]
                isClosed = end < text.endIndex
                index = isClosed ? text.index(after: end) : end
            } else {
                let end = text[index...].firstIndex(where: \.isWhitespace) ?? text.endIndex
                raw = text[index..<end]
                index = end
            }

            if !isQuoted, !isExcluded, raw == "OR" || raw == "|" {
                joinsPrevious = !clauses.isEmpty
                continue
            }

            let words = Self.tokenize(String(raw))
            guard !words.isEmpty else {
                // A lone `-` or an empty pair of quotes is a term still being typed, not text.
                if raw.contains(where: { $0 != "-" && $0 != "\"" }) { droppedText = true }
                isExcluded = false
                continue
            }
            // "deep-cut" normalizes to two words, which only mean the original together. A quoted
            // word stays a phrase of one: quotes mean exactly what's typed, never a near spelling
            // or partway into another word.
            let term: Term = isClosed ? .exact(words)
                : words.count == 1 && !isQuoted ? .word(words[0]) : .phrase(words)

            append(term, excluded: isExcluded, joiningPrevious: joinsPrevious, to: &clauses)
            isExcluded = false
            joinsPrevious = false
        }

        return EpisodeSearchQuery(clauses: Array(clauses.prefix(maximumClauses)), matchesNothing: clauses.isEmpty && droppedText)
    }

    /// Lowercased, accents folded, everything but letters, digits and marks made a space, spaces
    /// collapsed: the form terms are kept in. Letters and digits in any script: the index holds
    /// Hebrew, Arabic, CJK and the rest as words, and a search that dropped them found nothing to
    /// narrow by and kept every episode.
    ///
    /// Marks the folding leaves — Devanagari and Thai vowel signs, Hebrew points — stay, and the
    /// index's tokenizer reads the term exactly as it read the title. Stripped here, "हिन्दी"
    /// became a word no title has, and Hindi titles couldn't be found by any of their words.
    public static func normalize(_ text: String) -> String {
        text
            .lowercased()
            .folding(options: .diacriticInsensitive, locale: .current)
            .replacingOccurrences(of: "[^\\p{L}\\p{M}\\p{N} ]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func tokenize(_ value: String) -> [String] {
        normalize(value).split(separator: " ").map(String.init)
    }

    /// Whether an episode matches the way the full-text index would: terms where a word starts, a
    /// phrase's words together, and words of three or more letters anywhere inside the title. For
    /// the few episodes outside the index — ones auditioned from a show that isn't in the
    /// library — so they search like everything else.
    ///
    /// `normalizedNotes` is the episode's notes already through `normalize`, for a show read
    /// from its feed, whose notes are to hand: matched where a word starts, as the index does.
    public func matches(title: String, showTitle: String, normalizedNotes: String? = nil) -> Bool {
        guard !matchesNothing else { return false }
        let padded = " " + Self.normalize(title + " " + showTitle)
        let titleText = Self.normalize(title)
        let notes = normalizedNotes.map { " " + $0 }
        func found(_ term: Term) -> Bool {
            var needle = " " + term.words.joined(separator: " ")
            // A closed quote ends where its last word does.
            if case .exact = term { needle += " " }
            if (padded + " ").contains(needle) { return true }
            if let notes, (notes + " ").contains(needle) { return true }
            if case .word(let word) = term, word.count >= Self.midWordMinimumLength {
                return titleText.contains(word)
            }
            return false
        }
        guard !excludedClauses.contains(where: { $0.alternatives.contains(where: found) }) else {
            return false
        }
        return includedClauses.allSatisfy { $0.alternatives.contains(where: found) }
    }

    /// A short piece of `text` around where the searched words fall together (not on
    /// the first of them: for "john f. pennock" that could be a Johnson with no Pennock in the
    /// line), for a result to show why it is one when its title doesn't say: about
    /// `radius` characters after it and half that before, cut at word ends, with an ellipsis
    /// where it was cut. Less before than after, so the word itself is inside a row's one
    /// line: with as much before, a line ended "…at Little G…". Nil when none of the words is
    /// there. The text's own letters and capitals, not the folded ones.
    func snippet(in text: String, radius: Int = 40) -> String? {
        let plain = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !plain.isEmpty, let found = anchor(in: plain, radius: radius) else { return nil }

        var start = plain.index(found.lowerBound, offsetBy: -(radius / 2), limitedBy: plain.startIndex) ?? plain.startIndex
        var end = plain.index(found.upperBound, offsetBy: radius, limitedBy: plain.endIndex) ?? plain.endIndex
        // To a word's edge, so no word is shown cut in two.
        if start != plain.startIndex, let space = plain[start..<found.lowerBound].firstIndex(of: " ") {
            start = plain.index(after: space)
        }
        if end != plain.endIndex, let space = plain[found.upperBound..<end].lastIndex(of: " ") {
            end = space
        }
        // Never opening on a dash or a bar: from the first piece with a letter or a figure.
        if start != plain.startIndex { start = Self.firstWordStart(in: plain, from: start, before: found.lowerBound) }
        var piece = String(plain[start..<end])
        if start != plain.startIndex { piece = "…" + piece }
        if end != plain.endIndex { piece += "…" }
        return piece
    }

    /// Where in a transcript the words fall, as `snippet(in:)` finds them over its lines run
    /// together (so a phrase across two lines is found), with the start of the line the
    /// piece is anchored in where the lines are timed. Nil when none of the words is there.
    func snippet(in transcript: EpisodeTranscript, radius: Int = 40) -> (start: TimeInterval?, text: String)? {
        var joined = ""
        var starts: [(offset: Int, cue: TranscriptCue)] = []
        for cue in transcript.cues {
            let words = cue.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !words.isEmpty else { continue }
            if !joined.isEmpty { joined += " " }
            starts.append((joined.count, cue))
            joined += words
        }
        guard !joined.isEmpty, let found = anchor(in: joined, radius: radius),
              let text = snippet(in: joined, radius: radius) else { return nil }
        let at = joined.distance(from: joined.startIndex, to: found.lowerBound)
        let cue = starts.last(where: { $0.offset <= at })?.cue
        return (transcript.isTimed ? cue?.start : nil, text)
    }

    /// Where a line about `plain` is anchored: on the searched word where the most of the
    /// words fall within `radius` characters after it; among as many, on a whole word before
    /// one it only starts ("John" before "Johnson"), then the earliest. One of a letter or two
    /// (the "f" of "Ruth F. Hartwell", which starts half the words in any notes) anchors only
    /// where no longer one is there, though it counts towards where the words fall together.
    func anchor(in plain: String, radius: Int) -> Range<String.Index>? {
        var seen = Set<String>()
        let words = includedClauses.flatMap(\.alternatives).compactMap(\.words.first)
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        struct Hit {
            let range: Range<String.Index>
            let offset: Int
            let word: Int
            let isShort: Bool
            let isWhole: Bool
        }
        func isWordCharacter(_ character: Character) -> Bool { character.isLetter || character.isNumber }
        var hits: [Hit] = []
        for (index, word) in words.enumerated() {
            let isShort = word.count < Self.midWordMinimumLength
            var from = plain.startIndex
            while hits.count < 400, let range = plain.range(
                of: word,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: from..<plain.endIndex
            ) {
                let startsWord = range.lowerBound == plain.startIndex
                    || !isWordCharacter(plain[plain.index(before: range.lowerBound)])
                if startsWord {
                    hits.append(Hit(
                        range: range,
                        offset: plain.distance(from: plain.startIndex, to: range.lowerBound),
                        word: index,
                        isShort: isShort,
                        isWhole: range.upperBound == plain.endIndex || !isWordCharacter(plain[range.upperBound])
                    ))
                }
                from = range.upperBound
            }
        }
        let anchors = hits.contains { !$0.isShort } ? hits.filter { !$0.isShort } : hits
        func together(_ hit: Hit) -> Int {
            Set(hits.filter { $0.offset >= hit.offset && $0.offset <= hit.offset + radius }.map(\.word)).count
        }
        let scored = anchors.map { (hit: $0, together: together($0)) }
        return scored.min { a, b in
            if a.together != b.together { return a.together > b.together }
            if a.hit.isWhole != b.hit.isWhole { return a.hit.isWhole }
            return a.hit.offset < b.hit.offset
        }?.hit.range
    }

    /// The start of the first piece of `plain` from `from` that holds a letter or a figure,
    /// before `limit`; `from` itself where there is none.
    static func firstWordStart(in plain: String, from: String.Index, before limit: String.Index) -> String.Index {
        var index = from
        while index < limit {
            let end = plain[index..<limit].firstIndex(of: " ") ?? limit
            if plain[index..<end].contains(where: { $0.isLetter || $0.isNumber }) { return index }
            guard end < limit else { break }
            index = plain.index(after: end)
        }
        return from
    }

    /// Where a title holds the searched words, for a row whose one line may cut them off
    /// ("Mint Shop Delirium (Simon Bellingham, An…" for "ruth f. hartwell").
    public struct TitleStretch: Equatable, Sendable {
        /// The title's piece round the words, from `snippet(in:)`: "…An Ruth F. Hartwell)".
        public let text: String
        /// Where the last of the searched words ends, as a share of the title's characters:
        /// a row whose cut falls before it shows `text`.
        let matchEnd: Double
        /// The title, its spaces made single, and where the first of the searched words
        /// starts in it, in characters: for `text(cutAt:)`.
        public let title: String
        let matchStart: Int

        public init(text: String, matchEnd: Double, title: String = "", matchStart: Int = 0) {
            self.text = text
            self.matchEnd = matchEnd
            self.title = title
            self.matchStart = matchStart
        }

        /// The stretch for a title whose line was cut `shown` of the way through its
        /// characters: from the first word the line lost, so no word is
        /// skipped or said twice, never opening on a dash or a bar. Where that word is far
        /// before the searched ones, the stretch round them (`text`), which says by its "…"
        /// that something was passed over.
        public func text(cutAt shown: Double) -> String {
            guard !title.isEmpty, shown > 0, shown < 1 else { return text }
            let count = title.count
            let cut = min(count - 1, max(0, Int((shown * Double(count)).rounded(.down))))
            var start = title.index(title.startIndex, offsetBy: cut)
            // Back to the start of the word the cut fell in, which the line showed only part of.
            while title[start] != " ", start > title.startIndex, title[title.index(before: start)] != " " {
                start = title.index(before: start)
            }
            let match = title.index(title.startIndex, offsetBy: min(matchStart, count))
            guard start <= match, title.distance(from: start, to: match) <= Self.reach else { return text }
            start = EpisodeSearchQuery.firstWordStart(in: title, from: start, before: title.endIndex)
            guard start > title.startIndex else { return title }
            return "…" + title[start...]
        }

        /// How far before the searched words the stretch may start, in characters.
        static let reach = 40

        /// What a row says under a title drawn `shown` of the way through its characters, in
        /// place of its date line; nil to keep the date line. At the usual sizes, wherever the
        /// line cuts the title before the last of the words. At the accessibility sizes only
        /// where none of the words is on the title's lines: two lines there
        /// mostly hold them, and the stretch said the title again, its lead-in pushing a
        /// name off its own line. A word a little short of the cut counts as cut, for the
        /// ellipsis.
        public func shownText(shown: Double, isAccessibilitySize: Bool) -> String? {
            guard shown > 0, shown < 1 else { return nil }
            if isAccessibilitySize {
                guard !title.isEmpty, matchStartShare > shown - Self.cutAllowance else { return nil }
            } else {
                guard matchEnd > shown - Self.cutAllowance else { return nil }
            }
            return text(cutAt: shown)
        }

        /// Where the first of the searched words starts, as a share of the title's characters.
        var matchStartShare: Double {
            title.isEmpty ? 0 : Double(matchStart) / Double(title.count)
        }

        static let cutAllowance = 0.05
    }

    /// The title's stretch round the searched words, or nil where the title holds none of
    /// them where a word starts.
    public func titleStretch(in title: String) -> TitleStretch? {
        let plain = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard plain.count > 0, let text = snippet(in: plain) else { return nil }
        var end = plain.startIndex
        var first = plain.endIndex
        for word in includedClauses.flatMap(\.alternatives).flatMap(\.words) where !word.isEmpty {
            var from = plain.startIndex
            while let range = plain.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: from ..< plain.endIndex) {
                let startsWord = range.lowerBound == plain.startIndex
                    || !(plain[plain.index(before: range.lowerBound)].isLetter
                        || plain[plain.index(before: range.lowerBound)].isNumber)
                if startsWord {
                    end = max(end, range.upperBound)
                    first = min(first, range.lowerBound)
                    break
                }
                from = range.upperBound
            }
        }
        let share = Double(plain.distance(from: plain.startIndex, to: end)) / Double(plain.count)
        return TitleStretch(
            text: text,
            matchEnd: share,
            title: plain,
            matchStart: plain.distance(from: plain.startIndex, to: min(first, end))
        )
    }

    /// Shorter words only match where a word starts: inside words they'd match nearly everything,
    /// and the title index (trigrams) can't look for them anyway.
    static let midWordMinimumLength = 3

    private static func append(_ term: Term, excluded: Bool, joiningPrevious: Bool, to clauses: inout [Clause]) {
        if joiningPrevious, !excluded, let last = clauses.indices.last, !clauses[last].isExcluded {
            clauses[last].alternatives.append(term)
        } else {
            clauses.append(Clause(alternatives: [term], isExcluded: excluded))
        }
    }

    public init(
        clauses: [Clause],
        matchesNothing: Bool = false
    ) {
        self.clauses = clauses
        self.matchesNothing = matchesNothing
    }
}

extension EpisodeSearchQuery.Term {
    /// The plain words a term reads as, for list names and matching.
    public var words: [String] {
        switch self {
        case .word(let word): return [word]
        case .phrase(let words), .exact(let words): return words
        }
    }
}

// MARK: - Find's match option

/// How find reads what's typed: each word anywhere, the way every search here reads by default, or
/// all of it as one phrase. A choice in the field rather than syntax to know, for the one option
/// most searches want; the rest of the syntax (`-word`, `OR`, quotes around part of it) still works
/// as typed under all words.
enum FindMatch: CaseIterable, Sendable {
    case allWords
    case exactPhrase

    /// The search lists narrow by and saved lists store: what was typed, or for a phrase, its words
    /// in quotes.
    func searchText(for typed: String) -> String {
        switch self {
        case .allWords:
            return typed
        case .exactPhrase:
            // OR means nothing inside a phrase, and kept as a word it made one no episode says
            // ("brain OR sleep" searched "brain or sleep"). A dash or quotes just fall away.
            let kept = typed.split(whereSeparator: \.isWhitespace)
                .filter { $0 != "OR" && $0 != "|" }
                .joined(separator: " ")
            let words = EpisodeSearchQuery.tokenize(kept)
            return words.isEmpty ? "" : "\"\(words.joined(separator: " "))\""
        }
    }
}

extension EpisodeSearchQuery {
    /// A starting name for a list saved from this search: what it keeps, in title case, or what
    /// it leaves out when that's all it says. "Carl Tuna Live", "Without Holiday".
    public var suggestedListName: String { suggestedListName(typed: [:]) }

    /// A list's name from what was typed, keeping the capitals of a word typed with any:
    /// "RFH" stays "RFH", where every word used to be lowercased and capitalized ("Rfh").
    public static func suggestedListName(for text: String) -> String {
        var typed: [String: String] = [:]
        for piece in text.split(whereSeparator: { !($0.isLetter || $0.isNumber) }) where piece.contains(where: \.isUppercase) {
            let words = tokenize(String(piece))
            if words.count == 1 { typed[words[0]] = String(piece) }
        }
        return parse(text).suggestedListName(typed: typed)
    }

    /// `typed`: a word as it was typed, by the form it is kept in.
    public func suggestedListName(typed: [String: String]) -> String {
        func titled(_ clauses: [Clause]) -> String {
            clauses
                .flatMap { $0.alternatives.flatMap(\.words) }
                .map { typed[$0] ?? $0.localizedCapitalized }
                .joined(separator: " ")
        }
        let kept = titled(includedClauses)
        if !kept.isEmpty { return kept }
        let left = titled(excludedClauses)
        return left.isEmpty ? "" : String(localized: "Without \(left)", bundle: .module, comment: "A list name for a search that only leaves words out.")
    }
}

// MARK: - Full-text matching

extension EpisodeSearchQuery {
    /// The query as SQLite full-text (FTS5) expressions, a clause at a time, since a clause can be
    /// met in either of two indexes: `episode_search`, where words match where a word starts
    /// ("carl t" finds "Carl Tuna", as it does while typing) and a phrase needs its words together,
    /// its last one still allowed to be partway typed; or `episode_search_infix`, titles only,
    /// where a word of three or more letters matches anywhere ("cast" finds "Podcast").
    struct FullTextMatch: Equatable, Sendable {
        struct Clause: Equatable, Sendable {
            /// Against `episode_search`.
            var wordStart: String
            /// Against `episode_search_infix`; nil when the clause has no word long enough.
            var midWord: String?

            init(wordStart: String, midWord: String? = nil) {
                self.wordStart = wordStart
                self.midWord = midWord
            }
        }

        /// An episode has to meet every one.
        var included: [Clause]
        /// Meeting any one leaves an episode out.
        var excluded: [Clause]
        /// Every included clause in one `episode_search` expression, for ranking with `bm25`;
        /// episodes that only matched partway into a title word rank after these.
        var ranking: String?
        /// The kept words standing together in one column, for ranking such an episode first
        ///; nil for fewer than two words. It never decides what matches.
        var together: String?

        init(included: [Clause], excluded: [Clause], ranking: String? = nil, together: String? = nil) {
            self.included = included
            self.excluded = excluded
            self.ranking = ranking
            self.together = together
        }
    }

    /// One `episode_search` expression that holds for an episode whose show's name has every
    /// included word; nil when nothing is included.
    var showTitleMatch: String? {
        let words = fullTextMatch(includingShowTitles: true).included.map(\.wordStart)
        return words.isEmpty ? nil : "{show_title} : (\(words.joined(separator: " AND ")))"
    }

    /// Terms are normalized to letters and digits before they get here, and each is quoted, so
    /// nothing typed can be read as FTS5 syntax.
    ///
    /// `includingShowTitles: false` keeps show names out, for a show's own page, where one would
    /// match every episode.
    func fullTextMatch(includingShowTitles: Bool) -> FullTextMatch {
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        func anyOf(_ expressions: [String]) -> String {
            expressions.count == 1 ? expressions[0] : "(\(expressions.joined(separator: " OR ")))"
        }
        func wordStart(_ term: Term) -> String {
            let text = quoted(term.words.joined(separator: " "))
            if case .exact = term { return text }
            return text + "*"
        }
        func clause(_ clause: Clause, showTitles: Bool) -> FullTextMatch.Clause {
            let midWords = clause.alternatives.compactMap { term -> String? in
                guard case .word(let word) = term, word.count >= Self.midWordMinimumLength else { return nil }
                return quoted(word)
            }
            let body = anyOf(clause.alternatives.map(wordStart))
            return FullTextMatch.Clause(
                wordStart: Self.columns(showTitles: showTitles).map { "\($0) : (\(body))" } ?? body,
                midWord: midWords.isEmpty ? nil : anyOf(midWords)
            )
        }

        let included = includedClauses.map { clause($0, showTitles: includingShowTitles) }
        return FullTextMatch(
            included: included,
            // A word left out leaves out a show whose name holds it, wherever the words are
            // searched: "-kessler" kept every episode of Kessler's shows
            // that didn't say the name itself. Only what is kept keeps to a show's own page.
            excluded: excludedClauses.map { clause($0, showTitles: true) },
            ranking: included.isEmpty ? nil : included.map(\.wordStart).joined(separator: " AND "),
            together: together(includingShowTitles: includingShowTitles)
        )
    }

    /// The kept words as one `NEAR` group, at most one word apart in any order: "john f.
    /// pennock" as a name, where "Senator John Pennock… Brendan Pennock" holds all three
    /// spread out. Only clauses of one term take part; an `OR` has no one place to stand.
    private func together(includingShowTitles: Bool) -> String? {
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let words = includedClauses.filter { $0.alternatives.count == 1 }.flatMap { $0.alternatives[0].words }
        guard words.count >= 2 else { return nil }
        let near = "NEAR(" + words.map { quoted($0) + "*" }.joined(separator: " ") + ", 1)"
        return Self.columns(showTitles: includingShowTitles).map { "\($0) : \(near)" } ?? near
    }

    /// The index's columns a word is looked for in, as a filter; nil for every one.
    static func columns(showTitles: Bool) -> String? {
        showTitles ? nil : "{title notes transcript bookmarks people}"
    }
}
