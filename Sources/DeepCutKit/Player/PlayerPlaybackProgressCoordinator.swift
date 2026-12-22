// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The player and what serves it are Apple's frameworks: not built elsewhere.
#if canImport(AVFoundation)
import Foundation

struct PlayerPlaybackAdvanceDestination: Sendable {
    let episode: PodcastEpisode
    let source: EpisodePlaybackSource?

    init(episode: PodcastEpisode, source: EpisodePlaybackSource?) {
        self.episode = episode
        self.source = source
    }
}

struct PlayerPlaybackProgressCoordinator: Sendable {
    let repository: PodcastRepository

    func completedEpisodeSnapshot(
        from episode: PodcastEpisode,
        completedAt: Date = Date()
    ) -> PodcastEpisode {
        var updatedEpisode = episode
        updatedEpisode.state.positionSeconds = 0
        updatedEpisode.state.isPlayed = true
        updatedEpisode.state.playCount += 1
        updatedEpisode.state.lastPlayedAt = completedAt
        return updatedEpisode
    }

    func shouldMarkPlayedOnPlaybackHandoff(
        episode: PodcastEpisode,
        position: TimeInterval,
        duration: TimeInterval?,
        remainingFractionThreshold: Double = 0.05
    ) -> Bool {
        guard !episode.state.isPlayed else {
            return false
        }

        guard let duration, duration > 0, position >= 0 else {
            return false
        }

        let remaining = max(0, duration - position)
        return remaining / duration < remainingFractionThreshold
    }

    /// What plays when an episode ends: the queue's first episode, and with the queue empty the
    /// next in the list or show play began in, if `continuesIntoSource`. Nothing when that runs
    /// out: the list ending is the end. It used to go on to the newest unplayed episode of any
    /// show, which nobody had queued, and made "these six, then stop" impossible.
    ///
    /// A queued episode isn't in the source, so the source is read on from `anchorEpisodeID`,
    /// the last episode that was played from it.
    func nextEpisodeAfterCompletion(
        completedEpisode: PodcastEpisode,
        playbackSource: EpisodePlaybackSource?,
        anchorEpisodeID: Int64? = nil,
        continuesIntoSource: Bool = true
    ) async -> PlayerPlaybackAdvanceDestination? {
        if let queued = await nextQueuedEpisode(after: completedEpisode) {
            // The source stays as it is, for when the queue is empty.
            return PlayerPlaybackAdvanceDestination(episode: queued, source: nil)
        }
        guard continuesIntoSource else { return nil }
        var anchor = completedEpisode
        if let playbackSource, let anchorEpisodeID, anchorEpisodeID != completedEpisode.id,
           playbackSource.episodeIDs.contains(anchorEpisodeID),
           let loaded = try? await repository.loadEpisode(episodeID: anchorEpisodeID) {
            anchor = loaded
        }
        return await nextEpisodeInPlaybackSource(after: anchor, playbackSource: playbackSource)
    }

    /// The first episode up next that can be played, hand-picked or following the list,
    /// taken out of Up Next along with any before it that can't (hidden, pulled, or gone).
    private func nextQueuedEpisode(after completed: PodcastEpisode) async -> PodcastEpisode? {
        guard let queued = try? await repository.queuedEpisodeIDs(), !queued.isEmpty else { return nil }
        var passed: [Int64] = []
        var next: PodcastEpisode?
        for episodeID in queued {
            passed.append(episodeID)
            if episodeID != completed.id,
               let episode = try? await repository.loadEpisode(episodeID: episodeID),
               continues(onto: episode) {
                next = episode
                break
            }
        }
        _ = try? await repository.dequeue(episodeIDs: passed)
        return next
    }

    /// Whether play-through may start this episode: not one that's hidden, pulled by its
    /// publisher with nothing downloaded, or already played.
    private func continues(onto episode: PodcastEpisode) -> Bool {
        !episode.isHidden && !episode.isUnavailable && !episode.state.isPlayed
    }

    private func nextEpisodeInPlaybackSource(
        after episode: PodcastEpisode,
        playbackSource: EpisodePlaybackSource?
    ) async -> PlayerPlaybackAdvanceDestination? {
        guard let playbackSource,
              let completedIndex = playbackSource.episodeIDs.firstIndex(of: episode.id)
        else {
            return nil
        }

        // The list as it stands now, where it can be read: an episode added to it since play
        // began is in its place, and one taken out is passed over.
        switch await nextEpisodeReadingListAfresh(after: episode, at: completedIndex, playbackSource: playbackSource) {
        case .next(let destination): return destination
        case .ended: return nil
        case .unreadable: break
        }

        for episodeID in playbackSource.episodeIDs.dropFirst(completedIndex + 1) {
            if let nextEpisode = try? await repository.loadEpisode(episodeID: episodeID), continues(onto: nextEpisode) {
                // One the list holds from a show that isn't followed keeps the list only
                // when started from it by name.
                return PlayerPlaybackAdvanceDestination(episode: nextEpisode, source: nextEpisode.previewFeedURL != nil ? playbackSource : nil)
            }
        }

        // Past what the list had loaded when play began: on through the list itself, a page
        // at a time, the rows read so far carried along as the queue.
        guard var query = playbackSource.query, query.isPageable, let lastID = playbackSource.episodeIDs.last else {
            return nil
        }
        var known = playbackSource.episodeIDs
        var after = lastID
        for _ in 0 ..< Self.maximumPagesAhead {
            query.page = EpisodeQuerySpec.Page(limit: Self.pageAhead, offset: known.count, afterEpisodeID: after)
            guard let page = try? await repository.loadEpisodes(query), let last = page.last else { return nil }
            let fresh = page.filter { !known.contains($0.id) }
            known.append(contentsOf: fresh.map(\.id))
            if let nextEpisode = fresh.first(where: continues(onto:)) {
                return PlayerPlaybackAdvanceDestination(
                    episode: nextEpisode,
                    source: EpisodePlaybackSource(episodeIDs: known, query: playbackSource.query, listID: playbackSource.listID)
                )
            }
            guard page.count == Self.pageAhead else { return nil }
            after = last.id
        }
        return nil
    }

    private enum FreshRead {
        case next(PlayerPlaybackAdvanceDestination)
        /// The list was read and nothing follows.
        case ended
        /// No list to read, or an order that playing changes: go by the order play began in.
        case unreadable
    }

    /// The next episode by the list's own query, read again from its top. The finished episode
    /// is found in it, or, where finishing took it out (a list of unplayed episodes), the
    /// nearest episode before it that is still there; with neither, the list's top.
    private func nextEpisodeReadingListAfresh(
        after episode: PodcastEpisode,
        at completedIndex: Int,
        playbackSource: EpisodePlaybackSource
    ) async -> FreshRead {
        guard let read = await followingReadingListAfresh(
            after: episode, at: completedIndex, playbackSource: playbackSource, limit: 1, excluding: []
        ) else { return .unreadable }
        guard let next = read.episodes.first else { return .ended }
        return .next(PlayerPlaybackAdvanceDestination(episode: next, source: read.source))
    }

    /// What follows an episode in the list or show play began in: the episodes play-through
    /// would go on to, in order, and the source that holds them.
    struct Following: Sendable {
        var episodes: [PodcastEpisode] = []
        var source: EpisodePlaybackSource

        init(episodes: [PodcastEpisode] = [], source: EpisodePlaybackSource) {
            self.episodes = episodes
            self.source = source
        }
    }

    /// The next `limit` episodes play-through would start after `anchor`, for Up Next. By the
    /// list as it stands now where it can be read; otherwise by the rows it had when play
    /// began. `excluding` are passed over: the hand-picked, the player's own, the removed.
    func followingEpisodes(
        after anchor: PodcastEpisode,
        playbackSource: EpisodePlaybackSource,
        limit: Int,
        excluding: Set<Int64>
    ) async -> Following {
        guard let index = playbackSource.episodeIDs.firstIndex(of: anchor.id) else {
            return Following(source: playbackSource)
        }
        if let fresh = await followingReadingListAfresh(
            after: anchor, at: index, playbackSource: playbackSource, limit: limit, excluding: excluding
        ) {
            return fresh
        }
        var following = Following(source: playbackSource)
        for episodeID in playbackSource.episodeIDs.dropFirst(index + 1) where !excluding.contains(episodeID) {
            guard following.episodes.count < limit else { break }
            if let episode = try? await repository.loadEpisode(episodeID: episodeID), continues(onto: episode) {
                following.episodes.append(episode)
            }
        }
        return following
    }

    /// Nil where there is no list to read, or its order is one that playing changes.
    private func followingReadingListAfresh(
        after episode: PodcastEpisode,
        at completedIndex: Int,
        playbackSource: EpisodePlaybackSource,
        limit: Int,
        excluding: Set<Int64>
    ) async -> Following? {
        guard var query = playbackSource.query, query.isPageable, !query.settings.sort.movesWithPlayback else {
            return nil
        }
        // The list's hand-added and hand-removed episodes as they are now.
        if let listID = playbackSource.listID,
           let list = try? await repository.loadEpisodeLists().first(where: { $0.id == listID }) {
            query.scope.members = list.queryMembership
        }
        let freshQuery = query
        // The library's rows, which the pages are counted by, and the list as it reads: those
        // rows with the episodes it holds from shows that aren't followed set among them.
        // Such an episode is placed only once the rows reach it, so what has been read so far
        // never changes order as more is.
        var library: [PodcastEpisode] = []
        var read: [PodcastEpisode] = []
        var isComplete = false
        var pagesRead = 0
        func readPage() async -> Bool {
            query.page = EpisodeQuerySpec.Page(limit: Self.pageAhead, offset: library.count, afterEpisodeID: library.last?.id)
            guard let page = try? await repository.loadEpisodes(query) else { return false }
            let known = Set(library.map(\.id))
            library.append(contentsOf: page.filter { !known.contains($0.id) })
            isComplete = page.count < Self.pageAhead
            pagesRead += 1
            read = library
            return true
        }

        // Far enough to find where the finished episode was, with a page to spare for what
        // has been added before it since.
        while !isComplete, read.count <= completedIndex + Self.pageAhead, pagesRead < Self.maximumPagesAhead {
            guard await readPage() else { return nil }
        }
        var places: [Int64: Int] = [:]
        for (index, loaded) in read.enumerated() { places[loaded.id] = index }
        let before = playbackSource.episodeIDs[..<completedIndex].reversed()
        var index = ([episode.id] + before).lazy.compactMap { places[$0] }.first.map { $0 + 1 } ?? 0

        var found: [PodcastEpisode] = []
        func result() -> Following {
            Following(
                episodes: found,
                source: EpisodePlaybackSource(
                    episodeIDs: read.map(\.id),
                    query: { var kept = freshQuery; kept.page = nil; return kept }(),
                    listID: playbackSource.listID
                )
            )
        }
        while true {
            while index < read.count {
                let candidate = read[index]
                if candidate.id != episode.id, !excluding.contains(candidate.id), continues(onto: candidate) {
                    found.append(candidate)
                    if found.count >= limit { return result() }
                }
                index += 1
            }
            guard !isComplete, pagesRead < Self.maximumPagesAhead, await readPage() else { return result() }
        }
    }

    private static let pageAhead = 100
    /// How far past the loaded rows play-through looks for something unplayed before giving up.
    private static let maximumPagesAhead = 20

    init(repository: PodcastRepository) {
        self.repository = repository
    }
}


// MARK: - Up Next, to hand

/// Up Next as the screens see it: which episodes are in it, for a row's menu, and their order,
/// for its sheet. The database has it (`play_queue`); this is read from there once and follows
/// `PlayQueueDidChange`. Its first part is hand-picked (Play Next, Play Last); the rest is what
/// follows in the list or show play began in, which the player keeps. This device's own.
///
/// What the reader calls Up Next is the queue in code (`play_queue`, `PlayQueue`). Call
/// ``attach(repository:player:)`` once after the library and the player exist; until then
/// it has no library to read or write. Read `state`, `episodeIDs` and `firstEpisodes`
/// to draw it, and ``playNext(_:)``, ``playLast(_:)``, ``remove(_:)`` and ``clear()`` to change it.
@MainActor
@Observable
public final class PlayQueue {
    public static let shared = PlayQueue()

    public private(set) var state = PlayQueueState()
    @ObservationIgnored private var upNext: Set<Int64> = []
    @ObservationIgnored private var handPicked: Set<Int64> = []
    @ObservationIgnored private var repository: PodcastRepository?
    @ObservationIgnored private weak var player: PlayerController?
    @ObservationIgnored private var observer: NotificationCenter.ObservationToken?
    @ObservationIgnored private var changeObservers: [NotificationCenter.ObservationToken] = []

    private init() {}

    public func attach(repository: PodcastRepository, player: PlayerController) {
        self.repository = repository
        self.player = player
        observer = NotificationCenter.default.addObserver(for: PlayQueueDidChange.self) { [weak self] message in
            self?.set(message.state)
        }
        // Episodes leave Up Next in the database with no message of its own: a show's with
        // the show, and any that is finished, by a mark, Mark All or sync.
        let center = NotificationCenter.default
        changeObservers = [
            center.addObserver(for: ShowUnfollowed.self) { [weak self] _ in self?.readAgain() },
            center.addObserver(for: EpisodeMarkedPlayed.self) { [weak self] _ in self?.readAgain() },
            center.addObserver(for: EpisodeLibraryDidChange.self) { [weak self] _ in self?.readAgain() },
            center.addObserver(for: LibrarySyncDidApply.self) { [weak self] _ in self?.readAgain() },
            // A download landing or going changes how a row under the name is drawn.
            center.addObserver(for: EpisodeDownloadDidChange.self) { [weak self] message in
                guard let self, self.firstEpisodes.contains(where: { $0.id == message.episode.id }) else { return }
                self.readFirstEpisodes()
            },
        ]
        readAgain()
    }

    private func readAgain() {
        guard let repository else { return }
        Task {
            guard let stored = try? await repository.playQueueState(), stored != state else {
                readFirstEpisodes()
                return
            }
            // For the lists that filter or sort by it, and the player, as a write of its own is.
            NotificationCenter.default.post(PlayQueueDidChange(state: stored))
        }
    }

    public var episodeIDs: [Int64] { state.episodeIDs }
    public var isEmpty: Bool { state.episodeIDs.isEmpty }
    public var hasHandPicked: Bool { state.handPickedCount > 0 }

    /// The list or show the second part follows, for the sheet's heading.
    public var sourceTitle: String? { player?.upNextSourceTitle }

    /// The episodes up next, in order, for the sheet. One that has gone is left out.
    public func loadEpisodes() async -> [PodcastEpisode] {
        guard let repository else { return [] }
        var episodes: [PodcastEpisode] = []
        for episodeID in state.episodeIDs {
            if let episode = try? await repository.loadEpisode(episodeID: episodeID) {
                episodes.append(episode)
            }
        }
        return episodes
    }

    /// Whether the episode is up next at all, hand-picked or following the list.
    public func contains(_ episodeID: Int64) -> Bool {
        // Read through the observed state, so a view drawn from this follows it.
        !state.episodeIDs.isEmpty && upNext.contains(episodeID)
    }

    /// Whether it was put there by hand: such a row offers Remove from Up Next. One that only
    /// follows the list still offers Play Next and Play Last, which make it hand-picked.
    public func isHandPicked(_ episodeID: Int64) -> Bool {
        state.handPickedCount > 0 && handPicked.contains(episodeID)
    }

    /// Whether a row may offer Play Next and Play Last: an episode that could be played and
    /// isn't the player's, of a show that isn't followed as of one that is.
    /// A finished library one is marked unplayed as it is added.
    public func offers(_ episode: PodcastEpisode) -> Bool {
        !episode.isUnavailable && player?.currentEpisode?.id != episode.id
    }

    public func playNext(_ episode: PodcastEpisode) {
        add(
            episode, atFront: true,
            said: episode.state.isPlayed && !episode.isPreview
                ? String(localized: "Playing next · Marked unplayed", bundle: .module)
                : String(localized: "Playing next", bundle: .module)
        )
    }

    public func playLast(_ episode: PodcastEpisode) {
        add(
            episode, atFront: false,
            said: episode.state.isPlayed && !episode.isPreview
                ? String(localized: "Added to Up Next · Marked unplayed", bundle: .module)
                : String(localized: "Added to Up Next", bundle: .module)
        )
    }

    /// Several at once, from a selection, in the order given: Play Next puts them before
    /// what is up next, Play Last after. One that can't be offered (the player's own, one its
    /// publisher removed) is left out. One toast and one Undo for them all; `missed` says
    /// what of the selection couldn't be found, after it.
    public func add(_ episodes: [PodcastEpisode], atFront: Bool, missed: String? = nil) {
        var seen = Set<Int64>()
        var adding = episodes.filter { offers($0) && seen.insert($0.id).inserted }
        guard !adding.isEmpty else { return }
        // The toast counts what was asked for, the one cued into the player among them.
        let asked = adding.count
        var cued = 0
        // With nothing in the player the first goes into the player, paused, and the rest follow.
        if let player, player.currentEpisode == nil {
            player.cue(adding.removeFirst())
            cued = 1
            guard !adding.isEmpty else {
                var said = String(localized: "Ready to play", bundle: .module)
                if let missed { said += " · " + missed }
                PlayerNotice.say(said)
                return
            }
        }
        // What is said is what the write did: how many Up Next had room for, and how many
        // finished ones it marked unplayed. Worked out beforehand from what the screen held,
        // it said 200 for 88, and its Undo took out episodes that were up next already.
        put(adding, atFront: atFront, lasting: asked > 1) { addition, unplayed in
            var said = Self.addedText(
                asked: asked,
                fitted: cued + addition.written.count,
                atFront: atFront,
                unplayed: unplayed
            )
            if let missed { said += " · " + missed }
            return said
        }
    }

    /// Puts episodes up next and then says what that did, with an Undo that takes back only
    /// that: what it added goes, what it moved goes back where it stood, and what it marked
    /// unplayed is finished again. `words` gives nil to say nothing.
    private func put(
        _ episodes: [PodcastEpisode], atFront: Bool, lasting: Bool,
        words: @escaping @MainActor (UpNextAddition, Int) -> String
    ) {
        guard let repository else { return }
        let finished = Dictionary(
            episodes.filter { $0.state.isPlayed && !$0.isPreview }.map { ($0.id, $0.state) },
            uniquingKeysWith: { first, _ in first }
        )
        lastPut = Task { [weak self] in
            let addition: UpNextAddition
            do {
                addition = try await repository.putUpNext(episodes, atFront: atFront)
            } catch {
                // What the screen shows may be ahead of what was saved: read it again.
                if let stored = try? await repository.playQueueState() { self?.set(stored) }
                return
            }
            // Marked unplayed by the write: only those it put up next.
            let written = Set(addition.written)
            let before = finished.filter { written.contains($0.key) }
            for id in before.keys { Self.announceStateChanged(of: id) }
            let said = words(addition, before.count)
            // Nothing went in: nothing to take back.
            guard !addition.written.isEmpty else {
                PlayerNotice.say(said, about: .upNext)
                return
            }
            PlayerNotice.say(said, lasting: lasting, about: .upNext) { [weak self] in
                self?.write {
                    try await $0.takeBackUpNext(addition)
                    if !before.isEmpty {
                        try await $0.restoreListenStates(before)
                        for id in before.keys { Self.announceStateChanged(of: id) }
                    }
                }
            }
        }
    }

    /// The last add, for a test to wait on.
    @ObservationIgnored var lastPut: Task<Void, Never>?

    /// What is said when Up Next had no room for the one episode asked for.
    nonisolated static var fullText: String {
        String(localized: "Not added", bundle: .module, comment: "A toast: the episode was not put up next, as Up Next is full. Followed by how many it holds.")
            + " · " + String(localized: "Up Next holds \(PodcastDatabase.playQueueLimit)", bundle: .module, comment: "After a toast that put fewer up next than were picked: the most Up Next holds.")
    }

    /// What adding several says: how many, and where Up Next's own limit stopped them. Every
    /// entry syncs(a stamped set has no part that stays behind), so there is
    /// no longer a "first 200 sync" to say.
    nonisolated static func addedText(asked: Int, fitted: Int, atFront: Bool, unplayed: Int = 0) -> String {
        var said: String
        if fitted < asked {
            said = atFront
                ? String(localized: "\(fitted) of \(asked) playing next", bundle: .module, comment: "A toast: some of the episodes picked were put up next, as many as Up Next had room for.")
                : String(localized: "\(fitted) of \(asked) added to Up Next", bundle: .module, comment: "A toast: some of the episodes picked were added to Up Next, as many as it had room for.")
            said += " · " + String(localized: "Up Next holds \(PodcastDatabase.playQueueLimit)", bundle: .module, comment: "After a toast that put fewer up next than were picked: the most Up Next holds.")
        } else {
            said = atFront
                ? String(localized: "\(asked) playing next", bundle: .module)
                : String(localized: "\(asked) added to Up Next", bundle: .module)
        }
        // Finished ones put up next are marked unplayed: said, as one alone says it.
        if unplayed > 0 {
            said += " · " + String(localized: "\(unplayed) marked unplayed", bundle: .module, comment: "After a toast that put several episodes up next: how many of them were finished and are now unplayed.")
        }
        return said
    }

    /// From a row's menu: a hand-picked episode, taken out again.
    public func remove(_ episode: PodcastEpisode) {
        write { try await $0.dequeue(episodeIDs: [episode.id]) }
        PlayerNotice.say(String(localized: "Removed from Up Next", bundle: .module), about: .upNext) { [weak self] in
            self?.write { try await $0.enqueue([episode], atFront: false) }
        }
    }

    /// From the sheet: a hand-picked episode is taken out; one that follows the list is
    /// passed over for as long as that list is what's playing.
    public func removeInSheet(_ episodeID: Int64) {
        let wasHandPicked = isHandPicked(episodeID)
        var next = state
        if let index = next.episodeIDs.firstIndex(of: episodeID) {
            next.episodeIDs.remove(at: index)
            if index < next.handPickedCount { next.handPickedCount -= 1 }
        }
        set(next)
        if !wasHandPicked { player?.skipInUpNext(episodeID: episodeID) }
        write { try await $0.dequeue(episodeIDs: [episodeID]) }
    }

    /// The sheet's order after a drag, its first `handPicked` rows the hand-picked ones;
    /// `moved`, the rows the drag moved (they take new places; the others keep theirs).
    public func setOrder(_ ordered: [Int64], handPicked count: Int, moved: Set<Int64> = []) {
        let next = PlayQueueState(episodeIDs: ordered, handPickedCount: min(max(count, 0), ordered.count))
        guard next != state else { return }
        set(next)
        write { try await $0.reorderQueue(to: ordered, handPicked: next.handPickedCount, moved: moved) }
    }

    /// Takes out the hand-picked episodes. What follows the list stays.
    public func clear() {
        set(PlayQueueState(episodeIDs: state.fromSource, handPickedCount: 0))
        write { try await $0.clearQueue() }
    }

    private func add(_ episode: PodcastEpisode, atFront: Bool, said: String) {
        // With nothing in the player there is nothing for it to follow: the episode goes into
        // the player, paused.
        if let player, player.currentEpisode == nil {
            player.cue(episode)
            PlayerNotice.say(String(localized: "Ready to play", bundle: .module))
            return
        }
        // Added while finished, it is marked unplayed with the same write; Undo puts its
        // listening state back as it was, which takes it out again. Said after the write, by
        // what it did: Play Last with Up Next full adds nothing and marks nothing, and said
        // "Added to Up Next · Marked unplayed" all the same.
        put([episode], atFront: atFront, lasting: false) { addition, _ in
            addition.written.isEmpty ? Self.fullText : said
        }
    }

    /// A list or show page showing the episode reads itself again where it stands, as after
    /// an Undo (they don't reload on `EpisodeLibraryDidChange`); the root's previews do.
    private nonisolated static func announceStateChanged(of episodeID: Int64) {
        NotificationCenter.default.announce(EpisodeLibraryDidChange(), EpisodesRestoredByUndo(episodeIDs: [episodeID]))
    }

    private func set(_ next: PlayQueueState) {
        upNext = Set(next.episodeIDs)
        handPicked = Set(next.handPicked)
        if next != state { state = next }
        readFirstEpisodes()
    }

    /// The first few up next, for the library's root to draw under the name: read again as
    /// Up Next changes, and as the library does (a position, a mark).
    public private(set) var firstEpisodes: [PodcastEpisode] = []
    static let firstEpisodesShown = 3
    @ObservationIgnored private var firstEpisodesRead: Task<Void, Never>?

    private func readFirstEpisodes() {
        guard let repository else { return }
        let ids = Array(state.episodeIDs.prefix(Self.firstEpisodesShown))
        firstEpisodesRead?.cancel()
        firstEpisodesRead = Task { [weak self] in
            var episodes: [PodcastEpisode] = []
            for id in ids {
                if let episode = try? await repository.loadEpisode(episodeID: id) { episodes.append(episode) }
            }
            guard !Task.isCancelled, let self, self.firstEpisodes != episodes else { return }
            self.firstEpisodes = episodes
        }
    }

    /// From the root's rows: plays one that is up next now, as a tap in the sheet does.
    public func playNow(_ episode: PodcastEpisode) {
        player?.play(episode)
    }

    private func write(_ work: @escaping @Sendable (PodcastRepository) async throws -> Void) {
        guard let repository else { return }
        Task {
            do {
                try await work(repository)
            } catch {
                // What the screen shows may be ahead of what was saved: read it again.
                if let stored = try? await repository.playQueueState() { set(stored) }
            }
        }
    }
}
#endif
