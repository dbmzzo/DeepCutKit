// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

extension SyncRecordKey {
    /// Up Next's hand-picked episodes: one record.
    public static let upNext = SyncRecordKey(kind: "upnext", parts: [])
}

/// Sync (`Docs/SyncModel.md`): Up Next's hand-picked episodes as a
/// stamped set.
///
/// | Field of `upnext` | Projected into |
/// |---|---|
/// | `in.<element>` bool | a hand-picked row of `play_queue` (`from_source` 0) while it is true, the episode isn't finished (a read rule: nothing is written when it is) and it has a row: the library's, or one made from its episode record's `snap` under a show that isn't followed |
/// | `ord.<element>` an order key | the row's `position`, the rank by key |
///
/// The first `upNextShown` are shown; every entry syncs. What follows the list or show
/// play began in (`from_source` 1) is this device's and the player's, written only by it.
///
/// Writes are explicit operations, one stamp each, never a diff of the table: the player
/// rewrites the list's part as it plays, and a rewrite of the hand-picked rows would stamp
/// every entry anew and undo a removal made meanwhile elsewhere. An add puts `in` and a new
/// key (a finished episode is marked unplayed in the same write); one already shown is moved
/// (its key alone, as a move doesn't reassert membership); a removal is `in` false; a drag
/// gives new keys to what was moved; Clear takes every entry out, the hidden ones too.
/// Starting an episode takes it out (`syncRecordPlay` and the player's own removal).
extension PodcastDatabase {
    enum SyncUpNextField {
        static let entry = "in."
        static let order = "ord."
    }

    /// The most hand-picked entries Up Next shows: what it holds by hand. Every entry syncs;
    /// one past this shows once those before it have gone.
    nonisolated static var upNextShown: Int { playQueueLimit }

    // MARK: Schema: the guard

    /// The write guard for Up Next's hand-picked rows (debug builds): an insert of one, or a
    /// row made one, outside a projection aborts. The list's part is the player's to write.
    nonisolated static func installSyncUpNextGuard(on db: OpaquePointer) throws {
        for event in ["insert", "update"] {
            try execute(sql: "DROP TRIGGER IF EXISTS \(PodcastDatabase.syncGuardPrefix)upnext_\(event);", on: db)
        }
        #if DEBUG
        let projecting = "COALESCE((SELECT value FROM \(PodcastDatabase.syncStateTable) WHERE key = 'projecting'), 0) = 1"
        let abort = "BEGIN SELECT RAISE(ABORT, 'sync: play_queue hand-picked rows written outside a projection'); END;"
        try execute(sql: "CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)upnext_insert BEFORE INSERT ON play_queue WHEN NEW.from_source = 0 AND NOT \(projecting) \(abort)", on: db)
        try execute(sql: "CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)upnext_update BEFORE UPDATE ON play_queue WHEN (NEW.from_source = 0 OR OLD.from_source = 0) AND NOT \(projecting) \(abort)", on: db)
        #endif
    }

    // MARK: Reading

    /// The entries that are in, by key (ties by element), with their keys.
    func syncUpNextOrder(_ fields: [String: SyncField], keys: SyncOrderKey) -> [(element: String, key: [Int])] {
        var out: [(String, [Int])] = []
        for (name, field) in fields where name.hasPrefix(SyncUpNextField.entry) && field.value.boolValue == true {
            let element = String(name.dropFirst(SyncUpNextField.entry.count))
            out.append((element, keys.digits(fields[SyncUpNextField.order + element]?.value.stringValue ?? "")))
        }
        return out.sorted {
            let c = SyncOrderKey.compare($0.1, $1.1)
            return c != 0 ? c < 0 : $0.0 < $1.0
        }.map { (element: $0.0, key: $0.1) }
    }

    private func syncUpNextIsFinished(_ element: String) throws -> Bool {
        let parts = Self.syncListElementParts(element)
        return try syncEpisodeFacts(feedKey: parts.feedKey, guid: parts.guid).isPlayed
    }

    /// The entries Up Next shows, in order: in, not finished.
    func syncUpNextVisible() throws -> [String] {
        let fields = try syncFields(of: .upNext)
        return try syncUpNextOrder(fields, keys: try syncOrderKeys()).map(\.element).filter { try !syncUpNextIsFinished($0) }
    }

    /// The element an Up Next row names: its episode's feed and GUID.
    func syncUpNextElement(episodeID: Int64) throws -> String? {
        try syncEpisodeKey(episodeID: episodeID).map { Self.syncListElement(feedKey: $0.feedKey, guid: $0.guid) }
    }

    /// What an episode of a show that isn't followed is drawn from: its record's `snap`.
    func syncSnapshot(of episode: PodcastEpisode) -> SyncValue? {
        guard let feed = episode.previewFeedURL else { return nil }
        var object: [String: SyncValue] = ["feed": .string(feed), "title": .string(episode.title), "audio": .string(episode.audioURL),
                                           "date": .number(episode.publishedAt.timeIntervalSince1970)]
        if let duration = episode.feedDuration, duration > 0 { object["duration"] = .number(duration) }
        if let art = episode.episodeArtworkURL { object["art"] = .string(art) }
        if let show = episode.showTitle { object["show"] = .string(show) }
        if let art = episode.showArtworkURL { object["showArt"] = .string(art) }
        return (try? SyncValue.parse(SyncValue.object(object).canonical)) ?? .object(object)
    }

    // MARK: Projecting

    /// Writes the hand-picked rows of `play_queue` from the fields: the shown entries, in
    /// order, the first `upNextShown`. The list's part keeps its rows, but for an episode now
    /// hand-picked.
    func projectSyncUpNext() throws {
        try withSyncProjecting {
            try seedSyncUpNextIfNeeded()
            let ids = try syncUpNextProjectedRows(making: true)
            let current = try syncRows("SELECT episode_id FROM play_queue WHERE from_source = 0 ORDER BY position, episode_id;") {
                sqlite3_column_int64($0, 0)
            }
            guard ids != current else { return }
            try syncRun("DELETE FROM play_queue WHERE from_source = 0;")
            for (position, id) in ids.enumerated() {
                try syncRun("DELETE FROM play_queue WHERE episode_id = ?;", [.int(id)])
                try syncRun("INSERT INTO play_queue (episode_id, position, from_source) VALUES (?, ?, 0);",
                            [.int(id), .int(Int64(position))])
            }
        }
    }

    /// The rows of the entries shown, in order. `making`: an entry whose episode has no row
    /// here gets one from its `snap`; otherwise one that could be and isn't yet stands as -1,
    /// so the check sees a projection that hasn't run.
    private func syncUpNextProjectedRows(making: Bool) throws -> [Int64] {
        var out: [Int64] = []
        var seen = Set<Int64>()
        for element in try syncUpNextVisible() {
            guard out.count < Self.upNextShown else { break }
            if let id = try episodeRowID(element: element, makingFromSnapshot: making) {
                if seen.insert(id).inserted { out.append(id) }
            } else if !making, try canMakeRow(element: element) {
                out.append(-1)
            }
        }
        return out
    }

    /// Whether the element's episode record has a snapshot a row could be made from.
    func hasSyncSnapshot(element: String) throws -> Bool {
        let parts = Self.syncListElementParts(element)
        guard case .object(let snap)? = try syncField(.episode(feedKey: parts.feedKey, guid: parts.guid),
                                                      SyncListField.snapshot)?.value,
              let feed = snap["feed"]?.stringValue, FeedIdentity.key(for: feed) == parts.feedKey,
              snap["title"]?.stringValue != nil, snap["audio"]?.stringValue != nil else { return false }
        return true
    }

    /// Whether an episode is named by Up Next's fields (in or out): its facts changing can
    /// change what Up Next shows.
    func syncUpNextNames(feedKey: String, guid: String) throws -> Bool {
        try syncField(.upNext, SyncUpNextField.entry + Self.syncListElement(feedKey: feedKey, guid: guid)) != nil
    }

    /// Where the hand-picked rows differ from what the fields project to. Empty when they are
    /// the same. For tests, after any step.
    func syncUpNextProjectionMismatches() throws -> [String] {
        try seedSyncUpNextIfNeeded()
        let want = try syncUpNextProjectedRows(making: false)
        let have = try syncRows("SELECT episode_id FROM play_queue WHERE from_source = 0 ORDER BY position, episode_id;") {
            sqlite3_column_int64($0, 0)
        }
        return want == have ? [] : ["up next: table \(have), fields \(want)"]
    }

    // MARK: Seeding

    /// A library whose Up Next isn't fields yet keeps it: once, its hand-picked
    /// rows are written as fields at stamp (1, 0), to be sent, with what an episode outside the
    /// library is drawn from.
    func seedSyncUpNextIfNeeded() throws {
        if syncUpNextSeeded { return }
        if try !syncRows("SELECT 1 FROM \(PodcastDatabase.syncStateTable) WHERE key = 'seededUpNext';", row: { _ in true }).isEmpty {
            // Kept only once committed: set inside a transaction that rolls back, the seeding was skipped for good.
            syncUpNextSeeded = sqlite3_get_autocommit(db) != 0
            return
        }
        let keys = try syncOrderKeys()
        func put(_ record: SyncRecordKey, _ name: String, _ value: SyncValue) throws {
            try syncRun("INSERT OR IGNORE INTO sync_fields (record, field, value, hlc, device, sent) VALUES (?, ?, ?, 1, 0, 0);",
                        [.text(record.storageKey), .text(name), .text(value.canonical)])
        }
        var key: [Int]?
        for id in try syncRows("SELECT episode_id FROM play_queue WHERE from_source = 0 ORDER BY position, episode_id;", [], row: {
            sqlite3_column_int64($0, 0)
        }) {
            guard let element = try syncUpNextElement(episodeID: id) else { continue }
            key = keys.between(key, nil, device: 0)
            try put(.upNext, SyncUpNextField.entry + element, .bool(true))
            try put(.upNext, SyncUpNextField.order + element, .string(keys.text(key!)))
        }
        try syncRun("INSERT OR REPLACE INTO \(PodcastDatabase.syncStateTable) (key, value) VALUES ('seededUpNext', 1);")
        // Kept only once committed: set inside a transaction that rolls back, the seeding was skipped for good.
        syncUpNextSeeded = sqlite3_get_autocommit(db) != 0
    }

    /// For tests: Up Next's fields read as not yet seeded, so the next projection seeds them.
    func resetSyncUpNextSeededForTesting() { syncUpNextSeeded = false }

    // MARK: The operations

    /// Keys for `placing`, in order, at one end of the entries that are in (all of them,
    /// finished ones too: a hidden entry keeps its key and comes back with it), the others'
    /// keys as they stand.
    private func syncUpNextEndKeys(_ placing: [String], atFront: Bool, order: [(element: String, key: [Int])],
                                   keys: SyncOrderKey) throws -> [String: [Int]] {
        let moving = Set(placing)
        let others = order.filter { !moving.contains($0.element) }
        let device = try syncDeviceID()
        var out: [String: [Int]] = [:]
        var lo: [Int]? = atFront ? nil : others.last?.key
        let hi: [Int]? = atFront ? others.first?.key : nil
        for element in placing {
            let key = keys.between(lo, hi, device: device) ?? (lo ?? []) + keys.deviceDigits(device)
            out[element] = key
            lo = key
        }
        return out
    }

    /// Writes the `snap`s of the elements that have none yet, in one write before the entries
    /// that name them, so a device without the show can draw them.
    private func writeSyncUpNextSnapshots(_ elements: [String]) throws {
        var writes: [(SyncFieldRef, SyncWrite)] = []
        for element in elements {
            let parts = Self.syncListElementParts(element)
            let ref = SyncFieldRef(.episode(feedKey: parts.feedKey, guid: parts.guid), SyncListField.snapshot)
            guard try syncField(ref.record, ref.field) == nil else { continue }
            if let snap = try librarySyncSnapshot(element: element) {
                writes.append((ref, .value(snap)))
            }
        }
        guard !writes.isEmpty else { return }
        _ = try writeSyncFields(writes)
        // An audition's place or save that came before its snapshot is drawn now.
        try projectSyncRecords(writes.map(\.0.record))
        // A list naming one of these, whose show isn't here, can draw it now (as a list's own
        // add projects every list when it writes a snap; the harness's seed 87 found a list
        // left without it).
        try projectSyncLists(nil)
    }

    /// Adds entries at one end (Play Next, Play Last), in the order given: `in` and a new key,
    /// and a finished episode marked unplayed, under one stamp put past its show's cut. One
    /// already shown is moved (its key alone). nil where nothing changed.
    @discardableResult
    func syncUpNextAdd(_ elements: [String], atFront: Bool, writingSnapshots: Bool = true) throws -> SyncStamp? {
        var seen = Set<String>()
        let placing = elements.filter { seen.insert($0).inserted }
        guard !placing.isEmpty else { return nil }
        try seedSyncUpNextIfNeeded()
        if writingSnapshots { try writeSyncUpNextSnapshots(placing) }
        let fields = try syncFields(of: .upNext)
        let keys = try syncOrderKeys()
        let order = syncUpNextOrder(fields, keys: keys)
        let visible = Set(try order.map(\.element).filter { try !syncUpNextIsFinished($0) })
        let placed = try syncUpNextEndKeys(placing, atFront: atFront, order: order, keys: keys)
        var writes: [(SyncFieldRef, SyncWrite)] = []
        var cuts: [SyncFieldRef] = []
        for element in placing {
            if !visible.contains(element) {
                writes.append((SyncFieldRef(.upNext, SyncUpNextField.entry + element), .value(.bool(true))))
            }
            writes.append((SyncFieldRef(.upNext, SyncUpNextField.order + element), .value(.string(keys.text(placed[element]!)))))
            // Putting a finished episode up next marks it unplayed, in the same write.
            if try syncUpNextIsFinished(element) {
                let parts = Self.syncListElementParts(element)
                writes.append((SyncFieldRef(.episode(feedKey: parts.feedKey, guid: parts.guid), SyncEpisodeField.played), .value(.bool(false))))
                cuts.append(SyncFieldRef(.show(feedKey: parts.feedKey), SyncShowField.cut))
            }
        }
        return try writeSyncFields(writes, past: cuts)
    }

    /// Takes entries out: `in` false for each that is in. nil where none was.
    @discardableResult
    func syncUpNextRemove(_ elements: [String]) throws -> SyncStamp? {
        try seedSyncUpNextIfNeeded()
        let fields = try syncFields(of: .upNext)
        let going = Set(elements).filter { fields[SyncUpNextField.entry + $0]?.value.boolValue == true }
        guard !going.isEmpty else { return nil }
        return try writeSyncFields(going.sorted().map { (SyncFieldRef(.upNext, SyncUpNextField.entry + $0), .value(.bool(false))) })
    }

    /// The shown entries in a new order (a drag): what was moved, and what came in, gets a new
    /// key among the others, the rest keep theirs where they still stand in order; one shown
    /// that the order leaves out is taken out. Entries not shown (finished, or not drawable
    /// here) keep their keys. A run placed first goes before every entry that is in, one
    /// placed last after every one, as the model's moves do.
    @discardableResult
    func syncUpNextReorder(_ ordered: [String], moved: Set<String>) throws -> SyncStamp? {
        try seedSyncUpNextIfNeeded()
        let fields = try syncFields(of: .upNext)
        let keys = try syncOrderKeys()
        let order = syncUpNextOrder(fields, keys: keys)
        var current: [String: [Int]] = [:]
        for (element, key) in order { current[element] = key }
        let shown = try syncUpNextProjectedElements()
        let entering = Set(ordered).subtracting(order.map(\.element))
        let fixed = current.filter { !moved.contains($0.key) && !entering.contains($0.key) }
        // Which keep their keys: the longest run already in order (`rekey`'s choice).
        let rekeyed = Set(keys.rekey(ordered, current: fixed, device: try syncDeviceID()).keys)
        var writes: [(SyncFieldRef, SyncWrite)] = []
        let device = try syncDeviceID()
        var i = 0
        while i < ordered.count {
            guard rekeyed.contains(ordered[i]) else { i += 1; continue }
            var end = i
            while end < ordered.count, rekeyed.contains(ordered[end]) { end += 1 }
            let run = Set(ordered[i..<end])
            let rest = order.filter { !run.contains($0.element) }.map(\.key)
            var lo: [Int]? = i > 0 ? fixed[ordered[i - 1]] : nil
            var hi: [Int]? = end < ordered.count ? fixed[ordered[end]] : nil
            if i == 0 { hi = rest.first.map { first in hi.map { SyncOrderKey.compare(first, $0) < 0 ? first : $0 } ?? first } ?? hi }
            if end == ordered.count { lo = rest.last.map { last in lo.map { SyncOrderKey.compare(last, $0) > 0 ? last : $0 } ?? last } ?? lo }
            for k in i..<end {
                let key = keys.between(lo, hi, device: device) ?? (lo ?? []) + keys.deviceDigits(device)
                writes.append((SyncFieldRef(.upNext, SyncUpNextField.order + ordered[k]), .value(.string(keys.text(key)))))
                lo = key
            }
            i = end
        }
        for element in entering.sorted() { writes.append((SyncFieldRef(.upNext, SyncUpNextField.entry + element), .value(.bool(true)))) }
        for element in Set(shown).subtracting(ordered).sorted() {
            writes.append((SyncFieldRef(.upNext, SyncUpNextField.entry + element), .value(.bool(false))))
        }
        guard !writes.isEmpty else { return nil }
        return try writeSyncFields(writes)
    }

    /// The elements of the hand-picked rows as projected.
    private func syncUpNextProjectedElements() throws -> [String] {
        var out: [String] = []
        for element in try syncUpNextVisible() where out.count < Self.upNextShown {
            if try episodeRowID(element: element, makingFromSnapshot: false) != nil { out.append(element) }
        }
        return out
    }

    /// Clear: every entry out, the hidden ones too, so none comes back when unmarked.
    @discardableResult
    func syncUpNextClear() throws -> SyncStamp? {
        try seedSyncUpNextIfNeeded()
        return try syncUpNextRemove(syncUpNextOrder(try syncFields(of: .upNext), keys: try syncOrderKeys()).map(\.element))
    }

    // MARK: The model's operations, for a cross-check against it

    @discardableResult
    func syncUpNextAdd(feedKey: String, guid: String, atFront: Bool) throws -> SyncStamp? {
        let element = Self.syncListElement(feedKey: feedKey, guid: guid)
        // The model offers it only where it isn't shown.
        guard try !syncUpNextVisible().contains(element) else { return nil }
        // The model's add alone: the harness's held episode has its snapshot already.
        let stamp = try syncUpNextAdd([element], atFront: atFront, writingSnapshots: false)
        try projectSyncRecords([.episode(feedKey: feedKey, guid: guid)])
        try projectSyncUpNext()
        return stamp
    }

    @discardableResult
    func syncUpNextRemove(feedKey: String, guid: String) throws -> SyncStamp? {
        let element = Self.syncListElement(feedKey: feedKey, guid: guid)
        guard try syncUpNextVisible().contains(element) else { return nil }
        let stamp = try syncUpNextRemove([element])
        try projectSyncUpNext()
        return stamp
    }

    /// A move writes the key only: a removal made at the same time elsewhere stands.
    @discardableResult
    func syncUpNextMove(feedKey: String, guid: String, toFront: Bool) throws -> SyncStamp? {
        let element = Self.syncListElement(feedKey: feedKey, guid: guid)
        let visible = try syncUpNextVisible()
        guard visible.count >= 2, visible.contains(element), (toFront ? visible.first : visible.last) != element else { return nil }
        let keys = try syncOrderKeys()
        let order = syncUpNextOrder(try syncFields(of: .upNext), keys: keys)
        let key = try syncUpNextEndKeys([element], atFront: toFront, order: order, keys: keys)[element]!
        let stamp = try writeSyncFields([(SyncFieldRef(.upNext, SyncUpNextField.order + element), .value(.string(keys.text(key))))])
        try projectSyncUpNext()
        return stamp
    }
}
