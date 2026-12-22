// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// The episodes of one show that a host is to tell the reader about: what its feed brought in
/// since the show was last announced. The engine only says which; showing a notification is
/// the host's.
public struct NewEpisodeNotice: Equatable, Sendable {
    public let showID: Int64
    /// Newest published first.
    public let episodeIDs: [Int64]

    public init(showID: Int64, episodeIDs: [Int64]) {
        self.showID = showID
        self.episodeIDs = episodeIDs
    }
}

extension PodcastDatabase {
    /// An episode published longer ago than this is never announced, however lately the feed
    /// brought it in: a feed that reissues its back catalogue under new GUIDs would otherwise
    /// announce all of it.
    public static let newEpisodeNoticeAge: TimeInterval = 7 * 86_400

    static let newEpisodeNoticeSchema = [
        // A show whose new episodes are announced on this device, and the time up to which
        // they have been. In a table of its own, so the setting never touches the show's
        // synced row. Not synced, not in backups, and gone with its show.
        """
        CREATE TABLE IF NOT EXISTS notify_shows (
            show_id INTEGER PRIMARY KEY REFERENCES shows(id) ON DELETE CASCADE,
            since REAL NOT NULL
        );
        """,
    ]

    func notifiesOfNewEpisodes(showID: Int64) throws -> Bool {
        try !syncRows("SELECT 1 FROM notify_shows WHERE show_id = ?;", [.int(showID)]) { _ in true }.isEmpty
    }

    func notifyingShowCount() throws -> Int {
        try syncRows("SELECT COUNT(*) FROM notify_shows n JOIN shows s ON s.id = n.show_id WHERE s.is_subscribed = 1;") {
            Int(sqlite3_column_int64($0, 0))
        }.first ?? 0
    }

    /// Switched on, the show is announced from now: nothing already here is. Switching on a
    /// show that is on already changes nothing.
    func setNotifiesOfNewEpisodes(_ notifies: Bool, showID: Int64, now: Date = Date()) throws {
        guard notifies else {
            try syncRun("DELETE FROM notify_shows WHERE show_id = ?;", [.int(showID)])
            return
        }
        try syncRun(
            "INSERT INTO notify_shows (show_id, since) VALUES (?, ?) ON CONFLICT(show_id) DO NOTHING;",
            [.int(showID), .double(now.timeIntervalSince1970)]
        )
    }

    /// The followed shows that announce.
    func notifyingShowIDs() throws -> Set<Int64> {
        try Set(syncRows("SELECT n.show_id FROM notify_shows n JOIN shows s ON s.id = n.show_id WHERE s.is_subscribed = 1;") {
            sqlite3_column_int64($0, 0)
        })
    }

    /// Several shows at once, in one write. A show already on keeps the time it is announced
    /// from.
    func setNotifiesOfNewEpisodes(_ notifies: Bool, showIDs: [Int64], now: Date = Date()) throws {
        try inTransaction {
            for showID in showIDs {
                try setNotifiesOfNewEpisodes(notifies, showID: showID, now: now)
            }
        }
    }

    /// What there is to announce, and it is taken: each show is marked announced up to `now`,
    /// so nothing is handed out twice, whether or not the host goes on to show it.
    ///
    /// An episode counts where its show is followed and announces, this library first saw it
    /// after the show was last announced, it was published within `newEpisodeNoticeAge`, and
    /// it is neither finished nor hidden.
    func takeNewEpisodeNotices(now: Date = Date()) throws -> [NewEpisodeNotice] {
        try inTransaction {
            let rows = try syncRows(
                """
                SELECT e.show_id, e.id FROM episodes e
                JOIN notify_shows n ON n.show_id = e.show_id
                JOIN shows s ON s.id = e.show_id
                LEFT JOIN hidden_episodes he ON he.episode_id = e.id
                LEFT JOIN listen_states ls ON ls.episode_id = e.id
                WHERE s.is_subscribed = 1
                  AND e.added_at > n.since
                  AND e.published_at >= ?
                  AND he.episode_id IS NULL
                  AND COALESCE(ls.is_played, 0) = 0
                ORDER BY e.show_id, e.published_at DESC, e.id DESC;
                """,
                [.double(now.timeIntervalSince1970 - Self.newEpisodeNoticeAge)]
            ) { (sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1)) }
            try syncRun("UPDATE notify_shows SET since = ?;", [.double(now.timeIntervalSince1970)])

            var notices: [NewEpisodeNotice] = []
            for (showID, episodeID) in rows {
                if let last = notices.last, last.showID == showID {
                    notices[notices.count - 1] = NewEpisodeNotice(showID: showID, episodeIDs: last.episodeIDs + [episodeID])
                } else {
                    notices.append(NewEpisodeNotice(showID: showID, episodeIDs: [episodeID]))
                }
            }
            return notices
        }
    }
}

extension PodcastRepository {
    /// Whether the show's new episodes are announced on this device.
    public func notifiesOfNewEpisodes(showID: Int64) async -> Bool {
        (try? await database.notifiesOfNewEpisodes(showID: showID)) ?? false
    }

    public func setNotifiesOfNewEpisodes(_ notifies: Bool, showID: Int64) async throws {
        try await database.setNotifiesOfNewEpisodes(notifies, showID: showID)
    }

    /// Several shows at once, in one write.
    public func setNotifiesOfNewEpisodes(_ notifies: Bool, showIDs: [Int64]) async throws {
        try await database.setNotifiesOfNewEpisodes(notifies, showIDs: showIDs)
    }

    /// The followed shows whose new episodes are announced on this device.
    public func notifyingShowIDs() async -> Set<Int64> {
        (try? await database.notifyingShowIDs()) ?? []
    }

    /// How many followed shows announce their new episodes.
    public func notifyingShowCount() async -> Int {
        (try? await database.notifyingShowCount()) ?? 0
    }

    /// The new episodes to announce, a show at a time, each handed out once. Call it after a
    /// refresh (and after a sync, so what was finished elsewhere is left out).
    public func takeNewEpisodeNotices(now: Date = Date()) async throws -> [NewEpisodeNotice] {
        try await database.takeNewEpisodeNotices(now: now)
    }
}
