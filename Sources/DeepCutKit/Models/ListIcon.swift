// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// What a list shows beside its name in the library: an SF Symbol or one emoji. A list with no
/// icon of its own (nil) shows its default, which depends on the kind of list.
public enum ListIcon: Hashable, Sendable {
    case symbol(String)
    case emoji(String)

    /// What a list you make shows until it's given an icon.
    public static let savedListDefaultSymbol = "line.3.horizontal.decrease.circle"

    private static let symbolPrefix = "symbol:"
    private static let emojiPrefix = "emoji:"

    /// Room for the longest emoji sequences (a family, a flag with tags) and symbol names, but not
    /// for a backup that stuffs the field.
    private static let maxStoredLength = 64

    /// How it's kept in the database, prefs and backups.
    public var storageString: String {
        switch self {
        case .symbol(let name): Self.symbolPrefix + name
        case .emoji(let emoji): Self.emojiPrefix + emoji
        }
    }

    /// Nil for nothing stored, and for anything that isn't a symbol name or a single emoji: the
    /// list falls back to its default rather than drawing junk from a damaged row or backup.
    public init?(storageString: String?) {
        guard let storageString, storageString.count <= Self.maxStoredLength else { return nil }
        if storageString.hasPrefix(Self.symbolPrefix) {
            let name = String(storageString.dropFirst(Self.symbolPrefix.count))
            guard Self.isPlausibleSymbolName(name) else { return nil }
            self = .symbol(name)
        } else if storageString.hasPrefix(Self.emojiPrefix) {
            guard let emoji = Self.singleEmoji(in: String(storageString.dropFirst(Self.emojiPrefix.count))) else {
                return nil
            }
            self = .emoji(emoji)
        } else {
            return nil
        }
    }

    /// The text as one emoji, or nil when it's anything else: empty, two emoji, a letter, a bare
    /// digit (which Unicode counts as emoji-capable but draws as text).
    static func singleEmoji(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 1, let character = trimmed.first, character.isListIconEmoji else {
            return nil
        }
        return trimmed
    }

    /// SF Symbol names are lowercase words joined by dots.
    private static func isPlausibleSymbolName(_ name: String) -> Bool {
        !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == ".") }
    }
}

extension Character {
    /// Drawn as an emoji: a scalar shown as emoji by default, or one made emoji by what follows it
    /// (a variation selector, a skin tone, a keycap, a joined sequence).
    var isListIconEmoji: Bool {
        guard let first = unicodeScalars.first, first.properties.isEmoji else { return false }
        // A flag is two regional indicators; one alone draws as a boxed letter.
        if (0x1F1E6 ... 0x1F1FF).contains(first.value) {
            return unicodeScalars.count == 2 && unicodeScalars.allSatisfy { (0x1F1E6 ... 0x1F1FF).contains($0.value) }
        }
        if first.properties.isEmojiPresentation { return true }
        // A text-style character (a digit, ©, ™) is an emoji only with what makes it one: the
        // emoji variation selector or a keycap. An accent or the text selector doesn't.
        return unicodeScalars.dropFirst().contains { $0.value == 0xFE0F || $0.value == 0x20E3 }
    }
}
