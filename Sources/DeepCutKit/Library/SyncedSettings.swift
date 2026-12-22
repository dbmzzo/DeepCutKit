// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// The app preferences that sync: the ones that describe the reader, not the device. Everything
/// else in `UserDefaults` stays where it is: the testing switches, storage and cellular choices,
/// the app icon, and whatever is keyed by a row id that differs on every device. A new
/// preference stays on its device unless it's added to `keys`.
///
/// They travel as sync's `prefs` fields, written whether sync is on or off: a
/// change here is written as its field, and a field fetched from another device is copied out.
@MainActor
public final class SyncedSettings {
    /// The keys themselves, which the app's own constants are set from, so the two can't drift.
    public enum Key: Sendable {
        static let continuesToNextEpisode = "player.continuesToNextEpisode"
        /// Read when the player is made, and again when sync has applied a change.
        public static let playbackRate = "player.playbackRate"
        public static let accentColor = "accentColor"
        public static let libraryTitle = "libraryTitle"
    }

    public nonisolated static let keys = [
        Key.continuesToNextEpisode,
        Key.playbackRate,
        Key.accentColor,
        Key.libraryTitle
        // Not the directory choice: it is this device's, and synced it let
        // another device change where this one's search text goes.
    ]

    private let defaults: UserDefaults
    /// Each preference as this object last saw it. Only a value that has changed since is
    /// mirrored, so one fetched an instant ago can't be overwritten by the stale value it replaces.
    private var lastSeen: [String: Data]

    public init(defaults: UserDefaults = EngineHost.defaults) {
        self.defaults = defaults
        lastSeen = Self.values(in: defaults)
    }

    /// The library is open: a setting not yet a field takes this device's value (as a library
    /// from before sync's preferences, stamped (1, 0)), then the fields take effect here.
    public func attach(to database: PodcastDatabase) async {
        for (key, value) in Self.values(in: defaults) {
            try? await database.seedSyncSetting(key: key, value: value)
        }
        await applyMirrored(from: database)
        _ = await mirrorChanges(into: database)
    }

    /// Sync is being turned on: the mirror starts as this device has things.
    func mirrorAll(into database: PodcastDatabase) async {
        lastSeen = Self.values(in: defaults)
        for (key, value) in lastSeen {
            try? await database.setSyncSetting(key: key, value: value)
        }
    }

    /// Something in `UserDefaults` changed, which is mostly not one of these: returns whether
    /// one was mirrored, so only then is there anything to send.
    @discardableResult
    func mirrorChanges(into database: PodcastDatabase) async -> Bool {
        let changed = Self.values(in: defaults).filter { lastSeen[$0.key] != $0.value }
        for (key, value) in changed {
            lastSeen[key] = value
            try? await database.setSyncSetting(key: key, value: value)
        }
        return !changed.isEmpty
    }

    /// The mirror may hold preferences fetched from another device: they take effect here.
    func applyMirrored(from database: PodcastDatabase) async {
        guard let mirrored = try? await database.syncSettings() else { return }
        for key in Self.keys {
            guard let data = mirrored[key], lastSeen[key] != data,
                  let value = try? PropertyListSerialization.propertyList(from: data, format: nil),
                  // A switch, a number or a name: nothing else is expected, or taken.
                  value is String || value is NSNumber
            else { continue }
            lastSeen[key] = data
            defaults.set(value, forKey: key)
        }
    }

    /// The preferences that have been set, each as a property list. One never changed from its
    /// default has no value, and is left for another device's to fill.
    private static func values(in defaults: UserDefaults) -> [String: Data] {
        var values: [String: Data] = [:]
        for key in keys {
            guard let value = defaults.object(forKey: key),
                  let data = try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
            else { continue }
            values[key] = data
        }
        return values
    }
}
