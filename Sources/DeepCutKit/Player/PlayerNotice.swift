// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Something the player or Up Next did that the reader should be told, with a way to take
/// it back where there is one. A host with an interface shows it (a toast, say) by setting
/// `show`; with nothing set it is said through ``SpokenOutcome``, to VoiceOver by default.
@MainActor
public enum PlayerNotice: Sendable {
    public static var show: (String, (@MainActor () -> Void)?) -> Void = { text, _ in SpokenOutcome.say(text) }
    /// One about several episodes at once, whose Undo stays offered until it is used or another
    /// takes its place, as Mark All's does. Unset, it is shown as any other.
    public static var showLasting: ((String, (@MainActor () -> Void)?) -> Void)?

    /// Where a notice is about, for a host that offers a way there beside it.
    public enum Destination: Sendable {
        case upNext
    }
    /// Shows a notice with where it is about and whether it lasts. Set, it takes every notice
    /// in place of `show` and `showLasting`.
    public static var showWithDestination: ((String, Destination?, Bool, (@MainActor () -> Void)?) -> Void)?

    public static func say(_ text: String, lasting: Bool = false, about destination: Destination? = nil,
                           undo: (@MainActor () -> Void)? = nil) {
        if let showWithDestination {
            showWithDestination(text, destination, lasting, undo)
        } else if lasting, let showLasting {
            showLasting(text, undo)
        } else {
            show(text, undo)
        }
    }
}
