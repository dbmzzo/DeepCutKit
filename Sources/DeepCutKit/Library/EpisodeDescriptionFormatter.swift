// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

public enum EpisodeDescriptionFormatter: Sendable {
    public static func format(_ rawHTML: String) -> String {
        plainText(rawHTML) ?? "No notes"
    }

    /// Episode notes in both the shapes the app needs — drawable lines with
    /// their markup, and the plain text everything else reads — from one scan.
    public static func notes(_ rawHTML: String) -> EpisodeNotes? {
        let trimmed = rawHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        // A description with no markup at all still goes through the scanner:
        // it decodes character references, collapses whitespace and reads the
        // feed's own line breaks the same way, so there is no second set of
        // rules to keep in step with the first.
        let notes = HTMLPlainTextScanner.notes(fromHTML: trimmed)
        return notes.isEmpty ? nil : notes
    }

    public static func plainText(_ rawHTML: String) -> String? {
        notes(rawHTML)?.plainText
    }

    /// The notes as a search result quotes them: the plain text, less any tag the publisher
    /// escaped twice (`&lt;b&gt;`), which reads as "<b>" once the markup is gone. An angle
    /// bracket that isn't part of a tag ("<3") stays.
    public static func matchLineText(_ rawHTML: String) -> String? {
        guard let plain = plainText(rawHTML) else { return nil }
        guard plain.contains("<") else { return plain }
        // An inline tag goes with no gap ("removal.</b>\"" is "removal.\""); any other parts words.
        let inline = escapedInlineTag.stringByReplacingMatches(
            in: plain, range: NSRange(plain.startIndex..., in: plain), withTemplate: "")
        let stripped = escapedTag.stringByReplacingMatches(
            in: inline, range: NSRange(inline.startIndex..., in: inline), withTemplate: " ")
        let text = stripped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.isEmpty ? nil : text
    }

    /// An opening, closing or empty tag: a name after `<` or `</`, then anything but brackets.
    private static let escapedInlineTag = try! NSRegularExpression(
        pattern: #"</?(?:a|abbr|b|cite|code|em|font|i|mark|s|small|span|strong|sub|sup|u)(?:\s[^<>]*)?>"#,
        options: .caseInsensitive)
    private static let escapedTag = try! NSRegularExpression(pattern: #"</?[A-Za-z][A-Za-z0-9]*(?:\s[^<>]*)?/?>"#)
}
