// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// One line of episode notes as the scanner found it: the text to draw, the list
/// structure around it, and the inline markup inside it.
///
/// The scanner produces these beside the plain text, from one pass. The reading
/// view draws these; the plain text goes to everything else (show-preview
/// summaries, search). Neither is derived from the other, so the
/// view no longer reads indentation back out of a string, and the plain text
/// cannot drift from what is on screen.
public struct EpisodeNotesBlock: Sendable, Equatable {
    /// The line as it should be drawn: marker included, indentation not.
    public let text: String
    /// 0 for prose and for a top-level list item.
    public let indentLevel: Int
    /// The bullet or number with its trailing space, or "" for prose.
    public let marker: String
    /// 1...6 when the line came from an `<h1>`–`<h6>`.
    public let headingLevel: Int?
    /// True when a blank line followed, marking the end of a block. A line
    /// break without one is a break *inside* a block and is drawn tight.
    public var endsBlock: Bool
    /// Inline markup, as UTF-16 ranges into `text`.
    public let spans: [EpisodeNotesSpan]

    public var isListItem: Bool { !marker.isEmpty }

    public init(
        text: String,
        indentLevel: Int,
        marker: String,
        headingLevel: Int?,
        endsBlock: Bool,
        spans: [EpisodeNotesSpan]
    ) {
        self.text = text
        self.indentLevel = indentLevel
        self.marker = marker
        self.headingLevel = headingLevel
        self.endsBlock = endsBlock
        self.spans = spans
    }
}

/// A run of `EpisodeNotesBlock.text` that carries inline markup.
public struct EpisodeNotesSpan: Sendable, Equatable {
    public enum Style: Sendable, Equatable {
        case link(URL)
        case strong
        case emphasis
        case underline
        case strikethrough
        case code
    }

    public let style: Style
    /// UTF-16 range into the line's `text`.
    public let range: NSRange

    public init(style: Style, range: NSRange) {
        self.style = style
        self.range = range
    }
}

/// Episode notes in both the shapes the app needs, from a single scan.
public struct EpisodeNotes: Sendable, Equatable {
    public static let empty = EpisodeNotes(plainText: "", blocks: [])

    /// Blocks separated by a blank line, list items one per line with their
    /// nesting as leading indentation.
    public let plainText: String
    /// The same content as drawable lines carrying their markup.
    public let blocks: [EpisodeNotesBlock]

    public var isEmpty: Bool { plainText.isEmpty }

    public init(plainText: String, blocks: [EpisodeNotesBlock]) {
        self.plainText = plainText
        self.blocks = blocks
    }
}
