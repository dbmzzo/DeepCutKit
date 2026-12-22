// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

extension SyncRecordKey {
    /// A list's record, by its sync id.
    public static func list(syncID: String) -> SyncRecordKey { SyncRecordKey(kind: "list", parts: [syncID]) }
}

/// A list as its tables show it, or as its fields would project: what the app's queries read.
/// Members are named by element (`feedKey` + U+001F + GUID), shows by feed key, sources by
/// sync id.
struct SyncListShape: Equatable, Sendable, CustomStringConvertible {
    /// One value a setting column (`PodcastDatabase.syncListSettingColumns`).
    var settings: [String: SyncValue] = [:]
    /// `in`, `shown` or `out` (an `excluded` row). A member with no row reads as `none`.
    var members: [String: String] = [:]
    /// The members that are in (`in` or `shown`), in order.
    var order: [String] = []
    var shows: Set<String> = []
    var unfollowedShows: Set<String> = []
    var sources: Set<String> = []

    init() {}

    var description: String {
        "settings \(settings.keys.sorted().map { "\($0)=\(settings[$0]!)" }) members \(members.keys.sorted().map { "\($0)=\(members[$0]!)" }) order \(order) shows \(shows.sorted()) ushows \(unfollowedShows.sorted()) sources \(sources.sorted())"
    }
}

/// Sync (`Docs/SyncModel.md`): lists and their membership live.
///
/// | Field of `list <sync id>` | Projected into |
/// |---|---|
/// | `live` | the `episode_lists` row is there iff it is true |
/// | a setting column's name (`syncListSettingColumns`) | that column |
/// | `mem.<element>` `in`/`shown`/`out`/`none`; `ord.<element>` an order key | `episode_list_members` (`included`/`shown`/`excluded`, `position` the rank by key); a member that is in whose episode has no row here gets one from its episode record's `snap`, under a show that isn't followed |
/// | `show.<feed>` bool | `episode_list_shows` for a show here |
/// | `ushow.<feed>` bool | `unsubscribed_shows` |
/// | `src.<sync id>` bool | `episode_list_sources`: the edges in effect after the loop rule |
///
/// `snap` (on `ep <feed> <guid>`) is what an episode of a show that isn't followed is drawn
/// and played from where it has no row yet: its row is made from it.
///
/// How the app writes: each list write site runs inside `withSyncListWrites`, which reads the
/// tables before and after, turns what changed into the model's operations on the fields (one
/// stamp a list; a new member's key placed among every member that is in; an element the
/// tables can't show, as its show isn't here, left as the fields have it), and projects the
/// fields back. The write guard (debug builds) aborts a write to these tables made outside.
extension PodcastDatabase {
    enum SyncListField {
        static let live = "live"
        static let member = "mem."
        static let order = "ord."
        static let show = "show."
        /// Stored name: `ushow.`, from when following was called subscribing.
        static let unfollowedShow = "ushow."
        static let source = "src."
        /// On the episode's record.
        static let snapshot = "snap"
    }

    /// The columns of `episode_lists` that sync, one field each, named as the column. `subscribed_only` and
    /// `includes_unsubscribed` keep their names from when following was called subscribing.
    nonisolated static let syncListSettingColumns = [
        "title", "sort_option", "filter_option", "downloaded_only", "saved_only", "date_filter",
        "length_filter", "show_hidden", "search_text", "random_seed", "icon", "is_snapshot",
        "has_show_scope", "has_source_scope", "subscribed_only", "library_preview", "library_covers",
        "library_collapses_finished", "includes_unsubscribed", "transcript_only", "bookmarks_only", "seasons_only", "season", "list_group", "display_order", "created_at"
    ]

    nonisolated static func syncListElement(feedKey: String, guid: String) -> String {
        feedKey + String(SyncRecordKey.separator) + guid
    }

    nonisolated static func syncListElementParts(_ element: String) -> (feedKey: String, guid: String) {
        let pieces = element.split(separator: SyncRecordKey.separator, maxSplits: 1, omittingEmptySubsequences: false)
        return (String(pieces[0]), pieces.count > 1 ? String(pieces[1]) : "")
    }

    // MARK: Schema: the guard

    private nonisolated static let listGuardTables: [(name: String, table: String, columns: String?)] = [
        ("lists", "episode_lists", syncListSettingColumns.joined(separator: ", ") + ", unsubscribed_shows"),
        ("list_members", "episode_list_members", nil),
        ("list_shows", "episode_list_shows", nil),
        ("list_sources", "episode_list_sources", nil)
    ]

    /// Guards of tables that are no longer written (their rows were made episodes' own).
    private nonisolated static let retiredListGuards = ["list_saved_members", "saved_episodes"]

    /// The write guard for the list tables (debug builds): an insert or update outside a
    /// projection aborts, and so does deleting a list's row. A member's, show's or source's row
    /// going by cascade (an episode, show or list deleted) is not guarded.
    nonisolated static func dropSyncListGuard(on db: OpaquePointer) throws {
        for name in listGuardTables.map(\.name) + retiredListGuards {
            for event in ["insert", "update", "delete"] {
                try execute(sql: "DROP TRIGGER IF EXISTS \(PodcastDatabase.syncGuardPrefix)\(name)_\(event);", on: db)
            }
        }
    }

    nonisolated static func installSyncListGuard(on db: OpaquePointer) throws {
        let projecting = "COALESCE((SELECT value FROM \(PodcastDatabase.syncStateTable) WHERE key = 'projecting'), 0) = 1"
        for name in retiredListGuards {
            for event in ["insert", "update", "delete"] {
                try execute(sql: "DROP TRIGGER IF EXISTS \(PodcastDatabase.syncGuardPrefix)\(name)_\(event);", on: db)
            }
        }
        for (name, table, columns) in listGuardTables {
            for event in ["insert", "update", "delete"] {
                try execute(sql: "DROP TRIGGER IF EXISTS \(PodcastDatabase.syncGuardPrefix)\(name)_\(event);", on: db)
            }
            #if DEBUG
            let abort = "BEGIN SELECT RAISE(ABORT, 'sync: \(table) written outside a projection'); END;"
            try execute(sql: "CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)\(name)_insert BEFORE INSERT ON \(table) WHEN NOT \(projecting) \(abort)", on: db)
            let update = columns.map { "UPDATE OF \($0)" } ?? "UPDATE"
            try execute(sql: "CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)\(name)_update BEFORE \(update) ON \(table) WHEN NOT \(projecting) \(abort)", on: db)
            if table == "episode_lists" {
                try execute(sql: "CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)\(name)_delete BEFORE DELETE ON \(table) WHEN NOT \(projecting) \(abort)", on: db)
            }
            #endif
        }
    }

    // MARK: Reading the tables

    private func columnValue(_ statement: OpaquePointer?, _ column: Int32) -> SyncValue {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_NULL: return .null
        case SQLITE_INTEGER: return .int(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT: return .number(sqlite3_column_double(statement, column))
        default: return .string(string(from: statement, column: column))
        }
    }

    private func bindValue(_ value: SyncValue) -> SyncBind {
        switch value {
        case .null: return .text(nil)
        case .bool(let b): return .int(b ? 1 : 0)
        case .int(let i): return .int(i)
        case .double(let d): return .double(d)
        case .string(let s): return .text(s)
        default: return .text(value.canonical)
        }
    }

    private func inList(_ ids: Set<Int64>?, _ column: String) -> String {
        guard let ids else { return "" }
        return " AND \(column) IN (\(ids.isEmpty ? "NULL" : ids.map(String.init).joined(separator: ",")))"
    }

    /// The lists as their tables show them, by sync id (with their row ids); only `ids` where
    /// given.
    func syncListTableShapes(ids: Set<Int64>? = nil) throws -> [String: (id: Int64, shape: SyncListShape)] {
        try PodcastDatabase.fillMissingFeedKeys(on: db)
        let columns = Self.syncListSettingColumns
        var out: [String: (id: Int64, shape: SyncListShape)] = [:]
        var syncIDs: [Int64: String] = [:]
        for (id, syncID, shape) in try syncRows("""
        SELECT id, sync_id, unsubscribed_shows, \(columns.joined(separator: ", ")) FROM episode_lists
        WHERE entity_type = 'episodes' AND sync_id IS NOT NULL\(inList(ids, "id"));
        """, [], row: { statement -> (Int64, String, SyncListShape) in
            var shape = SyncListShape()
            for (index, column) in columns.enumerated() { shape.settings[column] = columnValue(statement, Int32(index + 3)) }
            shape.unfollowedShows = UnfollowedChoice.keys(storage: optionalString(from: statement, column: 2))
            return (sqlite3_column_int64(statement, 0), string(from: statement, column: 1), shape)
        }) {
            out[syncID] = (id, shape)
            syncIDs[id] = syncID
        }
        guard !out.isEmpty else { return out }
        var ordered: [Int64: [(position: Int64, kind: Int, tie: Int64, element: String)]] = [:]
        for (list, feed, guid, disposition, position, episode) in try syncRows("""
        SELECT m.list_id, s.feed_key, e.guid, m.disposition, m.position, m.episode_id
        FROM episode_list_members m JOIN episodes e ON e.id = m.episode_id JOIN shows s ON s.id = e.show_id
        WHERE s.feed_key IS NOT NULL\(inList(ids, "m.list_id"));
        """, [], row: { (sqlite3_column_int64($0, 0), string(from: $0, column: 1), string(from: $0, column: 2),
                         string(from: $0, column: 3), sqlite3_column_int64($0, 4), sqlite3_column_int64($0, 5)) }) {
            guard let syncID = syncIDs[list] else { continue }
            let element = Self.syncListElement(feedKey: feed, guid: guid)
            let value = disposition == "excluded" ? "out" : disposition == "shown" ? "shown" : "in"
            out[syncID]!.shape.members[element] = value
            if value != "out" { ordered[list, default: []].append((position, 0, episode, element)) }
        }
        for (list, rows) in ordered {
            guard let syncID = syncIDs[list] else { continue }
            out[syncID]!.shape.order = rows.sorted {
                ($0.position, $0.kind, $0.tie, $0.element) < ($1.position, $1.kind, $1.tie, $1.element)
            }.map(\.element)
        }
        for (list, feed) in try syncRows("""
        SELECT ls.list_id, s.feed_key FROM episode_list_shows ls JOIN shows s ON s.id = ls.show_id
        WHERE s.feed_key IS NOT NULL\(inList(ids, "ls.list_id"));
        """, [], row: { (sqlite3_column_int64($0, 0), string(from: $0, column: 1)) }) {
            if let syncID = syncIDs[list] { out[syncID]!.shape.shows.insert(feed) }
        }
        for (list, child) in try syncRows("""
        SELECT src.parent_list_id, child.sync_id FROM episode_list_sources src
        JOIN episode_lists child ON child.id = src.child_list_id
        WHERE child.sync_id IS NOT NULL\(inList(ids, "src.parent_list_id"));
        """, [], row: { (sqlite3_column_int64($0, 0), string(from: $0, column: 1)) }) {
            if let syncID = syncIDs[list] { out[syncID]!.shape.sources.insert(child) }
        }
        return out
    }

    /// An episode's `snap`, from its row.
    func librarySyncSnapshot(element: String) throws -> SyncValue? {
        let parts = Self.syncListElementParts(element)
        return try syncRows("""
        SELECT sh.feed_url, e.title, e.audio_url, e.published_at, e.feed_duration, e.artwork_url, sh.title, sh.artwork_url
        FROM episodes e JOIN shows sh ON sh.id = e.show_id WHERE sh.feed_key = ? AND e.guid = ? LIMIT 1;
        """, [.text(parts.feedKey), .text(parts.guid)], row: { statement -> SyncValue in
            var object: [String: SyncValue] = [:]
            for (index, name) in ["feed", "title", "audio", "date", "duration", "art", "show", "showArt"].enumerated() {
                let value = columnValue(statement, Int32(index))
                if value != .null { object[name] = value }
            }
            return .object(object)
        }).first.map { (try? SyncValue.parse($0.canonical)) ?? $0 }
    }

    // MARK: Reading the fields

    /// This library's order keys (base 62, six device digits, unless a test set others).
    func syncOrderKeys() throws -> SyncOrderKey {
        let rows = try syncRows("SELECT key, value FROM \(PodcastDatabase.syncStateTable) WHERE key IN ('keyBase', 'keyDeviceWidth');") {
            (string(from: $0, column: 0), Int(sqlite3_column_int64($0, 1)))
        }
        let settings = Dictionary(rows, uniquingKeysWith: { a, _ in a })
        return SyncOrderKey(base: settings["keyBase"] ?? 62, deviceWidth: settings["keyDeviceWidth"] ?? 6)
    }

    /// For tests: order keys in `base` with `deviceWidth` device digits (10 and 1 are the model's).
    func setSyncOrderKeysForTesting(base: Int, deviceWidth: Int) throws {
        try syncRun("INSERT OR REPLACE INTO \(PodcastDatabase.syncStateTable) (key, value) VALUES ('keyBase', ?), ('keyDeviceWidth', ?);",
                    [.int(Int64(base)), .int(Int64(deviceWidth))])
    }

    /// The members of a list's fields that are in, by key (ties by element), with their keys.
    func syncListFieldOrder(_ fields: [String: SyncField], keys: SyncOrderKey) -> [(element: String, key: [Int])] {
        var out: [(String, [Int])] = []
        for (name, field) in fields where name.hasPrefix(SyncListField.member) {
            guard let value = field.value.stringValue, value == "in" || value == "shown" else { continue }
            let element = String(name.dropFirst(SyncListField.member.count))
            out.append((element, keys.digits(fields[SyncListField.order + element]?.value.stringValue ?? "")))
        }
        return out.sorted {
            let c = SyncOrderKey.compare($0.1, $1.1)
            return c != 0 ? c < 0 : $0.0 < $1.0
        }.map { (element: $0.0, key: $0.1) }
    }

    /// Every list record's fields, by sync id.
    func allSyncListFields() throws -> [String: [String: SyncField]] {
        var out: [String: [String: SyncField]] = [:]
        for (record, fields) in try allSyncFields(kind: "list") where record.kind == "list" && record.parts.count == 1 {
            out[record.parts[0]] = fields
        }
        return out
    }

    /// The loop rule, as a read: every source edge that is on between live lists, newest stamp
    /// first (ties: the drawing list's id, then the drawn one's), each kept unless it closes a
    /// loop with those already kept. Returns the kept edges as (from, to).
    func effectiveSyncListSources() throws -> Set<[String]> {
        try effectiveSyncListSources(try allSyncListFields())
    }

    func effectiveSyncListSources(_ lists: [String: [String: SyncField]]) throws -> Set<[String]> {
        let live = Set(lists.filter { $0.value[SyncListField.live]?.value.boolValue == true }.keys)
        var edges: [(from: String, to: String, stamp: SyncStamp)] = []
        for (from, fields) in lists where live.contains(from) {
            for (name, field) in fields where name.hasPrefix(SyncListField.source) && field.value.boolValue == true {
                let to = String(name.dropFirst(SyncListField.source.count))
                if live.contains(to) { edges.append((from, to, field.stamp)) }
            }
        }
        edges.sort { a, b in
            if a.stamp != b.stamp { return b.stamp < a.stamp }
            return a.from != b.from ? a.from < b.from : a.to < b.to
        }
        var kept: [String: Set<String>] = [:]
        func reaches(_ from: String, _ to: String) -> Bool {
            var seen: Set<String> = [from]
            var stack = [from]
            while let n = stack.popLast() {
                if n == to { return true }
                for next in kept[n] ?? [] where seen.insert(next).inserted { stack.append(next) }
            }
            return false
        }
        var out = Set<[String]>()
        for edge in edges where !reaches(edge.to, edge.from) {
            kept[edge.from, default: []].insert(edge.to)
            out.insert([edge.from, edge.to])
        }
        return out
    }

    // MARK: Writing here

    /// Takes the stored order keys and member values, settings and sets as they stand now, and
    /// writes the change from `before` to `after` (the tables round one write site) as one
    /// operation on the list's record: the fields that differ, and `live` on; a list gone from
    /// the tables is `live` off alone. An element the tables lost because its show or list went
    /// (not a reader's removal) is left as the fields have it.
    private func writeSyncListChange(syncID: String, before: SyncListShape?, after: SyncListShape?,
                                     keys: SyncOrderKey) throws {
        let record = SyncRecordKey.list(syncID: syncID)
        let fields = try syncFields(of: record)
        func ref(_ name: String) -> SyncFieldRef { SyncFieldRef(record, name) }
        guard let after else {
            if before != nil, fields[SyncListField.live]?.value.boolValue == true {
                try writeSyncFields([(ref(SyncListField.live), .value(.bool(false)))])
            }
            return
        }
        let before = before ?? SyncListShape()
        var writes: [String: SyncValue] = [:]
        func set(_ name: String, _ value: SyncValue) {
            if fields[name]?.value != value { writes[name] = value }
        }
        for column in Self.syncListSettingColumns {
            let value = after.settings[column] ?? .null
            if fields[column] == nil || before.settings[column] != value { set(column, value) }
        }
        // Members.
        var removed = Set<String>()
        for element in Set(before.members.keys).union(after.members.keys) {
            let was = before.members[element], now = after.members[element]
            guard was != now else { continue }
            if let now {
                set(SyncListField.member + element, .string(now))
            } else if try syncLibraryEpisodeID(element: element) != nil,
                      try was != "out" || syncShowRowExists(feedKey: Self.syncListElementParts(element).feedKey) {
                // Not an episode taken out whose show was then unfollowed: the tables don't
                // show that while the show is gone, and the field keeps it for its return.
                set(SyncListField.member + element, .string("none"))
                removed.insert(element)
            }
        }
        // Order: the members in after the tables' order, with those the tables can't show kept
        // where they stand among them.
        let full = syncListFieldOrder(fields, keys: keys)
        var target = after.order
        var placed = Set(target)
        var previous: String?
        for (element, _) in full {
            if after.members[element] == nil, !removed.contains(element), !placed.contains(element) {
                let index = previous.flatMap { target.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
                target.insert(element, at: index)
                placed.insert(element)
            }
            if placed.contains(element) { previous = element }
        }
        var current: [String: [Int]] = [:]
        for (element, key) in full where !syncListMovedElements.contains(element) { current[element] = key }
        for (element, key) in keys.rekey(target, current: current, device: try syncDeviceID()) {
            let isIn = { (value: String?) in value == "in" || value == "shown" }
            if isIn(after.members[element]), !isIn(before.members[element]) {
                // An add writes its key whatever it was (the model's add: `in` and a new key),
                // so it is placed where it was added over a move of the old one elsewhere.
                writes[SyncListField.order + element] = .string(keys.text(key))
            } else {
                set(SyncListField.order + element, .string(keys.text(key)))
            }
        }
        // Shows, unfollowed shows, sources.
        for feed in after.shows.subtracting(before.shows) { set(SyncListField.show + feed, .bool(true)) }
        for feed in before.shows.subtracting(after.shows) where try syncShowRowExists(feedKey: feed) {
            set(SyncListField.show + feed, .bool(false))
        }
        if after.settings["has_show_scope"]?.intValue == 0 {
            // A list set to every show has none to give back.
            for (name, field) in fields where name.hasPrefix(SyncListField.show) && field.value.boolValue == true {
                set(name, .bool(false))
            }
        } else if after.shows != (try before.shows.filter { try syncShowRowExists(feedKey: $0) || after.shows.contains($0) }) {
            // A show that left the tables because it was unfollowed is no edit of the choice
            // (the fields keep it for when it is followed again), so it stamps nothing.
            // The chosen shows are one choice: an edit to them stamps the limit and every show
            // it holds, changed or not, so it stands whole over an edit made earlier elsewhere
            // (a list set to every show there would otherwise still win, the limit unstamped).
            writes["has_show_scope"] = after.settings["has_show_scope"] ?? .null
            for feed in after.shows { writes[SyncListField.show + feed] = .bool(true) }
        }
        for feed in after.unfollowedShows.subtracting(before.unfollowedShows) { set(SyncListField.unfollowedShow + feed, .bool(true)) }
        for feed in before.unfollowedShows.subtracting(after.unfollowedShows) { set(SyncListField.unfollowedShow + feed, .bool(false)) }
        for list in after.sources.subtracting(before.sources) { set(SyncListField.source + list, .bool(true)) }
        for list in before.sources.subtracting(after.sources) where try syncListID(syncID: list) != nil {
            set(SyncListField.source + list, .bool(false))
        }
        guard !writes.isEmpty || fields[SyncListField.live]?.value.boolValue != true else { return }
        writes[SyncListField.live] = .bool(true)
        try writeSyncFields(writes.sorted { $0.key < $1.key }.map { (ref($0.key), .value($0.value)) })
    }

    func syncLibraryEpisodeID(element: String) throws -> Int64? {
        let parts = Self.syncListElementParts(element)
        return try syncRows("""
        SELECT e.id FROM episodes e JOIN shows s ON s.id = e.show_id WHERE s.feed_key = ? AND e.guid = ?;
        """, [.text(parts.feedKey), .text(parts.guid)]) { sqlite3_column_int64($0, 0) }.first
    }

    /// The sync element a library episode is a member as; nil where its show has no feed key.
    func syncListElement(episodeID: Int64) throws -> String? {
        try syncRows("""
        SELECT s.feed_key, e.guid FROM episodes e JOIN shows s ON s.id = e.show_id WHERE e.id = ? AND s.feed_key IS NOT NULL;
        """, [.int(episodeID)]) {
            Self.syncListElement(feedKey: String(cString: sqlite3_column_text($0, 0)), guid: String(cString: sqlite3_column_text($0, 1)))
        }.first
    }

    private func syncShowRowExists(feedKey: String) throws -> Bool {
        try !syncRows("SELECT 1 FROM shows WHERE feed_key = ? AND is_subscribed = 1 LIMIT 1;", [.text(feedKey)]) { _ in true }.isEmpty
    }

    private func syncShowRowID(feedKey: String) throws -> Int64? {
        try syncRows("SELECT id FROM shows WHERE feed_key = ? AND is_subscribed = 1 ORDER BY id LIMIT 1;", [.text(feedKey)]) {
            sqlite3_column_int64($0, 0)
        }.first
    }

    /// Runs a list write site: the tables it changes become operations on the fields, which
    /// are then projected back (`SyncListShape`'s notes). `lists`: the rows it may touch (and
    /// any it makes); nil for any. `writingSnapshots`: off, no episode's `snap` is written, as
    /// when following another device's unfollow: its own copies come with the records, and
    /// what is drawn here from the local feed rows isn't the same on every device. Nested calls
    /// run inside the outermost one.
    func withSyncListWrites<T>(lists: Set<Int64>? = nil, writingSnapshots: Bool = true, _ body: () throws -> T) throws -> T {
        if syncListWriteDepth > 0 { return try body() }
        return try withSyncProjecting {
            try seedSyncListFieldsIfNeeded()
            let maxID = try syncRows("SELECT COALESCE(MAX(id), 0) FROM episode_lists;") { sqlite3_column_int64($0, 0) }.first ?? 0
            let before = try syncListTableShapes(ids: lists)
            syncListWriteDepth += 1
            let result: T
            defer { syncListMovedElements = [] }
            do {
                defer { syncListWriteDepth -= 1 }
                result = try body()
            }
            var touched = lists
            if lists != nil {
                let made = try syncRows("SELECT id FROM episode_lists WHERE id > ?;", [.int(maxID)]) { sqlite3_column_int64($0, 0) }
                touched?.formUnion(made)
            }
            let after = try syncListTableShapes(ids: touched)
            let keys = try syncOrderKeys()
            // What an episode is drawn from, before the members that name it, in one write: as
            // its row has it the first time a list holds it by hand, so a device that doesn't
            // have the show (unfollowed before the add reached it) can still draw it (the
            // real-path conformance found such a member missing there for good).
            var snaps: [SyncFieldRef: SyncValue] = [:]
            for (syncID, row) in after where writingSnapshots {
                for (element, value) in row.shape.members where value != "out" {
                    let was = before[syncID]?.shape.members[element]
                    guard was == nil || was == "out" else { continue }
                    let parts = Self.syncListElementParts(element)
                    let ref = SyncFieldRef(.episode(feedKey: parts.feedKey, guid: parts.guid), SyncListField.snapshot)
                    guard snaps[ref] == nil, try syncField(ref.record, ref.field) == nil,
                          let snap = try librarySyncSnapshot(element: element) else { continue }
                    snaps[ref] = snap
                }
            }
            if !snaps.isEmpty {
                try writeSyncFields(snaps.sorted { $0.key.record.storageKey + $0.key.field < $1.key.record.storageKey + $1.key.field }
                    .map { ($0.key, .value($0.value)) })
                // An audition's place or save that came before its snapshot is drawn now
                // (seed 201 of the package's random test: a saved mark taken from another device
                // of a show not here, and the episode held here after, showed nowhere here).
                try projectSyncRecords(snaps.keys.map(\.record))
            }
            var changed = Set<String>()
            for syncID in Set(before.keys).union(after.keys).sorted() where before[syncID]?.shape != after[syncID]?.shape {
                try writeSyncListChange(syncID: syncID, before: before[syncID]?.shape, after: after[syncID]?.shape, keys: keys)
                changed.insert(syncID)
            }
            // A snapshot written here can make a member of another list drawable at last (its
            // show not here, its `snap` not come till now): every list is projected then.
            if lists == nil || !snaps.isEmpty {
                try projectSyncLists(nil)
            } else {
                try projectSyncLists(changed)
            }
            return result
        }
    }

    /// Restore Removed Episodes: every member of the list's fields taken out is no longer, the
    /// ones of shows not here included (they stay restored if the show comes back).
    func forgetSyncListRemovals(listID: Int64) throws {
        guard let syncID = try syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(listID)], row: {
            optionalString(from: $0, column: 0)
        }).first ?? nil else { return }
        let record = SyncRecordKey.list(syncID: syncID)
        let outs = try syncFields(of: record).filter { $0.key.hasPrefix(SyncListField.member) && $0.value.value.stringValue == "out" }
        guard !outs.isEmpty else { return }
        try writeSyncFields([(SyncFieldRef(record, SyncListField.live), .value(.bool(true)))]
            + outs.keys.sorted().map { (SyncFieldRef(record, $0), .value(.string("none"))) })
    }

    // MARK: Seeding

    /// For tests of an upgrade: the lists read as never seeded (their fields and the mark
    /// gone), as a library older than its sync is.
    func forgetSyncListSeedForTesting() throws {
        try syncRun("DELETE FROM sync_fields WHERE record = 'list' OR record LIKE 'list' || char(31) || '%';")
        try syncRun("DELETE FROM \(PodcastDatabase.syncStateTable) WHERE key = 'seededLists';")
        syncListsSeeded = false
    }

    /// A library whose lists aren't fields yet (a new one, or one older than its sync) takes
    /// them: once, each list's tables are written as its fields at stamp (1, 0), to be sent,
    /// and the starting lists a new library made and never touched (`updated_at` 0) at (0, 0),
    /// as every device seeds them, and not sent.
    func seedSyncListFieldsIfNeeded() throws {
        if syncListsSeeded { return }
        if try !syncRows("SELECT 1 FROM \(PodcastDatabase.syncStateTable) WHERE key = 'seededLists';", row: { _ in true }).isEmpty {
            // Kept only once committed: set inside a transaction that rolls back, the seeding was skipped for good.
            syncListsSeeded = sqlite3_get_autocommit(db) != 0
            return
        }
        let keys = try syncOrderKeys()
        let untouched = Set(try syncRows("SELECT sync_id FROM episode_lists WHERE updated_at = 0 AND sync_id LIKE 'system:%';") {
            string(from: $0, column: 0)
        })
        func put(_ record: SyncRecordKey, _ name: String, _ value: SyncValue, hlc: Int64) throws {
            // What a library had before is still to be sent (`sent` 0); an untouched starting
            // list, seeded alike everywhere at 0, is not (`sent` 1).
            try syncRun("INSERT OR IGNORE INTO sync_fields (record, field, value, hlc, device, sent) VALUES (?, ?, ?, ?, 0, ?);",
                        [.text(record.storageKey), .text(name), .text(value.canonical), .int(hlc), .int(hlc == 0 ? 1 : 0)])
        }
        for (syncID, row) in try syncListTableShapes() {
            let record = SyncRecordKey.list(syncID: syncID)
            let hlc: Int64 = untouched.contains(syncID) ? 0 : 1
            let shape = row.shape
            try put(record, SyncListField.live, .bool(true), hlc: hlc)
            for (column, value) in shape.settings { try put(record, column, value, hlc: hlc) }
            for (element, value) in shape.members { try put(record, SyncListField.member + element, .string(value), hlc: hlc) }
            var key: [Int]?
            for element in shape.order {
                key = keys.between(key, nil, device: 0)
                try put(record, SyncListField.order + element, .string(keys.text(key!)), hlc: hlc)
            }
            for feed in shape.shows { try put(record, SyncListField.show + feed, .bool(true), hlc: hlc) }
            for feed in shape.unfollowedShows { try put(record, SyncListField.unfollowedShow + feed, .bool(true), hlc: hlc) }
            for list in shape.sources { try put(record, SyncListField.source + list, .bool(true), hlc: hlc) }
        }
        try syncRun("INSERT OR REPLACE INTO \(PodcastDatabase.syncStateTable) (key, value) VALUES ('seededLists', 1);")
        // Kept only once committed: set inside a transaction that rolls back, the seeding was skipped for good.
        syncListsSeeded = sqlite3_get_autocommit(db) != 0
    }

    // MARK: Projecting

    /// What the list's fields project to, and the library rows of its members; nil for a list
    /// that isn't live. `effective`: the loop rule's edges, read once for many lists.
    /// `making`: a member that is in whose episode has no row gets one from its `snap`;
    /// otherwise one that could be and isn't yet is still a member (the check then sees a
    /// projection that hasn't run).
    func projectedSyncListShape(syncID: String, fields: [String: SyncField], effective: Set<[String]>,
                                keys: SyncOrderKey, making: Bool = false) throws -> (shape: SyncListShape, libraryIDs: [String: Int64])? {
        guard fields[SyncListField.live]?.value.boolValue == true else { return nil }
        var shape = SyncListShape()
        var libraryIDs: [String: Int64] = [:]
        for column in Self.syncListSettingColumns {
            if let field = fields[column] { shape.settings[column] = field.value }
        }
        let inOrder = syncListFieldOrder(fields, keys: keys).map(\.element)
        for (name, field) in fields where name.hasPrefix(SyncListField.member) {
            let element = String(name.dropFirst(SyncListField.member.count))
            guard let value = field.value.stringValue, value != "none" else { continue }
            if let id = try episodeRowID(element: element, makingFromSnapshot: making && value != "out") {
                // An episode of a show that isn't followed is in a list only by hand: one
                // taken out has no row to say so until its show is followed again.
                if value == "out", try !syncShowRowExists(feedKey: Self.syncListElementParts(element).feedKey) { continue }
                shape.members[element] = value
                libraryIDs[element] = id
            } else if value != "out", try canMakeRow(element: element) {
                shape.members[element] = value
            }
        }
        shape.order = inOrder.filter { shape.members[$0] != nil }
        for (name, field) in fields where field.value.boolValue == true {
            if name.hasPrefix(SyncListField.show) {
                let feed = String(name.dropFirst(SyncListField.show.count))
                if try syncShowRowExists(feedKey: feed) { shape.shows.insert(feed) }
            } else if name.hasPrefix(SyncListField.unfollowedShow) {
                shape.unfollowedShows.insert(String(name.dropFirst(SyncListField.unfollowedShow.count)))
            }
        }
        for edge in effective where edge[0] == syncID {
            if try syncListID(syncID: edge[1]) != nil { shape.sources.insert(edge[1]) }
        }
        return (shape, libraryIDs)
    }

    /// Writes what the fields of the lists named (nil: every list) project to into the list
    /// tables, and the edges in effect of every list.
    func projectSyncLists(_ syncIDs: Set<String>?) throws {
        try withSyncProjecting {
            try seedSyncListFieldsIfNeeded()
            let keys = try syncOrderKeys()
            let all = try allSyncListFields()
            let effective = try effectiveSyncListSources(all)
            let names = try syncIDs ?? Set(all.keys).union(syncRows("SELECT sync_id FROM episode_lists WHERE sync_id IS NOT NULL;") {
                string(from: $0, column: 0)
            })
            // Rows first (a source names a list's row), then what hangs on them.
            var projected: [String: (shape: SyncListShape, libraryIDs: [String: Int64])] = [:]
            for syncID in names.sorted() {
                // A `live` that can't be read is no word on the list: it is left as it is, not deleted.
                if let live = all[syncID]?[SyncListField.live], live.value.boolValue == nil { continue }
                let target = try projectedSyncListShape(syncID: syncID, fields: all[syncID] ?? [:], effective: effective,
                                                        keys: keys, making: true)
                try projectSyncListRow(syncID: syncID, target: target?.shape, fields: all[syncID] ?? [:])
                if let target { projected[syncID] = target }
            }
            for (syncID, target) in projected.sorted(by: { $0.key < $1.key }) {
                try projectSyncListContents(syncID: syncID, target: target.shape, libraryIDs: target.libraryIDs)
            }
            // Every list's edges in effect: the loop rule reads every list.
            let rows = Dictionary(try syncRows("SELECT sync_id, id FROM episode_lists WHERE sync_id IS NOT NULL;") {
                (string(from: $0, column: 0), sqlite3_column_int64($0, 1))
            }, uniquingKeysWith: { a, _ in a })
            let wanted = Set(effective.compactMap { edge -> [Int64]? in
                guard let from = rows[edge[0]], let to = rows[edge[1]] else { return nil }
                return [from, to]
            })
            let held = Set(try syncRows("SELECT parent_list_id, child_list_id FROM episode_list_sources;") {
                [sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1)]
            })
            for edge in held.subtracting(wanted) {
                try syncRun("DELETE FROM episode_list_sources WHERE parent_list_id = ? AND child_list_id = ?;", [.int(edge[0]), .int(edge[1])])
            }
            for edge in wanted.subtracting(held) {
                try syncRun("INSERT OR IGNORE INTO episode_list_sources (parent_list_id, child_list_id) VALUES (?, ?);", [.int(edge[0]), .int(edge[1])])
            }
        }
    }

    /// Notes a list's row id as it goes, by its sync id, to be given back if the list comes
    /// back (`retired_row_ids`). Row ids are never handed out twice, so no other list takes it.
    func retireListRowID(_ rowID: Int64) throws {
        let lists = try syncRows("SELECT sync_id, id FROM episode_lists WHERE id = ? AND sync_id IS NOT NULL;", [.int(rowID)]) {
            (key: Self.retiredKey(string(from: $0, column: 0)), id: sqlite3_column_int64($0, 1))
        }
        try retireRowIDs(kind: "list", lists)
    }

    private func projectSyncListRow(syncID: String, target: SyncListShape?, fields: [String: SyncField]) throws {
        let rowID = try syncListID(syncID: syncID)
        guard let target else {
            if let rowID {
                try retireListRowID(rowID)
                try syncRun("DELETE FROM episode_lists WHERE id = ?;", [.int(rowID)])
            }
            return
        }
        let id: Int64
        if let rowID {
            id = rowID
        } else {
            let newest = fields.values.map(\.stamp.hlc).max() ?? 0
            let now = Date().timeIntervalSince1970
            // Under the row id it had before it was deleted here, where that is free, so what
            // this device keeps by row id (a list's pinned finds) finds it again.
            try syncRun("""
            INSERT INTO episode_lists (id, title, entity_type, sort_option, filter_option, display_order, created_at, updated_at, sync_id)
            VALUES ((SELECT r.id FROM retired_row_ids r WHERE r.kind = 'list' AND r.key = ?
                        AND NOT EXISTS (SELECT 1 FROM episode_lists x WHERE x.id = r.id)),
                    '', 'episodes', ?, ?, COALESCE((SELECT MAX(display_order) + 1 FROM episode_lists), 0), ?, ?, ?);
            """, [.text(Self.retiredKey(syncID)), .text(EpisodeSortOption.newestFirst.rawValue), .text(EpisodeFilterOption.all.rawValue),
                  .double(now), .double(Double(newest) / 1_000_000), .text(syncID)])
            id = sqlite3_last_insert_rowid(db)
            try syncRun("DELETE FROM retired_row_ids WHERE kind = 'list' AND key = ?;", [.text(Self.retiredKey(syncID))])
        }
        let current = try syncListTableShapes(ids: [id])[syncID]?.shape ?? SyncListShape()
        for (column, value) in target.settings where current.settings[column] != value {
            try syncRun("UPDATE episode_lists SET \(column) = ? WHERE id = ?;", [bindValue(value), .int(id)])
        }
        if current.unfollowedShows != target.unfollowedShows {
            try syncRun("UPDATE episode_lists SET unsubscribed_shows = ? WHERE id = ?;",
                        [.text(UnfollowedChoice.storage(target.unfollowedShows)), .int(id)])
        }
    }

    private func projectSyncListContents(syncID: String, target: SyncListShape, libraryIDs: [String: Int64]) throws {
        guard let id = try syncListID(syncID: syncID) else { return }
        let current = try syncListTableShapes(ids: [id])[syncID]?.shape ?? SyncListShape()
        var position: [String: Int64] = [:]
        for (index, element) in target.order.enumerated() { position[element] = Int64(index) }
        let currentPosition = Dictionary(try syncRows("""
        SELECT s.feed_key, e.guid, m.position FROM episode_list_members m JOIN episodes e ON e.id = m.episode_id
        JOIN shows s ON s.id = e.show_id WHERE m.list_id = ?1;
        """, [.int(id)]) { (Self.syncListElement(feedKey: string(from: $0, column: 0), guid: string(from: $0, column: 1)),
                            sqlite3_column_int64($0, 2)) }, uniquingKeysWith: { a, _ in a })
        for element in Set(current.members.keys).union(target.members.keys) {
            let parts = Self.syncListElementParts(element)
            let want = target.members[element], have = current.members[element]
            let wantPosition = position[element] ?? 0
            if want == have, (want == "out" || currentPosition[element] == wantPosition) { continue }
            if have != nil {
                try syncRun("""
                DELETE FROM episode_list_members WHERE list_id = ? AND episode_id IN (
                    SELECT e.id FROM episodes e JOIN shows s ON s.id = e.show_id WHERE s.feed_key = ? AND e.guid = ?);
                """, [.int(id), .text(parts.feedKey), .text(parts.guid)])
            }
            guard let want, let episodeID = libraryIDs[element] else { continue }
            let disposition = want == "out" ? "excluded" : want == "shown" ? "shown" : "included"
            try syncRun("""
            INSERT OR REPLACE INTO episode_list_members (list_id, episode_id, disposition, position) VALUES (?, ?, ?, ?);
            """, [.int(id), .int(episodeID), .text(disposition), .int(want == "out" ? 0 : wantPosition)])
        }
        for feed in current.shows.subtracting(target.shows) {
            try syncRun("DELETE FROM episode_list_shows WHERE list_id = ? AND show_id IN (SELECT id FROM shows WHERE feed_key = ?);",
                        [.int(id), .text(feed)])
        }
        for feed in target.shows.subtracting(current.shows) {
            if let show = try syncShowRowID(feedKey: feed) {
                try syncRun("INSERT OR IGNORE INTO episode_list_shows (list_id, show_id) VALUES (?, ?);", [.int(id), .int(show)])
            }
        }
    }

    // MARK: The projection check

    /// Where the list tables differ from what the fields project to. Empty when they are the
    /// same. For tests, after any step.
    func syncListProjectionMismatches() throws -> [String] {
        try seedSyncListFieldsIfNeeded()
        let keys = try syncOrderKeys()
        let all = try allSyncListFields()
        let effective = try effectiveSyncListSources(all)
        let tables = try syncListTableShapes()
        var out: [String] = []
        for syncID in Set(all.keys).union(tables.keys).sorted() {
            let want = try projectedSyncListShape(syncID: syncID, fields: all[syncID] ?? [:], effective: effective, keys: keys)?.shape
            var have = tables[syncID]?.shape
            if let want, let settings = have?.settings { have?.settings = settings.filter { want.settings[$0.key] != nil } }
            if want != have {
                out.append("list \(syncID): tables \(have.map(\.description) ?? "absent"), fields \(want.map(\.description) ?? "absent")")
            }
        }
        return out
    }

    // MARK: The model's list operations

    /// The model's list operations as they are (`Docs/SyncModel.md`, "Writes"), each one
    /// stamp put past the fields it writes, then projected; nil where the model offers nothing
    /// (already so, not there, would loop). The app's own write sites go through
    /// `withSyncListWrites`, which makes the same writes from the tables' change; these are for
    /// a cross-check against the executable model, which holds both to it.
    enum SyncListEnd: Sendable { case front, back }

    func syncListIsLive(_ syncID: String) throws -> Bool {
        try syncField(.list(syncID: syncID), SyncListField.live)?.value.boolValue == true
    }

    @discardableResult
    func syncListCreate(syncID: String, title: String) throws -> SyncStamp? {
        guard try !syncListIsLive(syncID) else { return nil }
        let record = SyncRecordKey.list(syncID: syncID)
        let stamp = try writeSyncFields([(SyncFieldRef(record, SyncListField.live), .value(.bool(true))),
                                         (SyncFieldRef(record, "title"), .value(.string(title)))])
        try projectSyncLists(nil)
        return stamp
    }

    @discardableResult
    func syncListRename(syncID: String, title: String) throws -> SyncStamp? {
        let record = SyncRecordKey.list(syncID: syncID)
        guard try syncListIsLive(syncID), try syncField(record, "title")?.value != .string(title) else { return nil }
        let stamp = try writeSyncFields([(SyncFieldRef(record, SyncListField.live), .value(.bool(true))),
                                         (SyncFieldRef(record, "title"), .value(.string(title)))])
        try projectSyncLists([syncID])
        return stamp
    }

    @discardableResult
    func syncListDelete(syncID: String) throws -> SyncStamp? {
        guard try syncListIsLive(syncID) else { return nil }
        let stamp = try writeSyncFields([(SyncFieldRef(.list(syncID: syncID), SyncListField.live), .value(.bool(false)))])
        try projectSyncLists(nil)
        return stamp
    }

    /// A key at one end of the list's members that are in, but for `element`.
    private func syncListEndKey(_ order: [(element: String, key: [Int])], _ end: SyncListEnd, without element: String,
                                keys: SyncOrderKey) throws -> [Int]? {
        let others = order.filter { $0.element != element }
        switch end {
        case .front: return keys.between(nil, others.first?.key, device: try syncDeviceID())
        case .back: return keys.between(others.last?.key, nil, device: try syncDeviceID())
        }
    }

    @discardableResult
    func syncListAddMember(syncID: String, feedKey: String, guid: String, at end: SyncListEnd) throws -> SyncStamp? {
        let record = SyncRecordKey.list(syncID: syncID)
        let element = Self.syncListElement(feedKey: feedKey, guid: guid)
        let fields = try syncFields(of: record)
        let keys = try syncOrderKeys()
        let order = syncListFieldOrder(fields, keys: keys)
        guard fields[SyncListField.live]?.value.boolValue == true, !order.contains(where: { $0.element == element }),
              let key = try syncListEndKey(order, end, without: element, keys: keys) else { return nil }
        let stamp = try writeSyncFields([(SyncFieldRef(record, SyncListField.live), .value(.bool(true))),
                                         (SyncFieldRef(record, SyncListField.member + element), .value(.string("in"))),
                                         (SyncFieldRef(record, SyncListField.order + element), .value(.string(keys.text(key))))])
        try projectSyncLists([syncID])
        return stamp
    }

    @discardableResult
    func syncListRemoveMember(syncID: String, feedKey: String, guid: String) throws -> SyncStamp? {
        let record = SyncRecordKey.list(syncID: syncID)
        let element = Self.syncListElement(feedKey: feedKey, guid: guid)
        let fields = try syncFields(of: record)
        guard fields[SyncListField.live]?.value.boolValue == true,
              syncListFieldOrder(fields, keys: try syncOrderKeys()).contains(where: { $0.element == element }) else { return nil }
        let stamp = try writeSyncFields([(SyncFieldRef(record, SyncListField.live), .value(.bool(true))),
                                         (SyncFieldRef(record, SyncListField.member + element), .value(.string("out")))])
        try projectSyncLists([syncID])
        return stamp
    }

    /// A move writes the key only: it doesn't say the member is in, so a removal made at the
    /// same time elsewhere stands.
    @discardableResult
    func syncListMoveMember(syncID: String, feedKey: String, guid: String, to end: SyncListEnd) throws -> SyncStamp? {
        let record = SyncRecordKey.list(syncID: syncID)
        let element = Self.syncListElement(feedKey: feedKey, guid: guid)
        let fields = try syncFields(of: record)
        let keys = try syncOrderKeys()
        let order = syncListFieldOrder(fields, keys: keys)
        guard fields[SyncListField.live]?.value.boolValue == true, order.count >= 2,
              order.contains(where: { $0.element == element }),
              (end == .front ? order.first : order.last)?.element != element,
              let key = try syncListEndKey(order, end, without: element, keys: keys) else { return nil }
        let stamp = try writeSyncFields([(SyncFieldRef(record, SyncListField.live), .value(.bool(true))),
                                         (SyncFieldRef(record, SyncListField.order + element), .value(.string(keys.text(key))))])
        try projectSyncLists([syncID])
        return stamp
    }

    /// `syncID` draws from `source`, or stops. The app offers no source that would loop with
    /// the edges in effect; a loop comes only from two devices at once, and the loop rule reads
    /// it away.
    @discardableResult
    func syncListSetSource(syncID: String, source: String, on: Bool) throws -> SyncStamp? {
        let record = SyncRecordKey.list(syncID: syncID)
        let current = try syncField(record, SyncListField.source + source)?.value.boolValue == true
        if on {
            guard syncID != source, try syncListIsLive(syncID), try syncListIsLive(source), !current else { return nil }
            let effective = try effectiveSyncListSources()
            var seen: Set<String> = [source]
            var stack = [source]
            while let n = stack.popLast() {
                if n == syncID { return nil }
                for edge in effective where edge[0] == n && seen.insert(edge[1]).inserted { stack.append(edge[1]) }
            }
        } else {
            guard try syncListIsLive(syncID), current else { return nil }
        }
        let stamp = try writeSyncFields([(SyncFieldRef(record, SyncListField.live), .value(.bool(true))),
                                         (SyncFieldRef(record, SyncListField.source + source), .value(.bool(on)))])
        try projectSyncLists(nil)
        return stamp
    }

    // MARK: Unfollowing with held episodes

    /// The episodes of a show that a list holds by hand (in or shown) with a place or a finish:
    /// what the unfollow alert asks about. Not a saved mark, which an unfollow leaves.
    func heldEpisodesWithProgress(showID: Int64, removing: UnfollowRemoval = []) throws -> [Int64] {
        // What stays of the show once it is unfollowed, by what the reader removes.
        var stays: [String] = []
        if !removing.contains(.listEpisodes) {
            stays.append("EXISTS (SELECT 1 FROM episode_list_members m WHERE m.episode_id = e.id AND m.disposition != 'excluded')")
        }
        if !removing.contains(.saved) { stays.append("COALESCE(e.is_saved, 0) != 0") }
        if !removing.contains(.bookmarks) { stays.append("EXISTS (SELECT 1 FROM episode_bookmarks pn WHERE pn.episode_id = e.id)") }
        if !removing.contains(.downloads) {
            stays.append("""
            EXISTS (SELECT 1 FROM episode_downloads d WHERE d.episode_id = e.id
                    AND NOT EXISTS (SELECT 1 FROM auto_download_marks am WHERE am.episode_id = e.id AND am.skipped = 0))
            """)
        }
        guard !stays.isEmpty else { return [] }
        return try syncRows("""
        SELECT e.id FROM episodes e
        LEFT JOIN listen_states ls ON ls.episode_id = e.id
        WHERE e.show_id = ? AND (COALESCE(ls.is_played, 0) != 0 OR COALESCE(ls.position_seconds, 0) > 0)
          AND (\(stays.joined(separator: " OR ")))
        ORDER BY e.id;
        """, [.int(showID)]) { sqlite3_column_int64($0, 0) }
    }

    /// What is kept of a show were it unfollowed now: what an unfollow has to ask about.
    public func unfollowHoldings(showID: Int64) throws -> UnfollowHoldings {
        func count(_ sql: String) throws -> Int {
            try syncRows(sql, [.int(showID)]) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
        }
        return UnfollowHoldings(
            listEpisodes: try count("""
            SELECT COUNT(DISTINCT m.episode_id) FROM episode_list_members m JOIN episodes e ON e.id = m.episode_id
            WHERE e.show_id = ? AND m.disposition != 'excluded';
            """),
            saved: try count("SELECT COUNT(*) FROM episodes WHERE show_id = ? AND COALESCE(is_saved, 0) != 0;"),
            bookmarks: try count("SELECT COUNT(*) FROM episode_bookmarks pn JOIN episodes e ON e.id = pn.episode_id WHERE e.show_id = ?;"),
            downloads: try count("""
            SELECT COUNT(*) FROM episode_downloads d JOIN episodes e ON e.id = d.episode_id
            WHERE e.show_id = ? AND NOT EXISTS (SELECT 1 FROM auto_download_marks am WHERE am.episode_id = e.id AND am.skipped = 0);
            """),
            withProgress: try heldEpisodesWithProgress(showID: showID).count
        )
    }
}
