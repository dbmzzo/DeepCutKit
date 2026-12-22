// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(os)
import os
#endif

/// The app's diagnostics log. It was named for the keyword index, its first user; Now Playing
/// still writes to it, under the same category, so existing log filters keep working.
///
/// View on a connected device with:
///   log stream --predicate 'subsystem == "<the app's bundle id>" AND category == "Indexing"'
/// or in Console.app filtered by that subsystem, category `Indexing`.
public enum IndexingLog: Sendable {
    public static let log = Logger(subsystem: EngineHost.identifier, category: "Indexing")
}
