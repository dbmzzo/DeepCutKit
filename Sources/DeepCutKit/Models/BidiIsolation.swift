// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

extension String {
    /// The mark that sets a line's direction to the interface language's: left-to-right
    /// for English. A line that starts with a name, "أ. سامر الوزيمي: Not found", otherwise
    /// takes its direction from the name's first letter, and an alert drew it right to left,
    /// the colon and the reason with it: "أ. سامر الوزيمي :Not found".
    /// The name itself is already set apart by the formatting (an isolate round each
    /// argument), but a line's direction is decided before that is looked at.
    public static var interfaceDirectionMark: String {
        #if canImport(Darwin)
        let language = Locale.Language(identifier: Bundle.module.preferredLocalizations.first ?? "en")
        #else
        // The words are the source's English where there is no catalog.
        let language = Locale.Language(identifier: "en")
        #endif
        return language.characterDirection == .rightToLeft ? "\u{200F}" : "\u{200E}"
    }

    /// The line, starting in the interface language's direction where it starts with
    /// right-to-left letters; otherwise as it is, with nothing invisible added.
    public var inInterfaceDirection: String {
        guard let first = unicodeScalars.first(where: { $0.properties.isAlphabetic }),
              Self.isRightToLeft(first)
        else { return self }
        return Self.interfaceDirectionMark + self
    }

    /// The Hebrew, Arabic, Syriac, Thaana, N'Ko, Samaritan and Mandaic blocks, their
    /// presentation forms, and the right-to-left scripts past the first plane.
    private static func isRightToLeft(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590 ... 0x08FF, 0xFB1D ... 0xFDFF, 0xFE70 ... 0xFEFF, 0x10800 ... 0x10FFF, 0x1E800 ... 0x1EFFF:
            true
        default:
            false
        }
    }
}
