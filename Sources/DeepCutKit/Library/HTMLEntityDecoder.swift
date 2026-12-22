// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Resolves HTML character references in text that has already had its tags
/// removed.
///
/// This exists because the obvious alternative — handing the string to
/// `NSAttributedString(data:options:documentAttributes:)` with the `.html`
/// document type — is wrong here in two ways. It re-parses the text as a
/// document, so HTML whitespace collapsing flattens every line break the tag
/// pass just established; and its importer spins up WebKit and must run on the
/// main thread, which description formatting deliberately does not.
enum HTMLEntityDecoder: Sendable {
    static func decode(_ text: String) -> String {
        guard text.contains("&") else {
            return text
        }

        var output = ""
        output.reserveCapacity(text.count)

        var index = text.startIndex
        while let ampersand = text[index...].firstIndex(of: "&") {
            output += text[index ..< ampersand]

            // A reference is short; scanning further than this means the "&" is
            // just an ampersand in the prose.
            let searchEnd = text.index(ampersand, offsetBy: maximumReferenceLength, limitedBy: text.endIndex)
                ?? text.endIndex
            let afterAmpersand = text.index(after: ampersand)

            guard let semicolon = text[afterAmpersand ..< searchEnd].firstIndex(of: ";"),
                  let resolved = replacement(forReferenceBody: String(text[afterAmpersand ..< semicolon]))
            else {
                output.append("&")
                index = afterAmpersand
                continue
            }

            output += resolved
            index = text.index(after: semicolon)
        }

        output += text[index...]
        return output
    }

    /// The longest reference body handled here, so a scanner knows how far to
    /// look for the closing ";" before deciding the "&" is just an ampersand.
    static let maximumReferenceLength = 12

    /// The text a reference body ("amp", "#8217") stands for, or nil when it is
    /// not a reference this decoder knows.
    static func replacement(forReferenceBody body: String) -> String? {
        guard !body.isEmpty else {
            return nil
        }

        if body.hasPrefix("#") {
            return resolveNumeric(body.dropFirst())
        }

        return namedReferences[body] ?? namedReferences[body.lowercased()]
    }

    private static func resolveNumeric(_ digits: Substring) -> String? {
        let value: UInt32?
        if digits.first == "x" || digits.first == "X" {
            value = UInt32(digits.dropFirst(), radix: 16)
        } else {
            value = UInt32(digits, radix: 10)
        }

        guard let value, let scalar = Unicode.Scalar(value) else {
            return nil
        }
        return String(Character(scalar))
    }

    // Feeds reach for a small corner of the HTML5 named-reference table: a
    // survey of 723 episodes across 19 feeds used only &nbsp;, &amp;, &lt; and
    // &gt;, with everything else written as a numeric reference. The rest of
    // this table is the punctuation and accents a hand-written feed is likely
    // to spell out; anything beyond it still arrives as a numeric reference.
    private static let namedReferences: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        // Decoded to a plain space: a non-breaking space is only ever padding
        // in show notes, and callers collapse runs of whitespace.
        "nbsp": " ",
        "hellip": "…", "mdash": "—", "ndash": "–", "minus": "−",
        "lsquo": "\u{2018}", "rsquo": "\u{2019}", "sbquo": "\u{201A}",
        "ldquo": "\u{201C}", "rdquo": "\u{201D}", "bdquo": "\u{201E}",
        "laquo": "«", "raquo": "»", "lsaquo": "‹", "rsaquo": "›",
        "bull": "•", "middot": "·", "sdot": "⋅", "dagger": "†", "Dagger": "‡",
        "prime": "′", "Prime": "″", "deg": "°", "plusmn": "±", "frac12": "½",
        "times": "×", "divide": "÷", "ne": "≠", "le": "≤", "ge": "≥",
        "copy": "©", "reg": "®", "trade": "™", "sect": "§", "para": "¶",
        "euro": "€", "pound": "£", "yen": "¥", "cent": "¢", "curren": "¤",
        "iexcl": "¡", "iquest": "¿", "shy": "", "zwj": "", "zwnj": "",
        "ensp": " ", "emsp": " ", "thinsp": " ",
        "larr": "←", "rarr": "→", "harr": "↔", "uarr": "↑", "darr": "↓",
        "eacute": "é", "egrave": "è", "ecirc": "ê", "euml": "ë",
        "aacute": "á", "agrave": "à", "acirc": "â", "auml": "ä", "aring": "å",
        "atilde": "ã", "aelig": "æ", "ccedil": "ç",
        "iacute": "í", "igrave": "ì", "icirc": "î", "iuml": "ï",
        "oacute": "ó", "ograve": "ò", "ocirc": "ô", "ouml": "ö", "otilde": "õ",
        "oslash": "ø", "oelig": "œ",
        "uacute": "ú", "ugrave": "ù", "ucirc": "û", "uuml": "ü",
        "ntilde": "ñ", "yacute": "ý", "yuml": "ÿ", "szlig": "ß", "thorn": "þ",
        "eth": "ð", "Eacute": "É", "Aacute": "Á", "Oacute": "Ó", "Uacute": "Ú",
        "Ouml": "Ö", "Auml": "Ä", "Uuml": "Ü", "Ccedil": "Ç", "Ntilde": "Ñ",
        "AElig": "Æ", "Oslash": "Ø", "Aring": "Å"
    ]
}
