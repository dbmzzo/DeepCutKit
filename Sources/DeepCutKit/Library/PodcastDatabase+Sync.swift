// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

// The library's sync bookkeeping that isn't the fields: the host's own values, the store's
// cursor, the iCloud engine's saved state, each list's sync id, and the SQL helpers sync's
// code shares. Sync itself is `sync_fields` (PodcastDatabase+SyncFields.swift and the files
// beside it; `Docs/SyncModel.md`).
extension PodcastDatabase {
    // MARK: - Schema

    /// Tables and triggers an earlier design of sync kept, dropped from a library that still
    /// has them. Nothing reads them.
    nonisolated static let retiredSyncTables = [
        "sync_settings", "sync_unsubscribe", "audition_bookmarks",
        "sync_records", "sync_deferred", "sync_outbox", "episode_list_kept"
    ]
    /// Fixed storage names in the library file, not a version of anything the reader sees:
    /// the table of the device's id, clock and seeding marks; the table of CloudKit's change
    /// tags; the write guards' trigger prefix; the store cursor's key in `sync_control`.
    /// Libraries already hold them under these names, so they never change.
    nonisolated static let syncStateTable = "sync_v4_control"
    nonisolated static let syncChangeTagsTable = "sync_v4_records"
    nonisolated static let syncGuardPrefix = "sync_v4_guard_"
    nonisolated static let syncCursorKey = "v4Cursor"
    /// Set once this device has saved to or fetched records from the store's zone, so a zone
    /// found gone afterwards was deleted elsewhere. Cleared with the rest of the bookkeeping.
    nonisolated static let syncZoneSeenKey = "zoneSeen"

    /// The sync tables and each list's sync id. Run on every launch, after the column
    /// additions, and before the field store's schema.
    nonisolated static func installSyncSchema(on db: OpaquePointer) throws {
        let tables = [
            // The host's own values (`host:`), the store's cursor and the iCloud engine's state.
            "CREATE TABLE IF NOT EXISTS sync_control (key TEXT PRIMARY KEY, value BLOB);",
            // A list made by an older build on this library has no sync id until now.
            """
            UPDATE episode_lists
            SET sync_id = lower(hex(randomblob(16)))
            WHERE sync_id IS NULL;
            """,
            "CREATE UNIQUE INDEX IF NOT EXISTS idx_episode_lists_sync_id ON episode_lists(sync_id) WHERE sync_id IS NOT NULL;"
        ]
        for statement in tables {
            try execute(sql: statement, on: db)
        }
        // Earlier triggers: every `sync_*` trigger but the write guards (made again after this)
        // and the sync id's, and the played, save and refollow stamps.
        var statement: OpaquePointer?
        var triggers: [String] = []
        if sqlite3_prepare_v2(db, """
            SELECT name FROM sqlite_master WHERE type = 'trigger'
            AND ((name LIKE 'sync\\_%' ESCAPE '\\' AND name NOT LIKE 'sync\\_v4\\_%' ESCAPE '\\' AND name != 'sync_lists_assign_id')
                 OR name IN ('states_played_stamp_update', 'states_played_stamp_insert', 'episodes_favorited_stamp',
                             'preview_played_stamp_forward'));
            """, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let text = sqlite3_column_text(statement, 0) { triggers.append(String(cString: text)) }
            }
        }
        sqlite3_finalize(statement)
        // A trigger on another table that names a table dropped here goes first: left behind,
        // every statement that fires it fails to prepare (`audition_bookmarks_unset`, on
        // episodes, once stopped every saved mark write).
        // The retired save stamp column too: a trigger naming it would make its drop fail.
        let named = retiredSyncTables + ["favorited_at"]
        if sqlite3_prepare_v2(db, "SELECT name, sql FROM sqlite_master WHERE type = 'trigger';", -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let name = sqlite3_column_text(statement, 0), let sql = sqlite3_column_text(statement, 1) else { continue }
                let body = String(cString: sql)
                if named.contains(where: { body.range(of: "\\b\($0)\\b", options: .regularExpression) != nil }) {
                    triggers.append(String(cString: name))
                }
            }
        }
        sqlite3_finalize(statement)
        for trigger in Set(triggers) {
            try execute(sql: "DROP TRIGGER IF EXISTS \"\(trigger)\";", on: db)
        }
        for table in retiredSyncTables {
            try execute(sql: "DROP TABLE IF EXISTS \(table);", on: db)
        }
        // When a saved mark was put on, as an earlier design stamped it: no index, trigger or
        // view names it once the stamp trigger above is gone.
        // Never fatal: left in place, the column is only unused, and a failed drop mustn't stop
        // the library opening.
        if columnExists("favorited_at", in: "episodes", db: db) {
            try? execute(sql: "ALTER TABLE episodes DROP COLUMN favorited_at;", on: db)
        }
        // Every list has a sync id from the instant it's made.
        try execute(sql: "DROP TRIGGER IF EXISTS sync_lists_assign_id;", on: db)
        try execute(sql: """
            CREATE TRIGGER sync_lists_assign_id AFTER INSERT ON episode_lists WHEN NEW.sync_id IS NULL
            BEGIN
                UPDATE episode_lists SET sync_id = lower(hex(randomblob(16))) WHERE id = NEW.id;
            END;
            """, on: db)
    }

    /// A value of the host's own, kept with the library and never synced: which copy a tool's
    /// sync bookkeeping is of, say, or its player's settings. Not touched by
    /// `resetSyncBookkeeping`.
    public func hostSyncValue(forKey key: String) throws -> String? {
        try syncRows("SELECT value FROM sync_control WHERE key = ?;", [.text("host:" + key)]) {
            string(from: $0, column: 0)
        }.first
    }

    public func setHostSyncValue(_ value: String?, forKey key: String) throws {
        guard let value else {
            try syncRun("DELETE FROM sync_control WHERE key = ?;", [.text("host:" + key)])
            return
        }
        try syncRun(
            "INSERT INTO sync_control (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
            [.text("host:" + key), .text(value)]
        )
    }

    func syncEngineState() throws -> Data? {
        try syncRows("SELECT value FROM sync_control WHERE key = 'engineState';") { statement in
            syncBlob(from: statement, column: 0)
        }.first ?? nil
    }

    func saveSyncEngineState(_ state: Data?) throws {
        guard let state else {
            try execute("DELETE FROM sync_control WHERE key = 'engineState';")
            return
        }
        try syncRun(
            "INSERT INTO sync_control (key, value) VALUES ('engineState', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
            [.blob(state)]
        )
    }

    /// Forgets what this device knows of the store: for a different iCloud account, a copy
    /// deleted, Reset Sync. The store's cursor and change tags are forgotten and every field
    /// is to send again; the library is never touched.
    public func resetSyncBookkeeping() throws {
        try forgetSyncBookkeeping()
    }

    // MARK: - Identity, for what's named outside the app

    /// Each episode's feed URL and GUID: what it's named by anywhere a row id won't do (a
    /// shortcut that syncs to another device, a link that outlives a reinstall).
    public func episodeIdentities(forIDs ids: [Int64]) throws -> [Int64: (feedURL: String, guid: String)] {
        var identities: [Int64: (feedURL: String, guid: String)] = [:]
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = Array(ids[start ..< min(start + 500, ids.count)])
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let rows = try syncRows("""
            SELECT e.id, s.feed_url, e.guid FROM episodes e JOIN shows s ON s.id = e.show_id
            WHERE e.id IN (\(marks));
            """, chunk.map { .int($0) }) { statement in
                (sqlite3_column_int64(statement, 0), string(from: statement, column: 1), string(from: statement, column: 2))
            }
            for row in rows {
                identities[row.0] = (row.1, row.2)
            }
        }
        return identities
    }

    public func episodeGUIDs(inShow showID: Int64) throws -> [(id: Int64, guid: String)] {
        try syncRows("SELECT id, guid FROM episodes WHERE show_id = ?;", [.int(showID)]) { statement in
            (id: sqlite3_column_int64(statement, 0), guid: string(from: statement, column: 1))
        }
    }

    /// Each saved list's sync id, by its row id.
    public func episodeListSyncIDs() throws -> [Int64: String] {
        var ids: [Int64: String] = [:]
        let rows = try syncRows("SELECT id, sync_id FROM episode_lists WHERE sync_id IS NOT NULL;") { statement in
            (sqlite3_column_int64(statement, 0), string(from: statement, column: 1))
        }
        for row in rows {
            ids[row.0] = row.1
        }
        return ids
    }

    /// Removes every listening session, the ones kept from unfollowed shows too: the totals
    /// every device counts are cut; sessions don't sync. Positions, played
    /// marks and play counts are the episodes' own and stay.
    public func clearListeningHistory() throws {
        try inTransaction {
            try syncClearListeningHistory()
            try execute("DELETE FROM listen_sessions;")
            try execute("DELETE FROM listen_sessions_kept;")
        }
    }

    func syncListID(syncID: String) throws -> Int64? {
        try syncRows("SELECT id FROM episode_lists WHERE sync_id = ?;", [.text(syncID)]) { sqlite3_column_int64($0, 0) }.first
    }

    // MARK: - SQLite helpers

    enum SyncBind: Sendable {
        case text(String?)
        case double(Double?)
        case int(Int64?)
        case blob(Data?)
    }

    private func syncBind(_ binds: [SyncBind], to statement: OpaquePointer?) {
        for (offset, value) in binds.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let text):
                bind(text: text, to: statement, at: index)
            case .double(let double?):
                sqlite3_bind_double(statement, index, double)
            case .int(let int?):
                sqlite3_bind_int64(statement, index, int)
            case .blob(let data?):
                _ = data.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), SQLITE_TRANSIENT)
                }
            case .double(nil), .int(nil), .blob(nil):
                sqlite3_bind_null(statement, index)
            }
        }
    }

    func syncRun(_ sql: String, _ binds: [SyncBind] = []) throws {
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        syncBind(binds, to: statement)
        try stepDone(statement)
    }

    func syncRows<Row>(_ sql: String, _ binds: [SyncBind] = [], row: (OpaquePointer?) throws -> Row) throws -> [Row] {
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        syncBind(binds, to: statement)
        var rows: [Row] = []
        while try nextRow(statement) {
            rows.append(try row(statement))
        }
        return rows
    }

    private func syncBlob(from statement: OpaquePointer?, column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: count)
    }
}
