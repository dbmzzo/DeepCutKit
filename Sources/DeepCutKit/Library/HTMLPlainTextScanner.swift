// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Reads show-note HTML in one forward pass and produces both shapes the app
/// needs: plain text, and drawable lines carrying their inline markup.
///
/// A single scan rather than a chain of regex replacements, because the things
/// that matter most here need state a replacement pass cannot keep: how deep the
/// current list is nested, how far through an ordered list we are, and where
/// each link or emphasis starts and ends in the text that comes out. Scanning
/// also means an "&" and a "<" that are just punctuation stay punctuation.
struct HTMLPlainTextScanner: Sendable {
    static func notes(fromHTML html: String) -> EpisodeNotes {
        var scanner = HTMLPlainTextScanner()
        scanner.scan(Array(html))
        return scanner.finished()
    }

    // MARK: - Output being built

    /// Finished plain-text lines, in order. An empty element is a blank
    /// separator line.
    private var lines: [String] = []
    /// The same lines as drawable blocks. A blank separator is not a block; it
    /// sets `endsBlock` on the block before it.
    private var blocks: [EpisodeNotesBlock] = []

    // MARK: - Line being built

    /// Text of the line being built, with its whitespace already collapsed.
    private var current = ""
    /// Indentation depth for the line being built, applied when it is flushed.
    private var pendingIndentLevel = 0
    /// Bullet or number for the line being built, applied when it is flushed.
    private var pendingMarker = ""
    /// Collapses runs of whitespace, and drops them at the start of a line.
    private var pendingSpace = false
    /// True when the pending space is one the scanner invented at an inline
    /// element's edge, rather than whitespace the feed wrote.
    private var pendingSpaceIsTagBoundary = false
    /// True when a space the feed *did* write then ran into a tag's edge.
    private var pendingSpaceTouchedTagEdge = false
    /// True when the last thing seen in the text was a line break. Two in a
    /// row, with nothing but whitespace between them, is how a feed writes a
    /// blank line — as "\n\n", as " \n \n", or as two <br>s.
    private var previousEventWasTextBreak = false
    /// Set when a block boundary was crossed; spends itself on the next line.
    private var wantsBlankLine = false
    /// True when the pending blank line came from two breaks in the text rather
    /// than from a tag, so a structural tag can overrule it.
    private var blankCameFromTextBreak = false
    private var listStack: [ListContext] = []
    /// Spans closed on the line being built, as ranges into `current`.
    private var currentSpans: [EpisodeNotesSpan] = []
    /// Inline elements open right now, innermost last.
    private var openInlines: [OpenInline] = []
    /// Set while inside an `<h1>`–`<h6>`.
    private var headingLevel: Int?

    private struct ListContext {
        let isOrdered: Bool
        var itemNumber: Int
    }

    private struct OpenInline {
        let name: String
        let style: EpisodeNotesSpan.Style
        /// Where its content began in `current`, once a character has landed.
        /// Nil until then, so a boundary space is never counted as content.
        var start: Int?
    }

    static let indentUnit = "  "
    static let bullet = "\u{2022}"

    // Punctuation that belongs to the word before it, so a tag boundary falling
    // in front of one is not a space between words.
    private static let attachesToPrecedingWord: Set<Character> = [
        ",", ".", ";", ":", "!", "?", ")", "]", "}", "%", "\u{2026}",
        "\u{2019}", "\u{201D}", "\"", "'"
    ]

    // The subset that can only ever end a word, never begin one. A "." starts a
    // file extension and a ":" a time or a ratio, so neither is safe to close up
    // against a space the feed actually wrote.
    private static let onlyEverClosesAWord: Set<Character> = [
        ",", ";", "!", "?", ")", "]", "}", "%", "\u{2026}", "\u{2019}", "\u{201D}"
    ]

    // Elements that separate blocks of prose. `hr` and the table and definition
    // -list elements are here because a feed that reaches for them is using them
    // as a divider between blocks, whatever they would mean in a real document.
    private static let blockElements: Set<String> = [
        "p", "div", "section", "article", "aside", "header", "footer", "main",
        "blockquote", "figure", "figcaption", "pre", "address", "hr",
        "table", "tbody", "thead", "tr", "dl", "dt", "dd"
    ]

    private static func carriesStructure(_ name: String) -> Bool {
        name == "li" || name == "ul" || name == "ol"
            || blockElements.contains(name)
            || (name.count == 2 && name.first == "h" && ("1" ... "6").contains(String(name.last!)))
    }

    // Elements whose content is markup for a machine, never prose to read.
    private static let skippedElements: Set<String> = ["script", "style", "head", "noscript"]

    // Inline elements that change how their text reads. Everything else inline
    // ("span", "font", …) is only a word boundary.
    private static let inlineStyles: [String: EpisodeNotesSpan.Style] = [
        "strong": .strong, "b": .strong,
        "em": .emphasis, "i": .emphasis, "cite": .emphasis,
        "u": .underline, "ins": .underline,
        "s": .strikethrough, "del": .strikethrough, "strike": .strikethrough,
        "code": .code, "kbd": .code, "samp": .code, "tt": .code
    ]

    // MARK: - Scanning

    private mutating func scan(_ characters: [Character]) {
        var index = 0
        while index < characters.count {
            switch characters[index] {
            case "<":
                // A comment is the publisher's note to itself, whatever it holds: a ">" or a
                // line break inside doesn't end it, and one never closed runs to the end, as
                // in a browser.
                if Self.startsComment(in: characters, at: index) {
                    index = Self.indexPastComment(in: characters, from: index + 4)
                    continue
                }
                guard let tag = Self.tag(in: characters, at: index) else {
                    // Not a tag at all — a "<" in the prose, as in "a < b".
                    append(characters[index])
                    index += 1
                    continue
                }

                if !tag.isClosing, Self.skippedElements.contains(tag.name) {
                    index = Self.indexPastClosingTag(named: tag.name, in: characters, from: tag.end)
                    continue
                }

                handle(tag)
                index = tag.end

            case "&":
                guard let reference = Self.reference(in: characters, at: index) else {
                    append(characters[index])
                    index += 1
                    continue
                }

                // Appended character by character so a decoded space or
                // non-breaking space collapses like any other whitespace.
                for character in reference.text {
                    append(character)
                }
                index = reference.end

            default:
                append(characters[index])
                index += 1
            }
        }
    }

    private mutating func handle(_ tag: Tag) {
        // A tag means the newline before it was the feed's own source
        // indentation ("<ul>\n  <li>"), not a blank line: the tag itself says
        // what the structure is. A <br> included — two of them in a row are a
        // double break, not an empty line with text above and below it.
        previousEventWasTextBreak = false

        // A space the feed wrote that then runs into a tag's edge is still the
        // feed's space, but it is now a candidate for the same treatment:
        // One feed's citations end a <strong> with a trailing space and reopen
        // tags on the comma — "…finds herself at home." </strong><i><strong>,
        // March 20" — which read as "at home. , March 20".
        if pendingSpace, !pendingSpaceIsTagBoundary {
            pendingSpaceTouchedTagEdge = true
        }

        // One feed writes a blank line inside an <li>, before the nested <ul> that
        // continues it. That blank is how the feed's source is laid out, not a
        // gap it wants in the outline, so a tag that carries structure of its
        // own overrules it — those tags set whatever spacing they need.
        // Only while the line is still empty: once text has landed behind the
        // blank, the blank belongs in front of that text ("Edinburgh\n \nProducer:
        // Florence Wetherby</p>" — the </p> arrives last and must not undo it).
        if Self.carriesStructure(tag.name), blankCameFromTextBreak, current.isEmpty {
            wantsBlankLine = false
        }
        blankCameFromTextBreak = false

        switch tag.name {
        case "br":
            breakLine()
        case "ul", "ol":
            if tag.isClosing {
                closeList()
            } else {
                openList(ordered: tag.name == "ol")
            }
        case "li":
            if tag.isClosing {
                breakLine()
            } else {
                startListItem()
            }
        case "h1", "h2", "h3", "h4", "h5", "h6":
            breakParagraph()
            headingLevel = tag.isClosing ? nil : Int(String(tag.name.dropFirst()))
        case let name where Self.blockElements.contains(name):
            breakParagraph()
        case "a":
            if tag.isClosing {
                closeInline(named: "a")
            } else if let url = tag.linkURL {
                openInline(named: "a", style: .link(url))
            }
            markWordBoundary()
        case let name where Self.inlineStyles[name] != nil:
            if tag.isClosing {
                closeInline(named: name)
            } else if let style = Self.inlineStyles[name] {
                openInline(named: name, style: style)
            }
            markWordBoundary()
        default:
            // Any other inline element ("span", "font", …) carries no structure
            // and no style of its own, but it is a boundary: without this, the
            // text on either side of it fuses into one word.
            markWordBoundary()
        }
    }

    /// An inline element's edge separates words, but it is not whitespace the
    /// feed wrote, so it gives way to punctuation that attaches to the word
    /// before it ("<a>Miriam Whitelock</a>, a movie critic").
    private mutating func markWordBoundary() {
        guard !current.isEmpty, !pendingSpace else {
            return
        }
        pendingSpace = true
        pendingSpaceIsTagBoundary = true
    }

    // MARK: - Inline markup

    private mutating func openInline(named name: String, style: EpisodeNotesSpan.Style) {
        openInlines.append(OpenInline(name: name, style: style, start: nil))
    }

    private mutating func closeInline(named name: String) {
        // Feeds cross and orphan their tags; close the innermost match and let
        // anything opened inside it close with it.
        guard let index = openInlines.lastIndex(where: { $0.name == name }) else {
            return
        }

        for inner in openInlines[index...] {
            recordSpan(for: inner, endingAt: current.utf16.count)
        }
        openInlines.removeSubrange(index...)
    }

    private mutating func recordSpan(for inline: OpenInline, endingAt end: Int) {
        guard let start = inline.start, end > start else {
            return
        }
        currentSpans.append(
            EpisodeNotesSpan(style: inline.style, range: NSRange(location: start, length: end - start))
        )
    }

    /// Marks where each still-unstarted inline's content begins, as the first
    /// character of that content is about to land.
    private mutating func markInlineStarts() {
        guard !openInlines.isEmpty else {
            return
        }
        let offset = current.utf16.count
        for index in openInlines.indices where openInlines[index].start == nil {
            openInlines[index].start = offset
        }
    }

    // MARK: - Text accumulation

    private mutating func append(_ character: Character) {
        if character.isNewline {
            // Feeds use literal newlines as layout — one feed separates each
            // guest from their affiliation with one — so they break the line
            // even though HTML itself would collapse them.
            textBreak()
        } else if character.isWhitespace {
            // Deliberately does not clear `previousEventWasTextBreak`: spaces
            // sitting between two line breaks are what makes the line between
            // them blank rather than absent.
            pendingSpace = !current.isEmpty
            pendingSpaceIsTagBoundary = false
            pendingSpaceTouchedTagEdge = false
        } else {
            previousEventWasTextBreak = false
            // A link that ends mid-sentence ("<a>Miriam Whitelock</a>, a movie
            // critic") would otherwise read as "Miriam Whitelock , a movie
            // critic": the boundary belongs between words, not before the
            // punctuation that attaches to the word before it.
            // A space the scanner invented can give way to any punctuation that
            // attaches to a word: there was no space in the feed to lose. A
            // space the feed wrote only gives way to punctuation that *closes* a
            // word, because the other kind opens one — some feeds write "a folder of
            // <code>.icon</code> files", where eating the space fuses "of.icon".
            let swallowedByPunctuation = (
                pendingSpaceIsTagBoundary && Self.attachesToPrecedingWord.contains(character)
            ) || (
                pendingSpaceTouchedTagEdge && Self.onlyEverClosesAWord.contains(character)
            )

            if pendingSpace, !current.isEmpty, !swallowedByPunctuation {
                current.append(" ")
            }
            pendingSpace = false
            pendingSpaceIsTagBoundary = false
            pendingSpaceTouchedTagEdge = false

            markInlineStarts()
            current.append(character)
        }
    }

    /// A newline in the text itself. Two of them with nothing but whitespace
    /// between leave a blank line, which is a block boundary — one feed
    /// separates guests with " \n \n", and a tag-free description its
    /// paragraphs with "\n\n".
    private mutating func textBreak() {
        if current.isEmpty, previousEventWasTextBreak, !lines.isEmpty {
            wantsBlankLine = true
            blankCameFromTextBreak = true
        }
        previousEventWasTextBreak = true
        breakLine()
    }

    private mutating func breakLine() {
        // An inline element that spans a line break closes at the end of this
        // line and starts again on the next.
        for inline in openInlines {
            recordSpan(for: inline, endingAt: current.utf16.count)
        }
        for index in openInlines.indices {
            openInlines[index].start = nil
        }

        let text = current
        let spans = currentSpans
        current.removeAll(keepingCapacity: true)
        currentSpans.removeAll(keepingCapacity: true)
        pendingSpace = false
        pendingSpaceIsTagBoundary = false
        pendingSpaceTouchedTagEdge = false

        let indentLevel = pendingIndentLevel
        let marker = pendingMarker
        pendingIndentLevel = 0
        pendingMarker = ""

        guard !text.isEmpty else {
            return
        }

        if wantsBlankLine, !lines.isEmpty {
            lines.append("")
            if !blocks.isEmpty {
                blocks[blocks.count - 1].endsBlock = true
            }
        }
        wantsBlankLine = false
        blankCameFromTextBreak = false

        lines.append(String(repeating: Self.indentUnit, count: indentLevel) + marker + text)

        // The marker is drawn in front of the text, so spans found in the text
        // shift by its length — but not by the indentation, which the view
        // draws as a real indent rather than as characters.
        let shift = marker.utf16.count
        blocks.append(
            EpisodeNotesBlock(
                text: marker + text,
                indentLevel: indentLevel,
                marker: marker,
                headingLevel: headingLevel,
                endsBlock: false,
                spans: shift == 0 ? spans : spans.map {
                    EpisodeNotesSpan(
                        style: $0.style,
                        range: NSRange(location: $0.range.location + shift, length: $0.range.length)
                    )
                }
            )
        )
    }

    private mutating func breakParagraph() {
        breakLine()
        wantsBlankLine = true
    }

    // MARK: - Lists

    private mutating func openList(ordered: Bool) {
        // A nested list continues its parent item, so it gets a line break; a
        // top-level one is a new block.
        if listStack.isEmpty {
            breakParagraph()
        } else {
            breakLine()
        }
        listStack.append(ListContext(isOrdered: ordered, itemNumber: 0))
    }

    private mutating func closeList() {
        breakLine()
        if !listStack.isEmpty {
            listStack.removeLast()
        }
        if listStack.isEmpty {
            wantsBlankLine = true
        }
    }

    private mutating func startListItem() {
        breakLine()

        if listStack.isEmpty {
            // A stray <li> outside any list still reads as an item.
            listStack.append(ListContext(isOrdered: false, itemNumber: 0))
        }

        listStack[listStack.count - 1].itemNumber += 1
        let context = listStack[listStack.count - 1]
        pendingIndentLevel = listStack.count - 1
        pendingMarker = context.isOrdered ? "\(context.itemNumber). " : "\(Self.bullet) "
    }

    // MARK: - Output

    private mutating func finished() -> EpisodeNotes {
        breakLine()

        // Trimmed by dropping whole lines, so a first or last line's own
        // indentation survives.
        while lines.first?.isEmpty == true {
            lines.removeFirst()
        }
        while lines.last?.isEmpty == true {
            lines.removeLast()
            if !blocks.isEmpty {
                blocks[blocks.count - 1].endsBlock = false
            }
        }

        return EpisodeNotes(plainText: lines.joined(separator: "\n"), blocks: blocks)
    }

    // MARK: - Tokens

    private struct Tag {
        let name: String
        let isClosing: Bool
        /// The raw attribute text, for the few attributes that carry meaning.
        let attributes: String
        /// Index just past the closing ">".
        let end: Int

        /// The `href`, when it is one worth following. A feed is untrusted, so
        /// only the schemes that can do no more than open a page or a draft.
        var linkURL: URL? {
            guard let raw = Self.attributeValue(named: "href", in: attributes),
                  let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https", "mailto"].contains(scheme)
            else {
                return nil
            }
            return url
        }

        private static func attributeValue(named name: String, in attributes: String) -> String? {
            let lowercased = attributes.lowercased()
            var searchStart = lowercased.startIndex

            while let nameRange = lowercased.range(of: name, range: searchStart ..< lowercased.endIndex) {
                searchStart = nameRange.upperBound

                // Must be a whole attribute name, not the tail of another
                // ("data-href").
                let startsCleanly = nameRange.lowerBound == lowercased.startIndex
                    || !(lowercased[lowercased.index(before: nameRange.lowerBound)].isLetter
                        || lowercased[lowercased.index(before: nameRange.lowerBound)] == "-")
                guard startsCleanly else {
                    continue
                }

                var index = nameRange.upperBound
                while index < lowercased.endIndex, lowercased[index].isWhitespace {
                    index = lowercased.index(after: index)
                }
                guard index < lowercased.endIndex, lowercased[index] == "=" else {
                    continue
                }
                index = lowercased.index(after: index)
                while index < lowercased.endIndex, lowercased[index].isWhitespace {
                    index = lowercased.index(after: index)
                }
                guard index < lowercased.endIndex else {
                    return nil
                }

                // Read the value from the original rather than the lowercased
                // copy: a URL's path and query are case-sensitive.
                let offset = lowercased.distance(from: lowercased.startIndex, to: index)
                let valueStart = attributes.index(attributes.startIndex, offsetBy: offset)
                let quote = attributes[valueStart]

                if quote == "\"" || quote == "'" {
                    let afterQuote = attributes.index(after: valueStart)
                    guard let closing = attributes[afterQuote...].firstIndex(of: quote) else {
                        return nil
                    }
                    return HTMLEntityDecoder.decode(String(attributes[afterQuote ..< closing]))
                }

                let unquoted = attributes[valueStart...].prefix { !$0.isWhitespace && $0 != ">" }
                return unquoted.isEmpty ? nil : HTMLEntityDecoder.decode(String(unquoted))
            }
            return nil
        }
    }

    private static func startsComment(in characters: [Character], at start: Int) -> Bool {
        start + 3 < characters.count
            && characters[start + 1] == "!" && characters[start + 2] == "-" && characters[start + 3] == "-"
    }

    private static func indexPastComment(in characters: [Character], from start: Int) -> Int {
        var index = start
        while index + 2 < characters.count {
            if characters[index] == "-", characters[index + 1] == "-", characters[index + 2] == ">" {
                return index + 3
            }
            index += 1
        }
        return characters.count
    }

    private static func tag(in characters: [Character], at start: Int) -> Tag? {
        var index = start + 1
        guard index < characters.count else {
            return nil
        }

        let isClosing = characters[index] == "/"
        if isClosing {
            index += 1
        }

        var name = ""
        while index < characters.count, characters[index].isLetter || characters[index].isNumber {
            name.append(characters[index])
            index += 1
        }

        guard !name.isEmpty else {
            return nil
        }

        // Walk to the closing ">", tracking quoted attribute values so a ">"
        // inside one ("<a title='a > b'>") doesn't end the tag early.
        let attributeStart = index
        var openQuote: Character?
        while index < characters.count {
            let character = characters[index]
            if let quote = openQuote {
                if character == quote {
                    openQuote = nil
                }
            } else if character == "\"" || character == "'" {
                openQuote = character
            } else if character == ">" {
                return Tag(
                    name: name.lowercased(),
                    isClosing: isClosing,
                    attributes: String(characters[attributeStart ..< index]),
                    end: index + 1
                )
            }
            index += 1
        }

        // Unterminated: treat the "<" that started this as literal text.
        return nil
    }

    private static func reference(in characters: [Character], at start: Int) -> (text: String, end: Int)? {
        let limit = min(start + HTMLEntityDecoder.maximumReferenceLength + 2, characters.count)
        var index = start + 1
        var body = ""
        while index < limit {
            if characters[index] == ";" {
                guard let text = HTMLEntityDecoder.replacement(forReferenceBody: body) else {
                    return nil
                }
                return (text, index + 1)
            }
            body.append(characters[index])
            index += 1
        }
        return nil
    }

    private static func indexPastClosingTag(
        named name: String,
        in characters: [Character],
        from start: Int
    ) -> Int {
        var index = start
        while index < characters.count {
            if characters[index] == "<",
               let tag = tag(in: characters, at: index),
               tag.isClosing,
               tag.name == name {
                return tag.end
            }
            index += 1
        }
        // Unterminated: the rest of the document belongs to the skipped element.
        return characters.count
    }
}
