// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// The keys `retired_row_ids` finds a row by. The table only has to find a row again, so it
/// keeps a digest of the key (SHA-256, in hex), never the key itself: a show's key is its feed's
/// address, which may carry a private feed's token, and should not outlive the show's row.
extension PodcastDatabase {
    /// The stored key for a plain key: a show's feed key, an episode's `retiredEpisodeKey`, a
    /// list's sync id.
    nonisolated static func retiredKey(_ plain: String) -> String {
        SHA256.hash(data: Data(plain.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether a stored key is already a digest: 64 lowercase hex digits. A plain key never is
    /// (a feed key has a dot or a slash, an episode's key a unit separator, a sync id dashes or
    /// a colon).
    nonisolated static func isRetiredKeyDigest(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Notes ids by their stored keys (digests, from `retiredKey` or `retiredEpisodeKey`).
    func retireRowIDs(kind: String, _ entries: [(key: String, id: Int64)]) throws {
        for entry in entries {
            try syncRun("INSERT OR REPLACE INTO retired_row_ids (kind, key, id) VALUES (?, ?, ?);",
                        [.text(kind), .text(entry.key), .int(entry.id)])
        }
    }

    /// A library from before the keys were digests holds them plain: each is rewritten as its
    /// digest, once. Run on open; with nothing plain it reads one row and writes nothing.
    nonisolated static func digestRetiredRowKeys(on db: OpaquePointer) throws {
        guard tableExists("retired_row_ids", in: db) else { return }
        var rows: [(kind: String, key: String, id: Int64)] = []
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT kind, key, id FROM retired_row_ids;", -1, &statement, nil) == SQLITE_OK else {
            throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db))) }
            guard let kind = sqlite3_column_text(statement, 0), let key = sqlite3_column_text(statement, 1) else { continue }
            let plain = String(cString: key)
            if isRetiredKeyDigest(plain) { continue }
            rows.append((String(cString: kind), plain, sqlite3_column_int64(statement, 2)))
        }
        guard !rows.isEmpty else { return }
        for row in rows {
            var write: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE OR REPLACE retired_row_ids SET key = ? WHERE kind = ? AND key = ?;", -1, &write, nil) == SQLITE_OK else {
                throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_text(write, 1, retiredKey(row.key), -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(write, 2, row.kind, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(write, 3, row.key, -1, SQLITE_TRANSIENT)
            let done = sqlite3_step(write)
            sqlite3_finalize(write)
            guard done == SQLITE_DONE else { throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db))) }
        }
    }
}
