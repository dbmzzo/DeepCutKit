// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Sync between a library and a store (`Docs/SyncModel.md`): what
/// every transport does with what it fetches and what it is answered, whatever the store.
///
/// A store keeps the join of every body it is sent and never deletes a record; a fetched body
/// is the store's whole copy of its record, so it is merged `whole` (a field this device had
/// sent that the copy lacks or holds older goes up again). A store that reads a group of
/// records whole (a WebDAV file, a folder read through) says so, and a record of that group
/// this device has sent and the store no longer holds at all goes up again too: a copy put
/// back from a backup, or a damaged file written afresh, heals from every device.
extension PodcastDatabase {
    nonisolated static func installSyncExchangeSchema(on db: OpaquePointer) throws {
        // CloudKit's change tag for each record (its system fields): the one piece of
        // per-record bookkeeping a store needs, kept by the iCloud transport.
        try execute(sql: """
        CREATE TABLE IF NOT EXISTS \(PodcastDatabase.syncChangeTagsTable) (
            record TEXT PRIMARY KEY,
            system_fields BLOB
        ) WITHOUT ROWID;
        """, on: db)
    }

    // MARK: The cursor

    /// Where the store's changes were last read up to: the store's own opaque mark.
    public func syncCursor() throws -> Data? {
        try syncRows("SELECT value FROM sync_control WHERE key = '\(PodcastDatabase.syncCursorKey)';") { statement in
            let count = Int(sqlite3_column_bytes(statement, 0))
            guard count > 0, let bytes = sqlite3_column_blob(statement, 0) else { return Data?.none }
            return Data(bytes: bytes, count: count)
        }.first ?? nil
    }

    public func saveSyncCursor(_ cursor: Data?) throws {
        guard let cursor else {
            try syncRun("DELETE FROM sync_control WHERE key = '\(PodcastDatabase.syncCursorKey)';")
            return
        }
        try syncRun(
            "INSERT INTO sync_control (key, value) VALUES ('\(PodcastDatabase.syncCursorKey)', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
            [.blob(cursor)]
        )
    }

    /// Whether this device has seen the store's zone hold its records: a save or fetch has
    /// worked against it since the bookkeeping was last forgotten.
    public func syncZoneSeen() throws -> Bool {
        try syncRows("SELECT 1 FROM sync_control WHERE key = '\(PodcastDatabase.syncZoneSeenKey)';") { _ in true }.first ?? false
    }

    public func markSyncZoneSeen() throws {
        try syncRun("INSERT OR IGNORE INTO sync_control (key, value) VALUES ('\(PodcastDatabase.syncZoneSeenKey)', x'01');")
    }

    /// CloudKit's system fields for a record, as last fetched or saved.
    public func syncSystemFields(of record: SyncRecordKey) throws -> Data? {
        try syncRows("SELECT system_fields FROM \(PodcastDatabase.syncChangeTagsTable) WHERE record = ?;", [.text(record.storageKey)]) { statement in
            let count = Int(sqlite3_column_bytes(statement, 0))
            guard count > 0, let bytes = sqlite3_column_blob(statement, 0) else { return Data?.none }
            return Data(bytes: bytes, count: count)
        }.first ?? nil
    }

    public func saveSyncSystemFields(_ data: Data?, of record: SyncRecordKey) throws {
        try syncRun("""
        INSERT INTO \(PodcastDatabase.syncChangeTagsTable) (record, system_fields) VALUES (?, ?)
        ON CONFLICT(record) DO UPDATE SET system_fields = excluded.system_fields;
        """, [.text(record.storageKey), .blob(data)])
    }

    /// Takes note of the CloudKit environment this build syncs with (Development or
    /// Production): one is a store of its own, so a library that last synced with the other
    /// forgets what it knew of it (as Reset Sync does) and sends everything again. A library
    /// with none noted synced with Production, where every build went before the split.
    /// Returns whether it forgot.
    @discardableResult
    public func adoptSyncEnvironment(_ environment: String) throws -> Bool {
        let key = "cloudEnvironment"
        let noted = try syncRows("SELECT value FROM sync_control WHERE key = ?;", [.text(key)]) {
            sqlite3_column_bytes($0, 0) > 0 ? String(cString: sqlite3_column_text($0, 0)) : ""
        }.first
        let was = noted ?? "Production"
        let forgot = was != environment
        try inTransaction {
            if forgot {
                try forgetSyncBookkeeping()
                try syncRun("DELETE FROM sync_control WHERE key = 'engineState';")
            }
            try syncRun("INSERT INTO sync_control (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
                        [.text(key), .text(environment)])
        }
        return forgot
    }

    /// Forgets everything this device knows of a store (Reset Sync, another account, a copy
    /// deleted): the cursor, the zone mark and the change tags go and every field is to be sent again, so
    /// the next round merges with the store afresh. The library and its fields are untouched.
    func forgetSyncBookkeeping() throws {
        try inTransaction {
            try syncRun("DELETE FROM sync_control WHERE key = '\(PodcastDatabase.syncCursorKey)';")
            // After a reset the zone may legitimately need making again.
            try syncRun("DELETE FROM sync_control WHERE key = '\(PodcastDatabase.syncZoneSeenKey)';")
            try syncRun("DELETE FROM \(PodcastDatabase.syncChangeTagsTable);")
            try syncRun("UPDATE sync_fields SET sent = 0 WHERE sent != 0;")
        }
    }

    // MARK: Taking what a store hands over

    /// Merges bodies a store handed over (fetched, or its answer to a save), each the store's
    /// whole copy of its record, and projects what they changed into the library's tables.
    ///
    /// `wholeGroups`: groups (by `group`) the store read whole; a record of one of them this
    /// device has sent and that isn't among `bodies` is no longer in the store, and goes up
    /// again. All of it in one transaction: a failure takes nothing, and the transport keeps
    /// its cursor, so the same is handed over again. Returns whether the library changed.
    @discardableResult
    public func takeSyncBodies(
        _ bodies: [SyncBody],
        wholeGroups: Set<String> = [],
        group: (SyncRecordKey) -> String = { _ in "" }
    ) throws -> Bool {
        guard !bodies.isEmpty || !wholeGroups.isEmpty else { return false }
        return try inTransaction {
            var changed: [SyncRecordKey] = []
            var listsToProject = Set<String>()
            var everyList = false
            for body in bodies {
                guard try mergeSyncBody(body, whole: true) else { continue }
                changed.append(body.record)
                switch body.record.kind {
                case "list": if let id = body.record.parts.first { listsToProject.insert(id) }
                // A show coming or going changes which members are drawn from the library and
                // which from their snapshots; a snapshot arriving draws a member at last.
                case "show": everyList = true
                case "ep": if body.fields["snap"] != nil { everyList = true }
                default: break
                }
            }
            if !wholeGroups.isEmpty {
                let present = Set(bodies.map(\.record.storageKey))
                let sent = try syncRows("SELECT DISTINCT record FROM sync_fields WHERE sent = 1;") {
                    string(from: $0, column: 0)
                }
                for storageKey in sent where !present.contains(storageKey) {
                    guard let key = SyncRecordKey(storageKey: storageKey), wholeGroups.contains(group(key)) else { continue }
                    try syncRun("UPDATE sync_fields SET sent = 0 WHERE record = ?;", [.text(storageKey)])
                }
            }
            guard !changed.isEmpty else { return false }
            try withSyncEpisodeBatch {
                try projectSyncRecords(changed)
                if everyList {
                    try projectSyncLists(nil)
                } else if !listsToProject.isEmpty {
                    try projectSyncLists(listsToProject)
                }
            }
            return true
        }
    }

    // MARK: Follows

    /// The shows whose `sub` field differs from the library: to follow (by feed key,
    /// with an address to fetch it from), and to unfollow (by row). A show with no
    /// `sub` field is left as it is.
    func syncFollowChanges() throws -> (follow: [(feedKey: String, feedURLs: [String])], unfollow: [Int64]) {
        try PodcastDatabase.fillMissingFeedKeys(on: db)
        let wanted = try syncRows("""
        SELECT record, value FROM sync_fields WHERE field = ? AND record >= ? AND record < ?;
        """, [.text(SyncShowField.followed), .text("show" + String(SyncRecordKey.separator)), .text("show\u{20}")]) {
            (string(from: $0, column: 0), string(from: $0, column: 1))
        }
        let here = Dictionary(try syncRows("SELECT feed_key, id FROM shows WHERE feed_key IS NOT NULL AND is_subscribed = 1;") {
            (string(from: $0, column: 0), sqlite3_column_int64($0, 1))
        }, uniquingKeysWith: { first, _ in first })
        var follow: [(feedKey: String, feedURLs: [String])] = []
        var unfollow: [Int64] = []
        for (storageKey, value) in wanted {
            guard let key = SyncRecordKey(storageKey: storageKey), let feedKey = key.feedKey else { continue }
            // A value that can't be read says nothing: it must not read as an unfollow.
            guard let isOn = (try? SyncValue.parse(value))?.boolValue else { continue }
            if isOn, here[feedKey] == nil {
                follow.append((feedKey, try syncFeedURLs(feedKey: feedKey)))
            } else if !isOn, let showID = here[feedKey] {
                unfollow.append(showID)
            }
        }
        return (follow.sorted { $0.feedKey < $1.feedKey }, unfollow.sorted())
    }

    /// Where a show of this feed key can be fetched from: the address of its row here (kept
    /// for an episode of it while it wasn't followed), one a snapshot names, then the key as
    /// https and as http. A feed key is
    /// the address without its scheme (`FeedIdentity.key`).
    private func syncFeedURLs(feedKey: String) throws -> [String] {
        var urls: [String] = []
        let kept = try syncRows("SELECT feed_url FROM shows WHERE feed_key = ?;", [.text(feedKey)]) { string(from: $0, column: 0) }
        let range = SyncRecordKey.episodeRange(feedKey: feedKey)
        let snapped = try syncRows("SELECT value FROM sync_fields WHERE field = 'snap' AND record >= ? AND record < ? LIMIT 5;",
                                   [.text(range.from), .text(range.to)]) { statement -> String? in
            guard case .object(let snap)? = try? SyncValue.parse(string(from: statement, column: 0)) else { return nil }
            return snap["feed"]?.stringValue
        }.compactMap { $0 }
        for url in kept + snapped where FeedIdentity.key(for: url) == feedKey && !urls.contains(url) { urls.append(url) }
        if feedKey.hasPrefix("//") {
            for scheme in ["https:", "http:"] where !urls.contains(scheme + feedKey) { urls.append(scheme + feedKey) }
        }
        return urls
    }
}

extension PodcastRepository {
    /// Follows to the shows another device followed and unfollows the ones it
    /// unfollowed, through the repository (feeds fetched, downloads removed). A feed
    /// that couldn't be fetched is named in `failed` and not tried again while it is there.
    /// Returns whether the library changed, and the feeds that failed.
    public func followSyncFollows(skipping failed: Set<String>) async throws -> (changed: Bool, failed: Set<String>) {
        let changes = try await database.syncFollowChanges()
        var changed = false
        var failed = failed
        for showID in changes.unfollow {
            try? await deleteShow(showID: showID, removing: .downloads, followingSync: true)
            changed = true
        }
        for show in changes.follow where !failed.contains(show.feedKey) {
            var followed = false
            for url in show.feedURLs {
                if (try? await importShow(from: url, followingSync: true)) != nil {
                    followed = true
                    break
                }
            }
            if followed { changed = true } else { failed.insert(show.feedKey) }
        }
        // An episode of a show that couldn't be fetched is drawn from its snapshot meanwhile.
        let unfetchable = failed != (await database.syncFeedsUnfetchable)
        await database.setSyncFeedsUnfetchable(failed)
        if changed || unfetchable {
            // What the shows brought: list members drawn from the library now, Up Next's rows.
            try await database.projectEverySyncListAndUpNext()
        }
        return (changed, failed)
    }
}

extension PodcastDatabase {
    func projectEverySyncListAndUpNext() throws {
        try withSyncProjecting {
            try projectSyncLists(nil)
            try projectSyncUpNext()
        }
    }
}
