// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Observation

/// Changes when a speed does, the shared one or a show's own: a view that says a time "left"
/// (`PlayerController.listeningTime`) reads `revision`, so it is drawn again at the new speed
/// rather than when something else redraws it.
@MainActor
@Observable
public final class ListeningSpeed {
    public static let shared = ListeningSpeed()
    public private(set) var revision = 0

    private init() {}

    func changed() {
        revision &+= 1
    }
}
