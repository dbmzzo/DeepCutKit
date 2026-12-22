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
    /// Bookmarks were called pins: the table `episode_pins` and its `pin_id`, the list setting
    /// `pins_only`, `recently_deleted_pins`, the sync fields `pin.<id>` and `pins_only`, and the
    /// search index's `pins` column. A library that has them is carried over to the names this
    /// build reads, once, before the schema adds them; a field renamed is unsent, so it is sent
    /// again under its new name. Recently Deleted's kept episodes are written under their new
    /// keys too (`pins` and, from the saved mark's rename, `bookmarked`).
    nonisolated static func carryOverRenamedBookmarkStorage(on db: OpaquePointer) throws {
        try renameTable("episode_pins", to: "episode_bookmarks", on: db)
        if columnExists("pin_id", in: "episode_bookmarks", db: db) {
            try execute(sql: "ALTER TABLE episode_bookmarks RENAME COLUMN pin_id TO bookmark_id;", on: db)
        }
        for name in ["pins_insert", "pins_update"] {
            try execute(sql: "DROP TRIGGER IF EXISTS \(syncGuardPrefix)\(name);", on: db)
        }
        try renameTable("recently_deleted_pins", to: "recently_deleted_bookmarks", on: db)
        if columnExists("pin_id", in: "recently_deleted_bookmarks", db: db) {
            try execute(sql: "ALTER TABLE recently_deleted_bookmarks RENAME COLUMN pin_id TO bookmark_id;", on: db)
        }
        if columnExists("pins_only", in: "episode_lists", db: db) {
            if columnExists("bookmarks_only", in: "episode_lists", db: db) {
                try execute(sql: "ALTER TABLE episode_lists DROP COLUMN pins_only;", on: db)
            } else {
                try execute(sql: "ALTER TABLE episode_lists RENAME COLUMN pins_only TO bookmarks_only;", on: db)
            }
        }
        // The index keeps no text of its own: made again under the new column's name.
        if tableExists("episode_search", in: db), columnExists("pins", in: "episode_search", db: db) {
            try execute(sql: "DROP TABLE episode_search;", on: db)
        }
        if tableExists("recently_deleted", in: db) {
            try execute(sql: """
            UPDATE recently_deleted SET episodes = replace(replace(episodes, '"pins":', '"bookmarks":'), '"bookmarked":', '"saved":')
            WHERE episodes LIKE '%"pins":%' OR episodes LIKE '%"bookmarked":%';
            """, on: db)
        }
        guard tableExists("sync_fields", in: db) else { return }
        let separator = "char(31)"
        let later = "(old.hlc > sync_fields.hlc OR (old.hlc = sync_fields.hlc AND old.device > sync_fields.device))"
        let episodes = "record LIKE 'ep' || \(separator) || '%'"
        // Of two fields for one bookmark, one under each name, the later stamp stands.
        try execute(sql: """
        DELETE FROM sync_fields WHERE \(episodes) AND field >= 'bookmark.' AND field < 'bookmark/'
        AND EXISTS (SELECT 1 FROM sync_fields old WHERE old.record = sync_fields.record
                    AND old.field = 'pin.' || substr(sync_fields.field, 10) AND \(later));
        """, on: db)
        try execute(sql: """
        UPDATE OR IGNORE sync_fields SET field = 'bookmark.' || substr(field, 5), sent = 0
        WHERE \(episodes) AND field >= 'pin.' AND field < 'pin/';
        """, on: db)
        try execute(sql: "DELETE FROM sync_fields WHERE \(episodes) AND field >= 'pin.' AND field < 'pin/';", on: db)
        let lists = "record LIKE 'list' || \(separator) || '%'"
        try execute(sql: """
        DELETE FROM sync_fields WHERE \(lists) AND field = 'bookmarks_only'
        AND EXISTS (SELECT 1 FROM sync_fields old WHERE old.record = sync_fields.record AND old.field = 'pins_only' AND \(later));
        """, on: db)
        try execute(sql: "UPDATE OR IGNORE sync_fields SET field = 'bookmarks_only', sent = 0 WHERE \(lists) AND field = 'pins_only';", on: db)
        try execute(sql: "DELETE FROM sync_fields WHERE \(lists) AND field = 'pins_only';", on: db)
    }

    private nonisolated static func renameTable(_ old: String, to new: String, on db: OpaquePointer) throws {
        guard tableExists(old, in: db) else { return }
        if tableExists(new, in: db) {
            try execute(sql: "DROP TABLE \(old);", on: db)
        } else {
            try execute(sql: "ALTER TABLE \(old) RENAME TO \(new);", on: db)
        }
    }
}
