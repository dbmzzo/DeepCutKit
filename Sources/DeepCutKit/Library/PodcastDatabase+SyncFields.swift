// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// The state of sync (`Docs/SyncModel.md`): every synced fact
/// as a field of a record, with the stamp it was written with, in one table, `sync_fields`.
/// It is the model's `Store`, kept in SQLite: rows keyed by natural keys with no foreign key
/// to a local row, so a field about a show or episode that isn't here is simply kept and
/// read once the thing comes.
///
/// Here: the table, the device's id and clock, the one merge, local writes and the body codec.
///
/// `sent` is 1 where the store is known to hold exactly this field's stamp: set when a field
/// is taken from the store or matches it, and when the store acknowledges a save of it;
/// cleared by a local write, and by a fetched copy older than the one this device had sent
/// (a store put back), so that field goes up again.
extension PodcastDatabase {
    nonisolated static func installSyncFieldSchema(on db: OpaquePointer) throws {
        try execute(sql: """
        CREATE TABLE IF NOT EXISTS sync_fields (
            record TEXT NOT NULL,
            field TEXT NOT NULL,
            value TEXT NOT NULL,
            hlc INTEGER NOT NULL,
            device INTEGER NOT NULL,
            sent INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (record, field)
        ) WITHOUT ROWID;
        """, on: db)
        try execute(sql: "CREATE INDEX IF NOT EXISTS idx_sync_fields_unsent ON sync_fields(record) WHERE sent = 0;", on: db)
        // The device's id and the clock: kept with the library, apart from today's
        // `sync_control`, which Reset Sync and the transports write.
        try execute(sql: "CREATE TABLE IF NOT EXISTS \(PodcastDatabase.syncStateTable) (key TEXT PRIMARY KEY, value INTEGER NOT NULL);", on: db)
    }

    /// Where the field's text says which value-shape a write takes: a plain value, or the
    /// write's own stamp (a cut, a history clear).
    enum SyncWrite: Sendable, Hashable {
        case value(SyncValue)
        case ownStamp
    }

    struct SyncFieldRef: Hashable, Sendable {
        var record: SyncRecordKey
        var field: String

        init(_ record: SyncRecordKey, _ field: String) {
            self.record = record
            self.field = field
        }
    }

    // MARK: The device and its clock

    private func syncState(_ key: String) throws -> Int64? {
        try syncRows("SELECT value FROM \(PodcastDatabase.syncStateTable) WHERE key = ?;", [.text(key)]) {
            sqlite3_column_int64($0, 0)
        }.first
    }

    private func setSyncState(_ key: String, _ value: Int64?) throws {
        if let value {
            try syncRun("""
            INSERT INTO \(PodcastDatabase.syncStateTable) (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value;
            """, [.text(key), .int(value)])
        } else {
            try syncRun("DELETE FROM \(PodcastDatabase.syncStateTable) WHERE key = ?;", [.text(key)])
        }
    }

    /// This library's device id: the tie-break of its stamps, and the name of its own
    /// counters (play counts, listening totals). Made once, at random, and kept with the
    /// library, so a library that starts again without its file starts with a new id (a
    /// counter written again from zero under an old id would read as going back).
    func syncDeviceID() throws -> Int64 {
        if let id = try syncState("device") { return id }
        let id = Int64.random(in: 1...Int64(Int32.max))
        try setSyncState("device", id)
        return id
    }

    /// Gives a library that has moved to another device a new device id. The host keeps a
    /// mark of the install that does not travel with the library file (a backup, a transfer
    /// to a new phone) and hands it here at launch. With none stored the mark is kept and
    /// nothing changes (an install updating to this version); with the same one nothing
    /// changes; with another the library is on a new device, and two devices under one id
    /// would each overwrite the other's single-writer fields (play counts, listening
    /// totals). The new id is made as the first was. Every field stays as it is: the old
    /// id's counts keep their names and still sum with the new id's, and what was not yet
    /// sent is still sent. The clock, which only moves forward, is kept.
    ///
    /// The library's own file is marked too (its file number): a file put back from a backup
    /// on the same device comes back with that device's install mark (a this-device-only
    /// Keychain item returns with an encrypted backup to the same phone), but as a new file.
    /// Its counters are older than what it already sent, so it takes a new id as well. A new
    /// id where none was needed costs nothing.
    /// Returns whether the id changed.
    @discardableResult
    public func renewSyncDeviceIDIfMoved(installMark: String) throws -> Bool {
        let key = "installMark"
        let fileKey = "libraryFileMark"
        let fileMark = libraryFileMark()
        guard let stored = try hostSyncValue(forKey: key) else {
            try setHostSyncValue(installMark, forKey: key)
            if let fileMark { try setHostSyncValue(fileMark, forKey: fileKey) }
            return false
        }
        let storedFile = try hostSyncValue(forKey: fileKey)
        let fileMoved = fileMark != nil && storedFile != nil && storedFile != fileMark
        guard stored != installMark || fileMoved else {
            if let fileMark, storedFile == nil { try setHostSyncValue(fileMark, forKey: fileKey) }
            return false
        }
        try inTransaction {
            let old = try syncState("device")
            var id: Int64
            repeat { id = Int64.random(in: 1...Int64(Int32.max)) } while id == old
            try setSyncState("device", id)
            try setHostSyncValue(installMark, forKey: key)
            if let fileMark { try setHostSyncValue(fileMark, forKey: fileKey) }
        }
        return true
    }

    /// The library file's identity on its volume (device and file number), or nil for a
    /// library in memory. A file put back from a backup, or copied, is a new file.
    private func libraryFileMark() -> String? {
        guard let name = sqlite3_db_filename(db, "main"), name.pointee != 0 else { return nil }
        let path = String(cString: name)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let number = attributes[.systemFileNumber] as? NSNumber else { return nil }
        let volume = (attributes[.systemNumber] as? NSNumber)?.stringValue ?? "?"
        return "\(volume):\(number.stringValue)"
    }

    /// For tests: this library's device id.
    func setSyncDeviceIDForTesting(_ id: Int64) throws {
        try setSyncState("device", id)
    }

    /// This device's own time in milliseconds, as sync reads it: the system's, and a
    /// test's skew.
    func syncFieldNowMs() throws -> Int64 {
        if let fixed = try syncState("now") { return fixed }
        return Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) + (try syncState("skewMs") ?? 0)
    }

    /// For tests: this library's clock reads `seconds` from the system's, as a device whose
    /// clock is set wrong would. Never set by the app.
    func setSyncClockSkewForTesting(_ seconds: Double) throws {
        try setSyncState("skewMs", seconds.isFinite ? Int64((seconds * 1000).rounded()) : nil)
    }

    /// The clock's last stamp, written or seen, in seconds; 0 before the first.
    func syncClockLast() throws -> Double {
        PodcastDatabase.syncSeconds(ofHLC: try syncFieldClock().last)
    }

    /// For tests: this library's clock reads `nowMs` until set again (nil: the system's).
    func setSyncFieldNowForTesting(_ nowMs: Int64?) throws {
        try setSyncState("now", nowMs)
    }

    /// The clock's last hlc, written or seen.
    func syncFieldClock() throws -> SyncHLC {
        SyncHLC(last: try syncState("clock") ?? 0)
    }

    private func saveSyncFieldClock(_ clock: SyncHLC) throws {
        try syncRun("""
        INSERT INTO \(PodcastDatabase.syncStateTable) (key, value) VALUES ('clock', ?)
        ON CONFLICT(key) DO UPDATE SET value = MAX(value, excluded.value);
        """, [.int(clock.last)])
    }

    // MARK: Reading the state

    private func decodeSyncFieldRow(_ statement: OpaquePointer?, valueColumn: Int32) throws -> SyncField {
        let text = string(from: statement, column: valueColumn)
        let value = (try? SyncValue.parse(text)) ?? .null
        return SyncField(value: value,
                         stamp: SyncStamp(hlc: sqlite3_column_int64(statement, valueColumn + 1),
                                          device: sqlite3_column_int64(statement, valueColumn + 2)))
    }

    /// One field, or nil if this device has none.
    func syncField(_ record: SyncRecordKey, _ field: String) throws -> SyncField? {
        try syncRows("SELECT value, hlc, device FROM sync_fields WHERE record = ? AND field = ?;",
                     [.text(record.storageKey), .text(field)]) {
            try decodeSyncFieldRow($0, valueColumn: 0)
        }.first
    }

    /// Every field of one record.
    func syncFields(of record: SyncRecordKey) throws -> [String: SyncField] {
        var out: [String: SyncField] = [:]
        for (name, field) in try syncRows("SELECT field, value, hlc, device FROM sync_fields WHERE record = ?;",
                                          [.text(record.storageKey)], row: { statement in
            (string(from: statement, column: 0), try decodeSyncFieldRow(statement, valueColumn: 1))
        }) {
            out[name] = field
        }
        return out
    }

    /// The whole state, by record: for tests, a migration's check, a full send.
    func allSyncFields() throws -> [SyncRecordKey: [String: SyncField]] {
        var out: [SyncRecordKey: [String: SyncField]] = [:]
        let rows = try syncRows("SELECT record, field, value, hlc, device FROM sync_fields;") { statement in
            (string(from: statement, column: 0), string(from: statement, column: 1),
             try decodeSyncFieldRow(statement, valueColumn: 2))
        }
        for (record, field, value) in rows {
            guard let key = SyncRecordKey(storageKey: record) else { continue }
            out[key, default: [:]][field] = value
        }
        return out
    }

    /// Every field of the records of one kind (`list`, `totals`, …), by record: a range scan
    /// of the key, so the thousands of episode records aren't read for the lists.
    func allSyncFields(kind: String) throws -> [SyncRecordKey: [String: SyncField]] {
        var out: [SyncRecordKey: [String: SyncField]] = [:]
        let rows = try syncRows("""
        SELECT record, field, value, hlc, device FROM sync_fields WHERE record = ?1 OR (record >= ?2 AND record < ?3);
        """, [.text(kind), .text(kind + String(SyncRecordKey.separator)), .text(kind + "\u{20}")]) { statement in
            (string(from: statement, column: 0), string(from: statement, column: 1),
             try decodeSyncFieldRow(statement, valueColumn: 2))
        }
        for (record, field, value) in rows {
            guard let key = SyncRecordKey(storageKey: record) else { continue }
            out[key, default: [:]][field] = value
        }
        return out
    }

    /// The record as this device holds it, as a body to send whole.
    public func syncBody(of record: SyncRecordKey) throws -> SyncBody? {
        let fields = try syncFields(of: record)
        return fields.isEmpty ? nil : SyncBody(record: record, fields: fields)
    }

    /// The greatest hlc among the fields of a feed's episodes, but for the fields whose names
    /// start with one of `excluding` (a device's play count, which no unfollow clears).
    func greatestEpisodeFieldHLC(feedKey: String, excluding prefixes: [String] = []) throws -> Int64 {
        let range = SyncRecordKey.episodeRange(feedKey: feedKey)
        var sql = "SELECT COALESCE(MAX(hlc), 0) FROM sync_fields WHERE record >= ? AND record < ?"
        var binds: [SyncBind] = [.text(range.from), .text(range.to)]
        for prefix in prefixes {
            sql += " AND substr(field, 1, ?) != ?"
            binds += [.int(Int64(prefix.utf8.count)), .text(prefix)]
        }
        return try syncRows(sql + ";", binds) { sqlite3_column_int64($0, 0) }.first ?? 0
    }

    // MARK: Writing here

    /// One operation's writes, under one stamp: put a tick past the clock, and past the
    /// greatest stamp among the fields it writes, the fields it overrides (`past`) and
    /// `pastHLC`, so what this device does always beats everything it had seen, whatever the
    /// clocks. Each field written is marked to send.
    @discardableResult
    func writeSyncFields(_ writes: [(SyncFieldRef, SyncWrite)],
                                past overridden: [SyncFieldRef] = [],
                                pastHLC: Int64 = 0) throws -> SyncStamp {
        try inTransaction {
            let nowMs = try syncFieldNowMs()
            let limit = SyncStamp.readLimit(nowMs: nowMs)
            var floor = min(pastHLC, limit)
            for ref in writes.map(\.0) + overridden {
                // A field held from before far-future stamps were refused isn't passed: the
                // write replaces it here, and other devices never read it.
                if let held = try syncField(ref.record, ref.field), held.stamp.hlc <= limit {
                    floor = max(floor, held.stamp.hlc)
                }
            }
            var clock = try syncFieldClock()
            let hlc = clock.stamp(nowMs: nowMs, past: floor)
            try saveSyncFieldClock(clock)
            let stamp = SyncStamp(hlc: hlc, device: try syncDeviceID())
            for (ref, write) in writes {
                let value: SyncValue
                switch write {
                case .value(let given): value = given
                case .ownStamp: value = .stamp(stamp)
                }
                try upsertSyncField(ref, SyncField(value: value, stamp: stamp), sent: false)
            }
            return stamp
        }
    }

    /// Copies a record's fields onto another record as they are, each with its own stamp,
    /// marked to send: a rename (an episode's GUID changed) that two devices make alike, so
    /// what they write is the same field under the same stamp and nothing is counted twice.
    /// `keepingLater`: a field the target already holds under a stamp at least as great stays.
    func copySyncFields(of from: SyncRecordKey, to: SyncRecordKey, excluding: Set<String> = [],
                        keepingLater: Bool = false) throws {
        try inTransaction {
            let held = keepingLater ? try syncFields(of: to) : [:]
            for (name, field) in try syncFields(of: from) where !excluding.contains(name) {
                if let mine = held[name], !field.beats(mine) { continue }
                try upsertSyncField(SyncFieldRef(to, name), field, sent: false)
            }
        }
    }

    private func upsertSyncField(_ ref: SyncFieldRef, _ field: SyncField, sent: Bool) throws {
        try syncRun("""
        INSERT INTO sync_fields (record, field, value, hlc, device, sent) VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(record, field) DO UPDATE SET value = excluded.value, hlc = excluded.hlc,
            device = excluded.device, sent = excluded.sent;
        """, [.text(ref.record.storageKey), .text(ref.field), .text(field.value.canonical),
              .int(field.stamp.hlc), .int(field.stamp.device), .int(sent ? 1 : 0)])
    }

    // MARK: Taking from the store

    /// Merges a record fetched from the store (or handed back by it): per field, the greater
    /// stamp wins; nothing else is read or written, so taking a record has no side effect but
    /// the clock, which every stamp seen moves on (never past this device's time and a day).
    ///
    /// `whole`: the body is the store's whole copy of the record, so a field this device had
    /// sent and the body lacks is one the store lost, and goes up again. Returns whether this
    /// device's state changed (what a later stage projects into the library's tables).
    @discardableResult
    func mergeSyncBody(_ fetched: SyncBody, whole: Bool) throws -> Bool {
        let body = Self.underCurrentNames(fetched)
        return try inTransaction {
            // A field stamped more than a year past this device's time is malformed: never
            // applied (`SyncStamp.readLimit`). One held from before this rule is beaten by
            // any field that can be read.
            let nowMs = try syncFieldNowMs()
            let limit = SyncStamp.readLimit(nowMs: nowMs)
            let held = try heldSyncFields(of: body.record).filter { $0.value.field.stamp.hlc <= limit }
            var changed = false
            var greatest: Int64 = 0
            for (name, incoming) in body.fields where incoming.stamp.hlc <= limit {
                greatest = max(greatest, incoming.stamp.hlc)
                let ref = SyncFieldRef(body.record, name)
                guard let mine = held[name] else {
                    guard Self.syncFieldIsReadable(kind: body.record.kind, name: name, value: incoming.value) else { continue }
                    try upsertSyncField(ref, incoming, sent: true)
                    changed = true
                    continue
                }
                if incoming.beats(mine.field) {
                    // A value this build can't read is no word on the fact (a damaged store, a
                    // later build): it is never taken, so it can't remove or bring back
                    // anything. This device's own stays, and isn't sent again over it.
                    guard Self.syncFieldIsReadable(kind: body.record.kind, name: name, value: incoming.value) else {
                        if !mine.sent { try setSyncFieldSent(ref, true) }
                        continue
                    }
                    try upsertSyncField(ref, incoming, sent: true)
                    changed = true
                } else if incoming == mine.field {
                    if !mine.sent { try setSyncFieldSent(ref, true) }
                } else if mine.sent {
                    // The store's copy is older than the one it acknowledged: send it again.
                    try setSyncFieldSent(ref, false)
                }
            }
            if whole {
                for (name, mine) in held where mine.sent && body.fields[name] == nil {
                    try setSyncFieldSent(SyncFieldRef(body.record, name), false)
                }
            }
            if greatest > 0 {
                var clock = try syncFieldClock()
                clock.observe(greatest, nowMs: nowMs)
                try saveSyncFieldClock(clock)
            }
            return changed
        }
    }

    /// A fetched body with the field names of older builds read under this build's: an
    /// episode's `bm` as `saved` and `pin.<id>` as `bookmark.<id>`, a list's `bookmarked_only`
    /// as `saved_only`, `pins_only` as `bookmarks_only` and `src.system:bookmarked` as
    /// `src.system:saved`. Of a field under both names, the later stamp stands, as the
    /// library's own carry-over has it. The old starting list's record is left as it comes.
    nonisolated static func underCurrentNames(_ body: SyncBody) -> SyncBody {
        func renamed(_ name: String) -> String? {
            switch body.record.kind {
            case "ep":
                if name == "bm" { return SyncEpisodeField.saved }
                if name.hasPrefix("pin.") { return SyncBookmarkField.prefix + name.dropFirst("pin.".count) }
            case "list":
                if name == "bookmarked_only" { return "saved_only" }
                if name == "pins_only" { return "bookmarks_only" }
                if name == SyncListField.source + "system:bookmarked" {
                    return SyncListField.source + DefaultEpisodeList.saved.syncID
                }
            default: break
            }
            return nil
        }
        guard body.fields.keys.contains(where: { renamed($0) != nil }) else { return body }
        var fields: [String: SyncField] = [:]
        for (name, field) in body.fields where renamed(name) == nil { fields[name] = field }
        for (name, field) in body.fields {
            guard let current = renamed(name) else { continue }
            if let other = fields[current], !field.beats(other) { continue }
            fields[current] = field
        }
        return SyncBody(record: body.record, fields: fields)
    }

    /// Whether a fetched value has the shape its field takes, for the fields whose reading
    /// would otherwise turn an unreadable value into a removal or a resurrection: an
    /// episode's finish, place, save, hidden mark and bookmarks, a show's follow and cut, a
    /// list's life, members and picks, a group's name, and Up Next's entries. Any other field
    /// is taken as it comes.
    nonisolated static func syncFieldIsReadable(kind: String, name: String, value: SyncValue) -> Bool {
        func isBool() -> Bool { value.boolValue != nil }
        switch kind {
        case "ep":
            switch name {
            case SyncEpisodeField.played, SyncEpisodeField.hidden, SyncEpisodeField.saved: return isBool()
            case SyncEpisodeField.position: return value.doubleValue != nil
            default:
                // A bookmark is an object with its time, or null once removed.
                if name.hasPrefix(SyncBookmarkField.prefix) {
                    if value == .null { return true }
                    guard case .object(let members) = value else { return false }
                    return members[SyncBookmarkField.time]?.doubleValue != nil
                }
                return true
            }
        case "show":
            switch name {
            case SyncShowField.followed: return isBool()
            case SyncShowField.cut: return value.stampValue != nil
            default: return true
            }
        case "list":
            if name == SyncListField.live { return isBool() }
            if name.hasPrefix(SyncListField.member) {
                return ["in", "shown", "out", "none"].contains(value.stringValue ?? "")
            }
            if name.hasPrefix(SyncListField.show) || name.hasPrefix(SyncListField.unfollowedShow)
                || name.hasPrefix(SyncListField.source) {
                return isBool() || value == .null
            }
            return true
        case "upnext":
            return name.hasPrefix(SyncUpNextField.entry) ? isBool() : true
        case "prefs":
            // A group's name is a string, or false once removed.
            if name.hasPrefix("group."), name.hasSuffix(".name") {
                return value.stringValue != nil || value.boolValue == false
            }
            return true
        default:
            return true
        }
    }

    private func heldSyncFields(of record: SyncRecordKey) throws -> [String: (field: SyncField, sent: Bool)] {
        var out: [String: (field: SyncField, sent: Bool)] = [:]
        let rows = try syncRows("SELECT field, value, hlc, device, sent FROM sync_fields WHERE record = ?;",
                                [.text(record.storageKey)]) { statement in
            (string(from: statement, column: 0), try decodeSyncFieldRow(statement, valueColumn: 1),
             sqlite3_column_int64(statement, 4) != 0)
        }
        for (name, field, sent) in rows { out[name] = (field, sent) }
        return out
    }

    private func setSyncFieldSent(_ ref: SyncFieldRef, _ sent: Bool) throws {
        try syncRun("UPDATE sync_fields SET sent = ? WHERE record = ? AND field = ?;",
                    [.int(sent ? 1 : 0), .text(ref.record.storageKey), .text(ref.field)])
    }

    // MARK: Sending

    /// What this device has that the store isn't known to hold: one delta a record, only the
    /// fields to send.
    public func unsentSyncBodies() throws -> [SyncBody] {
        let rows = try syncRows("SELECT record, field, value, hlc, device FROM sync_fields WHERE sent = 0 ORDER BY record;") { statement in
            (string(from: statement, column: 0), string(from: statement, column: 1),
             try decodeSyncFieldRow(statement, valueColumn: 2))
        }
        var bodies: [SyncBody] = []
        for (record, field, value) in rows {
            guard let key = SyncRecordKey(storageKey: record) else { continue }
            if bodies.last?.record == key {
                bodies[bodies.count - 1].fields[field] = value
            } else {
                bodies.append(SyncBody(record: key, fields: [field: value]))
            }
        }
        return bodies
    }

    /// The store took `body`: each of its fields this device still holds under the same stamp
    /// is marked sent. One written here since keeps its mark to send.
    func markSyncBodySent(_ body: SyncBody) throws {
        try inTransaction {
            for (name, field) in body.fields {
                try syncRun("UPDATE sync_fields SET sent = 1 WHERE record = ? AND field = ? AND hlc = ? AND device = ?;",
                            [.text(body.record.storageKey), .text(name), .int(field.stamp.hlc), .int(field.stamp.device)])
            }
        }
    }
}
