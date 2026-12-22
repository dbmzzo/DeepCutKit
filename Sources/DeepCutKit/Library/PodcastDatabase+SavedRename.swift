// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

extension PodcastDatabase {
    /// An episode's saved mark was stored as a favourite, then a bookmark: `episodes.is_favorite`,
    /// the list setting `bookmarked_only`, the sync fields `bm` and `bookmarked_only`, and the
    /// starting list `system:bookmarked`, titled "Bookmarked". A library that has them is carried
    /// over to the names this build reads, once, before the schema adds them; a field renamed is
    /// unsent, so it is sent again under its new name.
    nonisolated static func carryOverRenamedSavedStorage(on db: OpaquePointer) throws {
        if columnExists("is_favorite", in: "episodes", db: db) {
            if columnExists("is_saved", in: "episodes", db: db) {
                try execute(sql: "ALTER TABLE episodes DROP COLUMN is_favorite;", on: db)
            } else {
                try execute(sql: "ALTER TABLE episodes RENAME COLUMN is_favorite TO is_saved;", on: db)
            }
        }
        for name in ["favorite_insert", "favorite_update"] {
            try execute(sql: "DROP TRIGGER IF EXISTS \(syncGuardPrefix)\(name);", on: db)
        }
        if columnExists("bookmarked_only", in: "episode_lists", db: db) {
            if columnExists("saved_only", in: "episode_lists", db: db) {
                try execute(sql: "ALTER TABLE episode_lists DROP COLUMN bookmarked_only;", on: db)
            } else {
                try execute(sql: "ALTER TABLE episode_lists RENAME COLUMN bookmarked_only TO saved_only;", on: db)
            }
        }
        let oldList = "system:bookmarked", newList = DefaultEpisodeList.saved.syncID
        if tableExists("episode_lists", in: db) {
            try execute(sql: """
            UPDATE episode_lists SET title = CASE WHEN title = 'Bookmarked' THEN 'Saved' ELSE title END,
                sync_id = '\(newList)'
            WHERE sync_id = '\(oldList)'
              AND NOT EXISTS (SELECT 1 FROM episode_lists WHERE sync_id = '\(newList)');
            """, on: db)
        }
        guard tableExists("sync_fields", in: db) else { return }
        let separator = "char(31)"
        try renameSyncField(from: "bm", to: "saved", inRecordsLike: "'ep' || \(separator) || '%'", on: db)
        try renameSyncField(from: "bookmarked_only", to: "saved_only", inRecordsLike: "'list' || \(separator) || '%'", on: db)
        try renameSyncField(from: "src.\(oldList)", to: "src.\(newList)", inRecordsLike: "'list' || \(separator) || '%'", on: db)
        // The starting list's own record, its title with it.
        try execute(sql: """
        UPDATE OR IGNORE sync_fields SET record = 'list' || \(separator) || '\(newList)', sent = 0
        WHERE record = 'list' || \(separator) || '\(oldList)';
        """, on: db)
        try execute(sql: "DELETE FROM sync_fields WHERE record = 'list' || \(separator) || '\(oldList)';", on: db)
        try execute(sql: """
        UPDATE sync_fields SET value = '"Saved"', sent = 0
        WHERE record = 'list' || \(separator) || '\(newList)' AND field = 'title' AND value = '"Bookmarked"';
        """, on: db)
    }

    /// Of two fields, one under each name, the later stamp stands, as in any merge.
    private nonisolated static func renameSyncField(from old: String, to new: String, inRecordsLike pattern: String, on db: OpaquePointer) throws {
        let later = "(old.hlc > sync_fields.hlc OR (old.hlc = sync_fields.hlc AND old.device > sync_fields.device))"
        try execute(sql: """
        DELETE FROM sync_fields WHERE record LIKE \(pattern) AND field = '\(new)'
        AND EXISTS (SELECT 1 FROM sync_fields old WHERE old.record = sync_fields.record AND old.field = '\(old)' AND \(later));
        """, on: db)
        try execute(sql: """
        UPDATE OR IGNORE sync_fields SET field = '\(new)', sent = 0 WHERE record LIKE \(pattern) AND field = '\(old)';
        """, on: db)
        try execute(sql: "DELETE FROM sync_fields WHERE record LIKE \(pattern) AND field = '\(old)';", on: db)
    }
}
