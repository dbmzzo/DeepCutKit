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
    /// Clear Listening History's cut.
    static let history = SyncRecordKey(kind: "history", parts: [])
    /// The synced preferences and settings, one field each.
    static let prefs = SyncRecordKey(kind: "prefs", parts: [])
    /// A device's listening on one day (`yyyy-MM-dd`, the device's own calendar).
    static func totals(device: Int64, day: String) -> SyncRecordKey {
        SyncRecordKey(kind: "totals", parts: [String(device), day])
    }
    /// A device's listening to each show, one field a show.
    public static func showTotals(device: Int64) -> SyncRecordKey {
        SyncRecordKey(kind: "showtotals", parts: [String(device)])
    }
}

/// Listening summed over the reader's devices since the history was last cleared.
public struct ListeningTotals: Equatable, Sendable {
    public struct Show: Equatable, Sendable {
        public var showID: Int64
        public var title: String
        public var feedURL: String
        public var isFollowed: Bool
        public var seconds: Int64
    }

    /// Seconds by day, `yyyy-MM-dd`: the calendar day, in the time zone of the device that
    /// recorded it as it was then, on which each listening session started. A session that
    /// runs past midnight counts whole on the day it started.
    public var days: [String: Int64]
    /// Seconds by show, most first. The totals keep a show's listening without its days, so
    /// these are since the latest clear whatever span of days is asked about.
    public var shows: [Show]
}

/// Sync (`Docs/SyncModel.md`): listening as totals, Clear Listening
/// History, and the synced preferences.
///
/// | Record | Fields |
/// |---|---|
/// | `history` | `cut`: the stamp of the latest Clear Listening History |
/// | `totals <device> <day>` | `t`: {epoch, secs}, that device's listening that day |
/// | `showtotals <device>` | `s.<feed key>`: {epoch, secs}, that device's listening to the show |
/// | `prefs` | one field per synced library preference and setting, its value (null: none) |
///
/// A total is written only by its device and counts from the clear that device had seen when
/// it wrote (`epoch`); one from an older clear starts again at the next listen. What is read is
/// the sum of the totals whose epoch is the latest clear. Sessions stay on the device that
/// recorded them: an episode's listening, the hours of the day and the history are this
/// device's. Totals are never projected into a table; the Listening screen reads them.
extension PodcastDatabase {
    enum SyncListeningField {
        static let cut = "cut"
        static let total = "t"
        static let showPrefix = "s."
    }

    // MARK: Values

    nonisolated static func syncTotalValue(epoch: SyncStamp, seconds: Int64) -> SyncValue {
        .object(["epoch": .stamp(epoch), "secs": .int(seconds)])
    }

    nonisolated static func syncTotalParts(_ value: SyncValue?) -> (epoch: SyncStamp, seconds: Int64)? {
        guard case .object(let object)? = value, let epoch = object["epoch"]?.stampValue,
              let seconds = object["secs"]?.intValue else { return nil }
        return (epoch, seconds)
    }

    /// The day a session that started at `date` counts on: the device's own calendar day.
    nonisolated static func syncListeningDay(_ date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // MARK: Reads

    /// The stamp of the latest Clear Listening History (zero if never).
    func syncHistoryCut() throws -> SyncStamp {
        try syncField(.history, SyncListeningField.cut)?.value.stampValue ?? .zero
    }

    /// Listening by day (`yyyy-MM-dd`), in seconds, summed over every device's total counted
    /// from the latest clear.
    func syncListeningDays() throws -> [String: Int64] {
        let cut = try syncHistoryCut()
        var out: [String: Int64] = [:]
        for (record, fields) in try allSyncFields(kind: "totals") where record.kind == "totals" && record.parts.count == 2 {
            guard let total = Self.syncTotalParts(fields[SyncListeningField.total]?.value), total.epoch == cut else { continue }
            out[record.parts[1], default: 0] += total.seconds
        }
        return out
    }

    /// Listening by show (feed key), in seconds, summed over devices as the days are.
    func syncShowListening() throws -> [String: Int64] {
        let cut = try syncHistoryCut()
        var out: [String: Int64] = [:]
        for (record, fields) in try allSyncFields(kind: "showtotals") where record.kind == "showtotals" {
            for (name, field) in fields where name.hasPrefix(SyncListeningField.showPrefix) {
                guard let total = Self.syncTotalParts(field.value), total.epoch == cut else { continue }
                out[String(name.dropFirst(SyncListeningField.showPrefix.count)), default: 0] += total.seconds
            }
        }
        return out
    }

    /// Listening as the totals hold it, summed over every device since the latest clear: by
    /// day (`ListeningTotals.days`) and by show, each show found by its feed among this
    /// library's rows, followed or not; one with no row here is left out.
    public func listeningTotals() throws -> ListeningTotals {
        try Self.fillMissingFeedKeys(on: db)
        var shows: [ListeningTotals.Show] = []
        for (feedKey, seconds) in try syncShowListening() {
            let found = try syncRows(
                "SELECT id, title, feed_url, is_subscribed FROM shows WHERE feed_key = ? ORDER BY is_subscribed DESC, id LIMIT 1;",
                [.text(feedKey)]
            ) { statement in
                ListeningTotals.Show(
                    showID: sqlite3_column_int64(statement, 0), title: string(from: statement, column: 1),
                    feedURL: string(from: statement, column: 2), isFollowed: sqlite3_column_int(statement, 3) != 0, seconds: seconds
                )
            }
            shows += found
        }
        shows.sort { $0.seconds != $1.seconds ? $0.seconds > $1.seconds : $0.showID < $1.showID }
        return ListeningTotals(days: try syncListeningDays(), shows: shows)
    }

    /// The listening the history holds, summed: what Clear Listening History would clear.
    func syncListeningTotal() throws -> Int64 {
        try syncListeningDays().values.reduce(0, +)
    }

    // MARK: Operations

    /// The writes of listening `seconds` to an episode of `feedKey` on `day`: this device's
    /// total for the day and for the show, each counted from the clear it has seen. For
    /// `syncRecordListening` and the model's `play`.
    func syncListeningWrites(feedKey: String, seconds: Int64, day: String) throws -> [(SyncFieldRef, SyncWrite)] {
        let device = try syncDeviceID()
        let cut = try syncHistoryCut()
        func added(_ ref: SyncFieldRef) throws -> (SyncFieldRef, SyncWrite) {
            var total = seconds
            if let had = Self.syncTotalParts(try syncField(ref.record, ref.field)?.value), had.epoch == cut { total += had.seconds }
            return (ref, .value(Self.syncTotalValue(epoch: cut, seconds: total)))
        }
        return [try added(SyncFieldRef(.totals(device: device, day: day), SyncListeningField.total)),
                try added(SyncFieldRef(.showTotals(device: device), SyncListeningField.showPrefix + feedKey))]
    }

    /// Listening ended: `seconds` (rounded) to an episode of `feedKey` on `day`, under one
    /// stamp put past the history's cut. nil for less than a second.
    @discardableResult
    func syncRecordListening(feedKey: String, seconds: Double, day: String) throws -> SyncStamp? {
        let whole = Int64(seconds.rounded())
        guard whole >= 1 else { return nil }
        return try writeSyncFields(try syncListeningWrites(feedKey: feedKey, seconds: whole, day: day),
                                   past: [SyncFieldRef(.history, SyncListeningField.cut)])
    }

    /// Clear Listening History: the cut at the write's own stamp, put past every total this
    /// device has, so each is counted from before it. nil where there is nothing to clear.
    @discardableResult
    func syncClearListeningHistory() throws -> SyncStamp? {
        guard try syncListeningTotal() > 0 else { return nil }
        var past: [SyncFieldRef] = []
        for kind in ["totals", "showtotals"] {
            for (record, fields) in try allSyncFields(kind: kind) where record.kind == kind {
                past += fields.keys.map { SyncFieldRef(record, $0) }
            }
        }
        return try writeSyncFields([(SyncFieldRef(.history, SyncListeningField.cut), .ownStamp)], past: past)
    }

    // MARK: Preferences

    /// The write guard (debug builds): a synced row of `library_prefs` is written only by the
    /// projection. Installed after every migration of the table.
    nonisolated static func installSyncPrefsGuard(on db: OpaquePointer) throws {
        for event in ["insert", "update", "delete"] {
            try execute(sql: "DROP TRIGGER IF EXISTS \(PodcastDatabase.syncGuardPrefix)prefs_\(event);", on: db)
        }
        #if DEBUG
        let projecting = "COALESCE((SELECT value FROM \(PodcastDatabase.syncStateTable) WHERE key = 'projecting'), 0) = 1"
        let own = libraryPrefsKeptOutOfBackups.sorted().map { "'\($0)'" }.joined(separator: ", ")
        let abort = "BEGIN SELECT RAISE(ABORT, 'sync: library_prefs written outside a projection'); END;"
        try execute(sql: "CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)prefs_insert BEFORE INSERT ON library_prefs WHEN NOT \(projecting) AND NEW.key NOT IN (\(own)) \(abort)", on: db)
        try execute(sql: "CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)prefs_update BEFORE UPDATE ON library_prefs WHEN NOT \(projecting) AND NEW.key NOT IN (\(own)) \(abort)", on: db)
        try execute(sql: "CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)prefs_delete BEFORE DELETE ON library_prefs WHEN NOT \(projecting) AND OLD.key NOT IN (\(own)) \(abort)", on: db)
        #endif
    }

    /// Whether a library preference syncs: all but the ones that describe this library's own
    /// lists as they stand (`libraryPrefsKeptOutOfBackups`; `lists.defaults.removed` among
    /// them, which a list's stamped `live` makes needless).
    nonisolated static func librarySyncsPreference(_ key: String) -> Bool {
        !libraryPrefsKeptOutOfBackups.contains(key)
    }

    /// The prefs record's fields, by name.
    func syncPrefs() throws -> [String: SyncValue] {
        try seedSyncPrefsIfNeeded()
        return try syncFields(of: .prefs).mapValues(\.value)
    }

    /// A preference or setting set (nil: none), as one write; nil where it already reads so.
    @discardableResult
    func syncSetPref(_ key: String, _ value: SyncValue?) throws -> SyncStamp? {
        try seedSyncPrefsIfNeeded()
        let value = value ?? .null
        let current = try syncField(.prefs, key)?.value ?? .null
        guard current != value else { return nil }
        let stamp = try writeSyncFields([(SyncFieldRef(.prefs, key), .value(value))])
        try projectSyncPrefs()
        return stamp
    }

    /// `library_prefs`' synced rows as the prefs fields read: a string value a row, no row for
    /// null or a setting's key.
    func projectSyncPrefs() throws {
        try withSyncProjecting {
            let fields = try syncFields(of: .prefs)
            var want: [String: String] = [:]
            for (key, field) in fields where Self.librarySyncsPreference(key) && !SyncedSettings.keys.contains(key) {
                if let text = field.value.stringValue { want[key] = text }
            }
            let have = try allLibraryPreferences().filter { Self.librarySyncsPreference($0.key) }
            for key in Set(have.keys).subtracting(want.keys) {
                try syncRun("DELETE FROM library_prefs WHERE key = ?;", [.text(key)])
            }
            for (key, value) in want where have[key] != value {
                try syncRun("INSERT INTO library_prefs (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
                            [.text(key), .text(value)])
            }
        }
    }

    /// Where `library_prefs` differs from what the prefs fields project to. For tests.
    func syncPrefsProjectionMismatches() throws -> [String] {
        try seedSyncPrefsIfNeeded()
        let fields = try syncFields(of: .prefs)
        let have = try allLibraryPreferences().filter { Self.librarySyncsPreference($0.key) }
        var out: [String] = []
        for key in Set(have.keys).union(fields.keys).sorted() where !SyncedSettings.keys.contains(key) {
            let want = fields[key]?.value.stringValue
            if have[key] != want { out.append("pref \(key): table \(have[key] ?? "none"), field \(want ?? "none")") }
        }
        return out
    }

    /// A library whose preferences aren't fields yet (a new one, or one older than its sync)
    /// takes them: once, each synced row of `library_prefs` is written as its field at stamp
    /// (1, 0), to be sent, which anything written since beats. Settings are seeded from
    /// `UserDefaults` by `SyncedSettings.attach`.
    func seedSyncPrefsIfNeeded() throws {
        if syncPrefsSeeded { return }
        if try !syncRows("SELECT 1 FROM \(PodcastDatabase.syncStateTable) WHERE key = 'seededPrefs';", row: { _ in true }).isEmpty {
            // Kept only once committed: set inside a transaction that rolls back, the seeding was skipped for good.
            syncPrefsSeeded = sqlite3_get_autocommit(db) != 0
            return
        }
        try inTransaction {
            for (key, value) in try allLibraryPreferences() where Self.librarySyncsPreference(key) {
                try syncRun("INSERT OR IGNORE INTO sync_fields (record, field, value, hlc, device, sent) VALUES (?, ?, ?, 1, 0, 0);",
                            [.text(SyncRecordKey.prefs.storageKey), .text(key), .text(SyncValue.string(value).canonical)])
            }
            try syncRun("INSERT OR REPLACE INTO \(PodcastDatabase.syncStateTable) (key, value) VALUES ('seededPrefs', 1);")
        }
        // Kept only once committed: set inside a transaction that rolls back, the seeding was skipped for good.
        syncPrefsSeeded = sqlite3_get_autocommit(db) != 0
    }

    /// For tests of an upgrade: the preferences read as never seeded.
    func forgetSyncPrefsSeedForTesting() throws {
        try syncRun("DELETE FROM sync_fields WHERE record = ?;", [.text(SyncRecordKey.prefs.storageKey)])
        try syncRun("DELETE FROM \(PodcastDatabase.syncStateTable) WHERE key = 'seededPrefs';")
        syncPrefsSeeded = false
    }

    /// A setting not yet a field takes this device's value at stamp (1, 0), unsent: anything
    /// written since, here or on another device, wins over it.
    func seedSyncSetting(key: String, value: Data) throws {
        guard let field = Self.syncSettingValue(value), try syncField(.prefs, key) == nil else { return }
        try syncRun("INSERT OR IGNORE INTO sync_fields (record, field, value, hlc, device, sent) VALUES (?, ?, ?, 1, 0, 0);",
                    [.text(SyncRecordKey.prefs.storageKey), .text(key), .text(field.canonical)])
    }

    /// A setting's property list (a string, a number or a switch) as a field's value.
    nonisolated static func syncSettingValue(_ data: Data) -> SyncValue? {
        guard let value = try? PropertyListSerialization.propertyList(from: data, format: nil) else { return nil }
        if let text = value as? String { return .string(text) }
        guard let number = value as? NSNumber else { return nil }
        #if canImport(Darwin)
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
        #else
        // Without Core Foundation's types to ask, a switch is the number stored as a `char`.
        if String(cString: number.objCType) == "c" { return .bool(number.boolValue) }
        #endif
        return .number(number.doubleValue)
    }

    /// A field's value as a setting's property list.
    nonisolated static func syncSettingData(_ value: SyncValue) -> Data? {
        let object: Any
        switch value {
        case .string(let text): object = text
        case .bool(let flag): object = flag
        case .int(let n): object = n
        case .double(let d): object = d
        default: return nil
        }
        return try? PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
    }

    /// The synced settings as the prefs fields hold them, each as a property list.
    func syncSettings() throws -> [String: Data] {
        var out: [String: Data] = [:]
        let fields = try syncFields(of: .prefs)
        for key in SyncedSettings.keys {
            if let value = fields[key]?.value, let data = Self.syncSettingData(value) { out[key] = data }
        }
        return out
    }

    /// A setting changed on this device (nil: back to its default): its field, where it reads
    /// otherwise.
    func setSyncSetting(key: String, value: Data?) throws {
        let field = value.flatMap(Self.syncSettingValue)
        guard value == nil || field != nil else { return }
        try syncSetPref(key, field)
    }
}
