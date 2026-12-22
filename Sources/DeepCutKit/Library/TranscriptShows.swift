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
    static let transcriptShowSchema = [
        // A show whose downloaded episodes get transcripts made on this device by the automatic
        // run, whether or not it runs for every show. In a table of its own, so the setting
        // never touches the show's synced row. Not synced, not in backups, and gone with its show.
        """
        CREATE TABLE IF NOT EXISTS transcript_shows (
            show_id INTEGER PRIMARY KEY REFERENCES shows(id) ON DELETE CASCADE
        );
        """,
    ]

    func makesTranscripts(showID: Int64) throws -> Bool {
        try !syncRows("SELECT 1 FROM transcript_shows WHERE show_id = ?;", [.int(showID)]) { _ in true }.isEmpty
    }

    func setMakesTranscripts(_ makes: Bool, showID: Int64) throws {
        if makes {
            try syncRun("INSERT INTO transcript_shows (show_id) VALUES (?) ON CONFLICT(show_id) DO NOTHING;", [.int(showID)])
        } else {
            try syncRun("DELETE FROM transcript_shows WHERE show_id = ?;", [.int(showID)])
        }
    }

    /// Whether any show has its transcripts made by itself: the automatic run has work to look
    /// for though the setting for every show is off.
    func hasTranscriptShows() throws -> Bool {
        try !syncRows("SELECT 1 FROM transcript_shows LIMIT 1;") { _ in true }.isEmpty
    }
}

extension PodcastRepository {
    /// Whether the show's downloaded episodes get transcripts made on this device by themselves.
    public func makesTranscripts(showID: Int64) async -> Bool {
        (try? await database.makesTranscripts(showID: showID)) ?? false
    }

    public func setMakesTranscripts(_ makes: Bool, showID: Int64) async throws {
        try await database.setMakesTranscripts(makes, showID: showID)
    }

    public func hasTranscriptShows() async -> Bool {
        (try? await database.hasTranscriptShows()) ?? false
    }
}
