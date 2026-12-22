// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// A bookmark kept inside an episode: a time and, if the reader wrote one, a short note.
public struct EpisodeBookmark: Identifiable, Hashable, Sendable {
    /// Made at random on the device that kept it; the field's name in sync is `bookmark.<id>`.
    public let id: String
    public let episodeID: Int64
    /// Seconds into the episode.
    public var time: Double
    /// Empty when there is none.
    public var note: String
    /// Where the moment ends, when it has been given one (the clip sheet sets it); always
    /// after `time`. A bookmark is a moment; with an end it is a range, which a clip is made from.
    public var end: Double?
    /// When the bookmark was last written (kept, given a note or an end), from its field's stamp:
    /// the order of the list of every bookmark, newest first. Nil for one not yet read back.
    public var keptAt: Date?

    public init(id: String, episodeID: Int64, time: Double, note: String, end: Double? = nil, keptAt: Date? = nil) {
        self.id = id
        self.episodeID = episodeID
        self.time = time
        self.note = note
        self.end = end.flatMap { $0 > time ? $0 : nil }
        self.keptAt = keptAt
    }

    /// How far before the playing time a bookmark saved by a tap is put: you press after you've
    /// heard what you want to keep.
    public static let captureLead: Double = 5

    /// Where a bookmark saved by a tap at `playing` goes: `captureLead` before it, at the start of
    /// the transcript line said then where `lineStarts` (in time order) has one no more than
    /// 15 s earlier, never before the episode's start.
    public static func captureTime(playing: Double, lineStarts: [Double] = []) -> Double {
        let target = max(0, playing - captureLead)
        if let line = lineStarts.last(where: { $0 <= target }), target - line <= 15 { return max(0, line) }
        return target
    }

    /// The most a note holds, in characters.
    public static let noteLimit = 1_000
    /// From how many characters a note being written says how many it has left.
    public static let noteCounterFrom = 900
    /// The most bookmarks one episode takes by a new save, and the most read of one: past it, the
    /// first by time. A bookmark brought back (an Undo, an import) is never refused for it, and
    /// two devices can each add bookmarks before they meet, so an episode may hold more.
    public static let perEpisodeLimit = 200

    /// Whether the bookmark has a note of any words.
    public var hasNote: Bool {
        !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `bookmarks` parted into the ones that keep a row of their own and the unnoted ones gathered
    /// into one line of timecodes, each in the order given: a bookmark with a note keeps its row,
    /// and so does one named in `keeping` (being given a note, or just saved), so it can be
    /// typed in.
    public static func gathered(_ bookmarks: [EpisodeBookmark], keeping: Set<String> = []) -> (rows: [EpisodeBookmark], loose: [EpisodeBookmark]) {
        var rows: [EpisodeBookmark] = []
        var loose: [EpisodeBookmark] = []
        for bookmark in bookmarks {
            if bookmark.hasNote || keeping.contains(bookmark.id) { rows.append(bookmark) } else { loose.append(bookmark) }
        }
        return (rows, loose)
    }

    /// Whether two bookmark times fall in the same whole second, as a timecode shows them: a
    /// second bookmark there is the first again.
    static func sameSecond(_ a: Double, _ b: Double) -> Bool {
        floor(a) == floor(b)
    }

    /// A note as it is kept: trimmed, and cut to `noteLimit`.
    public static func keptNote(_ note: String) -> String {
        String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(noteLimit))
    }
}

/// Where a player stands among an episode's bookmarks. `bookmarks` in time order, as they are read.
public extension EpisodeBookmark {
    /// How long after a bookmark's time its note is the one shown, in seconds.
    static let noteHold: Double = 8

    /// The bookmark nearest `time` and no further from it than `reach`; the earlier of two as near.
    static func nearest(to time: Double, within reach: Double, in bookmarks: [EpisodeBookmark]) -> EpisodeBookmark? {
        var best: EpisodeBookmark?
        for bookmark in bookmarks where abs(bookmark.time - time) <= reach {
            if let held = best, abs(held.time - time) <= abs(bookmark.time - time) { continue }
            best = bookmark
        }
        return best
    }

    /// The bookmark whose note is shown at `time`: the latest with a note that `time` has
    /// reached and not left `noteHold` behind.
    static func noted(at time: Double, in bookmarks: [EpisodeBookmark]) -> EpisodeBookmark? {
        bookmarks.last { !$0.note.isEmpty && $0.time <= time + 0.25 && time < $0.time + noteHold }
    }

    /// The first bookmark after `time`.
    static func next(after time: Double, in bookmarks: [EpisodeBookmark]) -> EpisodeBookmark? {
        bookmarks.first { $0.time > time + 0.5 }
    }

    /// The bookmark before `time`. The one just passed is gone back to while it is three seconds
    /// behind or more, as a chapter's start is; within three seconds of it (just stepped to
    /// it), the step goes to the bookmark before that one, however close, so stepping back twice
    /// goes back twice and a bookmark a second or two earlier isn't passed over. Bookmarks in the same
    /// half second as the one passed are passed with it, as `next` passes them.
    static func previous(before time: Double, in bookmarks: [EpisodeBookmark]) -> EpisodeBookmark? {
        guard let passed = bookmarks.last(where: { $0.time <= time + 0.5 }) else { return nil }
        if time - passed.time >= 3 { return passed }
        return bookmarks.last { $0.time < passed.time - 0.5 }
    }
}

/// What saving a bookmark did.
public struct EpisodeBookmarkSave: Equatable, Sendable {
    /// The bookmark as it is now kept.
    public let bookmark: EpisodeBookmark
    /// The bookmark as it was, where the save landed on one already in that second (and may
    /// have given it a note); nil for a new bookmark.
    public let previous: EpisodeBookmark?

    public init(bookmark: EpisodeBookmark, previous: EpisodeBookmark?) {
        self.bookmark = bookmark
        self.previous = previous
    }

    public var isNew: Bool { previous == nil }
}

/// A bookmark with what it is kept in: a row of the list of every bookmark.
/// How many bookmarks a list's episodes hold, and how many have a note (`bookmarkCount`).
public struct BookmarkCount: Hashable, Sendable {
    public var bookmarks: Int
    public var noted: Int

    public init(bookmarks: Int, noted: Int) {
        self.bookmarks = bookmarks
        self.noted = noted
    }
}

public struct BookmarkEntry: Identifiable, Hashable, Sendable {
    public var bookmark: EpisodeBookmark
    public var episodeTitle: String
    public var showTitle: String
    public var showID: Int64
    public var publishedAt: Date
    /// Whether the episode's show is followed.
    public var isFollowed: Bool
    /// The episode's page, or its audio where that is a plain address with no secret in it.
    public var link: URL?

    public init(bookmark: EpisodeBookmark, episodeTitle: String, showTitle: String, showID: Int64, publishedAt: Date, isFollowed: Bool, link: URL?) {
        self.bookmark = bookmark
        self.episodeTitle = episodeTitle
        self.showTitle = showTitle
        self.showID = showID
        self.publishedAt = publishedAt
        self.isFollowed = isFollowed
        self.link = link
    }

    public var id: String { "\(bookmark.episodeID).\(bookmark.id)" }

    /// Whether `query`'s words are in the bookmark's note, its episode's title or its show's name.
    public func matches(_ query: EpisodeSearchQuery) -> Bool {
        query.matches(title: episodeTitle + "\n" + bookmark.note, showTitle: showTitle)
    }

    /// Whether `query`'s words are in the bookmark's note alone: what Search lists a bookmark by.
    public func noteMatches(_ query: EpisodeSearchQuery) -> Bool {
        !bookmark.note.isEmpty && query.matches(title: bookmark.note, showTitle: "")
    }

    /// A time in an episode as a bookmark's row shows it: "53:31", "1:02:10".
    public static func timecode(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds))
        let (hours, minutes, rest) = (whole / 3_600, whole / 60 % 60, whole % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    /// `entries` as a Markdown citation: each episode in the order it first comes, a bold
    /// heading of its show, its title in quotes and its date, the link on the line under it,
    /// then its bookmarks in time order, each a bullet of its time and note.
    ///
    ///     **The Show**, “Episode Title” (Nov 12, 2026)
    ///     https://example.com/episode
    ///
    ///     - 53:31 — the zeppelin part
    public static func markdown(_ entries: [BookmarkEntry], locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        var order: [Int64] = []
        var byEpisode: [Int64: [BookmarkEntry]] = [:]
        for entry in entries {
            if byEpisode[entry.bookmark.episodeID] == nil { order.append(entry.bookmark.episodeID) }
            byEpisode[entry.bookmark.episodeID, default: []].append(entry)
        }
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale)
        style.timeZone = timeZone
        return order.compactMap { id -> String? in
            guard let bookmarks = byEpisode[id]?.sorted(by: { ($0.bookmark.time, $0.bookmark.id) < ($1.bookmark.time, $1.bookmark.id) }),
                  let first = bookmarks.first else { return nil }
            var lines = ["**\(escaped(first.showTitle))**, “\(escaped(first.episodeTitle))” (\(first.publishedAt.formatted(style)))"]
            if let link = first.link { lines.append(link.absoluteString) }
            lines.append("")
            for entry in bookmarks {
                let note = entry.bookmark.note.replacingOccurrences(of: "\n", with: " ")
                lines.append("- " + timecode(entry.bookmark.time) + (note.isEmpty ? "" : " — " + escaped(note)))
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// Text as Markdown reads it literally: its emphasis, code and link marks escaped.
    private static func escaped(_ text: String) -> String {
        var out = ""
        for character in text {
            if "\\`*_[]".contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }
}

public enum EpisodeBookmarkError: LocalizedError, Equatable, Sendable {
    /// The episode keeps `EpisodeBookmark.perEpisodeLimit` already.
    case full
    /// Only a library episode keeps bookmarks.
    case notInLibrary

    public var errorDescription: String? {
        switch self {
        case .full:
            return String(localized: "This episode has \(EpisodeBookmark.perEpisodeLimit) bookmarks, the most it can hold.", bundle: .module)
        case .notInLibrary:
            return String(localized: "Follow to keep bookmarks in this episode.", bundle: .module)
        }
    }
}

/// Bookmarks in sync (`Docs/SyncModel.md`): each is a field of its episode's record,
/// `bookmark.<id>`, valued `{"t": seconds, "n": note}` (no `n` without a note), or null once
/// removed. Per bookmark the later write wins, as for any field. Not read under the show's cut,
/// as a saved mark isn't: an unfollow leaves them. Projected into `episode_bookmarks` for the
/// episode's row, whether or not its show is followed; written only by the projection.
extension PodcastDatabase {
    enum SyncBookmarkField {
        static let prefix = "bookmark."
        static let time = "t"
        static let note = "n"
        static let end = "e"
    }

    /// One bookmark as its field reads.
    struct SyncBookmark: Hashable, Sendable {
        var id: String
        var time: Double
        var note: String
        var end: Double? = nil
        /// The field's stamp's clock, in the stamp's units (milliseconds × 1000); 0 where unknown.
        var hlc: Int64 = 0

        /// What the field holds: the stamp is the field's, not part of the bookmark.
        var content: SyncBookmark { SyncBookmark(id: id, time: time, note: note, end: end) }
    }

    // MARK: Schema

    nonisolated static func installBookmarksSchema(on db: OpaquePointer) throws {
        try execute(sql: """
        CREATE TABLE IF NOT EXISTS episode_bookmarks (
            episode_id INTEGER NOT NULL REFERENCES episodes(id) ON DELETE CASCADE,
            bookmark_id TEXT NOT NULL,
            time_seconds REAL NOT NULL,
            note TEXT NOT NULL DEFAULT '',
            end_seconds REAL,
            kept_at REAL NOT NULL DEFAULT 0,
            PRIMARY KEY (episode_id, bookmark_id)
        ) WITHOUT ROWID;
        """, on: db)
        // A table made before bookmarks had an end and an order of their own.
        if !columnExists("end_seconds", in: "episode_bookmarks", db: db) {
            try execute(sql: "ALTER TABLE episode_bookmarks ADD COLUMN end_seconds REAL;", on: db)
        }
        if !columnExists("kept_at", in: "episode_bookmarks", db: db) {
            try execute(sql: "ALTER TABLE episode_bookmarks ADD COLUMN kept_at REAL NOT NULL DEFAULT 0;", on: db)
            // Filled in from the fields by the next projection of each episode; until then,
            // read again here so the list of every bookmark has its order at once. The write guard
            // from the last launch is still in place, and is made again after the schema.
            try execute(sql: "DROP TRIGGER IF EXISTS \(syncGuardPrefix)bookmarks_update;", on: db)
            try execute(sql: """
            UPDATE episode_bookmarks SET kept_at = COALESCE((
                SELECT f.hlc / 1000000.0 FROM sync_fields f JOIN episodes e ON e.id = episode_bookmarks.episode_id
                JOIN shows s ON s.id = e.show_id
                WHERE f.record = 'ep' || char(31) || s.feed_key || char(31) || e.guid AND f.field = 'bookmark.' || episode_bookmarks.bookmark_id
            ), 0);
            """, on: db)
        }
    }

    // MARK: Read rule

    /// The episode's bookmarks as its fields read: every `bookmark.` field whose value is a bookmark (a
    /// null is a removal; a value that can't be read is passed over). In time order, then by id.
    func syncEpisodeBookmarks(feedKey: String, guid: String) throws -> [SyncBookmark] {
        let record = SyncRecordKey.episode(feedKey: feedKey, guid: guid).storageKey
        let rows = try syncRows("""
        SELECT field, value, hlc FROM sync_fields WHERE record = ?1 AND field >= 'bookmark.' AND field < 'bookmark/';
        """, [.text(record)]) { statement in
            (string(from: statement, column: 0), string(from: statement, column: 1), sqlite3_column_int64(statement, 2))
        }
        var bookmarks: [SyncBookmark] = []
        for (field, text, hlc) in rows {
            let id = String(field.dropFirst(SyncBookmarkField.prefix.count))
            guard !id.isEmpty, var bookmark = Self.syncBookmark(id: id, value: (try? SyncValue.parse(text)) ?? .null) else { continue }
            bookmark.hlc = hlc
            bookmarks.append(bookmark)
        }
        return bookmarks.sorted { ($0.time, $0.id) < ($1.time, $1.id) }
    }

    nonisolated static func syncBookmark(id: String, value: SyncValue) -> SyncBookmark? {
        guard case .object(let members) = value,
              let time = members[SyncBookmarkField.time]?.doubleValue, time.isFinite, time >= 0 else { return nil }
        // An end that isn't after the start is read as none.
        let end = members[SyncBookmarkField.end]?.doubleValue.flatMap { $0.isFinite && $0 > time ? $0 : nil }
        return SyncBookmark(id: id, time: time, note: members[SyncBookmarkField.note]?.stringValue ?? "", end: end)
    }

    nonisolated static func syncBookmarkValue(time: Double, note: String, end: Double? = nil) -> SyncValue {
        let start = (max(0, time) * 1000).rounded() / 1000
        var members: [String: SyncValue] = [SyncBookmarkField.time: .number(start)]
        let note = EpisodeBookmark.keptNote(note)
        if !note.isEmpty { members[SyncBookmarkField.note] = .string(note) }
        if let end, end.isFinite {
            let kept = (end * 1000).rounded() / 1000
            if kept > start { members[SyncBookmarkField.end] = .number(kept) }
        }
        return .object(members)
    }

    // MARK: Operations

    /// A new bookmark, put past the show's cut, unless one already stands in the same second
    /// (`EpisodeBookmark.sameSecond`) with no note or with this one: then that bookmark is the answer,
    /// given this note where it had none. Refused (`EpisodeBookmarkError.full`) where the episode
    /// holds `perEpisodeLimit` already. The bookmark's id, and whether it is new.
    @discardableResult
    func syncAddBookmark(feedKey: String, guid: String, time: Double, note: String = "", end: Double? = nil,
                    id named: String? = nil) throws -> (id: String, isNew: Bool) {
        try inTransaction {
            let record = SyncRecordKey.episode(feedKey: feedKey, guid: guid)
            let current = try syncEpisodeBookmarks(feedKey: feedKey, guid: guid)
            let kept = EpisodeBookmark.keptNote(note)
            let start = (max(0, time) * 1000).rounded() / 1000
            if let same = current.first(where: {
                EpisodeBookmark.sameSecond($0.time, start) && (kept.isEmpty || $0.note.isEmpty || $0.note == kept)
            }) {
                if !kept.isEmpty, same.note.isEmpty {
                    try syncEditBookmark(feedKey: feedKey, guid: guid, id: same.id, time: same.time, note: kept, end: same.end)
                }
                return (same.id, false)
            }
            guard current.count < EpisodeBookmark.perEpisodeLimit else { throw EpisodeBookmarkError.full }
            // `named` is the conformance harness's, which names its bookmarks.
            var id = named ?? Self.newBookmarkID()
            while named == nil, try syncField(record, SyncBookmarkField.prefix + id) != nil { id = Self.newBookmarkID() }
            try writeSyncFields([(SyncFieldRef(record, SyncBookmarkField.prefix + id), .value(Self.syncBookmarkValue(time: time, note: note, end: end)))],
                                past: [SyncFieldRef(.show(feedKey: feedKey), SyncShowField.cut)])
            return (id, true)
        }
    }

    /// A live bookmark's time, note and end set (an edit), put past the show's cut. nil where it
    /// already reads so, or where the bookmark reads as none: an edit never brings back a bookmark
    /// removed meanwhile (a note committed as its row is deleted).
    @discardableResult
    func syncEditBookmark(feedKey: String, guid: String, id: String, time: Double, note: String, end: Double? = nil) throws -> SyncStamp? {
        try inTransaction {
            let value = Self.syncBookmarkValue(time: time, note: note, end: end)
            guard let live = try syncEpisodeBookmarks(feedKey: feedKey, guid: guid).first(where: { $0.id == id }),
                  Self.syncBookmarkValue(time: live.time, note: live.note, end: live.end) != value else { return nil }
            return try writeSyncFields([(SyncFieldRef(.episode(feedKey: feedKey, guid: guid), SyncBookmarkField.prefix + id), .value(value))],
                                       past: [SyncFieldRef(.show(feedKey: feedKey), SyncShowField.cut)])
        }
    }

    /// A bookmark written whole whether or not it is there: one removed set back (an Undo, an
    /// import, a new GUID's carry), put past the show's cut. Never refused for the episode's
    /// count. nil where it already reads so.
    @discardableResult
    func syncUpdateBookmark(feedKey: String, guid: String, id: String, time: Double, note: String, end: Double? = nil) throws -> SyncStamp? {
        try inTransaction {
            let value = Self.syncBookmarkValue(time: time, note: note, end: end)
            if let live = try syncEpisodeBookmarks(feedKey: feedKey, guid: guid).first(where: { $0.id == id }),
               Self.syncBookmarkValue(time: live.time, note: live.note, end: live.end) == value {
                return nil
            }
            return try writeSyncFields([(SyncFieldRef(.episode(feedKey: feedKey, guid: guid), SyncBookmarkField.prefix + id), .value(value))],
                                       past: [SyncFieldRef(.show(feedKey: feedKey), SyncShowField.cut)])
        }
    }

    /// A bookmark removed: its field null, put past the show's cut. nil where it reads as none.
    @discardableResult
    func syncRemoveBookmark(feedKey: String, guid: String, id: String) throws -> SyncStamp? {
        guard try syncEpisodeBookmarks(feedKey: feedKey, guid: guid).contains(where: { $0.id == id }) else { return nil }
        return try writeSyncFields([(SyncFieldRef(.episode(feedKey: feedKey, guid: guid), SyncBookmarkField.prefix + id), .value(.null))],
                                   past: [SyncFieldRef(.show(feedKey: feedKey), SyncShowField.cut)])
    }

    /// Twelve hex digits, at random.
    nonisolated static func newBookmarkID() -> String {
        (0..<6).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    // MARK: Projection

    /// Writes the episode's bookmarks, as its fields read, into `episode_bookmarks` for each of
    /// its library rows. Inside a projection.
    func projectEpisodeBookmarks(feedKey: String, guid: String, episodeIDs: [Int64]) throws {
        guard !episodeIDs.isEmpty else { return }
        let bookmarks = try syncEpisodeBookmarks(feedKey: feedKey, guid: guid)
        let notes = bookmarks.map(\.note).filter { !$0.isEmpty }.sorted()
        for id in episodeIDs {
            let notesWere = try syncRows("SELECT note FROM episode_bookmarks WHERE episode_id = ? AND note != '' ORDER BY note;", [.int(id)]) {
                self.string(from: $0, column: 0)
            }
            try syncRun("DELETE FROM episode_bookmarks WHERE episode_id = ?;", [.int(id)])
            for bookmark in bookmarks {
                try syncRun("""
                INSERT INTO episode_bookmarks (episode_id, bookmark_id, time_seconds, note, end_seconds, kept_at) VALUES (?, ?, ?, ?, ?, ?);
                """, [.int(id), .text(bookmark.id), .double(bookmark.time), .text(bookmark.note),
                      bookmark.end.map { SyncBind.double($0) } ?? .double(nil), .double(Double(bookmark.hlc) / 1_000_000)])
            }
            // The notes are in the search index: an episode whose notes changed is indexed again.
            if notes != notesWere {
                try syncRun("UPDATE episodes SET search_index_version = 0 WHERE id = ?;", [.int(id)])
                _ = try? indexEpisodesForSearch(episodeID: id)
            }
        }
    }

    // MARK: The library's side

    /// A library episode's bookmarks, in time order: the first `limit` by time
    /// (`EpisodeBookmark.perEpisodeLimit` unless given; nil for every one).
    public func episodeBookmarks(episodeID: Int64, limit: Int? = EpisodeBookmark.perEpisodeLimit) throws -> [EpisodeBookmark] {
        try syncRows("""
        SELECT bookmark_id, time_seconds, note, end_seconds, kept_at FROM episode_bookmarks WHERE episode_id = ?
        ORDER BY time_seconds, bookmark_id LIMIT ?;
        """, [.int(episodeID), .int(Int64(limit ?? -1))]) { statement in
            Self.bookmark(from: statement, episodeID: episodeID, columns: 0)
        }
    }

    /// A bookmark from five columns from `first`: id, time, note, end, kept-at.
    nonisolated private static func bookmark(from statement: OpaquePointer?, episodeID: Int64, columns first: Int32) -> EpisodeBookmark {
        let end = sqlite3_column_type(statement, first + 3) == SQLITE_NULL ? nil : sqlite3_column_double(statement, first + 3)
        let kept = sqlite3_column_double(statement, first + 4)
        return EpisodeBookmark(
            id: sqlite3_column_text(statement, first).map { String(cString: $0) } ?? "",
            episodeID: episodeID,
            time: sqlite3_column_double(statement, first + 1),
            note: sqlite3_column_text(statement, first + 2).map { String(cString: $0) } ?? "",
            end: end,
            keptAt: kept > 0 ? Date(timeIntervalSince1970: kept) : nil
        )
    }

    /// Every library episode's bookmarks with what they are kept in, the most recently written
    /// first; of `episodeIDs` alone where given. Each episode's first
    /// `EpisodeBookmark.perEpisodeLimit` by time, as `episodeBookmarks` reads them.
    public func bookmarkEntries(episodeIDs: Set<Int64>? = nil) throws -> [BookmarkEntry] {
        let only = episodeIDs.map { ids in
            ids.isEmpty ? "AND 0" : "AND p.episode_id IN (\(ids.map(String.init).joined(separator: ", ")))"
        } ?? ""
        return try syncRows("""
        SELECT p.episode_id, p.bookmark_id, p.time_seconds, p.note, p.end_seconds, p.kept_at,
               e.title, s.title, s.id, e.published_at, s.is_subscribed, e.link_url, e.audio_url
        FROM (
            SELECT *, ROW_NUMBER() OVER (PARTITION BY episode_id ORDER BY time_seconds, bookmark_id) AS place FROM episode_bookmarks
        ) p
        JOIN episodes e ON e.id = p.episode_id JOIN shows s ON s.id = e.show_id
        WHERE p.place <= ? \(only)
        ORDER BY p.kept_at DESC, p.episode_id, p.time_seconds, p.bookmark_id;
        """, [.int(Int64(EpisodeBookmark.perEpisodeLimit))]) { statement in
            BookmarkEntry(
                bookmark: Self.bookmark(from: statement, episodeID: sqlite3_column_int64(statement, 0), columns: 1),
                episodeTitle: string(from: statement, column: 6),
                showTitle: string(from: statement, column: 7),
                showID: sqlite3_column_int64(statement, 8),
                publishedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 9)),
                isFollowed: sqlite3_column_int(statement, 10) != 0,
                link: Self.firstURL(optionalString(from: statement, column: 11), optionalString(from: statement, column: 12))
            )
        }
    }

    /// Every library episode's bookmarks, the most recently written first, `limit` at most.
    func allEpisodeBookmarks(limit: Int = 500) throws -> [EpisodeBookmark] {
        Array(try bookmarkEntries().prefix(limit).map(\.bookmark))
    }

    private func bookmarkEpisodeKey(_ episodeID: Int64) throws -> (feedKey: String, guid: String) {
        guard episodeID > 0, let key = try syncEpisodeKey(episodeID: episodeID) else { throw EpisodeBookmarkError.notInLibrary }
        return key
    }

    /// Saves a bookmark at `time` in an episode, by its row, and projects it: a new bookmark, or the one
    /// already in that second (`syncAddBookmark`), given the note where it had none.
    public func saveEpisodeBookmark(episodeID: Int64, at time: Double, note: String = "", end: Double? = nil) throws -> EpisodeBookmarkSave {
        let key = try bookmarkEpisodeKey(episodeID)
        return try inTransaction {
            let before = try episodeBookmarks(episodeID: episodeID, limit: nil)
            try writeKeptSnapshotIfNeeded(feedKey: key.feedKey, guid: key.guid, marking: true)
            let saved = try syncAddBookmark(feedKey: key.feedKey, guid: key.guid, time: time, note: note, end: end)
            try projectSyncRecords([.episode(feedKey: key.feedKey, guid: key.guid)])
            let bookmark = try episodeBookmarks(episodeID: episodeID, limit: nil).first { $0.id == saved.id }
                ?? EpisodeBookmark(id: saved.id, episodeID: episodeID, time: time, note: EpisodeBookmark.keptNote(note), end: end)
            return EpisodeBookmarkSave(bookmark: bookmark, previous: saved.isNew ? nil : before.first { $0.id == saved.id } ?? bookmark)
        }
    }

    /// Keeps a bookmark at `time` in an episode, by its row: `saveEpisodeBookmark`'s bookmark.
    @discardableResult
    public func addEpisodeBookmark(episodeID: Int64, at time: Double, note: String = "", end: Double? = nil) throws -> EpisodeBookmark {
        try saveEpisodeBookmark(episodeID: episodeID, at: time, note: note, end: end).bookmark
    }

    /// Sets a bookmark's time, note and end as `bookmark` has them, where it is still kept. Whether it
    /// was: a bookmark removed meanwhile stays removed.
    @discardableResult
    public func updateEpisodeBookmark(_ bookmark: EpisodeBookmark) throws -> Bool {
        let key = try bookmarkEpisodeKey(bookmark.episodeID)
        return try inTransaction {
            guard try syncEpisodeBookmarks(feedKey: key.feedKey, guid: key.guid).contains(where: { $0.id == bookmark.id }) else { return false }
            try syncEditBookmark(feedKey: key.feedKey, guid: key.guid, id: bookmark.id, time: bookmark.time, note: bookmark.note, end: bookmark.end)
            try projectSyncRecords([.episode(feedKey: key.feedKey, guid: key.guid)])
            return true
        }
    }

    /// Writes `bookmark` back as it is, whether or not it is still kept: an Undo of a removal or an
    /// edit. Never refused for the episode's count.
    public func restoreEpisodeBookmark(_ bookmark: EpisodeBookmark) throws {
        let key = try bookmarkEpisodeKey(bookmark.episodeID)
        try inTransaction {
            try syncUpdateBookmark(feedKey: key.feedKey, guid: key.guid, id: bookmark.id, time: bookmark.time, note: bookmark.note, end: bookmark.end)
            try projectSyncRecords([.episode(feedKey: key.feedKey, guid: key.guid)])
        }
    }

    /// Removes the bookmark. `keeping` puts it in Recently Deleted first (a reader's delete; not a
    /// bookmark just saved and taken back by its own Undo).
    public func removeEpisodeBookmark(_ bookmark: EpisodeBookmark, keeping: Bool = false) throws {
        let key = try bookmarkEpisodeKey(bookmark.episodeID)
        try inTransaction {
            let entry = keeping ? try keepRecentlyDeletedBookmark(bookmark) : nil
            let stamp = try syncRemoveBookmark(feedKey: key.feedKey, guid: key.guid, id: bookmark.id)
            if let entry, let stamp { try markRecentlyDeletedBookmarkThrough(entry, stamp: stamp) }
            try projectSyncRecords([.episode(feedKey: key.feedKey, guid: key.guid)])
        }
    }

    /// The notes of the bookmarks kept in each of `episodeIDs`, in time order; an episode with
    /// none noted isn't in the answer.
    func bookmarkNotes(episodeIDs: [Int64]) throws -> [Int64: [String]] {
        var notes: [Int64: [String]] = [:]
        for id in episodeIDs {
            let found = try syncRows("SELECT note FROM episode_bookmarks WHERE episode_id = ? AND note != '' ORDER BY time_seconds, bookmark_id;", [.int(id)]) {
                self.string(from: $0, column: 0)
            }
            if !found.isEmpty { notes[id] = found }
        }
        return notes
    }

    /// The transcripts kept for each of `episodeIDs` (the publisher's, and one made here),
    /// for quoting where a find matched; an episode with none isn't in the answer.
    func storedTranscripts(episodeIDs: [Int64]) throws -> [Int64: [EpisodeTranscript]] {
        var found: [Int64: [EpisodeTranscript]] = [:]
        for id in episodeIDs {
            let rows = try syncRows("SELECT is_timed, cues FROM episode_transcripts WHERE episode_id = ? ORDER BY source_url LIKE 'generated:%', source_url;", [.int(id)]) { statement -> EpisodeTranscript? in
                guard let cues = try? JSONDecoder().decode([TranscriptCue].self, from: Data(self.string(from: statement, column: 1).utf8))
                else { return nil }
                return EpisodeTranscript(cues: cues, isTimed: sqlite3_column_int(statement, 0) != 0)
            }.compactMap { $0 }
            if !rows.isEmpty { found[id] = rows }
        }
        return found
    }

    // MARK: Backups

    /// Every library episode's bookmarks, for the listening backup.
    func loadBookmarksForExport() throws -> [ListeningDataBackup.BookmarkRow] {
        try syncRows("""
        SELECT s.feed_url, e.guid, m.bookmark_id, m.time_seconds, m.note, m.end_seconds
        FROM episode_bookmarks m JOIN episodes e ON e.id = m.episode_id JOIN shows s ON s.id = e.show_id
        ORDER BY s.feed_url COLLATE NOCASE ASC, e.guid COLLATE NOCASE ASC, m.time_seconds ASC, m.bookmark_id ASC;
        """) { statement in
            let note = string(from: statement, column: 4)
            return ListeningDataBackup.BookmarkRow(feedURL: string(from: statement, column: 0),
                                                 episodeGUID: string(from: statement, column: 1),
                                                 id: string(from: statement, column: 2),
                                                 seconds: sqlite3_column_double(statement, 3),
                                                 note: note.isEmpty ? nil : note,
                                                 end: sqlite3_column_type(statement, 5) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 5))
        }
    }

    /// A backup's bookmark, added where the episode has none of that id: added, never taken
    /// away, as a backup's saved marks are, and never refused for the episode's count. A bookmark
    /// removed after the backup was made (`exportedAt`; its field null under a later stamp)
    /// stays removed. Whether it was added.
    func importBookmark(episodeID: Int64, id: String, time: Double, note: String, end: Double? = nil, exportedAt: Date? = nil) throws -> Bool {
        guard let key = try syncEpisodeKey(episodeID: episodeID) else { return false }
        guard !(try syncEpisodeBookmarks(feedKey: key.feedKey, guid: key.guid)).contains(where: { $0.id == id }) else { return false }
        if let field = try syncField(.episode(feedKey: key.feedKey, guid: key.guid), SyncBookmarkField.prefix + id),
           field.value == .null,
           Double(field.stamp.hlc) / 1_000_000 >= (exportedAt ?? .distantPast).timeIntervalSince1970 {
            return false
        }
        try inTransaction {
            try syncUpdateBookmark(feedKey: key.feedKey, guid: key.guid, id: id, time: time, note: note, end: end)
            try projectSyncRecords([.episode(feedKey: key.feedKey, guid: key.guid)])
        }
        return true
    }

    // MARK: The projection check

    /// Where `episode_bookmarks` differs from what the fields read, for every library episode.
    func syncBookmarkMismatches() throws -> [String] {
        var out: [String] = []
        let episodes = try syncRows("""
        SELECT e.id, s.feed_key, e.guid FROM episodes e JOIN shows s ON s.id = e.show_id WHERE s.feed_key IS NOT NULL;
        """) { (sqlite3_column_int64($0, 0), string(from: $0, column: 1), string(from: $0, column: 2)) }
        for (id, feed, guid) in episodes {
            let read = try syncEpisodeBookmarks(feedKey: feed, guid: guid).map(\.content)
            let table = try episodeBookmarks(episodeID: id, limit: nil).map { SyncBookmark(id: $0.id, time: $0.time, note: $0.note, end: $0.end) }
            if read != table { out.append("bookmarks of episode \(id) (\(feed) \(guid)): table \(table), fields \(read)") }
        }
        return out
    }
}
