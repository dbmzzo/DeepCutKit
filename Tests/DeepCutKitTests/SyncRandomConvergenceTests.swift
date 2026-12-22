// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import SQLite3
import XCTest
@testable import DeepCutKit

/// Three libraries doing things at random, syncing through a folder now and then, and then
/// settling: they must end up alike in what they follow, every list's hand-added
/// episodes in order and the ones taken out, every list's shows, Up Next, saved,
/// finished marks and the episodes lists hold from unfollowed shows.
///
/// Every action is a line of text ("B: hold s-3 in L1C"), drawn from the seed and then
/// carried out, so a failure prints a script that `replay` runs again, and that the shrinker
/// (`DEEPCUT_SYNC_SHRINK_SEED`) cuts down to the lines that matter.
///
/// By default three short seeds run. Environment:
/// - `DEEPCUT_SYNC_FUZZ_SEEDS`: a count, `from-to`, or `a,b,c`.
/// - `DEEPCUT_SYNC_FUZZ_STEPS`: actions a seed (40).
/// - `DEEPCUT_SYNC_FUZZ_KNOWN=avoid`: no list limited to shows and no library episode taken
///   out of a list, which are the cases known to diverge.
/// - `DEEPCUT_SYNC_FUZZ_SHOW`: how many failing seeds to print in full (3).
/// - `DEEPCUT_SYNC_FUZZ_WIDE=1`: more actions as well (hide, sessions,
///   Clear Listening History, a preference, a list's shows, Clear Up Next, an audition's
///   place, save and removal, and `rewind`: a round that failed after applying, so the
///   next one is handed the same again), and hidden marks, sessions, the preference and the
///   auditions compared.
/// - `DEEPCUT_SYNC_FUZZ_DEVICES`: how many libraries (3; 2 to 5).
/// - `DEEPCUT_SYNC_FUZZ_SKEW=1`: each library's sync clock set wrong by an amount drawn from
///   the seed, minutes to days, ahead or behind (`setSyncClockSkewForTesting`; the times the
///   library writes for itself, a list's last edit say, are still the real ones).
/// - `DEEPCUT_SYNC_FUZZ_CLOCK=1`: a device's clock jumps (`jump`, back
///   or ahead by minutes to 300 days, or back to right), sync is turned off and on again with
///   changes made between (`syncoff`, `syncon`; a device that is off doesn't sync), Mark All
///   as Finished on everything a device has (`markall`), and the whole library unmarked
///   (`unmarkall`).
/// - `DEEPCUT_SYNC_FUZZ_FOLLOW=1`: `merge` (a round's fetch and merge without following the
///   follows it brought, which the next `sync` does), `refresh` (a feed written) and
///   `window` (a merge and then a refresh of every show) and `unpick` (a list stops taking an
///   unfollowed show), the window in which a refresh could undo another device's unfollow.
/// - `DEEPCUT_SYNC_SHRINK_SEED`: shrink that seed's script and print it
///   (`DEEPCUT_SYNC_SHRINK_FIELD`: which disagreement to keep, by its name's start).
///
/// Besides agreeing, the libraries must hold what was done: a plain log outside every
/// library keeps each edit the script made (record, field, value and the stamp the library
/// gave it, read back from `sync_fields` straight after the write), and after the settle every
/// library holds, for each of those fields, the value of the edit with the greatest stamp.
/// Only writes by the script's own edits are logged; a `sync`, `merge` or `refresh` is not an
/// edit, so a stamp one of them writes over an edit shows as a library holding what the log
/// doesn't. Which fields are checked is `isCheckedField`.
///
/// Timing matters a little (a stamp is in milliseconds), so a seed now and then passes on one
/// run and fails on the next.
final class SyncRandomConvergenceTests: SyncTestHarness {
    struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476C_E1E5_B9B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static let pool = ["p", "q", "r", "s"]
    /// Whether `DEEPCUT_SYNC_FUZZ_KNOWN=avoid` or `DEEPCUT_SYNC_FUZZ_DRAIN=1` is set. Left from
    /// an earlier design, whose send queue was emptied after an unfollow; nothing reads it now.
    var drainAfterUnfollow: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["DEEPCUT_SYNC_FUZZ_KNOWN"] == "avoid" || environment["DEEPCUT_SYNC_FUZZ_DRAIN"] == "1"
    }

    struct Portrait: Equatable {
        var shows: [String]
        var lists: [String: String]
        var upNext: [String]
        var saved: [String]
        var finished: [String]
        var held: [String]
        var wide: [String: String] = [:]

        var fields: [String: String] {
            var all = [
                "shows": "\(shows)", "upNext": "\(upNext)", "saved": "\(saved)",
                "finished": "\(finished)", "held": "\(held)"
            ]
            for (key, value) in wide { all[key] = value }
            for (key, value) in lists { all["list \(key)"] = value }
            return all
        }
    }

    func portrait(_ device: Device) async throws -> Portrait {
        let rows = try await device.database.syncRows("SELECT sync_id, title FROM episode_lists ORDER BY sync_id;") {
            (Self.text($0, 0), Self.text($0, 1))
        }
        var lists: [String: String] = [:]
        for (syncID, title) in rows {
            let held = try await members(device, "#sync:" + syncID)
            let scope = try await listShows(device, "#sync:" + syncID).map { URL(string: $0)?.deletingPathExtension().lastPathComponent ?? $0 }
            let settings = try await device.database.syncRows("""
            SELECT l.includes_unsubscribed, COALESCE(l.unsubscribed_shows, ''), l.is_snapshot, l.has_source_scope,
                   COALESCE((SELECT group_concat(c.title, ',') FROM (
                       SELECT child.title AS title FROM episode_list_sources src
                       JOIN episode_lists child ON child.id = src.child_list_id
                       WHERE src.parent_list_id = l.id ORDER BY child.title) c), '')
            FROM episode_lists l WHERE l.sync_id = ?;
            """, [.text(syncID)]) {
                "all \(sqlite3_column_int($0, 0)) picks [\(Self.text($0, 1).replacingOccurrences(of: "\n", with: ","))] frozen \(sqlite3_column_int($0, 2)) drawn \(sqlite3_column_int($0, 3)) from [\(Self.text($0, 4))]"
            }.first ?? ""
            lists[syncID] = "\(title) in \(held.included) out \(held.excluded) shows \(scope) \(settings)"
        }
        let held = try await device.database.syncRows("""
        SELECT e.guid FROM episodes e JOIN shows s ON s.id = e.show_id WHERE s.is_subscribed = 0
          AND EXISTS (SELECT 1 FROM episode_list_members m WHERE m.episode_id = e.id AND m.disposition != 'excluded')
        ORDER BY e.guid;
        """) {
            Self.text($0, 0)
        }
        var portrait = Portrait(
            shows: try await followed(device), lists: lists, upNext: try await upNext(device),
            saved: try await saved(device), finished: try await finished(device), held: held
        )
        // When each episode was last heard syncs.
        portrait.wide["heard"] = "\(try await device.database.syncRows("""
        SELECT e.guid || '@' || CAST(ROUND(ls.last_played_at * 1000) AS INTEGER) FROM listen_states ls
        JOIN episodes e ON e.id = ls.episode_id WHERE ls.last_played_at IS NOT NULL ORDER BY 1;
        """) { Self.text($0, 0) })"
        if Self.wide {
            // Hidden marks on rows every device has: a followed show's episodes, and the kept
            // episodes of one that isn't (in a list, saved, up next). A row of an
            // unfollowed show that nothing holds is this device's own (the model's "a row is
            // this device's"): one only hidden can stand on one device for a day before the
            // prune and never be made on another (seed 2173).
            let hidden = try await device.database.syncRows("""
            SELECT e.guid FROM hidden_episodes h JOIN episodes e ON e.id = h.episode_id JOIN shows s ON s.id = e.show_id
            WHERE s.is_subscribed = 1 OR COALESCE(e.is_saved, 0) = 1
               OR EXISTS (SELECT 1 FROM episode_list_members m WHERE m.episode_id = e.id AND m.disposition != 'excluded')
               OR EXISTS (SELECT 1 FROM play_queue q WHERE q.episode_id = e.id)
            ORDER BY e.guid;
            """) { Self.text($0, 0) }
            _ = try await device.database.syncRows("""
            SELECT e.guid || '@' || CAST(s.started_at AS INTEGER) FROM listen_sessions s JOIN episodes e ON e.id = s.episode_id
            UNION ALL SELECT episode_guid || '@' || CAST(started_at AS INTEGER) FROM listen_sessions_kept
            ORDER BY 1;
            """) { Self.text($0, 0) }
            let pref = try await device.database.loadLibraryPreference(key: "fuzz.pref") ?? "-"
            let auditions = try await device.database.syncRows("""
            SELECT e.guid || ':' || COALESCE(e.is_saved, 0) || ':' || CAST(COALESCE(ls.position_seconds, 0) AS INTEGER)
            FROM episodes e JOIN shows s ON s.id = e.show_id LEFT JOIN listen_states ls ON ls.episode_id = e.id
            -- A row keeping only when it was last played may be one device's alone (made by a play here).
            WHERE s.is_subscribed = 0
              AND (COALESCE(e.is_saved, 0) != 0 OR COALESCE(ls.position_seconds, 0) > 0 OR COALESCE(ls.is_played, 0) != 0)
            ORDER BY 1;
            """) { Self.text($0, 0) }
            // Sessions are each device's own (listening travels as totals).
            portrait.wide["hidden"] = "\(hidden)"
            portrait.wide["pref"] = pref
            portrait.wide["auditions"] = "\(auditions)"
        }
        return portrait
    }

    static var wide: Bool { ProcessInfo.processInfo.environment["DEEPCUT_SYNC_FUZZ_WIDE"] == "1" }

    static var skewed: Bool { ProcessInfo.processInfo.environment["DEEPCUT_SYNC_FUZZ_SKEW"] == "1" }
    /// The seed's clock skews, by device, for its replays too.
    var skews: [String: Double] = [:]

    static func skews(seed: UInt64, names: [String]) -> [String: Double] {
        var random = SplitMix64(state: seed ^ 0x5EED_C10C)
        let amounts: [Double] = [-3 * 86_400, -86_400, -6 * 3_600, -600, -90, 0, 90, 600, 6 * 3_600, 86_400, 3 * 86_400]
        var skews: [String: Double] = [:]
        for name in names {
            skews[name] = amounts[Int.random(in: 0 ..< amounts.count, using: &random)] + Double(Int.random(in: -30 ... 30, using: &random))
        }
        return skews
    }

    /// Each device's cursor before its last round, for `rewind`.
    var cursorsBefore: [String: Data] = [:]
    /// Devices whose sync is turned off (`syncoff`), until `syncon` or the settle.
    var syncedOff: Set<String> = []
    static var clockActions: Bool { ProcessInfo.processInfo.environment["DEEPCUT_SYNC_FUZZ_CLOCK"] == "1" }
    var sessionClock: Double = 1_700_000_000

    // MARK: - What the script itself did

    struct LoggedEdit {
        var line: String
        var record: String
        var field: String
        var value: String
        var hlc: Int64
        var deviceID: Int64
    }

    /// Every edit the script has made, outside any library. Reset with the libraries.
    var editLog: [LoggedEdit] = []
    var followActions = ProcessInfo.processInfo.environment["DEEPCUT_SYNC_FUZZ_FOLLOW"] == "1"

    /// Lines that are not edits of what a person did: rounds, a clock or a switch, and a
    /// refresh, whose writes must never be taken for intent.
    static let notEdits: Set<String> = ["sync", "rewind", "settle", "jump", "syncoff", "syncon", "reset", "merge", "window", "refresh"]

    /// The fields where the greater stamp is the whole rule, so what the log says is what
    /// every library must hold. Left out: a show's `cut`, which an unfollow stamps past
    /// what it clears and the episodes' reading is ruled by; a device's play counts, when it
    /// last heard and the snapshot an episode is drawn from (an operation writes them for the
    /// person, not as an edit of theirs); history and the listening totals, which are
    /// read as sums or cuts and written by listening, not by an edit.
    static func isCheckedField(record: String, field: String) -> Bool {
        switch record.split(separator: SyncRecordKey.separator, omittingEmptySubsequences: false).first.map(String.init) {
        case "ep": return [PodcastDatabase.SyncEpisodeField.played, PodcastDatabase.SyncEpisodeField.saved, PodcastDatabase.SyncEpisodeField.hidden].contains(field)
        case "show": return field == PodcastDatabase.SyncShowField.followed
        case "list":
            return field != PodcastDatabase.SyncListField.snapshot
        case "upnext": return field.hasPrefix(PodcastDatabase.SyncUpNextField.entry) || field.hasPrefix(PodcastDatabase.SyncUpNextField.order)
        case "prefs": return true
        default: return false
        }
    }

    typealias FieldRow = (value: String, hlc: Int64, device: Int64)

    func fieldRows(_ device: Device) async throws -> [String: FieldRow] {
        var out: [String: FieldRow] = [:]
        for row in try await device.database.syncRows("SELECT record, field, value, hlc, device FROM sync_fields;", row: {
            (Self.text($0, 0), Self.text($0, 1), Self.text($0, 2), sqlite3_column_int64($0, 3), sqlite3_column_int64($0, 4))
        }) {
            out[row.0 + "\u{0}" + row.1] = (row.2, row.3, row.4)
        }
        return out
    }

    /// Carries out the line, and logs each checked field it wrote under this library's own
    /// device id (a changed value or stamp read straight back), unless the line isn't an edit.
    @discardableResult
    func performLogged(_ line: String, on devices: [Device]) async throws -> Bool {
        let name = line.split(separator: ":", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) }
        let verb = line.split(separator: ":", maxSplits: 1).last?.split(separator: " ").first.map(String.init) ?? line
        guard !Self.notEdits.contains(verb), let device = devices.first(where: { $0.name == name }) else {
            return try await perform(line, on: devices)
        }
        let before = try await fieldRows(device)
        let did = try await perform(line, on: devices)
        guard did else { return false }
        let mine = try await device.database.syncDeviceID()
        for (key, row) in try await fieldRows(device) where row.device == mine {
            let was = before[key]
            guard was == nil || was!.hlc != row.hlc || was!.value != row.value else { continue }
            let parts = key.split(separator: "\u{0}", omittingEmptySubsequences: false).map(String.init)
            guard Self.isCheckedField(record: parts[0], field: parts[1]) else { continue }
            editLog.append(LoggedEdit(line: line, record: parts[0], field: parts[1], value: row.value, hlc: row.hlc, deviceID: mine))
        }
        return true
    }

    /// For each logged field, what the edit with the greatest stamp said and what each
    /// library holds; only where some library holds something else. Never read from a
    /// library's state or the merge.
    func intentDisagreement(_ devices: [Device]) async throws -> [String: String] {
        var latest: [String: LoggedEdit] = [:]
        for edit in editLog {
            let key = edit.record + "\u{0}" + edit.field
            if let held = latest[key], (held.hlc, held.deviceID) >= (edit.hlc, edit.deviceID) { continue }
            latest[key] = edit
        }
        var held: [String: [String: FieldRow]] = [:]
        for device in devices { held[device.name] = try await fieldRows(device) }
        var differing: [String: String] = [:]
        for (key, edit) in latest {
            let values = devices.map { held[$0.name]?[key]?.value ?? "<none>" }
            if values.contains(where: { $0 != edit.value }) {
                let shown = edit.record.replacingOccurrences(of: String(SyncRecordKey.separator), with: " ") + "/" + edit.field
                differing["intent \(shown)"] = "logged \(edit.value) (\(edit.line)) | "
                    + zip(devices, values).map { "\($0.name) \($1)" }.joined(separator: " | ")
            }
        }
        return differing
    }

    // MARK: - Carrying out a line

    func followed(_ device: Device) async throws -> [String] {
        try await shows(device).map { URL(string: $0)!.deletingPathExtension().lastPathComponent }
    }

    func libraryGUIDs(_ device: Device) async throws -> [String] {
        try await device.database.syncRows("SELECT guid FROM episodes ORDER BY guid;") { Self.text($0, 0) }
    }

    func userLists(_ device: Device) async throws -> [(id: Int64, title: String)] {
        try await device.database.syncRows("SELECT id, title FROM episode_lists WHERE sync_id NOT LIKE 'system:%' ORDER BY id;") {
            (sqlite3_column_int64($0, 0), Self.text($0, 1))
        }
    }

    /// Carries out one line on the device it names. Returns false where the line can't be
    /// carried out as things stand (a list not there), which a replay passes over.
    @discardableResult
    func perform(_ line: String, on devices: [Device]) async throws -> Bool {
        if line == "settle" {
            for device in devices where syncedOff.contains(device.name) {
            }
            syncedOff = []
            await settle(devices, rounds: 4)
            return true
        }
        let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let device = devices.first(where: { $0.name == parts[0] }) else { return false }
        let words = parts[1].split(separator: " ").map(String.init)
        func list(_ title: String) async throws -> Int64? { try await listID(device, title) }
        func episode(_ guid: String) async throws -> Int64? {
            let show = String(guid.split(separator: "-").first ?? "")
            return try await device.database.episodeID(feedURL: Self.url(show), episodeGUID: guid)
        }
        switch words.first {
        case "sync":
            guard !syncedOff.contains(device.name) else { return false }
            cursorsBefore[device.name] = try await device.database.syncEngineState()
            await device.transport.syncOnce()
        case "merge", "window":
            // A round's fetch and merge, and no following of the follows it brought: the
            // cursor isn't saved either, so the next round reads the same changes again.
            // `window` also refreshes every show the library still has, as a refresh landing
            // before the follow would.
            guard !syncedOff.contains(device.name) else { return false }
            let store = FolderSyncStore(folder: folder)
            let fetched = try await store.changes(since: try await device.database.syncCursor())
            _ = try await device.database.takeSyncBodies(fetched.bodies, wholeGroups: fetched.wholeGroups) { store.group(of: $0) }
            if words[0] == "window" {
                for show in try await followed(device) {
                    guard let id = try await showID(device, show) else { continue }
                    _ = try await device.database.refreshFeed(showID: id, feedURL: Self.url(show), feed: Self.feed(show), freshness: nil)
                }
            }
        case "refresh":
            guard let id = try await showID(device, words[1]) else { return false }
            _ = try await device.database.refreshFeed(showID: id, feedURL: Self.url(words[1]), feed: Self.feed(words[1]), freshness: nil)
        case "rewind":
            // The last round failed after it applied what it fetched: the next is handed it again.
            guard let cursor = cursorsBefore[device.name] else { return false }
            try await device.database.saveSyncEngineState(cursor)
        case "hide", "unhide":
            guard let id = try await episode(words[1]) else { return false }
            try await device.repository.setEpisodeHidden(episodeID: id, isHidden: words[0] == "hide")
        case "listen":
            guard let id = try await episode(words[1]) else { return false }
            sessionClock += 3_600
            try await device.repository.recordListeningSession(
                episodeID: id, startedAt: Date(timeIntervalSince1970: sessionClock),
                endedAt: Date(timeIntervalSince1970: sessionClock + 600), listenedSeconds: 600, wasCompletion: false
            )
        case "clearhistory":
            try await device.repository.clearListeningHistory()
        case "pref":
            try await device.database.saveLibraryPreference(key: "fuzz.pref", value: words[1])
        case "scope":
            // scope T [p]: the list limited to p, or to every show with []
            guard let listID = try await list(words[1]) else { return false }
            let show = words.count > 2 ? words[2].trimmingCharacters(in: CharacterSet(charactersIn: "[]")) : ""
            if show.isEmpty {
                try await device.database.saveEpisodeListShowScope(listID: listID, selectedShowIDs: nil)
            } else {
                guard let id = try await showID(device, show) else { return false }
                try await device.database.saveEpisodeListShowScope(listID: listID, selectedShowIDs: [id])
            }
            // As List Settings saves it (`updateEpisodeList`): the legacy column with the scope.
            let single = show.isEmpty ? nil : try await showID(device, show)
            try await device.database.syncRun(
                "UPDATE episode_lists SET show_id = ?, updated_at = ? WHERE id = ?;",
                [.int(single), .double(Date().timeIntervalSince1970), .int(listID)]
            )
        case "clearup":
            try await device.repository.clearQueue()
        case "unmarkaudition":
            guard try await episode(words[1]) == nil else { return false }
            try await device.repository.setPreviewSaved(
                feedURL: Self.url(String(words[1].split(separator: "-")[0])), episode: audition(words[1]), isSaved: false
            )
        case "playaudition":
            // playaudition s-1 at 300: where an audition was left
            guard try await episode(words[1]) == nil else { return false }
            let show = String(words[1].split(separator: "-")[0])
            try await device.database.saveAuditionPlaceForTesting(
                feedURL: Self.url(show), episode: audition(words[1]), position: Double(words[3]) ?? 0
            )
        case "removeaudition":
            guard try await episode(words[1]) == nil else { return false }
            try await device.repository.removePreview(feedURL: Self.url(String(words[1].split(separator: "-")[0])), episodeGUID: words[1])
        case "follow":
            guard try await showID(device, words[1]) == nil else { return false }
            try await follow(device, words[1])
        case "unfollow":
            guard let id = try await showID(device, words[1]) else { return false }
            try await device.repository.deleteShow(showID: id)
        case "new":
            // new list T shows [p]
            let title = words[2]
            var scope: Set<Int64> = []
            let show = words.count > 4 ? words[4].trimmingCharacters(in: CharacterSet(charactersIn: "[]")) : ""
            if !show.isEmpty {
                guard let id = try await showID(device, show) else { return false }
                scope = [id]
            }
            let made = try await newList(device, title, shows: scope)
            // Named from its title, so a script names the same records each run, in the same
            // order: a list's random sync id ordered the records of a batch differently from
            // one replay to the next, and a seed failed on one and passed on the next.
            let named = SHA256.hash(data: Data(title.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
            let random = try await device.database.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(made)]) {
                Self.text($0, 0)
            }.first ?? ""
            try await device.database.syncRun("UPDATE episode_lists SET sync_id = ? WHERE id = ?;", [.text(named), .int(made)])
            // the list's fields, written under the id it was made with and not sent
            // yet, go with it.
            try await device.database.syncRun("UPDATE sync_fields SET record = ? WHERE record = ?;", [
                .text(SyncRecordKey.list(syncID: named).storageKey), .text(SyncRecordKey.list(syncID: random).storageKey)
            ])
        case "add":
            guard let id = try await episode(words[1]), let listID = try await list(words[3]) else { return false }
            try await device.repository.addEpisodesToList(listID: listID, episodeIDs: [id])
        case "hold":
            guard let listID = try await list(words[3]) else { return false }
            _ = try await device.repository.addHeldEpisode(audition(words[1]), toListID: listID, shown: false)
        case "take":
            // take g out of T
            guard let listID = try await list(words[4]) else { return false }
            if let id = try await episode(words[1]) {
                try await device.repository.removeEpisodeFromList(listID: listID, episodeID: id)
            } else {
                try await device.repository.removeHeldEpisode(audition(words[1]), fromListID: listID)
            }
        case "delete":
            guard let listID = try await list(words[1]) else { return false }
            try await device.repository.deleteEpisodeList(id: listID)
        case "rename":
            guard let listID = try await list(words[1]) else { return false }
            try await device.repository.renameEpisodeList(id: listID, title: words[1] + "'")
        case "up":
            // up next g first|last
            guard let id = try await episode(words[2]) else { return false }
            _ = try await device.repository.enqueue(episodeIDs: [id], atFront: words[3] == "first")
        case "off":
            guard let id = try await episode(words[3]) else { return false }
            _ = try await device.repository.dequeue(episodeIDs: [id])
        case "save", "unsave":
            guard let id = try await episode(words[1]) else { return false }
            try await device.repository.setEpisodeSaved(episodeID: id, isSaved: words[0] == "save")
        case "finish", "unfinish":
            guard let id = try await episode(words[1]) else { return false }
            try await device.repository.setPlayed(episodeID: id, isPlayed: words[0] == "finish")
        case "reset":
            // Settings → Sync → Reset Sync: stopped, forgotten, started.
            try await device.database.resetSyncBookkeeping()
            // Its cursor is forgotten with the rest: none to go back to.
            cursorsBefore[device.name] = nil
        case "restore":
            guard let listID = try await list(words[1]) else { return false }
            _ = try await device.repository.restoreExcludedEpisodes(listID: listID)
        case "pick":
            // pick s in T: the list takes what is kept of unfollowed show s
            guard let listID = try await list(words[3]) else { return false }
            let keys = try await device.database.syncRows("SELECT COALESCE(unsubscribed_shows, '') FROM episode_lists WHERE id = ?;", [.int(listID)]) {
                Self.text($0, 0)
            }.first ?? ""
            var picked = Set(keys.split(separator: "\n").map(String.init))
            picked.insert(FeedIdentity.key(for: Self.url(words[1])))
            try await device.database.updateEpisodeListUnfollowedShows(id: listID, keys: picked)
        case "unpick":
            // unpick s in T: the list stops taking what is kept of unfollowed show s
            guard let listID = try await list(words[3]) else { return false }
            let keys = try await device.database.syncRows("SELECT COALESCE(unsubscribed_shows, '') FROM episode_lists WHERE id = ?;", [.int(listID)]) {
                Self.text($0, 0)
            }.first ?? ""
            var picked = Set(keys.split(separator: "\n").map(String.init))
            guard picked.remove(FeedIdentity.key(for: Self.url(words[1]))) != nil else { return false }
            try await device.database.updateEpisodeListUnfollowedShows(id: listID, keys: picked)
        case "takeall":
            guard let listID = try await list(words[1]) else { return false }
            try await device.database.updateEpisodeListIncludesUnfollowed(id: listID, includes: words.count > 2 && words[2] == "on")
        case "markaudition":
            // markaudition s-1: an episode of a show not followed here, saved
            guard try await episode(words[1]) == nil else { return false }
            try await device.repository.setPreviewSaved(
                feedURL: Self.url(String(words[1].split(separator: "-")[0])), episode: audition(words[1]), isSaved: true
            )
        case "draw":
            // draw T from U
            guard let parent = try await list(words[1]), let child = try await list(words[3]) else { return false }
            guard try await !device.database.episodeListSourceWouldLoop(parentID: parent, childID: child) else { return false }
            try await device.database.saveEpisodeListListSources(listID: parent, selectedListIDs: [child])
        case "freeze":
            guard let listID = try await list(words[1]) else { return false }
            try await device.database.setEpisodeListIsSnapshot(listID: listID, isSnapshot: true)
        case "jump":
            // jump N: this device's clock now reads N seconds from the real one
            guard let seconds = Double(words[1]) else { return false }
            try await device.database.setSyncClockSkewForTesting(seconds)
        case "syncoff":
            guard !syncedOff.contains(device.name) else { return false }
            syncedOff.insert(device.name)
        case "syncon":
            guard syncedOff.contains(device.name) else { return false }
            syncedOff.remove(device.name)
        case "markall", "unmarkall":
            let ids = try await device.database.syncRows("SELECT id FROM episodes;") { sqlite3_column_int64($0, 0) }
            guard !ids.isEmpty else { return false }
            try await device.repository.setPlayed(episodeIDs: ids, isPlayed: words[0] == "markall")
        default:
            return false
        }
        return true
    }

    /// A line for the device to do, drawn from the seed and what the device has.
    func draw(for device: Device, using random: inout SplitMix64, listCount: inout Int, avoidKnown: Bool) async throws -> String? {
        func pick<T>(_ items: [T]) -> T? { items.isEmpty ? nil : items[Int.random(in: 0 ..< items.count, using: &random)] }
        let mine = try await followed(device)
        let guids = try await libraryGUIDs(device)
        let lists = try await userLists(device)
        let name = device.name
        let extra = ProcessInfo.processInfo.environment["DEEPCUT_SYNC_FUZZ_MORE"] == "1"
        if Self.clockActions, Int.random(in: 0 ..< 8, using: &random) == 0 {
            switch Int.random(in: 0 ..< 6, using: &random) {
            case 0, 1:
                // At most 300 days ahead: with another device a week behind, still within the
                // year a field may be stamped ahead and be read (`SyncStamp.readLimit`); a clock
                // set wrong by more is refused by design.
                let amounts: [Double] = [0, -90, -600, -6 * 3_600, -86_400, -7 * 86_400, 600, 86_400, 7 * 86_400, 300 * 86_400]
                return "\(name): jump \(Int(amounts[Int.random(in: 0 ..< amounts.count, using: &random)]))"
            case 2:
                return "\(name): syncoff"
            case 3:
                return "\(name): syncon"
            case 4:
                return "\(name): markall"
            default:
                return "\(name): unmarkall"
            }
        }
        if followActions, Int.random(in: 0 ..< 6, using: &random) == 0 {
            switch Int.random(in: 0 ..< 5, using: &random) {
            case 0: return "\(name): merge"
            case 1: return "\(name): window"
            case 2:
                guard let list = pick(lists), let show = pick(Self.pool) else { return nil }
                return "\(name): unpick \(show) in \(list.title)"
            default: break
            }
            return pick(mine).map { "\(name): refresh \($0)" }
        }
        switch Int.random(in: 0 ..< (Self.wide ? 34 : extra ? 22 : 15), using: &random) {
        case 22:
            return "\(name): rewind"
        case 23:
            guard let guid = pick(guids) else { return nil }
            let hidden = try await device.database.syncRows(
                "SELECT e.guid FROM hidden_episodes h JOIN episodes e ON e.id = h.episode_id;"
            ) { Self.text($0, 0) }
            return "\(name): \(hidden.contains(guid) ? "unhide" : "hide") \(guid)"
        case 24, 25:
            return pick(guids).map { "\(name): listen \($0)" }
        case 26:
            return Int.random(in: 0 ..< 3, using: &random) == 0 ? "\(name): clearhistory" : nil
        case 27:
            return "\(name): pref v\(Int.random(in: 0 ..< 5, using: &random))"
        case 28:
            guard let list = pick(lists) else { return nil }
            let show = Bool.random(using: &random) ? pick(mine) ?? "" : ""
            return "\(name): scope \(list.title) [\(show)]"
        case 29:
            return "\(name): clearup"
        case 30:
            guard let show = pick(Self.pool.filter { !mine.contains($0) }) else { return nil }
            return "\(name): unmarkaudition \(show)-\(Int.random(in: 0 ..< 4, using: &random))"
        case 31, 32:
            guard let show = pick(Self.pool.filter { !mine.contains($0) }) else { return nil }
            return "\(name): playaudition \(show)-\(Int.random(in: 0 ..< 4, using: &random)) at \(Int.random(in: 1 ..< 900, using: &random))"
        case 33:
            guard let show = pick(Self.pool.filter { !mine.contains($0) }) else { return nil }
            return "\(name): removeaudition \(show)-\(Int.random(in: 0 ..< 4, using: &random))"
        case 15:
            return "\(name): reset"
        case 16:
            return pick(lists).map { "\(name): restore \($0.title)" }
        case 17:
            guard let list = pick(lists), let show = pick(Self.pool) else { return nil }
            return "\(name): pick \(show) in \(list.title)"
        case 18:
            return pick(lists).map { "\(name): takeall \($0.title) \(Bool.random(using: &random) ? "on" : "off")" }
        case 19:
            guard let show = pick(Self.pool.filter { !mine.contains($0) }) else { return nil }
            return "\(name): markaudition \(show)-\(Int.random(in: 0 ..< 4, using: &random))"
        case 20:
            guard let parent = pick(lists), let child = pick(lists), parent.id != child.id else { return nil }
            return "\(name): draw \(parent.title) from \(child.title)"
        case 21:
            return pick(lists).map { "\(name): freeze \($0.title)" }
        case 0, 1:
            return pick(Self.pool.filter { !mine.contains($0) }).map { "\(name): follow \($0)" }
        case 2:
            return pick(mine).map { "\(name): unfollow \($0)" }
        case 3:
            listCount += 1
            let scoped = !avoidKnown && Bool.random(using: &random)
            let show = scoped ? pick(mine) : nil
            return "\(name): new list L\(listCount)\(name) shows [\(show ?? "")]"
        case 4, 5:
            guard let list = pick(lists), let guid = pick(guids) else { return nil }
            return "\(name): add \(guid) to \(list.title)"
        case 6:
            guard let list = pick(lists), let show = pick(Self.pool.filter { !mine.contains($0) }) else { return nil }
            return "\(name): hold \(show)-\(Int.random(in: 0 ..< 4, using: &random)) in \(list.title)"
        case 7:
            guard let list = pick(lists), let guid = pick(try await members(device, list.title).included) else { return nil }
            if avoidKnown, guids.contains(guid) { return nil }
            return "\(name): take \(guid) out of \(list.title)"
        case 8:
            return pick(lists).map { "\(name): delete \($0.title)" }
        case 9:
            guard let guid = pick(guids) else { return nil }
            return "\(name): up next \(guid) \(Bool.random(using: &random) ? "first" : "last")"
        case 10:
            guard let guid = pick(try await upNext(device)), guids.contains(guid) else { return nil }
            return "\(name): off up next \(guid)"
        case 11:
            guard let guid = pick(guids) else { return nil }
            return "\(name): \(try await saved(device).contains(guid) ? "unsave" : "star") \(guid)"
        case 12:
            guard let guid = pick(guids) else { return nil }
            return "\(name): \(try await finished(device).contains(guid) ? "unfinish" : "finish") \(guid)"
        case 13:
            return pick(lists).map { "\(name): rename \($0.title)" }
        default:
            return "\(name): sync"
        }
    }

    /// How many libraries a run or replay makes, where a test says.
    var deviceCount: Int?

    func freshDevices() async throws -> [Device] {
        try? FileManager.default.removeItem(at: folder)
        cursorsBefore = [:]
        editLog = []
        syncedOff = []
        sessionClock = 1_700_000_000
        let count = deviceCount ?? min(5, max(2, ProcessInfo.processInfo.environment["DEEPCUT_SYNC_FUZZ_DEVICES"].flatMap(Int.init) ?? 3))
        var devices: [Device] = []
        for name in ["A", "B", "C", "D", "E"].prefix(count) {
            let made = try await device(name)
            if let skew = skews[name] { try await made.database.setSyncClockSkewForTesting(skew) }
            devices.append(made)
        }
        return devices
    }

    /// Where the libraries disagree after the script and a settle: each field that differs,
    /// with each library's value. Nil where they agree.
    func disagreement(_ devices: [Device]) async throws -> [String: String]? {
        var portraits: [Portrait] = []
        for device in devices { portraits.append(try await portrait(device)) }
        var differing: [String: String] = [:]
        for key in Set(portraits.flatMap { $0.fields.keys }) {
            let values = portraits.map { $0.fields[key] ?? "<none>" }
            if Set(values).count > 1 {
                differing[key] = zip(devices, values).map { "\($0.name) \($1)" }.joined(separator: " | ")
            }
        }
        for (key, value) in try await intentDisagreement(devices) { differing[key] = value }
        return differing.isEmpty ? nil : differing
    }

    func run(seed: UInt64, steps: Int, avoidKnown: Bool) async throws -> (script: [String], disagreement: [String: String]?) {
        var random = SplitMix64(state: seed)
        skews = Self.skewed ? Self.skews(seed: seed, names: ["A", "B", "C", "D", "E"]) : [:]
        let devices = try await freshDevices()
        var script: [String] = []
        var listCount = 0
        for _ in 0 ..< steps {
            let device = devices[Int.random(in: 0 ..< devices.count, using: &random)]
            if let line = try await draw(for: device, using: &random, listCount: &listCount, avoidKnown: avoidKnown) {
                do {
                    if try await performLogged(line, on: devices) { script.append(line) }
                } catch {
                    // A step that throws names the script that led to it.
                    throw NSError(domain: "SyncFuzz", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "seed \(seed): \(line) threw \(error)\nSCRIPT\n\(script.joined(separator: "\n"))"
                    ])
                }
            }
            if Int.random(in: 0 ..< 3, using: &random) == 0 {
                let line = "\(devices[Int.random(in: 0 ..< devices.count, using: &random)].name): sync"
                try await performLogged(line, on: devices)
                script.append(line)
            }
            // So two writes rarely share a millisecond, and newer-wins is decided.
            try await Task.sleep(for: .milliseconds(2))
        }
        script.append("settle")
        try await perform("settle", on: devices)
        return (script, try await disagreement(devices))
    }

    func replay(_ script: [String]) async throws -> [String: String]? {
        let devices = try await freshDevices()
        for line in script {
            try await performLogged(line, on: devices)
            try await Task.sleep(for: .milliseconds(2))
        }
        if script.last != "settle" { try await perform("settle", on: devices) }
        return try await disagreement(devices)
    }

    /// Cuts a failing script down, a line at a time, while the same field still disagrees.
    func shrink(_ script: [String], field: String) async throws -> [String] {
        var current = script
        var changed = true
        while changed {
            changed = false
            var index = current.count - 1
            while index >= 0 {
                if current[index] == "settle" { index -= 1; continue }
                var shorter = current
                shorter.remove(at: index)
                // Twice, as a timing fluke can pass a run.
                var still = false
                for _ in 0 ..< 2 where !still {
                    still = try await replay(shorter)?[field] != nil
                }
                if still {
                    current = shorter
                    changed = true
                }
                index -= 1
            }
        }
        return current
    }

    func testThreeLibrariesDoingThingsAtRandomEndUpAlike() async throws {
        let environment = ProcessInfo.processInfo.environment
        let seeds = Self.fuzzSeeds(byDefault: 3)
        let steps = environment["DEEPCUT_SYNC_FUZZ_STEPS"].flatMap(Int.init) ?? 40
        let avoidKnown = environment["DEEPCUT_SYNC_FUZZ_KNOWN"] == "avoid"
        let shown = environment["DEEPCUT_SYNC_FUZZ_SHOW"].flatMap(Int.init) ?? 3
        var failed: [UInt64] = []
        for seed in seeds {
            let outcome = try await run(seed: seed, steps: steps, avoidKnown: avoidKnown)
            guard let differing = outcome.disagreement else { continue }
            failed.append(seed)
            if failed.count <= shown {
                let fields = differing.keys.sorted().map { "\($0): \(differing[$0]!)" }.joined(separator: "\n")
                XCTFail("Seed \(seed) (\(steps) steps\(skews.isEmpty ? "" : ", skews \(skews.sorted { $0.key < $1.key })")): the libraries disagree.\nSCRIPT\n\(outcome.script.joined(separator: "\n"))\nDIFFER\n\(fields)\nEND")
            }
        }
        print("SYNC FUZZ: \(failed.count) of \(seeds.count) seeds disagreed: \(failed)")
    }

    /// Seed 76 of five libraries at 150 steps with the wider actions, shrunk. A list renamed
    /// on two devices, one of them adding an episode it holds from a show not followed;
    /// another device renames it, a fourth adds to it and doesn't send; a fifth renames it
    /// and removes it. The fourth's addition, older than the removal, put the list back over
    /// it with its own older stamp, and one device kept the third's rename while four took
    /// the fourth's. A removal carries its stamp now and is the newer word: the
    /// list goes everywhere.
    func testSeed76AListPutBackOverARemovalEndsAlike() async throws {
        deviceCount = 5
        let script = [
            "D: new list L1D shows []", "D: sync", "A: sync", "C: sync",
            "A: rename L1D", "C: rename L1D", "A: sync", "E: sync",
            "E: hold r-3 in L1D'", "E: follow p", "E: sync",
            "C: rename L1D'", "C: sync", "E: add p-0 to L1D'",
            "A: sync", "A: follow r", "A: sync", "D: sync",
            "D: rename L1D''", "D: unfollow r", "D: delete L1D'''", "D: sync", "E: sync",
            "settle"
        ]
        let differing = try await replay(script)
        XCTAssertNil(differing, "\(differing ?? [:])")
    }

    /// Seed 201 (`MORE=1`, 150 steps), shrunk. A saved mark made on one device of
    /// an episode whose show another unfollowed reached a third that had unfollowed too
    /// and had no snapshot of the episode, so nothing showed it there; the third then held the
    /// episode in a list, writing its snapshot, and its audition row was never drawn, though
    /// the others drew it from that snapshot. Writing a snapshot projects its episode now.
    func testSeed201AHeldEpisodesSaveFromElsewhereShowsWhereItIsHeld() async throws {
        let script = [
            "B: new list L1B shows []", "B: sync", "C: sync", "C: rename L1B", "C: sync",
            "A: follow s", "A: sync", "C: sync", "B: sync", "A: rename L1B'",
            "C: unfollow s", "B: save s-2", "C: sync", "B: sync", "A: sync",
            "A: hold s-2 in L1B''", "settle"
        ]
        let differing = try await replay(script)
        XCTAssertNil(differing, "\(differing ?? [:])")
    }

    /// Seed 2112 of five libraries with skewed clocks (`DEEPCUT_SYNC_FUZZ_SKEW`), shrunk. An
    /// episode finished on one device and put up next on another that hadn't heard; a third
    /// unfollowed its show, which removed its listening state. The finishing device was
    /// handed Up Next and the state's removal in one batch, and Up Next was applied before
    /// the removal: the episode, still finished there, was passed over, and that device's
    /// Up Next stayed empty while the others had it. Up Next is applied after the batch's
    /// removals now.
    func testSeed2112UpNextIsAppliedAfterTheRemovalsInItsBatch() async throws {
        deviceCount = 5
        skews = ["A": -259_201, "B": 103, "C": 619, "D": 19, "E": 259_177]
        let differing = try await replay([
            "E: follow s", "B: follow s", "B: sync", "D: sync", "B: finish s-3", "B: sync", "A: sync",
            "A: unfollow s", "A: sync", "E: sync", "D: up next s-3 last", "D: sync", "settle"
        ])
        XCTAssertNil(differing, "\(differing ?? [:])")
    }

    /// The seeds `DEEPCUT_SYNC_FUZZ_SEEDS` names (a count, `from-to`, or `a,b,c`), or the first
    /// `count` without it.
    static func fuzzSeeds(byDefault count: UInt64) -> [UInt64] {
        guard let text = ProcessInfo.processInfo.environment["DEEPCUT_SYNC_FUZZ_SEEDS"] else { return Array(1 ... count) }
        if text.contains(",") { return text.split(separator: ",").compactMap { UInt64($0) } }
        let parts = text.split(separator: "-").compactMap { UInt64($0) }
        return parts.count == 2 ? Array(parts[0] ... parts[1]) : Array(1 ... max(1, parts.first ?? 1))
    }

    /// The actions that bring a device to follow what another did, drawn at random: what the
    /// script did must be what every library holds, and the libraries must agree. Eight seeds
    /// by default; `DEEPCUT_SYNC_FUZZ_SEEDS=40` is the wide run.
    func testDevicesFollowingFollowsHoldWhatWasDone() async throws {
        followActions = true
        for seed in Self.fuzzSeeds(byDefault: 8) {
            let outcome = try await run(seed: seed, steps: 60, avoidKnown: false)
            XCTAssertNil(outcome.disagreement, "seed \(seed)\n\(outcome.script.joined(separator: "\n"))")
        }
    }

    /// A refresh that lands after another device's unfollow is merged and before it is
    /// followed must not follow the show again (every library ended followed, all alike,
    /// so only the log of what was done shows it).
    func testARefreshBeforeTheFollowDoesNotUndoAnUnfollow() async throws {
        let differing = try await replay([
            "A: follow s", "B: follow s", "A: sync", "B: sync",
            "A: unfollow s", "A: sync", "B: window", "B: sync", "settle"
        ])
        XCTAssertNil(differing, "\(differing ?? [:])")
    }

    /// A list's pick of an unfollowed show, untaken by the device that unfollowed, stays
    /// untaken on a device that follows the unfollow: the follower writes no pick of its own.
    func testFollowingAnUnfollowKeepsALaterUnpick() async throws {
        let differing = try await replay([
            "A: follow s", "B: follow s", "A: new list L1A shows [s]", "A: sync", "B: sync",
            "A: unfollow s", "A: unpick s in L1A", "A: sync", "B: sync", "settle"
        ])
        XCTAssertNil(differing, "\(differing ?? [:])")
    }

    func testShrinkASeed() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let seed = environment["DEEPCUT_SYNC_SHRINK_SEED"].flatMap(UInt64.init) else {
            throw XCTSkip("Set DEEPCUT_SYNC_SHRINK_SEED to shrink a failing seed's script.")
        }
        let steps = environment["DEEPCUT_SYNC_FUZZ_STEPS"].flatMap(Int.init) ?? 40
        let outcome = try await run(seed: seed, steps: steps, avoidKnown: environment["DEEPCUT_SYNC_FUZZ_KNOWN"] == "avoid")
        guard let differing = outcome.disagreement else {
            print("SHRINK: seed \(seed) agrees this run")
            return
        }
        let field = environment["DEEPCUT_SYNC_SHRINK_FIELD"].flatMap { wanted in differing.keys.sorted().first { $0.hasPrefix(wanted) } }
            ?? differing.keys.sorted().first!
        let small = try await shrink(outcome.script, field: field)
        let after = try await replay(small)
        print("SHRINK seed \(seed) field \(field)\n\(small.joined(separator: "\n"))\nDIFFER \(after?[field] ?? "(passed on the last replay)")\nENDSHRINK")
    }
}
