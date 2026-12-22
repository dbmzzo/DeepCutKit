// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// The app the engine is running in, for the few places the system wants a name: the log's
/// subsystem, the background download session, the Now Playing session, a directory's
/// User-Agent. Read from the main bundle, so the engine names no app of its own: the host app
/// sets these by being the app (its bundle identifier and `CFBundleName`), and there is nothing
/// to configure. A tool with no bundle is "DeepCutKit" by identifier and by its own program's
/// name in words. Messages that name the app interpolate `name`; the identifier must stay
/// stable, as the system hands a finished background download back by the session it names.
public enum EngineHost {
    /// The host's bundle identifier.
    public static let identifier = Bundle.main.bundleIdentifier ?? "DeepCutKit"
    /// The host's name, as its bundle gives it, or for a tool without one the name it was
    /// run by: what a person typed, and so what a message to them should say.
    public static let name = Bundle.main.infoDictionary?["CFBundleName"] as? String ?? ProcessInfo.processInfo.processName

    /// Where the engine keeps its own settings between runs: when feeds were last refreshed,
    /// the stream cache's and automatic downloads' cellular choices, recent finds, the
    /// search directory and Apple store choice, the preferences that sync and travel in a
    /// backup, and whether sync is on. It is `UserDefaults.standard` unless a host gives
    /// another store, which it does once, before it uses the engine; a host that never sets
    /// it reads and writes the standard store as it would have.
    ///
    /// The player's speeds and saved session are `PlayerController.defaults`, a store of their
    /// own that is likewise the standard one until set. A function that takes a store as
    /// a parameter takes this one by default and uses the one given when there is one.
    ///
    /// This is a static, so it is the whole process's. A host with several libraries in one
    /// process sets it before using each, or runs them in separate processes; that is the
    /// limit of a static. Set it from one place before concurrent use, as with
    /// `PlayerController.defaults`: it is not guarded.
    public nonisolated(unsafe) static var defaults: UserDefaults = .standard
}
