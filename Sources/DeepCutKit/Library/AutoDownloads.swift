// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// A show or a list that keeps its first unfinished episodes downloaded: a show's newest, a
/// list's first in its own order. This device's own, as downloads are: not synced, not in
/// backups, and gone with its show or list.
public struct AutoDownloadRule: Equatable, Sendable {
    public enum Owner: Hashable, Sendable {
        case show(Int64)
        case list(Int64)
    }

    var owner: Owner
    /// How many unfinished episodes are kept downloaded.
    public var amount: Int

    public init(owner: Owner, amount: Int) {
        self.owner = owner
        self.amount = amount
    }

    /// What a show's page offers, and a list's settings.
    public static let showAmounts = [1, 3, 5, 10]
    public static let listAmounts = [3, 5, 10, 25]
}

/// What the rules ask for as the library stands.
struct AutoDownloadPlan: Equatable, Sendable {
    /// Wanted and not downloaded, in the rules' order.
    var start: [Int64] = []
    /// Downloaded by a rule and no longer wanted by any.
    var remove: [Int64] = []

    init(start: [Int64] = [], remove: [Int64] = []) {
        self.start = start
        self.remove = remove
    }
}

/// A download as the storage page lists it.
public struct StoredDownload: Identifiable, Hashable, Sendable {
    public var id: Int64 { episodeID }
    public let episodeID: Int64
    public let title: String
    /// Nil for an episode of a show that isn't followed.
    public let showID: Int64?
    public let showTitle: String
    public let byteCount: Int64
    public let isAutomatic: Bool
}

extension PodcastDatabase {
    static let autoDownloadSchema = [
        // One of the two ids is set. In a table of its own, so setting a rule never touches a
        // show's or a list's synced row.
        """
        CREATE TABLE IF NOT EXISTS auto_download_rules (
            show_id INTEGER UNIQUE REFERENCES shows(id) ON DELETE CASCADE,
            list_id INTEGER UNIQUE REFERENCES episode_lists(id) ON DELETE CASCADE,
            amount INTEGER NOT NULL
        );
        """,
        // An episode a rule downloaded (`skipped` 0: its file is the rules' to remove), or one
        // whose automatic download was removed by hand (`skipped` 1: no rule fetches it again).
        // A download with no row here was asked for by hand and is never removed.
        """
        CREATE TABLE IF NOT EXISTS auto_download_marks (
            episode_id INTEGER PRIMARY KEY REFERENCES episodes(id) ON DELETE CASCADE,
            skipped INTEGER NOT NULL DEFAULT 0
        );
        """,
    ]

    func autoDownloadRules() throws -> [AutoDownloadRule] {
        try syncRows("SELECT show_id, list_id, amount FROM auto_download_rules ORDER BY rowid;") { statement in
            let amount = Int(sqlite3_column_int64(statement, 2))
            if sqlite3_column_type(statement, 0) != SQLITE_NULL {
                return AutoDownloadRule(owner: .show(sqlite3_column_int64(statement, 0)), amount: amount)
            }
            return AutoDownloadRule(owner: .list(sqlite3_column_int64(statement, 1)), amount: amount)
        }
    }

    /// Zero or less takes the rule away.
    public func setAutoDownloadAmount(_ amount: Int, for owner: AutoDownloadRule.Owner) throws {
        let (column, id): (String, Int64) = switch owner {
        case let .show(id): ("show_id", id)
        case let .list(id): ("list_id", id)
        }
        guard amount > 0 else {
            try syncRun("DELETE FROM auto_download_rules WHERE \(column) = ?;", [.int(id)])
            return
        }
        try syncRun(
            """
            INSERT INTO auto_download_rules (\(column), amount) VALUES (?, ?)
            ON CONFLICT(\(column)) DO UPDATE SET amount = excluded.amount;
            """,
            [.int(id), .int(Int64(amount))]
        )
    }

    /// A rule is starting this episode's download.
    func markAutoDownload(episodeID: Int64) throws {
        try syncRun(
            """
            INSERT INTO auto_download_marks (episode_id, skipped) VALUES (?, 0)
            ON CONFLICT(episode_id) DO UPDATE SET skipped = 0;
            """,
            [.int(episodeID)]
        )
    }

    /// The episode is nothing to the rules any more: downloaded by hand, or its automatic
    /// download taken away by them.
    func forgetAutoDownload(episodeID: Int64) throws {
        try syncRun("DELETE FROM auto_download_marks WHERE episode_id = ?;", [.int(episodeID)])
    }

    /// An automatic download removed by hand is not fetched again.
    func skipAutoDownloadIfMarked(episodeID: Int64) throws {
        try syncRun("UPDATE auto_download_marks SET skipped = 1 WHERE episode_id = ?;", [.int(episodeID)])
    }

    /// The episodes whose downloads are the rules', and the ones no rule is to fetch.
    func autoDownloadMarks() throws -> (automatic: Set<Int64>, skipped: Set<Int64>) {
        var automatic: Set<Int64> = []
        var skipped: Set<Int64> = []
        _ = try syncRows(
            """
            SELECT m.episode_id, m.skipped, d.episode_id IS NOT NULL
            FROM auto_download_marks m
            LEFT JOIN episode_downloads d ON d.episode_id = m.episode_id;
            """
        ) { statement in
            let id = sqlite3_column_int64(statement, 0)
            if sqlite3_column_int64(statement, 1) != 0 {
                skipped.insert(id)
            } else if sqlite3_column_int64(statement, 2) != 0 {
                automatic.insert(id)
            }
        }
        return (automatic, skipped)
    }

    /// Every download, largest first, with its show.
    public func storedDownloads() throws -> [StoredDownload] {
        try syncRows(
            """
            SELECT d.episode_id, e.title, CASE WHEN s.is_subscribed = 0 THEN NULL ELSE e.show_id END, s.title,
                   COALESCE(d.byte_count, 0), COALESCE(m.skipped = 0, 0)
            FROM episode_downloads d
            INNER JOIN episodes e ON e.id = d.episode_id
            INNER JOIN shows s ON s.id = e.show_id
            LEFT JOIN auto_download_marks m ON m.episode_id = d.episode_id
            ORDER BY 5 DESC;
            """
        ) { statement in
            StoredDownload(
                episodeID: sqlite3_column_int64(statement, 0),
                title: string(from: statement, column: 1),
                showID: sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 2),
                showTitle: string(from: statement, column: 3),
                byteCount: sqlite3_column_int64(statement, 4),
                isAutomatic: sqlite3_column_int64(statement, 5) != 0
            )
        }
    }
}

extension PodcastRepository {
    public func autoDownloadAmount(for owner: AutoDownloadRule.Owner) async -> Int {
        ((try? await database.autoDownloadRules()) ?? []).first { $0.owner == owner }?.amount ?? 0
    }

    public func setAutoDownloadAmount(_ amount: Int, for owner: AutoDownloadRule.Owner) async throws {
        try await database.setAutoDownloadAmount(amount, for: owner)
    }

    /// Whether any show or list keeps episodes downloaded by itself.
    public func hasAutoDownloadRules() async -> Bool {
        !((try? await database.autoDownloadRules()) ?? []).isEmpty
    }

    func markAutoDownload(episodeID: Int64) async throws {
        try await database.markAutoDownload(episodeID: episodeID)
    }

    func forgetAutoDownload(episodeID: Int64) async {
        try? await database.forgetAutoDownload(episodeID: episodeID)
    }

    public func storedDownloads() async throws -> [StoredDownload] {
        try await database.storedDownloads()
    }

    /// What to start and what to remove. A rule wants its first `amount` episodes that aren't
    /// finished, hidden, pulled by their publisher or passed over by hand; a list's are its
    /// episodes of shows that aren't followed too, set among the library's as its page shows
    /// them. A download the rules
    /// made goes once none wants it, unless it is in the player or partway heard: that one
    /// goes when it is finished. A download asked for by hand is never in `remove`.
    func autoDownloadPlan(playingEpisodeID: Int64? = nil) async throws -> AutoDownloadPlan {
        let rules = try await database.autoDownloadRules()
        let marks = try await database.autoDownloadMarks()
        guard !rules.isEmpty || !marks.automatic.isEmpty else { return AutoDownloadPlan() }

        let lists = rules.contains { if case .list = $0.owner { true } else { false } }
            ? Dictionary(try await loadEpisodeLists().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            : [:]
        let skipped = marks.skipped
        var wanted: Set<Int64> = []
        var plan = AutoDownloadPlan()
        for rule in rules {
            let spec: EpisodeQuerySpec
            switch rule.owner {
            case let .show(showID):
                spec = EpisodeQuerySpec(scope: .init(showIDs: [showID]), settings: .init())
            case let .list(listID):
                guard let list = lists[listID] else { continue }
                spec = list.querySpec
            }
            let wants: @Sendable (PodcastEpisode) -> Bool = { episode in
                !episode.state.isPlayed && !episode.isUnavailable && !episode.isHidden && !skipped.contains(episode.id)
            }
            let episodes = try await episodes(in: spec, limit: rule.amount) { wants($0) }
            for episode in episodes where wanted.insert(episode.id).inserted && !episode.isDownloaded {
                plan.start.append(episode.id)
            }
        }
        for episodeID in marks.automatic.subtracting(wanted).sorted() where episodeID != playingEpisodeID {
            if let episode = try await loadEpisode(episodeID: episodeID),
               episode.state.isInProgress, !episode.isHidden {
                continue
            }
            plan.remove.append(episodeID)
        }
        return plan
    }
}

#if canImport(AVFoundation)
/// Carries the rules out: after a refresh, after the library changes, and when a rule is set.
@MainActor
public final class AutoDownloads {
    public static let shared = AutoDownloads()

    /// Off until the reader says otherwise: automatic downloads wait for Wi-Fi.
    public nonisolated static let usesCellularDefaultsKey = "downloads.auto.cellular"
    /// The most one run starts.
    nonisolated static let startsPerRun = 25
    /// Nothing is started with less than this free.
    nonisolated static let spaceToLeave: Int64 = 1_000_000_000

    private var repository: PodcastRepository?
    private var playingEpisodeID: @MainActor () -> Int64? = { nil }
    private var observers: [Any] = []
    private var pending: Task<Void, Never>?
    private var isRunning = false
    private var runsAgain = false
    /// Downloads that failed since launch: not tried again on every change to the library.
    private var failed: Set<Int64> = []
    /// How many changes have asked for a run, for tests.
    private(set) var runsAsked = 0
    /// While true, nothing the rules made is removed: the host says so while an Undo that puts
    /// back finished marks is still offered. Mark All on a list with a rule
    /// had its finished downloads removed in two seconds, and Undo fetched them all again.
    /// When it turns false, the host asks for a run (`libraryChanged`).
    public var removalsHeld: @MainActor () -> Bool = { false }

    private init() {}

    /// Once the library is open. Runs then, and two seconds after the library changes.
    public func attach(repository: PodcastRepository, playingEpisodeID: @escaping @MainActor () -> Int64?) {
        self.repository = repository
        self.playingEpisodeID = playingEpisodeID
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(for: EpisodeLibraryDidChange.self) { [weak self] _ in self?.libraryChanged() },
            center.addObserver(for: EpisodeMarkedPlayed.self) { [weak self] _ in self?.libraryChanged() },
            center.addObserver(for: EpisodeListenStateReset.self) { [weak self] _ in self?.libraryChanged() },
            center.addObserver(for: EpisodesRestoredByUndo.self) { [weak self] _ in self?.libraryChanged() },
            center.addObserver(for: ListeningSessionRecorded.self) { [weak self] _ in self?.libraryChanged() },
            // One removed by hand gives its place to the next; one that lands changes nothing.
            center.addObserver(for: EpisodeDownloadDidChange.self) { [weak self] _ in self?.libraryChanged() },
            // A list's order, settings or members, a show gone or back, and what sync brought
            // change which episodes a rule wants (a list's rule would otherwise go on
            // keeping what its new order had pushed out).
            center.addObserver(for: EpisodeListDidChange.self) { [weak self] _ in self?.libraryChanged() },
            center.addObserver(for: ShowUnfollowed.self) { [weak self] _ in self?.libraryChanged() },
            center.addObserver(for: ShowFollowed.self) { [weak self] _ in self?.libraryChanged() },
            center.addObserver(for: LibrarySyncDidApply.self) { [weak self] _ in self?.libraryChanged() },
        ]
        libraryChanged()
    }

    /// Several changes close together are one run.
    public func libraryChanged() {
        runsAsked += 1
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.run()
        }
    }

    /// A rule or the cellular setting changed: at once.
    public func rulesChanged() {
        failed = []
        pending?.cancel()
        pending = Task { [weak self] in await self?.run() }
    }

    public func run() async {
        guard let repository else { return }
        guard !isRunning else {
            runsAgain = true
            return
        }
        isRunning = true
        defer {
            isRunning = false
            if runsAgain {
                runsAgain = false
                libraryChanged()
            }
        }
        guard let plan = try? await repository.autoDownloadPlan(playingEpisodeID: playingEpisodeID()) else { return }
        let manager = EpisodeDownloadManager.shared

        let removals = removals(in: plan, active: manager.activeEpisodeIDs)
        for episodeID in removals {
            manager.removeAutomaticDownload(episodeID: episodeID, repository: repository)
        }
        if !removals.isEmpty {
            await repository.logActivity(.autoDownloadsRemoved(count: removals.count))
        }

        let starts = plan.start
            .filter { !manager.activeEpisodeIDs.contains($0) && !failed.contains($0) }
            .prefix(Self.startsPerRun)
        guard !starts.isEmpty else { return }
        // Low Data Mode always holds them; cellular and hotspots unless the reader allows it.
        let usesCellular = EngineHost.defaults.bool(forKey: Self.usesCellularDefaultsKey)
        if await NetworkConditions.isConstrained() { return }
        if !usesCellular, await NetworkConditions.isMetered() { return }
        // Said in Activity, as nothing else shows it; the same within an
        // hour is one entry.
        guard Self.hasRoom() else {
            await repository.logActivity(.autoDownloadsPaused(waiting: plan.start.count))
            return
        }
        for episodeID in starts {
            manager.download(
                episodeID: episodeID,
                automatic: usesCellular ? .anyNetwork : .unmeteredOnly,
                repository: repository
            ) { [weak self] _ in
                self?.failed.insert(episodeID)
            }
        }
    }

    /// What a run removes of what the plan says: nothing while removals are held, and never a
    /// download under way.
    func removals(in plan: AutoDownloadPlan, active: Set<Int64>) -> [Int64] {
        guard !removalsHeld() else { return [] }
        return plan.remove.filter { !active.contains($0) }
    }

    private nonisolated static func hasRoom() -> Bool {
        guard let directory = try? EpisodeDownloadStorage.downloadsDirectoryURL(),
              let free = try? directory.deletingLastPathComponent()
                  .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                  .volumeAvailableCapacityForImportantUsage
        else {
            return true
        }
        return free > spaceToLeave
    }
}
#endif

/// How a rule's download may travel. Either way it waits out Low Data Mode.
public enum AutomaticDownloadNetwork: Sendable {
    case unmeteredOnly
    case anyNetwork
}
