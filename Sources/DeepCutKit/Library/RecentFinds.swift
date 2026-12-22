// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// A list's finds for its title's menu, kept on this device, per list: the recent ones, newest
/// first, and the pinned ones, which stay until the reader unpins them.
public enum RecentFinds: Sendable {
    /// How many recent finds a list keeps: the menu shows the newest few, and All Finds the rest.
    public static let limit = 25
    /// How many the menu shows before All Finds.
    public static let menuLimit = 5
    /// A find longer than this isn't kept as a recent one.
    public static let maximumLength = 100

    public static func recentsKey(listID: Int64?) -> String { listID.map { "list.\($0)" } ?? "allEpisodes" }
    public static func recentsKey(showID: Int64) -> String { "show.\(showID)" }
    /// Search's own: what was looked for there, pinned and recent, shown before anything is typed.
    public static let searchKey = "search"

    public static func defaultsKey(_ recentsKey: String) -> String { "recentFinds.\(recentsKey)" }
    public static func pinnedDefaultsKey(_ recentsKey: String) -> String { "pinnedFinds.\(recentsKey)" }

    /// Drops a list's or show's finds once it's gone: what was searched there shouldn't outlive it.
    static func forget(_ recentsKey: String, in defaults: UserDefaults = EngineHost.defaults) {
        defaults.removeObject(forKey: defaultsKey(recentsKey))
        defaults.removeObject(forKey: pinnedDefaultsKey(recentsKey))
    }

    /// One per line: the field takes no line breaks.
    public static func decode(_ stored: String) -> [String] {
        stored.split(separator: "\n").map(String.init)
    }

    /// A find as it's kept: trimmed, and nil when there's nothing to keep.
    public static func normalized(_ text: String) -> String? {
        let find = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return find.isEmpty || find.contains(where: \.isNewline) ? nil : find
    }

    public static func contains(_ finds: [String], _ find: String) -> Bool {
        finds.contains { $0.localizedCaseInsensitiveCompare(find) == .orderedSame }
    }

    /// Nothing a search can use (a lone quote or hyphen), or a pasted page: not worth a place.
    static func isWorthKeeping(_ find: String) -> Bool {
        find.count <= maximumLength && !EpisodeSearchQuery.parse(find).clauses.isEmpty
    }

    /// Whether the sweep below has run.
    static let sweptDefaultsKey = "recentFinds.swept"

    /// Once, the recent finds kept before `isWorthKeeping` was the rule, which it would turn
    /// away now (a 550-character find could stay in a list's menu). Pinned finds stay: the
    /// reader chose them.
    public static func sweepOnce(in defaults: UserDefaults = EngineHost.defaults) {
        guard !defaults.bool(forKey: sweptDefaultsKey) else { return }
        let prefix = defaultsKey("")
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(prefix) {
            guard let stored = value as? String else { continue }
            let kept = decode(stored).filter { normalized($0) != nil && isWorthKeeping($0) }
            if kept.isEmpty {
                defaults.removeObject(forKey: key)
            } else {
                defaults.set(kept.joined(separator: "\n"), forKey: key)
            }
        }
        defaults.set(true, forKey: sweptDefaultsKey)
    }

    /// A pinned find isn’t also a recent one: it's already in the menu.
    public static func record(_ text: String, for recentsKey: String) {
        guard let find = normalized(text), !contains(pinned(for: recentsKey), find) else { return }
        guard isWorthKeeping(find) else { return }
        update(defaultsKey(recentsKey)) { finds in
            finds.removeAll { $0.localizedCaseInsensitiveCompare(find) == .orderedSame }
            finds.insert(find, at: 0)
            finds = Array(finds.prefix(limit))
        }
    }

    public static func recents(for recentsKey: String) -> [String] {
        decode(EngineHost.defaults.string(forKey: defaultsKey(recentsKey)) ?? "")
    }

    public static func pinned(for recentsKey: String) -> [String] {
        decode(EngineHost.defaults.string(forKey: pinnedDefaultsKey(recentsKey)) ?? "")
    }

    /// Pinned finds keep the order they were pinned in, so they stay where you left them.
    public static func pin(_ text: String, for recentsKey: String) {
        guard let find = normalized(text) else { return }
        update(pinnedDefaultsKey(recentsKey)) { finds in
            if !contains(finds, find) { finds.append(find) }
        }
        update(defaultsKey(recentsKey)) { finds in
            finds.removeAll { $0.localizedCaseInsensitiveCompare(find) == .orderedSame }
        }
    }

    /// Unpinned, a find goes back among the recent ones, newest.
    public static func unpin(_ text: String, for recentsKey: String) {
        guard let find = normalized(text) else { return }
        update(pinnedDefaultsKey(recentsKey)) { finds in
            finds.removeAll { $0.localizedCaseInsensitiveCompare(find) == .orderedSame }
        }
        record(find, for: recentsKey)
    }

    /// Gone from both, pinned or recent: unlike `unpin`, it doesn't come back as a recent one.
    public static func remove(_ text: String, for recentsKey: String) {
        guard let find = normalized(text) else { return }
        for key in [defaultsKey(recentsKey), pinnedDefaultsKey(recentsKey)] {
            update(key) { finds in
                finds.removeAll { $0.localizedCaseInsensitiveCompare(find) == .orderedSame }
            }
        }
    }

    /// The recent finds only: pinned ones stay.
    public static func clear(for recentsKey: String) {
        EngineHost.defaults.removeObject(forKey: defaultsKey(recentsKey))
    }

    private static func update(_ key: String, _ change: (inout [String]) -> Void) {
        let defaults = EngineHost.defaults
        var finds = decode(defaults.string(forKey: key) ?? "")
        change(&finds)
        if finds.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(finds.joined(separator: "\n"), forKey: key)
        }
    }
}
