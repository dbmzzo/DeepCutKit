// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Where an episode stands, as sync reads its fields: under its show's cut, its play count
/// the sum of every device's own.
struct SyncEpisodeFacts: Hashable, Sendable {
    var isPlayed: Bool
    /// nil where no position reads as set.
    var position: Double?
    var isSaved: Bool
    var isHidden: Bool
    var playCount: Int64
    /// When it was last heard, in seconds since 1970; nil if never (or cleared).
    var lastPlayed: Double?

    init(isPlayed: Bool = false, position: Double? = nil, isSaved: Bool = false,
                isHidden: Bool = false, playCount: Int64 = 0, lastPlayed: Double? = nil) {
        self.isPlayed = isPlayed
        self.position = position
        self.isSaved = isSaved
        self.isHidden = isHidden
        self.playCount = playCount
        self.lastPlayed = lastPlayed
    }
}

/// The episode facts and a show's follow in sync: the record shapes, the operations
/// that write them (what each writes and what it is put past) and the read rules (the cut,
/// the summed play count). One record whether or not the show is followed, so an
/// audition's place and save are these same fields.
///
/// | Record | Fields |
/// |---|---|
/// | `show <feed>` | `sub` bool; `cut` the stamp of its last unfollow, which clears its episodes' `played`, `pos` and `hidden` |
/// | `ep <feed> <guid>` | `played` bool; `pos` seconds; `saved` bool; `hidden` bool; `pc.<device>` that device's plays; `bookmark.<id>` a bookmark |
///
/// The library's own tables are their projections (PodcastDatabase+SyncProjection.swift).
extension PodcastDatabase {
    enum SyncEpisodeField {
        static let played = "played"
        static let position = "pos"
        static let saved = "saved"
        static let hidden = "hidden"
        /// A device's play count is `pc.<device id>`.
        static let playCountPrefix = "pc."
        /// When the episode was last heard (it syncs, so Recently Listened
        /// and Started agree across devices). Its value is a stamp: a play writes its own, so
        /// the later play is the later stamp and the one merge keeps the latest time (a
        /// max-join). Not cut by an unfollow: history outlives a follow, as play
        /// counts do.
        static let lastPlayed = "lp"
        /// The fields a show's unfollow clears (by its cut). Not the saved mark, nor a bookmark
        /// (`SyncBookmarkField`): what the reader marked outlives the follow.
        static let cut: [String] = [played, position, hidden]
    }

    enum SyncShowField {
        /// Stored name: the field is `sub`, from when following was called subscribing.
        static let followed = "sub"
        static let cut = "cut"
        /// The speed the show keeps for itself: a number, or null once taken away. Not cut by
        /// an unfollow, so the show has it again when it is followed again.
        static let speed = "speed"
    }

    // MARK: Read rules

    /// The stamp of the show's latest unfollow (zero if never).
    func syncShowCut(feedKey: String) throws -> SyncStamp {
        // A cut whose value can't be read (held from before such values were refused) reads as
        // its own stamp, never as no cut.
        guard let field = try syncField(.show(feedKey: feedKey), SyncShowField.cut) else { return .zero }
        return field.value.stampValue ?? field.stamp
    }

    func syncIsFollowed(feedKey: String) throws -> Bool {
        try syncField(.show(feedKey: feedKey), SyncShowField.followed)?.value.boolValue ?? false
    }

    /// An episode's facts. While its show isn't followed, a place, a finish or a hidden mark
    /// stamped no later than the show's cut reads as never set: unfollowing hides them by
    /// comparison, not by writing to each. Followed again, the cut isn't read and they show as
    /// they were: unfollowing hides, it doesn't clear.
    /// A saved mark is not cut (nor a bookmark, nor when it was last heard): what the reader marked
    /// stays. Play counts are not cut; the count is the sum of the devices' own.
    func syncEpisodeFacts(feedKey: String, guid: String) throws -> SyncEpisodeFacts {
        let record = SyncRecordKey.episode(feedKey: feedKey, guid: guid).storageKey
        let show = SyncRecordKey.show(feedKey: feedKey).storageKey
        var facts = SyncEpisodeFacts()
        let rows = try syncRows("""
        WITH cut(h, d) AS (
            SELECT COALESCE(MAX(COALESCE(json_extract(value, '$[0]'), hlc)), 0), COALESCE(MAX(COALESCE(json_extract(value, '$[1]'), device)), 0)
            FROM sync_fields WHERE record = ?2 AND field = 'cut'
              AND NOT EXISTS (SELECT 1 FROM sync_fields f WHERE f.record = ?2 AND f.field = 'sub' AND f.value = 'true')
        )
        SELECT field, value FROM sync_fields, cut
        WHERE record = ?1 AND (field = 'saved' OR (field IN ('played', 'pos', 'hidden') AND (hlc, device) > (cut.h, cut.d)));
        """, [.text(record), .text(show)]) { statement in
            (string(from: statement, column: 0), (try? SyncValue.parse(string(from: statement, column: 1))) ?? .null)
        }
        for (field, value) in rows {
            switch field {
            case SyncEpisodeField.played: facts.isPlayed = value.boolValue ?? false
            case SyncEpisodeField.position: facts.position = value.doubleValue
            case SyncEpisodeField.saved: facts.isSaved = value.boolValue ?? false
            case SyncEpisodeField.hidden: facts.isHidden = value.boolValue ?? false
            default: break
            }
        }
        facts.playCount = try syncRows("""
        SELECT COALESCE(SUM(CAST(value AS INTEGER)), 0) FROM sync_fields
        WHERE record = ? AND field >= 'pc.' AND field < 'pc/';
        """, [.text(record)]) { sqlite3_column_int64($0, 0) }.first ?? 0
        facts.lastPlayed = try syncField(.episode(feedKey: feedKey, guid: guid), SyncEpisodeField.lastPlayed)?.value
            .stampValue.map { PodcastDatabase.syncSeconds(ofHLC: $0.hlc) }
        return facts
    }

    /// An hlc as seconds since 1970 (the library's times).
    nonisolated static func syncSeconds(ofHLC hlc: Int64) -> Double { Double(hlc) / 1_000_000 }

    /// Seconds since 1970 as an hlc (`round(seconds × 10^6)`), as the migration stamps a time.
    nonisolated static func syncHLC(ofSeconds seconds: Double) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        // Clamped before the conversion: a date a backup holds from the far future would trap it.
        // Clamped before the conversion: a date a backup holds from the far future would trap it.
        return SyncStamp.sane(Int64(min(seconds * 1_000_000, Double(SyncStamp.ceiling)).rounded()))
    }

    // MARK: Operations

    /// Writes one fact of an episode, put past its show's cut, so an edit after an unfollow
    /// and a follow again shows whatever the clocks. nil where it already reads so (the app
    /// writes nothing then, as the model's operation isn't offered).
    private func writeEpisodeFact(feedKey: String, guid: String, field: String, value: SyncValue,
                                  unchangedIf current: Bool) throws -> SyncStamp? {
        guard !current else { return nil }
        return try writeSyncFields([(SyncFieldRef(.episode(feedKey: feedKey, guid: guid), field), .value(value))],
                                   past: [SyncFieldRef(.show(feedKey: feedKey), SyncShowField.cut)])
    }

    @discardableResult
    func syncMarkPlayed(feedKey: String, guid: String, _ played: Bool) throws -> SyncStamp? {
        let facts = try syncEpisodeFacts(feedKey: feedKey, guid: guid)
        return try writeEpisodeFact(feedKey: feedKey, guid: guid, field: SyncEpisodeField.played,
                                    value: .bool(played), unchangedIf: facts.isPlayed == played)
    }

    @discardableResult
    func syncSetPosition(feedKey: String, guid: String, _ seconds: Double) throws -> SyncStamp? {
        let facts = try syncEpisodeFacts(feedKey: feedKey, guid: guid)
        return try writeEpisodeFact(feedKey: feedKey, guid: guid, field: SyncEpisodeField.position,
                                    value: .number(seconds), unchangedIf: facts.position == seconds)
    }

    /// Heard now: the place as it stands, and when it was last heard, the write's own stamp
    /// (the player's saves as it plays). The place only where it differs.
    @discardableResult
    func syncHeard(feedKey: String, guid: String, position: Double?) throws -> SyncStamp {
        let record = SyncRecordKey.episode(feedKey: feedKey, guid: guid)
        var writes: [(SyncFieldRef, SyncWrite)] = [(SyncFieldRef(record, SyncEpisodeField.lastPlayed), .ownStamp)]
        if let position, try syncEpisodeFacts(feedKey: feedKey, guid: guid).position != position {
            writes.append((SyncFieldRef(record, SyncEpisodeField.position), .value(.number(position))))
        }
        return try writeSyncFields(writes, past: [SyncFieldRef(.show(feedKey: feedKey), SyncShowField.cut)])
    }

    /// When the episode was last heard set to `seconds` (an Undo, a backup), or cleared (nil:
    /// Clear Progress), as an edit put past the time it replaces. nil where it already reads so.
    @discardableResult
    func syncSetLastPlayed(feedKey: String, guid: String, _ seconds: Double?) throws -> SyncStamp? {
        let record = SyncRecordKey.episode(feedKey: feedKey, guid: guid)
        let current = try syncField(record, SyncEpisodeField.lastPlayed)?.value.stampValue
        let wanted = seconds.map { PodcastDatabase.syncHLC(ofSeconds: $0) }
        guard current?.hlc != wanted else { return nil }
        let value: SyncValue = try wanted.map { .stamp(SyncStamp(hlc: $0, device: try syncDeviceID())) } ?? .null
        return try writeSyncFields([(SyncFieldRef(record, SyncEpisodeField.lastPlayed), .value(value))])
    }

    @discardableResult
    func syncSetSaved(feedKey: String, guid: String, _ on: Bool) throws -> SyncStamp? {
        let facts = try syncEpisodeFacts(feedKey: feedKey, guid: guid)
        return try writeEpisodeFact(feedKey: feedKey, guid: guid, field: SyncEpisodeField.saved,
                                    value: .bool(on), unchangedIf: facts.isSaved == on)
    }

    @discardableResult
    func syncSetHidden(feedKey: String, guid: String, _ hidden: Bool) throws -> SyncStamp? {
        let facts = try syncEpisodeFacts(feedKey: feedKey, guid: guid)
        return try writeEpisodeFact(feedKey: feedKey, guid: guid, field: SyncEpisodeField.hidden,
                                    value: .bool(hidden), unchangedIf: facts.isHidden == hidden)
    }

    /// Starting an episode: its place, and one more play on this device's own count (read as
    /// written, not under the cut: counts outlive a follow). The same write takes it out
    /// of Up Next and adds to this device's listening total.
    @discardableResult
    func syncRecordPlay(feedKey: String, guid: String, position: Double,
                               listened: (seconds: Int64, day: String)? = nil) throws -> SyncStamp {
        let record = SyncRecordKey.episode(feedKey: feedKey, guid: guid)
        let own = SyncEpisodeField.playCountPrefix + String(try syncDeviceID())
        let count = try syncField(record, own)?.value.intValue ?? 0
        // When it was last heard is the play's own stamp (the latest play is the latest stamp).
        var writes: [(SyncFieldRef, SyncWrite)] = [(SyncFieldRef(record, SyncEpisodeField.position), .value(.number(position))),
                                                   (SyncFieldRef(record, own), .value(.int(count + 1))),
                                                   (SyncFieldRef(record, SyncEpisodeField.lastPlayed), .ownStamp)]
        // A play takes the episode out of Up Next, in the same write (the model's `play`).
        let entry = PodcastDatabase.SyncUpNextField.entry + PodcastDatabase.syncListElement(feedKey: feedKey, guid: guid)
        if try syncField(.upNext, entry)?.value.boolValue == true {
            writes.append((SyncFieldRef(.upNext, entry), .value(.bool(false))))
        }
        // The model's `play` counts its listening in the same write (the app records listening
        // apart, as a session ends: `syncRecordListening`).
        var past = [SyncFieldRef(.show(feedKey: feedKey), SyncShowField.cut)]
        if let listened {
            writes += try syncListeningWrites(feedKey: feedKey, seconds: listened.seconds, day: listened.day)
            past.append(SyncFieldRef(.history, SyncListeningField.cut))
        }
        return try writeSyncFields(writes, past: past)
    }

    /// Following: `sub` on, put past the show's cut. The cut stays, but isn't read while the
    /// show is followed: what the unfollow hid shows again.
    @discardableResult
    func syncFollow(feedKey: String) throws -> SyncStamp? {
        guard try !syncIsFollowed(feedKey: feedKey) else { return nil }
        let show = SyncRecordKey.show(feedKey: feedKey)
        return try writeSyncFields([(SyncFieldRef(show, SyncShowField.followed), .value(.bool(true)))],
                                   past: [SyncFieldRef(show, SyncShowField.cut)])
    }

    /// Unfollowing: `sub` off and the cut at the write's own stamp, put past every field of
    /// the show's episodes this device has (play counts aside), so everything it saw is
    /// hidden while the show is gone, even a stamp from a device far ahead.
    @discardableResult
    func syncUnfollow(feedKey: String) throws -> SyncStamp? {
        guard try syncIsFollowed(feedKey: feedKey) else { return nil }
        let show = SyncRecordKey.show(feedKey: feedKey)
        let floor = try greatestEpisodeFieldHLC(feedKey: feedKey, excluding: [SyncEpisodeField.playCountPrefix])
        return try writeSyncFields([(SyncFieldRef(show, SyncShowField.followed), .value(.bool(false))),
                                    (SyncFieldRef(show, SyncShowField.cut), .ownStamp)],
                                   pastHLC: floor)
    }
}

// MARK: A show's own speed

extension PodcastDatabase {
    /// Gives a show a speed of its own, or with nil takes it away.
    func syncSetShowSpeed(showID: Int64, rate: Double?) throws {
        guard let feedURL = try feedURL(forShowID: showID) else { return }
        let ref = SyncFieldRef(.show(feedKey: FeedIdentity.key(for: feedURL)), SyncShowField.speed)
        _ = try writeSyncFields([(ref, .value(rate.map(SyncValue.number) ?? .null))])
    }

    /// The speeds the shows here keep, by show id. A speed this device held before speeds were
    /// fields (`seeding`) becomes one at stamp (1, 0) where the show has none, so anything
    /// written since, here or elsewhere, wins over it.
    func syncShowSpeeds(seeding held: [Int64: Double] = [:]) throws -> [Int64: Double] {
        let shows = try syncRows("SELECT id, feed_url FROM shows;") {
            (id: sqlite3_column_int64($0, 0), feedURL: self.string(from: $0, column: 1))
        }
        var speeds: [Int64: Double] = [:]
        for show in shows {
            let record = SyncRecordKey.show(feedKey: FeedIdentity.key(for: show.feedURL))
            if let rate = held[show.id], try syncField(record, SyncShowField.speed) == nil {
                try syncRun("INSERT OR IGNORE INTO sync_fields (record, field, value, hlc, device, sent) VALUES (?, ?, ?, 1, 0, 0);",
                            [.text(record.storageKey), .text(SyncShowField.speed), .text(SyncValue.number(rate).canonical)])
            }
            if let rate = try syncField(record, SyncShowField.speed)?.value.doubleValue, (0.5 ... 3.0).contains(rate) {
                speeds[show.id] = rate
            }
        }
        return speeds
    }
}
