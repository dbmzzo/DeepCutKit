// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
@testable import DeepCutKit

/// A store of settings of the test's own, put in place of the engine's and the player's for
/// as long as the test runs.
///
/// `swift test --parallel` runs tests in processes side by side, and every one of them reads
/// and writes the same standard store: a test that turned Bookmarks off, or wrote a setting a
/// backup restores, changed what a test in another process read. A test that writes a setting
/// takes one of these in `setUp` and calls `end()` in `tearDown`.
final class PrivateDefaults {
    let store: UserDefaults
    private let name = "deepcut.test.\(UUID().uuidString)"
    private let engineBefore: UserDefaults
    private let playerBefore: UserDefaults

    init() {
        store = UserDefaults(suiteName: name)!
        engineBefore = EngineHost.defaults
        playerBefore = PlayerController.defaults
        EngineHost.defaults = store
        PlayerController.defaults = store
    }

    func end() {
        EngineHost.defaults = engineBefore
        PlayerController.defaults = playerBefore
        store.removePersistentDomain(forName: name)
    }
}
