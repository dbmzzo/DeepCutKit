// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The player and what serves it are Apple's frameworks: not built elsewhere.
#if canImport(AVFoundation)
@preconcurrency import AVFoundation
import Foundation
#if canImport(UIKit)
import UIKit
#endif

public struct EpisodePlaybackSource: Equatable, Sendable {
    public let episodeIDs: [Int64]
    /// The list these came from, when there's more of it than was on screen: play-through
    /// reads on from it. Without it, finishing the last row loaded (the hundredth, in a list
    /// of thousands) ended the queue.
    public var query: EpisodeQuerySpec?
    /// The saved list the query is, so play-through reads the episodes added to it and taken
    /// out of it by hand since play began: the query holds them as they were then.
    public var listID: Int64?

    /// `held` are the episodes among them that a list keeps from shows that aren't followed:
    /// those are played on to in their place. Any other audition plays when asked for and is
    /// never played on to, so it is left out here, once, for every list.
    public init(episodes: [PodcastEpisode], query: EpisodeQuerySpec? = nil, listID: Int64? = nil, held: Set<Int64> = []) {
        episodeIDs = episodes.filter { !$0.isPreview || held.contains($0.id) }.map(\.id)
        self.query = query
        self.listID = listID
    }

    public init(episodeIDs: [Int64], query: EpisodeQuerySpec? = nil, listID: Int64? = nil) {
        self.episodeIDs = episodeIDs
        self.query = query
        self.listID = listID
    }
}

/// An episode being auditioned from a show that isn't followed. It has no database row,
/// so every `episode.id`-keyed write must be skipped for it; its position is saved against
/// (feed URL, GUID) instead and adopted by the real listen state on follow.
private struct EphemeralPreviewPlayback {
    let episodeID: Int64
    let feedURL: String
    let episodeGUID: String
}

/// The player's database writes, run one at a time in the order the player made them, with any
/// that fails logged. Each used to be a task of its own, which Swift doesn't promise to run in
/// order, and each dropped its error, so a lost position or completion left no trace.
@MainActor
final class PlaybackWriteQueue {
    private var last: Task<Void, Never>?
    private let onFailure: @MainActor (String, any Error) -> Void

    init(onFailure: @escaping @MainActor (String, any Error) -> Void = PlaybackWriteQueue.log) {
        self.onFailure = onFailure
    }

    /// Runs `write` once every write queued before it has finished. The task it returns ends
    /// when this one has, for a caller that has to wait for the save.
    @discardableResult
    func enqueue(_ name: String, _ write: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        let previous = last
        let onFailure = self.onFailure
        let task = Task {
            await previous?.value
            do {
                try await write()
            } catch {
                onFailure(name, error)
            }
        }
        last = task
        return task
    }

    /// Waits for every write queued so far.
    func drain() async {
        await last?.value
    }

    static func log(_ name: String, _ error: any Error) {
        IndexingLog.log.error("Couldn’t save \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
    }
}

/// The player: one episode at a time over `AVPlayer`, with its position, speed, chapters, sleep
/// timer, Up Next, play-through, Now Playing, listening record and recovery from a failed or
/// stalled stream. Position, finish and listening are written to the library as it plays.
/// `@MainActor` and `@Observable`: make one on the main actor, `PlayerController(repository:)`,
/// and read its state (`currentEpisode`, `isPlaying`, `currentTime`, `duration`) from views or
/// by observation.
///
/// The calls to start with are ``play(_:from:startAt:)``, ``togglePlayPause()``,
/// ``seek(to:)`` and ``setPlaybackRate(_:)``. A host also wires:
/// - ``defaults``, before the first player is made, if it keeps settings in a store other than
///   `UserDefaults.standard`;
/// - ``PlayerNotice/show``, to say what the player and Up Next tell the reader (the default
///   speaks to VoiceOver on iOS and says nothing elsewhere);
/// - ``restoreLastSession()`` at launch, and ``persistPlaybackProgressOnBackground()`` when the
///   app leaves the screen;
/// - ``PlayQueue/attach(repository:player:)`` and ``EpisodeDownloadManager/attach(repository:session:)``,
///   if it uses Up Next or downloads.
///
/// On iOS the player manages the audio session and the lock screen's remote commands; on the
/// Mac it plays without an audio session. It never decides what to play next beyond the
/// source it was given and Up Next.
@MainActor
@Observable
public final class PlayerController {
    public private(set) var currentEpisode: PodcastEpisode?
    /// Whether play has been asked for: set with every play and pause the listener, the lock
    /// screen or the system makes, ahead of AVPlayer catching up.
    public private(set) var isPlaying = false {
        didSet {
            if isPlaying != oldValue {
                watchForStalls(isPlaying)
            }
            refreshLoadingState()
            if isPlaying, !oldValue {
                restoreSavedSleepTimer()
                streamCacheOnPlaybackStart()
            }
            if isPlaying != oldValue { runSleepCountdown() }
        }
    }
    /// The spinner. Derived, never set by hand: see `refreshLoadingState`.
    public private(set) var isLoading = false
    public var currentTime: Double = 0
    public var duration: Double = 0
    public private(set) var episodeListUpdate: EpisodePlaybackListUpdate?
    public private(set) var chapters: [EpisodeChapter] = []
    /// Whether the current episode has a transcript (its feed names one, or one was made on the device); the player offers it then.
    public private(set) var hasTranscript = false
    /// The open dock keeps a line under the show name for chapters and the transcript.
    public var hasHeaderRow: Bool { !chapters.isEmpty || hasTranscript }

    /// The publisher's transcript, for the player's sheet: see `PodcastRepository.transcript`.
    public func transcript(forEpisodeID episodeID: Int64, refreshing: Bool = false) async throws -> EpisodeTranscript? {
        // An audition has no row to look up: its transcript is read from its feed.
        if let current = currentEpisode, current.id == episodeID, current.previewFeedURL != nil {
            return try await repository.transcript(for: current, refreshing: refreshing)
        }
        return try await repository.transcript(forEpisodeID: episodeID, refreshing: refreshing)
    }
    public private(set) var sleepTimerRemaining: TimeInterval?
    public private(set) var sleepTimerTotalDuration: TimeInterval?
    /// "End of Episode": stops when whatever's playing plays out, instead of after a set time.
    public private(set) var sleepTimerEndsWithEpisode = false
    /// When a set-length timer runs out, while it is counting: nil while paused, when the
    /// time left stands still. Set once, unlike `sleepTimerRemaining`, which ticks, so
    /// the watch can follow the timer without hearing every second of it.
    public private(set) var sleepTimerEndDate: Date?
    public private(set) var playbackRate: Float {
        didSet { if playbackRate != oldValue { ListeningSpeed.shared.changed() } }
    }
    /// Set when the current episode's audio fails to load or stops partway, so the UI can say so
    /// rather than leaving the loading spinner running.
    public var playbackFailure: PlaybackFailure?
    /// Up to 3×, the fastest the player takes: the menu stopped at 2× while Shortcuts could
    /// already set more.
    public nonisolated static let supportedPlaybackRates: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    /// The speed each show keeps for itself, by show id: this device's copy of the shows' synced
    /// `speed` fields, kept in step by `setSpeed(_:forShowID:)` and `adoptShowSpeeds()` and read
    /// from here because a row asks for it without waiting. A show with none plays at the speed
    /// everything else does.
    nonisolated static let showPlaybackRatesDefaultsKey = "player.showPlaybackRates"

    /// Where the player keeps its speeds, its last session and its other settings between
    /// runs: the host's own defaults, unless a host gives it another store before a player is
    /// made. The command-line tool keeps them with each library file, so one library's speed
    /// or session isn't another's.
    public nonisolated(unsafe) static var defaults: UserDefaults = .standard

    public nonisolated static func showPlaybackRate(showID: Int64, defaults: UserDefaults = PlayerController.defaults) -> Float? {
        (defaults.dictionary(forKey: showPlaybackRatesDefaultsKey)?[String(showID)] as? NSNumber)?.floatValue
    }

    /// Gives a show a speed of its own, or with nil takes it away.
    public static func setShowPlaybackRate(_ rate: Float?, showID: Int64, defaults: UserDefaults = PlayerController.defaults) {
        var rates = defaults.dictionary(forKey: showPlaybackRatesDefaultsKey) ?? [:]
        rates[String(showID)] = rate.map { NSNumber(value: max(0.5, min(3.0, $0))) }
        defaults.set(rates, forKey: showPlaybackRatesDefaultsKey)
        ListeningSpeed.shared.changed()
    }

    /// The speed everything plays at unless its show has its own.
    private nonisolated static var sharedPlaybackRate: Float {
        let saved = PlayerController.defaults.float(forKey: playbackRateDefaultsKey)
        // Any speed the player takes, not only the menu's: Shortcuts can set 1.3, which read
        // as 1× at the next launch.
        return (0.5 ... 3.0).contains(saved) ? saved : 1.0
    }

    /// An episode's time as the listener will spend it: at 2× an hour left is thirty minutes.
    /// Wherever "left" is said (rows, the episode's page, the watch, VoiceOver), it
    /// is this; positions and the scrubber stay in the episode's own time.
    public nonisolated static func listeningTime(_ seconds: TimeInterval, for episode: PodcastEpisode?) -> TimeInterval {
        seconds / Double(max(playbackRate(for: episode), 0.5))
    }

    /// The speed for an episode: its show's own, or the shared one.
    public nonisolated static func playbackRate(for episode: PodcastEpisode?) -> Float {
        guard let episode, episode.previewFeedURL == nil else { return sharedPlaybackRate }
        return showPlaybackRate(showID: episode.showID) ?? sharedPlaybackRate
    }

    /// Gives a show a speed of its own, or with nil takes it away: kept here, written to the
    /// library as the show's synced field, and followed at once by what is playing from it.
    public func setSpeed(_ rate: Float?, forShowID showID: Int64) {
        Self.setShowPlaybackRate(rate, showID: showID)
        showSpeedEdits += 1
        let repository = self.repository
        // Two places: 1.3 as a Float is 1.2999999523 as a Double.
        let kept = rate.map { (Double(max(0.5, min(3.0, $0))) * 100).rounded() / 100 }
        writes.enqueue("a show's speed") {
            try await repository.setShowPlaybackRate(showID: showID, rate: kept)
        }
        showPlaybackRateChanged(showID: showID)
    }

    /// The shows' speeds may have changed in the library (sync, a follow, a launch): this
    /// device's copy is made the library's, and what is in the player follows. A speed set
    /// here while the library was being read is not written over: it is read again.
    func adoptShowSpeeds() {
        let edits = showSpeedEdits
        let repository = self.repository
        let held = (Self.defaults.dictionary(forKey: Self.showPlaybackRatesDefaultsKey) ?? [:])
            .reduce(into: [Int64: Double]()) { result, entry in
                guard let id = Int64(entry.key), let rate = entry.value as? NSNumber else { return }
                result[id] = (rate.doubleValue * 100).rounded() / 100
            }
        Task { [weak self] in
            await self?.writes.drain()
            guard let speeds = try? await repository.showPlaybackRates(seeding: held), let self else { return }
            guard self.showSpeedEdits == edits else { return self.adoptShowSpeeds() }
            let kept = Dictionary(uniqueKeysWithValues: speeds.map { (String($0.key), NSNumber(value: Float($0.value))) })
            Self.defaults.set(kept, forKey: Self.showPlaybackRatesDefaultsKey)
            ListeningSpeed.shared.changed()
            self.adoptSharedPlaybackRate()
        }
    }

    /// A show's speed was set or cleared: what's playing from it follows at once.
    public func showPlaybackRateChanged(showID: Int64) {
        guard currentEpisode?.showID == showID else { return }
        applyPlaybackRate(Self.playbackRate(for: currentEpisode))
    }

    /// The shared speed may have come from another device: what is in the player follows at
    /// once, playing or not, unless its show keeps a speed of its own.
    func adoptSharedPlaybackRate() {
        applyPlaybackRate(Self.playbackRate(for: currentEpisode))
    }

    private func applyPlaybackRate(_ rate: Float) {
        guard playbackRate != rate else { return }
        playbackRate = rate
        if isPlaying {
            setPlayerRate(rate)
        }
        updateNowPlayingInfo()
    }

    private let repository: PodcastRepository
    private let player: AVPlayer
    private let writes = PlaybackWriteQueue()

    @ObservationIgnored private var periodicObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var didBecomeInactiveObserver: NotificationCenter.ObservationToken?
    @ObservationIgnored private var resumptionRecommendationObserver: NotificationCenter.ObservationToken?
    @ObservationIgnored private var routeChangeObserver: NSObjectProtocol?
    @ObservationIgnored private var mediaServicesResetObserver: NSObjectProtocol?
    @ObservationIgnored private var timeControlStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var failedToEndObserver: NSObjectProtocol?
    @ObservationIgnored private var showUnfollowedObserver: NotificationCenter.ObservationToken?
    @ObservationIgnored private var showFollowedObserver: NotificationCenter.ObservationToken?
    @ObservationIgnored private var episodeMarkedPlayedObserver: NotificationCenter.ObservationToken?
    @ObservationIgnored private var episodeResetObserver: NotificationCenter.ObservationToken?
    @ObservationIgnored private var syncObserver: NotificationCenter.ObservationToken?
    @ObservationIgnored private var transcriptObserver: NotificationCenter.ObservationToken?
    /// How many times a show's speed has been set here, so a reading begun before one isn't taken.
    @ObservationIgnored private var showSpeedEdits = 0
    /// What to try when an episode's audio fails, and the once-per-episode bookkeeping of it.
    @ObservationIgnored private var recovery: PlaybackRecovery
    /// Whether anyone asked the loaded item to play. A session restored at launch wasn't, so its
    /// failure waits for a press of play rather than raising an alert on its own.
    @ObservationIgnored private var currentItemWasRequested = false
    @ObservationIgnored private var linkRefreshTask: Task<Void, Never>?
    /// Gives up on an item that's loaded no audio after `firstPlayDeadline`.
    @ObservationIgnored private var firstPlayDeadlineTask: Task<Void, Never>?
    @ObservationIgnored private weak var firstPlayDeadlineItem: AVPlayerItem?
    /// How long a start may spin before it fails as timed out. AVPlayer itself waited 80 s or more
    /// on a dead host, and a stale-link retry added another minute.
    static let firstPlayDeadline: Duration = .seconds(30)
    /// A start that failed is being tried again with a fresh link or the stream: the spinner
    /// stays up across the fetch, though nothing is playing, so to the listener it's just a
    /// slower start. Cleared by the next load, or when the retry gives up.
    @ObservationIgnored private var isRecovering = false {
        didSet { refreshLoadingState() }
    }
    /// Keeps time on a stream that has stopped moving (`checkForStall`).
    @ObservationIgnored private var stallWatch = PlaybackStallWatch()
    @ObservationIgnored private var stallWatchTask: Task<Void, Never>?
    /// The loaded item is a stalled stream's: one made to take its place, or one that was
    /// playing and failed as a lost signal does. Its start isn't held to the first-play
    /// deadline, and a failure of the connection's isn't reported: the watch tries again, and
    /// gives up in its own time.
    @ObservationIgnored private var currentItemIsStallRebuild = false
    /// Paused while the stream stood stalled: the next play makes the stream again at once,
    /// since resuming one whose connection has died plays nothing.
    @ObservationIgnored private var resumeNeedsRebuild = false
    @ObservationIgnored private var lastPersistedTime: Double = -1
    @ObservationIgnored private var isSeeking = false
    /// Counts seeks so only the latest one's completion ends `isSeeking`. A seek that's
    /// interrupted by another completes first (unfinished), and clearing the flag then let ticks
    /// from before the newer seek through.
    @ObservationIgnored private var seekGeneration = 0

    @ObservationIgnored private var listeningSession = ListeningSessionTracker()

    private let sleepTimerController = SleepTimerController()
    /// The set-length timer, which counts only while playing.
    @ObservationIgnored private var sleepCountdown: SleepCountdown?
    /// The save a paused move is waiting for (`savePausedPlaceSoon`).
    /// The id the player's episode was drawn from its feed with, and its row's since
    /// (`isCurrent(loadedFor:)`).
    @ObservationIgnored private var adoptedDrawnID: Int64?
    @ObservationIgnored private var adoptedRowID: Int64?
    @ObservationIgnored private var pausedPlaceSave: Task<Void, Never>?
    private let chapterMetadataController = ChapterMetadataController()
    private let playbackProgressCoordinator: PlayerPlaybackProgressCoordinator
    @ObservationIgnored private var hasPresetAudioSessionCategory = false
    @ObservationIgnored private var hasActivatedAudioSession = false
    @ObservationIgnored private var lastObservedTimeControlStatus: AVPlayer.TimeControlStatus?
    /// Whether the current item's audio has moved yet. Until it has, AVPlayer saying `.playing`
    /// isn't taken at its word: on a slow link it can say so over a stream that never starts, and
    /// the pause glyph then claimed audio that wasn't there.
    @ObservationIgnored private var currentItemAudioHasMoved = false
    /// Fires once the time passes where `.playing` was first reported, to settle that.
    @ObservationIgnored private var audioMovedObserver: Any?
    @ObservationIgnored private var wasPlayingBeforeInterruption = false
    private let nowPlayingSessionController: NowPlayingSessionController
    @ObservationIgnored private var playbackSource: EpisodePlaybackSource?
    /// What the player is playing on from, for a test of the doors that start it.
    var playbackSourceForTesting: EpisodePlaybackSource? { playbackSource }
    /// The item the player holds, to tell a rebuilt one from the old.
    var currentItemForTesting: AVPlayerItem? { player.currentItem }
    /// The last episode played from `playbackSource`: where play-through takes the list or show
    /// up again once the queue, whose episodes aren't in it, is empty.
    @ObservationIgnored private var sourceAnchorEpisodeID: Int64?

    // Up Next's second part: what follows in the list or show play began in, which the player
    // reads and writes into the queue after the hand-picked episodes (`refreshUpNext`).
    /// How many of the source's following episodes are kept up next.
    static let upNextFromSourceLimit = 20
    /// The episode last put in the player, which what follows is read for. Not `currentEpisode`,
    /// which a load sets an instant after it starts.
    @ObservationIgnored private var upNextEpisode: PodcastEpisode?
    /// The following episodes as last written, and the source as read then, which holds them:
    /// one of them starting makes that the source, so the next reading goes on from it.
    @ObservationIgnored private var upNextFromSourceIDs: Set<Int64> = []
    @ObservationIgnored private var upNextSource: EpisodePlaybackSource?
    /// Taken out of what follows by hand, for this run of the source only.
    @ObservationIgnored private var upNextSkippedIDs: Set<Int64> = []
    @ObservationIgnored private var upNextHandPicked: [Int64] = []
    @ObservationIgnored private var upNextContinues = ContinuePlayback.current(in: PlayerController.defaults) == .allEpisodes
    @ObservationIgnored private var upNextRefresh: Task<Void, Never>?
    /// The player's episode, where it is of a show that isn't followed and was put up
    /// next by hand: it ends into what is up next after it, as a library episode does.
    @ObservationIgnored private var auditionFromUpNextID: Int64?
    @ObservationIgnored private var upNextObservers: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var upNextDefaultsObserver: (any NSObjectProtocol)?
    /// The list or show what follows is from, for the sheet's heading. Observed.
    public private(set) var upNextSourceTitle: String?
    /// The episode play-through started on its own, and how many before it had to be skipped.
    @ObservationIgnored private var continuedEpisodeID: Int64?
    @ObservationIgnored private var continuationSkips = 0
    @ObservationIgnored private var isContinuing = false
    private static let maximumContinuationSkips = 5
    /// Observed, unlike the rest of this plumbing: `isPlayingEphemeralPreview` reads it, and the
    /// dock's info tap turns on and off with that.
    private var ephemeralPreview: EphemeralPreviewPlayback?
    @ObservationIgnored private var playbackEndedAwaitingRemoteAdvance = false
    @ObservationIgnored private var episodeListUpdateSequence: UInt64 = 0
    @ObservationIgnored private var durationResolutionTask: Task<Void, Never>?
    private let streamCache: EpisodeStreamCache

    /// Clears the streaming cache's finished episodes under the host's setting
    /// (`EpisodeStreamCache.clearsFinishedDefaultsKey`). The player's own episode keeps its file.
    public func clearFinishedStreamCopies() async {
        await streamCache.removeFinished(keeping: currentEpisode?.id)
    }
    /// The streaming episode's file, saved whole, waiting for a skip, seek or pause to move onto
    /// it where the move won't be heard.
    @ObservationIgnored private var cachedFileAwaitingSwitch: URL?

    nonisolated static let playbackRateDefaultsKey = SyncedSettings.Key.playbackRate
    static let lastSessionDefaultsKey = "player.lastSession"
    /// The session before the last one, with another episode: what comes back when the last
    /// one's episode has gone (an episode whose row an unfollow has just removed can be
    /// the saved session, which would otherwise come back empty).
    static let previousSessionDefaultsKey = "player.previousSession"
    /// The listening session in progress, saved as it goes: a session is only recorded when it
    /// ends, and an app killed mid-play never got there.
    public static let openListeningSessionDefaultsKey = "player.openListeningSession"
    /// Settings' "Continue Listening", a `ContinuePlayback` stored as its number. Off, playback
    /// stops when an episode ends, and Play on the lock screen or headphones moves on; Up Next
    /// Only, the episodes the reader lined up start themselves; All Episodes, so does the next
    /// of the list or show play began in. An older build's switch (true) reads as All Episodes.
    public static let continuesToNextEpisodeDefaultsKey = SyncedSettings.Key.continuesToNextEpisode

    static let sleepTimerDefaultsKey = "player.sleepTimer"

    /// The running sleep timer, so one set before the app was closed carries on if playback
    /// starts again in time. Absolute, so the time the app wasn't running counts.
    struct SavedSleepTimer: Codable, Sendable {
        var endDate: Date?
        var total: TimeInterval?
        /// The time left of a timer that was standing still (paused) when it was saved.
        var left: TimeInterval?
        /// The episode "End of Episode" was set on; any other one playing after a relaunch
        /// isn't what the listener meant to fall asleep to.
        var endOfEpisodeID: Int64?

        init(endDate: Date? = nil, total: TimeInterval? = nil, left: TimeInterval? = nil, endOfEpisodeID: Int64? = nil) {
            self.endDate = endDate
            self.total = total
            self.left = left
            self.endOfEpisodeID = endOfEpisodeID
        }
    }

    /// What was in the player, so a relaunch can put it back: the episode, and the list it was
    /// playing through. Its position is the episode's own listen state.
    private struct SavedSession: Codable {
        let episodeID: Int64
        let sourceEpisodeIDs: [Int64]?
        /// The saved list the source is, so it can be read on and afresh after a relaunch.
        var sourceListID: Int64?
        /// Where the source is taken up again after the queue (`sourceAnchorEpisodeID`).
        var sourceAnchorEpisodeID: Int64?
    }

    /// A player over `repository`, idle until `play`. Keep one for the life of the app: it owns
    /// the `AVPlayer`, the audio session and the Now Playing entry, and observes the library's
    /// messages (a show unfollowed, an episode marked finished, sync applied).
    public init(repository: PodcastRepository) {
        self.repository = repository
        self.player = AVPlayer()
        self.recovery = PlaybackRecovery(repository: repository)
        self.nowPlayingSessionController = NowPlayingSessionController(repository: repository)
        self.playbackProgressCoordinator = PlayerPlaybackProgressCoordinator(repository: repository)
        self.streamCache = EpisodeStreamCache(repository: repository, directory: repository.database.streamCacheDirectory)

        playbackRate = Self.sharedPlaybackRate

        installTimeObserver()
        installTimeControlStatusObserver()
        installInterruptionObserver()
        installAudioRouteObservers()
        showUnfollowedObserver = NotificationCenter.default.addObserver(for: ShowUnfollowed.self) { [weak self] message in
            self?.continueAsAudition(showID: message.showID, feedURL: message.feedURL)
        }
        showFollowedObserver = NotificationCenter.default.addObserver(for: ShowFollowed.self) { [weak self] message in
            // A show followed again has the speed it kept.
            self?.adoptShowSpeeds()
            Task { @MainActor [weak self] in
                await self?.adoptPreviewPlayback(followedFeedURL: message.feedURL)
            }
        }
        episodeMarkedPlayedObserver = NotificationCenter.default.addObserver(for: EpisodeMarkedPlayed.self) { [weak self] message in
            self?.endEpisodeMarkedPlayed(episodeID: message.episodeID)
        }
        episodeResetObserver = NotificationCenter.default.addObserver(for: EpisodeListenStateReset.self) { [weak self] message in
            self?.rewindResetEpisode(episodeID: message.episodeID)
        }
        syncObserver = NotificationCenter.default.addObserver(for: LibrarySyncDidApply.self) { [weak self] _ in
            self?.adoptSyncedState()
            self?.adoptSharedPlaybackRate()
            self?.adoptShowSpeeds()
        }
        // A transcript made here, or taken away, changes whether the episode has one.
        transcriptObserver = NotificationCenter.default.addObserver(for: EpisodeTranscriptDidChange.self) { [weak self] message in
            guard let self, self.currentEpisode?.id == message.episodeID else { return }
            let episodeID = message.episodeID
            Task { [weak self] in
                guard let self else { return }
                let has = await self.repository.hasTranscript(forEpisodeID: episodeID)
                if self.currentEpisode?.id == episodeID { self.hasTranscript = has }
            }
        }
        adoptShowSpeeds()
        observeForUpNext()

        // Pre-warm the media session's command registration and the
        // AVAudioSession category so the first play tap doesn't pay
        // first-call UIKit / AVAudioSession setup time. Activation
        // (setActive(true), which actually interrupts other apps' audio)
        // is deliberately left lazy and only runs when the user starts
        // playback.
        configureRemoteCommandsIfNeeded()
        presetAudioSessionCategoryIfNeeded()
    }

#if DEBUG
    public func loadPreviewEpisode(_ episode: PodcastEpisode, isPlaying previewIsPlaying: Bool = false) {
        currentEpisode = episode
        currentTime = max(0, episode.state.positionSeconds)
        duration = episode.duration ?? 0
        isPlaying = previewIsPlaying
        chapters = []
    }

    func testPersistPlaybackDurationIfMissing(for episodeID: Int64) {
        persistPlaybackDurationIfMissing(for: episodeID)
    }

    func testPlayToEnd() {
        handlePlaybackEnd()
    }
#endif

    /// Waits for every database write the player has made so far.
    public func waitForPendingWrites() async {
        savePausedPlaceIfWaiting()
        await upNextRefresh?.value
        await writes.drain()
    }

    // MARK: Up Next from the source

    private func observeForUpNext() {
        let center = NotificationCenter.default
        upNextObservers = [
            // The hand-picked ones changed: one of the list's may have become one of them, or
            // gone back to being the list's.
            center.addObserver(for: PlayQueueDidChange.self) { [weak self] message in
                guard let self, message.state.handPicked != self.upNextHandPicked else { return }
                self.upNextHandPicked = message.state.handPicked
                self.scheduleUpNextRefresh()
            },
            // The list may hold something else now, or an episode in it may be finished.
            center.addObserver(for: EpisodeLibraryDidChange.self) { [weak self] _ in self?.scheduleUpNextRefresh() },
            center.addObserver(for: EpisodesRestoredByUndo.self) { [weak self] _ in self?.scheduleUpNextRefresh() },
        ]
        // Continue to Next Episode, switched in Settings.
        upNextDefaultsObserver = center.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let continues = ContinuePlayback.current(in: PlayerController.defaults) == .allEpisodes
                guard continues != self.upNextContinues else { return }
                self.scheduleUpNextRefresh()
            }
        }
    }

    /// Reads what follows again shortly: several changes in a row are one reading.
    private func scheduleUpNextRefresh() {
        upNextRefresh?.cancel()
        upNextRefresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.refreshUpNext()
        }
    }

    /// Takes one of the list's following episodes out of Up Next, for as long as this list or
    /// show is what's playing.
    func skipInUpNext(episodeID: Int64) {
        upNextSkippedIDs.insert(episodeID)
        scheduleUpNextRefresh()
    }

    /// Writes what follows in the list or show play began in after the hand-picked episodes:
    /// the next few that play-through would start, by the list as it stands. Nothing with
    /// Continue to Next Episode off, or with nothing to follow.
    private func refreshUpNext() async {
        let continues = ContinuePlayback.current(in: PlayerController.defaults) == .allEpisodes
        upNextContinues = continues
        let repository = self.repository
        func clear() async {
            upNextFromSourceIDs = []
            upNextSource = nil
            upNextSourceTitle = nil
            try? await repository.setQueueFromSource([])
        }
        // An audition that isn't one of the source's has dropped the source already.
        guard continues, let source = playbackSource, let playing = upNextEpisode else {
            return await clear()
        }
        // From the player's episode, or, when that is a hand-picked one, from the last that
        // was played from the source.
        // (A hand-picked one may be in the same list, further on: the list still waits where
        // it was left, not where that one stands.)
        guard let anchorID = sourceAnchorEpisodeID, source.episodeIDs.contains(anchorID) else {
            return await clear()
        }
        var anchor = playing
        if anchorID != playing.id {
            guard let loaded = try? await repository.loadEpisode(episodeID: anchorID) else { return await clear() }
            anchor = loaded
        }
        let handPicked = (try? await repository.playQueueState().handPicked) ?? []
        upNextHandPicked = handPicked
        let following = await playbackProgressCoordinator.followingEpisodes(
            after: anchor,
            playbackSource: source,
            limit: Self.upNextFromSourceLimit,
            excluding: Set(handPicked).union(upNextSkippedIDs).union([playing.id])
        )
        var title: String?
        if let listID = source.listID {
            title = try? await repository.loadEpisodeLists().first(where: { $0.id == listID })?.title
        } else if source.query?.scope.showIDs?.count == 1 {
            title = anchor.showTitle
        }
        // Another episode, or another list, since this was begun: that load reads its own.
        guard playbackSource == source, upNextEpisode?.id == playing.id else { return }
        upNextFromSourceIDs = Set(following.episodes.map(\.id))
        upNextSource = following.source
        if upNextSourceTitle != title { upNextSourceTitle = title }
        try? await repository.setQueueFromSource(following.episodes.map(\.id))
    }

    // `isolated deinit` keeps teardown on the main actor, so these observers can
    // stay ordinary main-actor state. Before it, every one of them needed
    // `nonisolated(unsafe)` purely so a nonisolated deinit could reach them.
    isolated deinit {
        if let periodicObserver {
            player.removeTimeObserver(periodicObserver)
        }

        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }

        if let didBecomeInactiveObserver {
            NotificationCenter.default.removeObserver(didBecomeInactiveObserver)
        }

        if let upNextDefaultsObserver {
            NotificationCenter.default.removeObserver(upNextDefaultsObserver)
        }
        upNextRefresh?.cancel()

        if let resumptionRecommendationObserver {
            NotificationCenter.default.removeObserver(resumptionRecommendationObserver)
        }

        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }

        if let mediaServicesResetObserver {
            NotificationCenter.default.removeObserver(mediaServicesResetObserver)
        }

        durationResolutionTask?.cancel()
        timeControlStatusObservation?.invalidate()
        itemStatusObservation?.invalidate()
        stopWatchingForAudioToMove()
        linkRefreshTask?.cancel()
        if let failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
        }
        if let showUnfollowedObserver {
            NotificationCenter.default.removeObserver(showUnfollowedObserver)
        }
        if let showFollowedObserver {
            NotificationCenter.default.removeObserver(showFollowedObserver)
        }
        if let episodeResetObserver {
            NotificationCenter.default.removeObserver(episodeResetObserver)
        }
        if let episodeMarkedPlayedObserver {
            NotificationCenter.default.removeObserver(episodeMarkedPlayedObserver)
        }
    }

    /// The show of the episode in the player was unfollowed, which let go of the episode's
    /// row unless something holds it. It carries on as an episode of a show that isn't
    /// followed, drawn afresh: its next save makes (or finds) its row, and the list or show
    /// it was playing from no longer follows it.
    private func continueAsAudition(showID: Int64, feedURL: String) {
        guard let episode = currentEpisode, episode.showID == showID, episode.previewFeedURL == nil else {
            return
        }
        // The listening session belongs to a row that may be gone.
        _ = listeningSession.endIfActive()
        PlayerController.defaults.removeObject(forKey: Self.openListeningSessionDefaultsKey)
        // What the player is doing, not what the player last said: the two can disagree for an
        // instant after a pause.
        let wasPlaying = player.rate > 0
        let position = currentTime
        let audition = EphemeralPreviewEpisode.make(
            feedURL: feedURL,
            guid: episode.guid,
            title: episode.title,
            showTitle: episode.showTitle ?? "",
            episodeDescription: episode.episodeDescription,
            audioURL: episode.audioURL,
            publishedAt: episode.publishedAt,
            duration: episode.duration ?? (duration > 0 ? duration : nil),
            episodeArtworkURL: episode.episodeArtworkURL,
            showArtworkURL: episode.showArtworkURL,
            resumePosition: position
        )

        if let download = episode.download, !FileManager.default.fileExists(atPath: download.localFileURL.path) {
            // The file it was playing from went with its row: carry on from the feed's copy,
            // playing only if it was. The old item goes first, or `load` takes this for the
            // episode already loaded and just resumes it.
            player.replaceCurrentItem(with: nil)
            load(audition, from: nil, startAt: position, autoplay: wasPlaying)
            return
        }
        currentEpisode = audition
        ephemeralPreview = EphemeralPreviewPlayback(episodeID: audition.id, feedURL: feedURL, episodeGUID: audition.guid)
        playbackSource = nil
        sourceAnchorEpisodeID = nil
        upNextEpisode = audition
        scheduleUpNextRefresh()
        if wasPlaying { startListeningSessionIfNeeded() }
        persistPosition(episodeID: audition.id, position: position, duration: audition.duration, episode: audition)
        publishEpisodeListUpdate(audition)
    }

    /// A show was followed (from search, by URL, or by import): an episode of it in the
    /// player is a followed show's from here. One drawn from the feed whose row was still
    /// being made takes the row's episode.
    private func adoptPreviewPlayback(followedFeedURL: String) async {
        guard let current = currentEpisode, let feedURL = current.previewFeedURL,
              FeedIdentity.key(for: feedURL) == FeedIdentity.key(for: followedFeedURL),
              let persisted = try? await repository.loadEpisode(feedURL: feedURL, episodeGUID: current.guid),
              currentEpisode?.id == current.id
        else { return }
        if isPlayingEphemeralPreview {
            adoptEphemeralPreview(as: persisted)
        } else {
            var followed = current
            followed.previewFeedURL = nil
            currentEpisode = followed
            publishEpisodeListUpdate(followed)
        }
    }

    /// Whether the loaded item can be resumed. A failed item never recovers, so callers rebuild
    /// it rather than asking it to play again — which only re-arms the spinner.
    private var hasPlayableItem: Bool {
        guard let item = player.currentItem else { return false }
        return item.status != .failed
    }

    /// True while the player is playing an episode drawn from a feed whose row isn't made yet:
    /// an instant at most, at the start of its first play (`keepEpisode`).
    /// Surfaces so chrome that would navigate into the library (the player's info tap) can
    /// stand down — there is no episode to open.
    public var isPlayingEphemeralPreview: Bool {
        guard let ephemeralPreview, let currentEpisode else {
            return false
        }
        return ephemeralPreview.episodeID == currentEpisode.id
    }

    /// The system's Now Playing shows DeepCut. Not after a launch that restored the player until
    /// it plays, nor once another app has played. Observable.
    public var isSystemNowPlaying: Bool {
        nowPlayingSessionController.isSystemPrimary
    }

    /// Feed URL of the preview episode currently playing, if any. Lets a follow flow ask
    /// "is the player still playing something of mine?" without exposing the whole preview state.
    var ephemeralPreviewFeedURL: String? {
        guard isPlayingEphemeralPreview else {
            return nil
        }
        return ephemeralPreview?.feedURL
    }

    /// Swaps the playing episode drawn from a feed for its row's, leaving the audio untouched:
    /// from here on the position, listening session and completion are saved as any
    /// episode's are.
    func adoptEphemeralPreview(as persistedEpisode: PodcastEpisode) {
        guard let ephemeralPreview,
              currentEpisode?.id == ephemeralPreview.episodeID,
              ephemeralPreview.episodeGUID == persistedEpisode.guid
        else {
            return
        }

        var adopted = persistedEpisode
        adopted.state.positionSeconds = max(0, currentTime)
        if (adopted.duration ?? 0) <= 0, duration > 0 {
            adopted.duration = duration
        }

        self.ephemeralPreview = nil
        adoptedDrawnID = ephemeralPreview.episodeID
        adoptedRowID = adopted.id
        currentEpisode = adopted
        // It has a row now, so the player comes back with it after a relaunch.
        rememberSession(for: adopted)
        // The listening session is keyed by episode id and was never going to be recorded for
        // the preview; restart it against the real episode so this sitting still counts.
        _ = listeningSession.endIfActive()
        startListeningSessionIfNeeded()
        publishEpisodeListUpdate(adopted)
        updateNowPlayingInfo(for: adopted)
        refreshNowPlayingContext(for: adopted)
        persistCurrentProgressIfNeeded(for: adopted.id)
    }

    /// `startAt` begins the episode at an offset rather than where it was left
    /// — a timestamp tapped in the episode notes. It rides the same path as the
    /// saved position, so the item is seeked once, after it loads.
    public func play(
        _ episode: PodcastEpisode,
        from source: EpisodePlaybackSource? = nil,
        startAt: TimeInterval? = nil
    ) {
        load(episode, from: source, startAt: startAt, autoplay: true)
    }

    /// Puts an episode in the player, paused: what Play Next does with nothing there, where a
    /// queue would have nothing to follow.
    func cue(_ episode: PodcastEpisode) {
        load(episode, from: nil, startAt: nil, autoplay: false)
    }

    /// Puts back the episode that was in the player when the app last ran, paused where it was
    /// left, with the list it was playing through. Leaves the audio session alone (activating it
    /// would stop other apps' audio before anyone presses play), and stands down if something —
    /// a Siri request on a cold launch — started playing first.
    public func restoreLastSession() async {
        recoverInterruptedListeningSession()
        guard currentEpisode == nil else { return }

        // Only an episode that's really gone (or can't be played) clears the saved session, and
        // then the one before it is tried. A read that fails, as one can while the launch refresh
        // holds the database, leaves both for the next launch rather than losing the player.
        var found: (SavedSession, PodcastEpisode)?
        for key in [Self.lastSessionDefaultsKey, Self.previousSessionDefaultsKey] {
            guard let data = PlayerController.defaults.data(forKey: key),
                  let candidate = try? JSONDecoder().decode(SavedSession.self, from: data)
            else { continue }
            let loaded: PodcastEpisode?
            do {
                loaded = try await repository.loadEpisode(episodeID: candidate.episodeID)
            } catch {
                return
            }
            if let loaded, !loaded.isUnavailable, !loaded.isPreview {
                found = (candidate, loaded)
                break
            }
            PlayerController.defaults.removeObject(forKey: key)
        }
        guard let (saved, episode) = found else { return }
        // The list it was playing through, as the list is saved now: its own page's find and
        // filters aren't kept. A show's page keeps only the rows it had.
        var source = saved.sourceEpisodeIDs.map { EpisodePlaybackSource(episodeIDs: $0) }
        if let listID = saved.sourceListID, source != nil,
           let list = try? await repository.loadEpisodeLists().first(where: { $0.id == listID }) {
            source?.query = list.querySpec
            source?.listID = listID
        }
        guard currentEpisode == nil else { return }

        load(episode, from: source, startAt: nil, autoplay: false)
        // A hand-picked episode isn't in the source: where the source is taken up again is
        // what was saved, which the load has no way to know.
        if let anchorID = saved.sourceAnchorEpisodeID, sourceAnchorEpisodeID == nil,
           playbackSource?.episodeIDs.contains(anchorID) == true {
            sourceAnchorEpisodeID = anchorID
            rememberSession(for: episode)
            scheduleUpNextRefresh()
        }
    }

    private func rememberSession(for episode: PodcastEpisode) {
        // One drawn from a feed has no row to come back to until it is kept.
        guard !episode.isPreview else {
            PlayerController.defaults.removeObject(forKey: Self.lastSessionDefaultsKey)
            PlayerController.defaults.removeObject(forKey: Self.previousSessionDefaultsKey)
            return
        }
        let saved = SavedSession(
            episodeID: episode.id,
            sourceEpisodeIDs: playbackSource?.episodeIDs,
            sourceListID: playbackSource?.listID,
            sourceAnchorEpisodeID: sourceAnchorEpisodeID
        )
        if let data = try? JSONEncoder().encode(saved) {
            let defaults = PlayerController.defaults
            if let last = defaults.data(forKey: Self.lastSessionDefaultsKey),
               let lastSession = try? JSONDecoder().decode(SavedSession.self, from: last),
               lastSession.episodeID != episode.id {
                defaults.set(last, forKey: Self.previousSessionDefaultsKey)
            }
            defaults.set(data, forKey: Self.lastSessionDefaultsKey)
        }
    }

    private func load(
        _ episode: PodcastEpisode,
        from source: EpisodePlaybackSource?,
        startAt: TimeInterval?,
        autoplay: Bool
    ) {
        // Pulled from its feed with no download: there's no file or link left to play, so say
        // so rather than spinning on a stream that can only fail. Anything already loaded for
        // it is still allowed to carry on.
        if episode.isUnavailable, !(currentEpisode?.id == episode.id && hasPlayableItem) {
            playbackFailure = .removedByPublisher(episodeTitle: episode.title)
            return
        }

        // Played from a time in it (a bookmark, a timestamp in its notes), a finished episode
        // is started again, before anything of it is saved.
        var episode = episode
        let startedAgain = autoplay && startAt.map { startAgainIfFinished(&episode, at: $0) } == true
        // Another episode's place, moved to while paused and not yet saved, is saved first.
        savePausedPlaceIfWaiting()

        // An episode carrying a feed URL belongs to a show that isn't followed. One drawn
        // from the feed (no row yet) starts at once and gets its row as its first save
        // (`persistPosition`), which swaps it for the row's episode; one that has a row is
        // saved as any episode is. Recognised here rather than behind a separate entry point
        // so every surface that lists episodes can just call `play`.
        if let previewFeedURL = episode.previewFeedURL {
            if episode.isPreview {
                ephemeralPreview = EphemeralPreviewPlayback(
                    episodeID: episode.id,
                    feedURL: previewFeedURL,
                    episodeGUID: episode.guid
                )
            } else if ephemeralPreview?.episodeID != episode.id {
                ephemeralPreview = nil
            }
            // A preview episode belongs to no library queue, so it must not inherit the one the
            // dock was last playing from — finishing it would advance into an unrelated show.
            // One a list holds is the exception: started from that list, or reached in it by
            // play-through, the list is what follows it (below).
            let followsFromSource = source == nil && upNextFromSourceIDs.contains(episode.id) && upNextSource != nil
            // So is one put up next by hand: the list waits behind it, as behind any
            // hand-picked episode.
            let wasPutUpNext = upNextHandPicked.contains(episode.id)
            auditionFromUpNextID = wasPutUpNext ? episode.id : nil
            if source?.episodeIDs.contains(episode.id) != true, !followsFromSource, !wasPutUpNext {
                playbackSource = nil
                sourceAnchorEpisodeID = nil
            }
            // Record it up front rather than waiting for the first autosave, so even a few
            // seconds of listening is enough to find it again in Recently Played.
            persistPosition(
                episodeID: episode.id,
                position: episode.state.positionSeconds,
                duration: episode.duration,
                episode: episode
            )
        } else {
            auditionFromUpNextID = nil
            if ephemeralPreview?.episodeID != episode.id { ephemeralPreview = nil }
        }

        isRecovering = false
        configureRemoteCommandsIfNeeded()
        if autoplay {
            configureAudioSessionIfNeeded()
        }
        // Preview playback deliberately cleared the queue above; a list it happened to be tapped
        // from (Recently Played passes its whole contents) must not put it back. A source holds
        // an audition only where its list does.
        let takesSource = episode.previewFeedURL == nil || source?.episodeIDs.contains(episode.id) == true
            || (source == nil && upNextFromSourceIDs.contains(episode.id))
        if let source, takesSource {
            playbackSource = source
        }
        upNextEpisode = episode
        if takesSource {
            if let source {
                // Started from a list or show: that is what follows now, from here.
                sourceAnchorEpisodeID = source.episodeIDs.contains(episode.id) ? episode.id : nil
                upNextSkippedIDs = []
            } else if upNextFromSourceIDs.contains(episode.id), let read = upNextSource {
                // One of the source's following episodes, reached by play-through or tapped
                // in Up Next: the source as it was read then holds it, and goes on from it.
                playbackSource = read
                sourceAnchorEpisodeID = episode.id
            }
            // Otherwise a hand-picked one, or one from nowhere: the source waits where it was.
        }
        // An episode leaves Up Next when it starts, however it was started, and what follows
        // is read again from where the player now is.
        let leaves = autoplay
        let repository = self.repository
        let episodeID = episode.id
        writes.enqueue("up next") { [weak self] in
            if leaves { _ = try await repository.dequeue(episodeIDs: [episodeID]) }
            await self?.refreshUpNext()
        }
        // At its show's own speed, if it has one.
        applyPlaybackRate(Self.playbackRate(for: episode))
        // Chosen by the reader, not reached by play-through: a failure is theirs to see.
        if !isContinuing {
            continuedEpisodeID = nil
            continuationSkips = 0
        }
        rememberSession(for: episode)
        playbackEndedAwaitingRemoteAdvance = false
        playbackFailure = nil
        if currentEpisode?.id == episode.id, hasPlayableItem {
            if let startAt {
                if startedAgain, var current = currentEpisode {
                    current.state.isPlayed = false
                    currentEpisode = current
                }
                seek(to: startAt)
            }
            // Already loaded: resume it, unless asked not to play.
            if autoplay, !isPlaying {
                player.playImmediately(atRate: playbackRate)
                isPlaying = true
                startListeningSessionIfNeeded()
                updateNowPlayingInfo()
                refreshNowPlayingContext(for: episode)
            }
            return
        }

        guard var url = episode.playableAudioURL else {
            return
        }
        // Saved whole the last time it streamed: played from the file, so skips don't wait on
        // the network.
        if !url.isFileURL, !episode.isPreview, let cached = EpisodeStreamCache.fileURL(for: episode.id, in: repository.database.streamCacheDirectory) {
            url = cached
        }
        // Switching episodes stops the last one's download, so sampling a few doesn't fetch each
        // in full.
        if currentEpisode?.id != episode.id {
            streamCache.cancel()
        }
        cachedFileAwaitingSwitch = nil

        let completedCurrentOnHandoff = markCurrentEpisodePlayedIfNearEndOnHandoff(toEpisodeID: episode.id)
        endListeningSessionIfNeeded(wasCompletion: completedCurrentOnHandoff)
        // currentEpisode.state.positionSeconds is set once in play() and never
        // advanced during ticks — only currentTime moves. Without this nudge,
        // the outgoing episode's row snapshot keeps the position it had when
        // play() last ran for it (typically 0). The live ring hides that while
        // the episode is current (it reads the ticker), but the instant we hand
        // off the row falls back to the snapshot, and the next tap on that row
        // hands the stale 0 back into play() — losing the user's saved spot.
        // Republish the outgoing episode with currentTime baked in so list
        // snapshots stay in lockstep with what's been persisted. Skip when the
        // near-end-handoff path already republished it as completed.
        if !completedCurrentOnHandoff,
           let outgoing = currentEpisode,
           outgoing.id != episode.id
        {
            var updatedOutgoing = outgoing
            updatedOutgoing.state.positionSeconds = max(0, currentTime)
            if (updatedOutgoing.duration ?? 0) <= 0, duration > 0 {
                updatedOutgoing.duration = duration
            }
            publishEpisodeListUpdate(updatedOutgoing)
        }
        currentEpisode = episode
        currentTime = max(0, startAt ?? episode.state.positionSeconds)
        duration = episode.duration ?? 0

        let item = AVPlayerItem(url: url)
        stopWatchingForAudioToMove()
        currentItemAudioHasMoved = false
        forgetStall()
        player.replaceCurrentItem(with: item)
        currentItemWasRequested = autoplay
        chapters = []
        hasTranscript = false
        resolveDurationWhenAvailable(for: item, episodeID: episode.id)
        observeEnd(of: item)
        observeFailures(of: item, episodeTitle: episode.title)

        loadChapterMetadata(
            for: item,
            audioURL: url,
            audioURLCacheKey: episode.audioURL,
            episodeID: episode.id,
            episodeDuration: duration > 0 ? duration : episode.duration
        )

        if currentTime > 0 {
            let seekTime = CMTime(seconds: currentTime, preferredTimescale: 600)
            player.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero)
        }

        lastPersistedTime = currentTime
        if autoplay {
            player.playImmediately(atRate: playbackRate)
            isPlaying = true
            startListeningSessionIfNeeded()
            // Saved as it starts, as an audition's is above, rather than at the first autosave
            // ten seconds in: its last-played time is what Recently Played and a list sorted by
            // it read, and the library's lists change the instant play starts.
            if !episode.isPreview {
                persistPosition(
                    episodeID: episode.id,
                    position: currentTime,
                    duration: duration > 0 ? duration : episode.duration
                )
            }
        } else {
            isPlaying = false
        }
        updateNowPlayingInfo(for: episode)
        refreshNowPlayingContext(for: episode)
    }

    private func observeEnd(of item: AVPlayerItem) {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePlaybackEnd()
            }
        }
    }

    // MARK: - Saving streamed episodes

    private var currentItemURL: URL? {
        (player.currentItem?.asset as? AVURLAsset)?.url
    }

    /// The episode's audio as a file, for Share Clip: the copy saved as it streamed, or the same
    /// download the player makes of it, begun now if it hasn't been. Nil if it can't be fetched.
    public func audioFile(
        for episode: PodcastEpisode,
        from sourceURL: URL,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async -> URL? {
        await streamCache.file(for: episode, from: sourceURL, onProgress: onProgress)
    }

    /// Playback started: a streaming episode starts saving, and a saved one's three days start
    /// over.
    private func streamCacheOnPlaybackStart() {
        guard let episode = currentEpisode, !episode.isPreview, let url = currentItemURL else { return }
        if !url.isFileURL {
            streamCache.cache(episode, from: url) { [weak self] fileURL in
                self?.cachedFileReady(fileURL, episodeID: episode.id)
            }
        } else if url.deletingLastPathComponent().standardizedFileURL == repository.database.streamCacheDirectory?.standardizedFileURL {
            EpisodeStreamCache.markPlayed(url)
        }
    }

    /// Paused, it moves onto the file now; playing, at the next skip or seek.
    private func cachedFileReady(_ fileURL: URL, episodeID: Int64) {
        guard currentEpisode?.id == episodeID, let url = currentItemURL, !url.isFileURL else { return }
        cachedFileAwaitingSwitch = fileURL
        if !isPlaying {
            switchToCachedFileWhilePaused()
        }
    }

    /// Swaps the stream for the saved file, paused, and reports whether it did. Only `seek(to:)`
    /// calls it: the seek puts the file in place, and holds off ticks from its start until then.
    private func switchToCachedFile() -> Bool {
        guard let fileURL = cachedFileAwaitingSwitch, let episode = currentEpisode, hasPlayableItem else {
            return false
        }
        cachedFileAwaitingSwitch = nil
        let item = AVPlayerItem(url: fileURL)
        // So the new item doesn't start from its beginning before the seek lands.
        player.pause()
        stopWatchingForAudioToMove()
        currentItemAudioHasMoved = false
        forgetStall()
        player.replaceCurrentItem(with: item)
        observeEnd(of: item)
        observeFailures(of: item, episodeTitle: episode.title)
        return true
    }

    private func switchToCachedFileWhilePaused() {
        guard !isPlaying, cachedFileAwaitingSwitch != nil else { return }
        move(to: currentTime)
    }

    public func togglePlayPause() {
        guard player.currentItem != nil else {
            return
        }

        // A failed item can't be resumed; start the episode again from where it was.
        if !hasPlayableItem, let episode = currentEpisode {
            player.replaceCurrentItem(with: nil)
            play(episode, startAt: currentTime)
            return
        }

        if isPlaying {
            pausePlayback()
        } else {
            // A fresh play is not an "ended, waiting for remote advance" state, even when the
            // episode played out before this tap.
            playbackEndedAwaitingRemoteAdvance = false
            currentItemWasRequested = true
            configureAudioSessionIfNeeded()
            resumePlayer()
            isPlaying = true
            startListeningSessionIfNeeded()
        }

        updateNowPlayingInfo()
    }

    /// Pauses without deciding why. Used by the player's toggle and by audio route changes; the
    /// caller is responsible for refreshing Now Playing afterwards.
    private func pausePlayback() {
        guard isPlaying || player.rate > 0 else {
            return
        }
        let wasStalled = stallWatch.isStalled
        player.pause()
        isPlaying = false
        resumeNeedsRebuild = wasStalled
        endListeningSessionIfNeeded(wasCompletion: false)
        // Paused, the episode's row stops reading the live time and falls back to its snapshot,
        // set when play started: it showed the "left" from then. Brought up to where it paused.
        if var paused = currentEpisode {
            paused.state.positionSeconds = max(0, currentTime)
            if (paused.duration ?? 0) <= 0, duration > 0 {
                paused.duration = duration
            }
            currentEpisode = paused
            publishEpisodeListUpdate(paused)
        }
        switchToCachedFileWhilePaused()
    }

    /// Starts the episode that just failed again, from where it was.
    public func retryFailedPlayback() {
        playbackFailure = nil
        guard let episode = currentEpisode else { return }
        player.replaceCurrentItem(with: nil)
        play(episode, startAt: currentTime)
    }

    public func replay(_ episode: PodcastEpisode) {
        playbackEndedAwaitingRemoteAdvance = false
        announceUnplayedByReplay(episode)
        if currentEpisode?.id == episode.id, hasPlayableItem {
            forgetPausedPlace()
            move(to: 0)
            if !isPlaying {
                configureAudioSessionIfNeeded()
                player.playImmediately(atRate: playbackRate)
                isPlaying = true
                startListeningSessionIfNeeded()
            }

            if var current = currentEpisode {
                current.state.positionSeconds = 0
                current.state.isPlayed = false
                currentEpisode = current
            }
            markEpisodeStartedAgain(episodeID: episode.id)
            updateNowPlayingInfo()
            return
        }

        var replayEpisode = episode
        replayEpisode.state.positionSeconds = 0
        replayEpisode.state.isPlayed = false
        markEpisodeStartedAgain(episodeID: episode.id)
        play(replayEpisode)
    }

    /// Playing a played episode again marks it unplayed at the tap, with a way back. Undo stops it and puts the episode's state back as it was, once the
    /// pause's own save has landed.
    private func announceUnplayedByReplay(_ episode: PodcastEpisode) {
        guard episode.state.isPlayed, !episode.isPreview else { return }
        let before = episode.state
        PlayerNotice.say(String(localized: "Marked unplayed", bundle: .module)) { [weak self] in
            guard let self else { return }
            if self.currentEpisode?.id == episode.id {
                if self.isPlaying { self.togglePlayPause() }
                self.currentEpisode?.state = before
            }
            let repository = self.repository
            self.writes.enqueue("undoing a replay's unplayed mark") {
                try await repository.restoreListenStates([episode.id: before])
                NotificationCenter.default.announce(EpisodesRestoredByUndo(episodeIDs: [episode.id]))
            }
        }
    }

    public func setPlaybackRate(_ rate: Float) {
        let clamped = max(0.5, min(3.0, rate))
        playbackRate = clamped
        // Playing a show that keeps its own speed, the change is that show's; otherwise it's
        // the speed everything else plays at.
        if let episode = currentEpisode, episode.previewFeedURL == nil,
           Self.showPlaybackRate(showID: episode.showID) != nil {
            setSpeed(clamped, forShowID: episode.showID)
        } else {
            PlayerController.defaults.set(clamped, forKey: Self.playbackRateDefaultsKey)
        }

        if isPlaying {
            setPlayerRate(clamped)
        }

        updateNowPlayingInfo()
    }

    public func seek(by seconds: Double) {
        // Not past the end: a skip of an hour from Shortcuts asked for a time that isn't there.
        let upper = duration > 0 ? duration : .greatestFiniteMagnitude
        let target = min(max(0, currentTime + seconds), upper)
        seek(to: target)
        registerSessionSkip(delta: seconds)
    }

    /// Moves to a time. Paused, the place is saved a moment after the last such move (a skip
    /// or a scrub made while paused was kept only in memory, and lost when the app closed).
    public func seek(to seconds: Double) {
        move(to: seconds)
        if !isPlaying, currentEpisode != nil { savePausedPlaceSoon() }
    }

    /// The seek alone, for the player's own moves (an end's rewind, a reset, a place taken
    /// from sync), which are not the listener's place to save.
    private func move(to seconds: Double) {
        let clamped = max(0, seconds)
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        seekGeneration += 1
        let generation = seekGeneration
        isSeeking = true
        currentTime = clamped
        // Where the audio stands is about to change: the watch starts over from there.
        stallWatch.reset()
        updateNowPlayingInfo()
        // The seek breaks the audio anyway, so the stream gives way to its saved file here.
        let switched = switchToCachedFile()
        player.seek(to: target) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == generation else { return }
                self.isSeeking = false
            }
        }
        if switched, isPlaying {
            player.playImmediately(atRate: playbackRate)
        }
    }

    /// How long after a paused move its place is saved: a scrub's steps are one save.
    static let pausedPlaceDelay: Duration = .milliseconds(400)

    private func savePausedPlaceSoon() {
        pausedPlaceSave?.cancel()
        pausedPlaceSave = Task { [weak self] in
            try? await Task.sleep(for: Self.pausedPlaceDelay)
            guard !Task.isCancelled else { return }
            self?.savePausedPlaceIfWaiting()
        }
    }

    /// Saves a paused move's place now, if one is waiting. A finished episode's is not
    /// saved: its finish stands until it is played again.
    private func savePausedPlaceIfWaiting() {
        guard pausedPlaceSave != nil else { return }
        pausedPlaceSave?.cancel()
        pausedPlaceSave = nil
        guard var episode = currentEpisode, !episode.state.isPlayed else { return }
        persistCurrentProgressIfNeeded(for: episode.id)
        lastPersistedTime = currentTime
        // Still paused, its rows read the snapshot: brought to where it now stands.
        if !isPlaying {
            episode.state.positionSeconds = max(0, currentTime)
            currentEpisode = episode
            publishEpisodeListUpdate(episode)
        }
    }

    private func forgetPausedPlace() {
        pausedPlaceSave?.cancel()
        pausedPlaceSave = nil
    }

    /// Plays the player's own episode from a time, paused or not: a bookmark's play. A
    /// finished one is started again, as from any time (`startAgainIfFinished`).
    public func playCurrentEpisode(from seconds: Double) {
        guard var episode = currentEpisode else { return }
        if startAgainIfFinished(&episode, at: seconds) { currentEpisode = episode }
        seek(to: seconds)
        if !isPlaying { togglePlayPause() }
    }

    /// A finished episode played from a time in it is no longer finished: its place is saved
    /// as it plays, where a finished one's is refused, so a pause kept nothing and the next
    /// tap started it over. Said as Replay's is, with its Undo. True if it was.
    private func startAgainIfFinished(_ episode: inout PodcastEpisode, at seconds: Double) -> Bool {
        guard seconds > 0, episode.state.isPlayed, !episode.isPreview else { return false }
        announceUnplayedByReplay(episode)
        episode.state.isPlayed = false
        markEpisodeStartedAgain(episodeID: episode.id)
        return true
    }

    public func seek(toChapter chapter: EpisodeChapter) {
        seek(to: chapter.startTime)
    }

    public var currentChapterIndex: Int? {
        chapters.currentChapterIndex(for: currentTime)
    }

    public var currentChapter: EpisodeChapter? {
        chapters.currentChapter(for: currentTime)
    }

    /// A timer of so many minutes of listening: it counts down only while playing, and
    /// stands still while paused.
    public func setSleepTimer(minutes: Int) {
        sleepTimerEndsWithEpisode = false
        // A day at most: the watch sends minutes as it likes, and a huge count would overflow.
        let total = TimeInterval(min(max(minutes, 1), 24 * 60) * 60)
        sleepCountdown = SleepCountdown(total: total)
        runSleepCountdown()
    }

    /// Brings the countdown in step with whether the player is playing: counting to an end
    /// time while it is, standing at its time left while it isn't.
    private func runSleepCountdown(now: Date = Date()) {
        guard var countdown = sleepCountdown else { return }
        countdown.setPlaying(isPlaying, at: now)
        sleepCountdown = countdown
        let total = countdown.total
        if let endDate = countdown.endDate {
            saveSleepTimer(SavedSleepTimer(endDate: endDate, total: total))
            sleepTimerEndDate = endDate
            sleepTimerController.start(
                until: endDate,
                total: total,
                onStateChange: { [weak self] remaining, total in
                    // Its last word, as it runs out, is the elapsed handler's to say.
                    guard let self, remaining != nil else { return }
                    self.sleepTimerRemaining = remaining
                    // Set only as it changes: the watch is told when it does.
                    if self.sleepTimerTotalDuration != total { self.sleepTimerTotalDuration = total }
                },
                onElapsed: { [weak self] in
                    self?.handleSleepTimerElapsed()
                }
            )
        } else {
            sleepTimerController.cancel()
            let left = countdown.remaining(at: now)
            saveSleepTimer(SavedSleepTimer(total: total, left: left))
            sleepTimerEndDate = nil
            sleepTimerRemaining = left
            if sleepTimerTotalDuration != total { sleepTimerTotalDuration = total }
        }
    }

    public func setSleepTimerToEndOfEpisode() {
        cancelSleepTimer()
        sleepTimerEndsWithEpisode = true
        saveSleepTimer(currentEpisode.map { SavedSleepTimer(endOfEpisodeID: $0.id) })
    }

    public func cancelSleepTimer() {
        sleepTimerController.cancel()
        sleepCountdown = nil
        sleepTimerRemaining = nil
        sleepTimerTotalDuration = nil
        sleepTimerEndDate = nil
        sleepTimerEndsWithEpisode = false
        saveSleepTimer(nil)
    }

    private func saveSleepTimer(_ saved: SavedSleepTimer?) {
        if let saved, let data = try? JSONEncoder().encode(saved) {
            PlayerController.defaults.set(data, forKey: Self.sleepTimerDefaultsKey)
        } else {
            PlayerController.defaults.removeObject(forKey: Self.sleepTimerDefaultsKey)
        }
    }

    /// Run as playback starts, not at launch: a timer only comes back if it's still running
    /// when the listener presses play again. Anything stale is forgotten.
    private func restoreSavedSleepTimer() {
        // A live timer is the saved one already.
        guard sleepTimerRemaining == nil, !sleepTimerEndsWithEpisode,
              let data = PlayerController.defaults.data(forKey: Self.sleepTimerDefaultsKey)
        else { return }
        saveSleepTimer(nil)
        guard let saved = try? JSONDecoder().decode(SavedSleepTimer.self, from: data) else { return }
        if let left = saved.left, left > 0 {
            // It stood still when the app closed: it goes on from there.
            sleepCountdown = SleepCountdown(total: saved.total ?? left, left: left)
            runSleepCountdown()
        } else if let endDate = saved.endDate, endDate > Date() {
            // It was counting when the app closed: the time since counts.
            let left = endDate.timeIntervalSinceNow
            sleepCountdown = SleepCountdown(total: saved.total ?? left, left: left)
            runSleepCountdown()
        } else if let episodeID = saved.endOfEpisodeID, episodeID == currentEpisode?.id {
            sleepTimerEndsWithEpisode = true
            saveSleepTimer(saved)
        }
    }

    private func installTimeObserver() {
        let interval = CMTime(seconds: 1, preferredTimescale: 600)
        // Handled in place on the main queue, not in a Task: the hop let a tick sampled before a
        // seek run after that seek's completion had cleared `isSeeking`, writing the old position
        // back. The scrubber's thumb jumped back to where playback was, then on to the drop point
        // with the next tick.
        periodicObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                self?.handleTick(time)
            }
        }
    }

    private func installTimeControlStatusObserver() {
        timeControlStatusObservation = player.observe(
            \.timeControlStatus,
            options: [.new]
        ) { [weak self] player, _ in
            let status = player.timeControlStatus
            // When AVPlayer fires KVO on the main thread (typical) handle it
            // synchronously so the spinner clears in the same frame the
            // status flips to .playing. The async Task hop used to add up to
            // one runloop pass between "audio audible" and "isLoading=false",
            // which the user perceived as the spinner sticking around after
            // playback started.
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleTimeControlStatusChange(status)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleTimeControlStatusChange(status)
                }
            }
        }
    }

    private func handleTimeControlStatusChange(_ status: AVPlayer.TimeControlStatus) {
        // Dedupe re-emissions of the same status. AVPlayer fires KVO with
        // the current value at several points — including during item swap,
        // where the OLD item's `.playing` state can be re-emitted before
        // the new item is attached. Treating those as fresh `.playing`
        // events would briefly clear isLoading, flickering the spinner off
        // and the pause icon on before the real new-item transitions
        // (.waitingToPlay → .playing) arrive.
        guard lastObservedTimeControlStatus != status else { return }
        lastObservedTimeControlStatus = status

        // `player.rate` is the latest play or pause request (every play goes through
        // `playImmediately(atRate:)`, every pause through `pause()`), so it tells a live status from
        // one that arrives after the user already changed their mind: quick pause–play–pause taps
        // can deliver the middle tap's `.playing` after the last pause.
        let playRequested = player.rate > 0

        if status == .playing {
            recovery.audioDidPlay()
            if !currentItemAudioHasMoved {
                watchForAudioToMove()
            }
            if !isPlaying, playRequested {
                isPlaying = true
                updateNowPlayingInfo()
            }
        }
        refreshLoadingState()
    }

    /// The one place the spinner is decided. It shows while play has been asked for and the
    /// audio isn't moving yet — a new item buffering, a resume AVPlayer hasn't acted on — and
    /// while a failed start is being retried (`isRecovering`). It reads AVPlayer's status live
    /// rather than the last status it reported, which during an item swap can be the old item's
    /// `.playing` again. `player.rate` is the latest play or pause request (every play goes
    /// through `playImmediately(atRate:)`, every pause through `pause()`), so a pause AVPlayer
    /// made on its own — a route change — isn't waited on as if it were a start.
    private func refreshLoadingState() {
        let loading = isRecovering
            || (isPlaying && stallWatch.isStalled)
            || (isPlaying && player.rate > 0
                && (player.timeControlStatus != .playing || !currentItemAudioHasMoved))
        if isLoading != loading {
            isLoading = loading
        }
        updateFirstPlayDeadline(isLoading: loading)
    }

    /// Times the wait for an item's first audio: only before any has played, so a stall later in
    /// an episode is left to buffer.
    private func updateFirstPlayDeadline(isLoading: Bool) {
        guard isLoading, !currentItemAudioHasMoved, !currentItemIsStallRebuild, let item = player.currentItem else {
            firstPlayDeadlineTask?.cancel()
            firstPlayDeadlineTask = nil
            firstPlayDeadlineItem = nil
            return
        }
        guard item !== firstPlayDeadlineItem else { return }
        firstPlayDeadlineItem = item
        firstPlayDeadlineTask?.cancel()
        firstPlayDeadlineTask = Task { @MainActor [weak self, weak item] in
            try? await Task.sleep(for: Self.firstPlayDeadline)
            guard !Task.isCancelled, let self, let item, self.isLoading, !self.currentItemAudioHasMoved else { return }
            self.linkRefreshTask?.cancel()
            self.handlePlaybackFailure(of: item, error: URLError(.timedOut), episodeTitle: self.currentEpisode?.title ?? "")
        }
    }

    /// Keeps the spinner up from `.playing` until the time moves a twentieth of a second past it.
    private func watchForAudioToMove() {
        stopWatchingForAudioToMove()
        let mark = CMTimeAdd(player.currentTime(), CMTime(value: 1, timescale: 20))
        audioMovedObserver = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: mark)],
            queue: .main
        ) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stopWatchingForAudioToMove()
                self.currentItemAudioHasMoved = true
                self.refreshLoadingState()
            }
        }
    }

    private func stopWatchingForAudioToMove() {
        if let audioMovedObserver {
            player.removeTimeObserver(audioMovedObserver)
            self.audioMovedObserver = nil
        }
    }

    /// Interruption handling comes in two halves. `didBecomeInactive` tells us the
    /// session stopped and whether that was the system interrupting us or our own
    /// deactivation; `resumptionRecommendation` arrives later with the system's call
    /// on whether to pick back up. Both closures are already `@MainActor`, so unlike
    /// the old `interruptionNotification` path there's no hop back onto the actor.
    private func installInterruptionObserver() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()

        didBecomeInactiveObserver = NotificationCenter.default.addObserver(
            of: session,
            for: .didBecomeInactive
        ) { [weak self] message in
            self?.handleAudioSessionDidBecomeInactive(message.deactivationResult)
        }

        resumptionRecommendationObserver = NotificationCenter.default.addObserver(
            of: session,
            for: .resumptionRecommendation
        ) { [weak self] message in
            self?.handleAudioSessionResumptionRecommendation(message.recommendation)
        }
        #endif
    }

    /// Audio route changes and media-services resets are separate from interruptions: the
    /// session stays active, but the route we were playing to can disappear (headphones
    /// unplugged) and the system can rebuild its audio objects under us.
    private func installAudioRouteObservers() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let rawReason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            MainActor.assumeIsolated {
                guard let self,
                      let rawReason,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason)
                else {
                    return
                }
                self.handleAudioRouteChange(reason)
            }
        }

        mediaServicesResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMediaServicesReset()
            }
        }
        #endif
    }

    #if os(iOS)
    private func handleAudioRouteChange(_ reason: AVAudioSession.RouteChangeReason) {
        // Headphones were unplugged: stop rather than carrying on through the speaker, and make
        // the player and lock screen say so.
        guard reason == .oldDeviceUnavailable else {
            return
        }
        pausePlayback()
        updateNowPlayingInfo()
    }
    #endif

    private func handleMediaServicesReset() {
        // The session's audio objects are gone; rebuild the category and activation on the next
        // play, and stop claiming we're still playing.
        hasPresetAudioSessionCategory = false
        hasActivatedAudioSession = false
        wasPlayingBeforeInterruption = false
        pausePlayback()
        updateNowPlayingInfo()
    }

    #if os(iOS)
    private func handleAudioSessionDidBecomeInactive(
        _ result: AVAudioSession.DeactivationResult
    ) {
        switch result {
        case .systemInterruption:
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying {
                isPlaying = false
                endListeningSessionIfNeeded(wasCompletion: false)
                updateNowPlayingInfo()
            }
        case .appDeactivated:
            // We tore our own session down, so there is nothing to resume later and
            // nothing to pause that we didn't already pause ourselves.
            wasPlayingBeforeInterruption = false
        @unknown default:
            break
        }
    }
    #endif

    #if os(iOS)
    private func handleAudioSessionResumptionRecommendation(
        _ recommendation: AVAudioSession.ResumptionRecommendation
    ) {
        let wasPlaying = wasPlayingBeforeInterruption
        wasPlayingBeforeInterruption = false

        // The system's recommendation only authorizes a resume; whether we *want* one
        // still depends on us having been playing when the interruption landed, so a
        // manual pause mid-interruption stays paused.
        guard wasPlaying, recommendation == .shouldResume, player.currentItem != nil else {
            return
        }

        handleRemotePlayCommand()
    }
    #endif

    private func handleTick(_ time: CMTime) {
        guard let episode = currentEpisode else {
            return
        }

        if isSeeking {
            return
        }

        let seconds = max(0, CMTimeGetSeconds(time))
        guard seconds.isFinite else {
            return
        }

        // The status observer is the usual way the spinner clears, but a pause and play in quick
        // succession can leave AVPlayer at `.playing` throughout, so the change it waits for never
        // comes (or arrives as a repeat and is deduped). A tick while AVPlayer says it's playing
        // settles it, and time moving past where it was settles that the audio has started.
        if player.timeControlStatus == .playing {
            if !currentItemAudioHasMoved, player.rate > 0, seconds > currentTime {
                stopWatchingForAudioToMove()
                currentItemAudioHasMoved = true
            }
            lastObservedTimeControlStatus = .playing
        }
        refreshLoadingState()

        let previousDuration = duration

        if let currentItemDuration = player.currentItem?.duration.seconds,
           currentItemDuration.isFinite,
           currentItemDuration > 0
        {
            duration = currentItemDuration
        }

        // Ignore backward jumps to currentTime while still loading. After
        // `replaceCurrentItem` AVPlayer briefly reports the new item's
        // pre-seek position (often 0) before our seek to the saved spot
        // takes effect; without this guard the periodic observer would
        // clobber `currentTime` back to 0 and the row's progress arc
        // would visibly flash to empty on every tap. Once AVPlayer
        // reports `.playing` (isLoading=false) we trust the ticker.
        let allowsCurrentTimeUpdate = !isLoading || seconds + 1 >= currentTime
        if allowsCurrentTimeUpdate {
            currentTime = seconds
            if isPlaying, !isLoading {
                listeningSession.recordPosition(seconds, rate: Double(playbackRate))
            }

            if abs(seconds - lastPersistedTime) >= 10 {
                lastPersistedTime = seconds
                checkpointListeningSession()
                let durationSnapshot = duration > 0 ? duration : episode.duration
                persistPosition(
                    episodeID: episode.id,
                    position: seconds,
                    duration: durationSnapshot
                )
            }
        }

        // Avoid pushing full lock-screen metadata updates every second.
        // iOS advances elapsed time automatically using elapsedPlaybackTime + playbackRate.
        if duration > 0, abs(previousDuration - duration) >= 1 {
            applyResolvedDuration(duration, episodeID: episode.id)
        }
    }

    private func resolveDurationWhenAvailable(for item: AVPlayerItem, episodeID: Int64) {
        durationResolutionTask?.cancel()
        durationResolutionTask = Task { [weak self, weak item] in
            let assetDuration: CMTime?
            if #available(iOS 16.0, *) {
                assetDuration = try? await item?.asset.load(.duration)
            } else {
                assetDuration = item?.asset.duration
            }

            guard !Task.isCancelled,
                  let seconds = assetDuration?.seconds,
                  seconds.isFinite,
                  seconds > 0
            else {
                return
            }

            await MainActor.run { [weak self, weak item] in
                guard let self,
                      !Task.isCancelled,
                      self.player.currentItem === item,
                      self.currentEpisode?.id == episodeID
                else {
                    return
                }

                self.applyResolvedDuration(seconds, episodeID: episodeID)
            }
        }
    }

    private func applyResolvedDuration(_ resolvedDuration: TimeInterval, episodeID: Int64) {
        guard resolvedDuration.isFinite, resolvedDuration > 0 else {
            return
        }

        let hadNoDuration = duration <= 0
        duration = resolvedDuration

        // The measured asset wins over the feed's figure, which often predates inserted ads.
        guard var ep = currentEpisode, ep.id == episodeID,
              abs((ep.duration ?? 0) - resolvedDuration) >= 1
        else {
            if hadNoDuration {
                updateNowPlayingInfo()
            }
            return
        }

        ep.duration = resolvedDuration
        currentEpisode = ep
        publishEpisodeListUpdate(ep)

        if !isEphemeralPreview(episodeID) {
            let repository = self.repository
            writes.enqueue("measured duration") {
                try await repository.setEpisodeDurationFromPlayback(
                    episodeID: episodeID,
                    durationSeconds: resolvedDuration
                )
            }
        }

        updateNowPlayingInfo()
    }

    private func resolvedPlaybackDuration(for episode: PodcastEpisode) -> TimeInterval? {
        if duration > 0 {
            return duration
        }
        if let episodeDuration = episode.duration, episodeDuration > 0 {
            return episodeDuration
        }
        if let itemDuration = player.currentItem?.duration.seconds,
           itemDuration.isFinite,
           itemDuration > 0 {
            return itemDuration
        }
        return nil
    }

    /// Backfills episode duration from the player when RSS omitted `itunes:duration`.
    private func persistPlaybackDurationIfMissing(for episodeID: Int64) {
        guard let episode = currentEpisode, episode.id == episodeID else {
            return
        }
        guard (episode.duration ?? 0) <= 0 else {
            return
        }
        guard let resolvedDuration = resolvedPlaybackDuration(for: episode) else {
            return
        }
        applyResolvedDuration(resolvedDuration, episodeID: episodeID)
    }

    /// `mayContinue` is false for an end that didn't come from playing, so "Continue to Next
    /// Episode" has nothing to carry on from.
    /// `recordsCompletion` is false when the end wasn't a listen: a finish heard on another
    /// device, which has counted it, or a mark. No play count, no last-heard stamp, and the
    /// session closes as not a completion (what was heard still counts as heard).
    private func handlePlaybackEnd(mayContinue: Bool = true, recordsCompletion: Bool = true) {
        guard let currentEpisode else {
            return
        }

        endListeningSessionIfNeeded(wasCompletion: recordsCompletion, atFinish: true)

        isPlaying = false
        playbackEndedAwaitingRemoteAdvance = true
        // Rewind the AVPlayerItem so re-tapping play starts from the beginning
        // rather than trying to play from the end of the stream. A seek, so the
        // tick AVPlayer sends as playback stops can't put the old time back.
        forgetPausedPlace()
        move(to: 0)

        persistPlaybackDurationIfMissing(for: currentEpisode.id)
        let episodeForCompletion = self.currentEpisode ?? currentEpisode
        let completedEpisode = playbackProgressCoordinator.completedEpisodeSnapshot(from: episodeForCompletion)
        self.currentEpisode = completedEpisode
        publishEpisodeListUpdate(completedEpisode)
        updateNowPlayingInfo(for: completedEpisode)

        // The timer wins over "Continue to Next Episode": it ends here and goes off.
        let sleepsHere = sleepTimerEndsWithEpisode
        sleepTimerEndsWithEpisode = false
        if sleepsHere { saveSleepTimer(nil) }

        // Off stops here. Otherwise the queue goes on; All Episodes is also for carrying on
        // into the list or show once the queue is empty.
        let mode = ContinuePlayback.current(in: PlayerController.defaults)
        let continuesToNext = mayContinue && !sleepsHere && mode != .off
        let continuesIntoSource = mode == .allEpisodes
        let completionSaved: Task<Void, Never>
        // An episode of a show that isn't followed ends where it is, unless a list holds it
        // and it was playing from that list: then the list goes on, as after any of its
        // episodes. One put up next by hand goes on too, to the next up or back to the list.
        let endsHere = currentEpisode.previewFeedURL != nil
            && playbackSource?.episodeIDs.contains(currentEpisode.id) != true
            && auditionFromUpNextID != currentEpisode.id
        if isEphemeralPreview(currentEpisode.id) {
            guard let saved = markPreviewPlaybackCompleted(recordsCompletion: recordsCompletion), !endsHere else { return }
            completionSaved = saved
        } else {
            let repository = self.repository
            let episodeID = currentEpisode.id
            completionSaved = writes.enqueue("completion") {
                if recordsCompletion {
                    try await repository.recordEpisodePlaybackCompleted(episodeID: episodeID)
                }
            }
            if endsHere { return }
        }
        if continuesToNext {
            Task {
                // After the completion is saved, so the next pick sees this one as played.
                await completionSaved.value
                await playNextEpisodeAfterCompletedCurrentEpisode(continuesIntoSource: continuesIntoSource)
            }
        }
    }

    /// The player's episode was marked played: it stops and ends there, as if it had played out,
    /// but a mark is never a listen, so nothing is counted.
    /// One that's paused doesn't go on to the next, and one already finished isn't finished again.
    private func endEpisodeMarkedPlayed(episodeID: Int64, recordsCompletion: Bool = false) {
        guard let currentEpisode, currentEpisode.id == episodeID,
              isPlaying || !currentEpisode.state.isPlayed
        else {
            return
        }

        let wasPlaying = isPlaying
        player.pause()
        handlePlaybackEnd(mayContinue: wasPlaying, recordsCompletion: recordsCompletion)
    }

    /// Sync brought changes from another device. If the player's episode is sitting paused, it takes
    /// what happened to it there: played further, finished, or marked never started. A playing
    /// episode is left alone; what it saves next is the newer word, and goes the other way.
    private func adoptSyncedState() {
        guard !isPlaying, let current = currentEpisode, !current.isPreview else { return }
        let repository = self.repository
        Task { [weak self] in
            // A pause's own save may still be on its way to the database.
            await self?.waitForPendingWrites()
            guard let fresh = try? await repository.loadEpisode(episodeID: current.id),
                  let self, !self.isPlaying, var episode = self.currentEpisode, episode.id == current.id
            else { return }
            let state = fresh.state
            if state.isPlayed, !episode.state.isPlayed {
                self.endEpisodeMarkedPlayed(episodeID: episode.id, recordsCompletion: false)
                return
            }
            guard abs(state.positionSeconds - self.currentTime) > 1 else { return }
            self.forgetPausedPlace()
            self.move(to: state.positionSeconds)
            self.lastPersistedTime = state.positionSeconds
            episode.state = state
            self.currentEpisode = episode
            self.publishEpisodeListUpdate(episode)
            self.updateNowPlayingInfo(for: episode)
        }
    }

    /// Never started, from whichever screen: the player's episode stops and goes back to its start,
    /// so Play doesn't pick up where it was and save it in progress again.
    private func rewindResetEpisode(episodeID: Int64) {
        guard var current = currentEpisode, current.id == episodeID else { return }
        forgetPausedPlace()
        move(to: 0)
        lastPersistedTime = 0
        if isPlaying {
            pausePlayback()
        }
        // Pausing saves the position, and a periodic save may be on its way: cleared again
        // behind them, so the episode stays never started.
        let repository = self.repository
        writes.enqueue("never started") {
            try await repository.clearListenState(episodeID: episodeID)
        }
        current.state = .empty
        currentEpisode = current
        publishEpisodeListUpdate(current)
        updateNowPlayingInfo(for: current)
    }

    private func markEpisodeStartedAgain(episodeID: Int64) {
        guard !isEphemeralPreview(episodeID) else {
            return
        }

        let repository = self.repository
        writes.enqueue("unplayed after a replay") {
            try await repository.setPlayed(episodeID: episodeID, isPlayed: false)
        }
    }

    private func markCurrentEpisodePlayedIfNearEndOnHandoff(toEpisodeID incomingID: Int64) -> Bool {
        // Loading the same episode again (Retry, a fresh link) hands off to nothing: it plays
        // on and is finished when it ends.
        guard let currentEpisode, currentEpisode.id != incomingID else {
            return false
        }

        let durationSnapshot = duration > 0 ? duration : currentEpisode.duration
        guard playbackProgressCoordinator.shouldMarkPlayedOnPlaybackHandoff(
            episode: currentEpisode,
            position: currentTime,
            duration: durationSnapshot
        ) else {
            return false
        }

        persistPlaybackDurationIfMissing(for: currentEpisode.id)
        let episodeForCompletion = self.currentEpisode ?? currentEpisode
        let completedEpisode = playbackProgressCoordinator.completedEpisodeSnapshot(from: episodeForCompletion)
        self.currentEpisode = completedEpisode
        publishEpisodeListUpdate(completedEpisode)

        if isEphemeralPreview(currentEpisode.id) {
            markPreviewPlaybackCompleted()
        } else {
            let repository = self.repository
            let episodeID = currentEpisode.id
            writes.enqueue("completion on handoff") {
                try await repository.recordEpisodePlaybackCompleted(episodeID: episodeID)
            }
        }

        return true
    }

    private func publishEpisodeListUpdate(_ episode: PodcastEpisode) {
        episodeListUpdateSequence &+= 1
        episodeListUpdate = EpisodePlaybackListUpdate(
            sequence: episodeListUpdateSequence,
            episode: episode
        )
    }

    private func startListeningSessionIfNeeded() {
        guard isPlaying, let episode = currentEpisode else {
            return
        }
        listeningSession.startIfNeeded(episodeID: episode.id)
    }

    /// Saves the session so far, beside the position. Overwritten every ten seconds of play and
    /// cleared when the session ends; one still there at launch is a session the app died in.
    private func checkpointListeningSession() {
        guard let snapshot = listeningSession.snapshot(), !isEphemeralPreview(snapshot.episodeID),
              let data = try? JSONEncoder().encode(snapshot)
        else { return }
        PlayerController.defaults.set(data, forKey: Self.openListeningSessionDefaultsKey)
    }

    /// Records the session the last run was killed in, up to its last checkpoint.
    private func recoverInterruptedListeningSession() {
        let defaults = PlayerController.defaults
        guard let data = defaults.data(forKey: Self.openListeningSessionDefaultsKey) else { return }
        defaults.removeObject(forKey: Self.openListeningSessionDefaultsKey)
        guard !listeningSession.isActive,
              let snapshot = try? JSONDecoder().decode(ListeningSessionTracker.Snapshot.self, from: data)
        else { return }
        let repository = self.repository
        writes.enqueue("interrupted listening session") {
            try await repository.recordListeningSession(
                episodeID: snapshot.episodeID,
                startedAt: snapshot.startedAt,
                endedAt: snapshot.endedAt,
                listenedSeconds: snapshot.listenedSeconds,
                wasCompletion: false,
                forwardSkipCount: snapshot.forwardSkipCount,
                backwardSkipCount: snapshot.backwardSkipCount,
                heardRanges: snapshot.heardRanges
            )
            NotificationCenter.default.post(ListeningSessionRecorded(episodeID: snapshot.episodeID))
        }
    }

    /// `atFinish` is an end that finishes the episode, counted or not: its place is the finish's
    /// to write, not this session's.
    private func endListeningSessionIfNeeded(wasCompletion: Bool, atFinish: Bool = false) {
        guard let snapshot = listeningSession.endIfActive() else {
            return
        }
        PlayerController.defaults.removeObject(forKey: Self.openListeningSessionDefaultsKey)

        if !wasCompletion && !atFinish {
            persistCurrentProgressIfNeeded(for: snapshot.episodeID)
        }

        // Listening history is a library statistic; an episode you auditioned from a show
        // you never followed has nowhere to hang it (`listen_sessions` is keyed by
        // episode id) and shouldn't skew the library's stats either.
        guard !isEphemeralPreview(snapshot.episodeID) else {
            return
        }

        let repository = self.repository
        writes.enqueue("listening session") {
            try await repository.recordListeningSession(
                episodeID: snapshot.episodeID,
                startedAt: snapshot.startedAt,
                endedAt: snapshot.endedAt,
                listenedSeconds: snapshot.listenedSeconds,
                wasCompletion: wasCompletion,
                forwardSkipCount: snapshot.forwardSkipCount,
                backwardSkipCount: snapshot.backwardSkipCount,
                heardRanges: snapshot.heardRanges
            )
            NotificationCenter.default.post(ListeningSessionRecorded(episodeID: snapshot.episodeID))
        }
    }

    /// The listen under way, as Listening counts it: what would be saved if it paused now. Nil
    /// with nothing playing, for an episode with no row, or under a second.
    public func listeningInProgress(now: Date = Date()) -> ListeningSample? {
        guard let snapshot = listeningSession.snapshot(endedAt: now), snapshot.listenedSeconds >= 1,
              !isEphemeralPreview(snapshot.episodeID),
              let episode = currentEpisode, episode.id == snapshot.episodeID
        else { return nil }
        return ListeningSample(
            episodeID: snapshot.episodeID,
            showID: episode.showID,
            startedAt: snapshot.startedAt,
            listenedSeconds: snapshot.listenedSeconds,
            wasCompletion: false,
            heardRanges: snapshot.heardRanges
        )
    }

    private func registerSessionSkip(delta: Double) {
        listeningSession.registerSkip(delta: delta)
    }

    /// Immediately persists the playing episode's position. Called when the app backgrounds so a
    /// later force-quit keeps the saved spot within a second of reality — and a near-end position is
    /// captured for the launch-time completion reconciliation — instead of losing up to one autosave
    /// interval. Paused, it saves only a move made since the pause (the pause saved the rest).
    public func persistPlaybackProgressOnBackground() {
        // Paused: a move made since the pause may still be waiting to be saved.
        savePausedPlaceIfWaiting()
        guard isPlaying, let episode = currentEpisode else {
            return
        }

        persistCurrentProgressIfNeeded(for: episode.id)
        lastPersistedTime = currentTime
    }

    private func persistCurrentProgressIfNeeded(for episodeID: Int64) {
        guard let episode = currentEpisode, episode.id == episodeID else {
            return
        }

        persistPosition(
            episodeID: episodeID,
            position: currentTime,
            duration: duration > 0 ? duration : episode.duration
        )
    }

    /// Single door for position writes. An episode drawn from a feed gets its row here, with
    /// its first save, and the player takes the row's episode from then on. `episode`
    /// overrides `currentEpisode` for the one call that happens before it has been assigned.
    private func persistPosition(
        episodeID: Int64,
        position: Double,
        duration: TimeInterval?,
        episode: PodcastEpisode? = nil
    ) {
        let repository = self.repository

        if let ephemeralPreview, ephemeralPreview.episodeID == episodeID {
            guard let drawn = episode ?? currentEpisode, drawn.id == episodeID else {
                return
            }
            writes.enqueue("keeping the episode") { [weak self] in
                let kept = try await repository.keepEpisode(drawn)
                try await repository.updateProgress(for: kept.id, position: position, duration: duration)
                self?.adoptEphemeralPreview(as: kept)
            }
            return
        }

        writes.enqueue("position") {
            try await repository.updateProgress(
                for: episodeID,
                position: position,
                duration: duration
            )
        }
    }

    private func isEphemeralPreview(_ episodeID: Int64) -> Bool {
        ephemeralPreview?.episodeID == episodeID
    }

    /// Records as finished an episode drawn from a feed that ended before its row's episode
    /// took its place in the player: the row is made (or found) and finished.
    @discardableResult
    private func markPreviewPlaybackCompleted(recordsCompletion: Bool = true) -> Task<Void, Never>? {
        guard let ephemeralPreview, let drawn = currentEpisode, drawn.id == ephemeralPreview.episodeID else {
            return nil
        }

        let repository = self.repository
        return writes.enqueue("completion of a kept episode") {
            let kept = try await repository.keepEpisode(drawn)
            if recordsCompletion { try await repository.recordEpisodePlaybackCompleted(episodeID: kept.id) }
        }
    }

    func handleSleepTimerElapsed() {
        sleepCountdown = nil
        sleepTimerEndDate = nil
        sleepTimerRemaining = nil
        sleepTimerTotalDuration = nil
        saveSleepTimer(nil)

        guard isPlaying else {
            return
        }

        // The ordinary pause, so the row keeps where it stopped and a stalled stream is made
        // again when play is next asked for.
        pausePlayback()
        updateNowPlayingInfo()
    }

    private func loadChapterMetadata(
        for item: AVPlayerItem,
        audioURL: URL,
        audioURLCacheKey: String,
        episodeID: Int64,
        episodeDuration: TimeInterval?
    ) {
        // An episode of a show that isn't followed may have no row, or one that lacks its
        // chapters link: its feed has it.
        let audition = currentEpisode.flatMap { $0.id == episodeID && $0.previewFeedURL != nil ? $0 : nil }
        chapterMetadataController.loadChapters(
            for: item,
            audioURL: audioURL,
            audioURLCacheKey: audioURLCacheKey,
            episodeID: episodeID,
            episodeDuration: episodeDuration,
            feedChaptersURL: { [repository, audition] in
                if let audition {
                    return try? await repository.chaptersURL(for: audition)
                }
                return try? await repository.chaptersURL(forEpisodeID: episodeID)
            }
        ) { [weak self] chapters in
            guard self?.isCurrent(loadedFor: episodeID) == true else {
                return
            }

            self?.chapters = chapters
        }
        Task { [weak self, repository, audition] in
            let hasTranscript: Bool
            if let audition {
                hasTranscript = await repository.hasTranscript(for: audition)
            } else {
                hasTranscript = await repository.hasTranscript(forEpisodeID: episodeID)
            }
            guard let self, self.isCurrent(loadedFor: episodeID) else { return }
            self.hasTranscript = hasTranscript
        }
    }

    /// Whether what was loaded for an episode's id is still the player's episode's. An
    /// episode drawn from a feed is loaded under the id it was drawn with, and takes its
    /// row's id at its first save: chapters and a transcript that answered after that were
    /// dropped as another episode's, so the dock never offered them for a show that isn't
    /// followed.
    func isCurrent(loadedFor episodeID: Int64) -> Bool {
        guard let current = currentEpisode else { return false }
        return current.id == episodeID || (adoptedDrawnID == episodeID && adoptedRowID == current.id)
    }

    /// Declares the AVAudioSession category and mode. Does **not** activate
    /// the session — that would interrupt other apps' audio just because the
    /// user opened DeepCut. Called at init so the session knows what
    /// category we want before the first play tap arrives.
    private func presetAudioSessionCategoryIfNeeded() {
        guard !hasPresetAudioSessionCategory else {
            return
        }
        hasPresetAudioSessionCategory = true

        #if os(iOS)
        Task.detached(priority: .utility) {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(
                    .playback,
                    mode: .spokenAudio,
                    options: [.allowAirPlay, .allowBluetoothA2DP]
                )
            } catch {
                try? session.setCategory(.playback)
            }
        }
        #endif
    }

    private func configureAudioSessionIfNeeded() {
        guard !hasActivatedAudioSession else {
            return
        }
        hasActivatedAudioSession = true
        #if os(iOS)
        UIApplication.shared.beginReceivingRemoteControlEvents()

        Task.detached(priority: .userInitiated) {
            let session = AVAudioSession.sharedInstance()

            // Re-set the category in case the preset Task hasn't run yet
            // (we're racing it). setCategory with the same values is a
            // no-op, and the do/catch covers the rare failure path.
            do {
                try session.setCategory(
                    .playback,
                    mode: .spokenAudio,
                    options: [.allowAirPlay, .allowBluetoothA2DP]
                )
                try session.setActive(true)
            } catch {
                // Keep playback functional even if session category tuning fails.
                try? session.setCategory(.playback)
                try? session.setActive(true)
            }
        }
        #endif
    }

    private func configureRemoteCommandsIfNeeded() {
        nowPlayingSessionController.configureIfNeeded(
            supportedPlaybackRates: Self.supportedPlaybackRates,
            handlers: NowPlayingSessionController.Handlers(
                play: { [weak self] in
                    _ = self?.handleRemotePlayCommand()
                },
                pause: { [weak self] in
                    _ = self?.handleRemotePauseCommand()
                },
                togglePlayPause: { [weak self] in
                    _ = self?.handleRemoteTogglePlayPauseCommand()
                },
                seek: { [weak self] positionTime in
                    _ = self?.handleRemoteSeekCommand(positionTime: positionTime)
                },
                skip: { [weak self] interval in
                    _ = self?.handleRemoteSkipCommand(by: interval)
                },
                changeRate: { [weak self] playbackRate in
                    _ = self?.handleRemoteRateCommand(playbackRate: playbackRate)
                }
            )
        )
    }

    func handleRemotePlayCommand() {
        guard player.currentItem != nil else {
            return
        }

        // A failed item can't be resumed: asking it to play only re-arms the spinner until the
        // first-play deadline or the stall watch rebuilds it. Start the episode again, as the
        // dock's own play button does.
        if !hasPlayableItem, let episode = currentEpisode {
            player.replaceCurrentItem(with: nil)
            play(episode, startAt: currentTime)
            return
        }

        if playbackEndedAwaitingRemoteAdvance {
            Task { await playNextEpisodeAfterCompletedCurrentEpisode() }
            return
        }

        if !isPlaying {
            // A play that resumes the current item is not the ended-awaiting-advance state, even
            // when an audio-session resumption recommendation brought us here after an end.
            playbackEndedAwaitingRemoteAdvance = false
            configureAudioSessionIfNeeded()
            resumePlayer()
            isPlaying = true
            startListeningSessionIfNeeded()
            updateNowPlayingInfo()
        }
    }

    private func playNextEpisodeAfterCompletedCurrentEpisode(continuesIntoSource: Bool = true) async {
        guard playbackEndedAwaitingRemoteAdvance, let completedEpisode = currentEpisode else {
            return
        }
        // The list as it stands at this instant, not as it was when the episode began.
        await refreshUpNext()
        guard playbackEndedAwaitingRemoteAdvance, currentEpisode?.id == completedEpisode.id else { return }

        if let destination = await playbackProgressCoordinator.nextEpisodeAfterCompletion(
            completedEpisode: completedEpisode,
            playbackSource: playbackSource,
            anchorEpisodeID: sourceAnchorEpisodeID,
            continuesIntoSource: continuesIntoSource
        ) {
            // Asked for again while this was being read (a remote Play): one start is enough.
            guard playbackEndedAwaitingRemoteAdvance, currentEpisode?.id == completedEpisode.id else { return }
            playContinuing(destination)
        }
    }

    /// Starts the next episode of a play-through. Marked as such, so that one that can't be
    /// loaded is passed over (`reportFailure`) rather than ending the run on an alert.
    private func playContinuing(_ destination: PlayerPlaybackAdvanceDestination) {
        isContinuing = true
        play(destination.episode, from: destination.source)
        isContinuing = false
        continuedEpisodeID = destination.episode.id
    }

    /// The episode play-through moved to couldn't be played: on to the one after it, with the
    /// skip noted in Activity. False when there's nothing further, or too many have failed in
    /// a row (the network is likelier gone than every file), and the failure is shown instead.
    private func skipFailedContinuation(of episode: PodcastEpisode, error: Error?) async -> Bool {
        guard continuedEpisodeID == episode.id, continuationSkips < Self.maximumContinuationSkips,
              let destination = await playbackProgressCoordinator.nextEpisodeAfterCompletion(
                  completedEpisode: episode,
                  playbackSource: playbackSource,
                  anchorEpisodeID: sourceAnchorEpisodeID,
                  // From the queue with the setting off, the queue's next or nothing.
                  continuesIntoSource: playbackSource?.episodeIDs.contains(episode.id) == true
                      || ContinuePlayback.current(in: PlayerController.defaults) == .allEpisodes
              )
        else { return false }
        continuationSkips += 1
        let reason = error.map(EpisodeDownloadManager.activityReason(for:)) ?? ""
        await repository.logActivity(.playbackSkipped(reason: reason), episodeID: episode.id)
        playContinuing(destination)
        return true
    }

    private func handleRemotePauseCommand() {
        guard player.currentItem != nil else {
            return
        }

        pausePlayback()
        updateNowPlayingInfo()
    }

    private func handleRemoteTogglePlayPauseCommand() {
        guard player.currentItem != nil else {
            return
        }

        togglePlayPause()
    }

    private func handleRemoteSeekCommand(positionTime: TimeInterval) {
        guard player.currentItem != nil else {
            return
        }

        seek(to: positionTime)
    }

    private func handleRemoteSkipCommand(by interval: TimeInterval) {
        guard player.currentItem != nil else {
            return
        }

        seek(by: interval)
    }

    private func handleRemoteRateCommand(playbackRate: Float) {
        guard player.currentItem != nil else {
            return
        }

        setPlaybackRate(playbackRate)
    }

    private func updateNowPlayingInfo(for episode: PodcastEpisode? = nil) {
        nowPlayingSessionController.update(
            episode: episode ?? currentEpisode,
            snapshot: nowPlayingSnapshot()
        )
    }

    private func refreshNowPlayingContext(for episode: PodcastEpisode) {
        nowPlayingSessionController.refreshContext(for: episode)
    }

    private func nowPlayingSnapshot() -> NowPlayingSessionController.PlaybackSnapshot {
        NowPlayingSessionController.PlaybackSnapshot(
            currentTime: currentTime,
            duration: duration,
            isPlaying: isPlaying,
            playbackRate: playbackRate
        )
    }

    // MARK: - Stalls

    /// A stream that has started can stop for want of signal, and AVPlayer doesn't always say
    /// so: it can report `.playing` over audio that isn't moving, and it waits for good on a
    /// connection that died as the phone changed towers, which pause and play don't reopen
    /// (on a weak signal it said playing and wasn't, and after a change of speed
    /// only a relaunch brought it back). So while play is
    /// asked for, the time is looked at once a second.
    private func watchForStalls(_ watching: Bool) {
        stallWatchTask?.cancel()
        stallWatchTask = nil
        guard watching else {
            stallWatch.reset()
            return
        }
        stallWatchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.checkForStall()
            }
        }
    }

    /// A new item, or a failure taken as one: nothing of the last stall is carried on.
    private func forgetStall() {
        stallWatch.reset()
        currentItemIsStallRebuild = false
        resumeNeedsRebuild = false
    }

    private func checkForStall() {
        // A file doesn't wait on the network. A start is the first-play deadline's, until
        // its audio has moved; a seek or a retry in flight is its own wait.
        guard isPlaying, !isSeeking, !isRecovering, currentEpisode != nil,
              let item = player.currentItem, let url = currentItemURL, !url.isFileURL,
              currentItemAudioHasMoved || currentItemIsStallRebuild
        else { return }
        let seconds = player.currentTime().seconds
        switch stallWatch.sample(position: seconds.isFinite ? seconds : currentTime, at: .now) {
        case .moving, .stalled:
            break
        case .rebuild:
            rebuildStalledStream()
        case .giveUp:
            handlePlaybackFailure(
                of: item, error: URLError(.timedOut), episodeTitle: currentEpisode?.title ?? "", afterStall: true
            )
        }
        refreshLoadingState()
    }

    /// Puts a new item in the stalled one's place, at the same spot: a new connection. The
    /// episode's file, if it finished saving meanwhile, is taken in the stream's place.
    /// Nothing else changes: not the source, the session, Up Next or what is saved.
    private func rebuildStalledStream() {
        guard let episode = currentEpisode, let url = currentItemURL, !url.isFileURL else { return }
        let item = AVPlayerItem(url: cachedFileAwaitingSwitch ?? url)
        cachedFileAwaitingSwitch = nil
        stopWatchingForAudioToMove()
        currentItemAudioHasMoved = false
        currentItemIsStallRebuild = true
        resumeNeedsRebuild = false
        lastObservedTimeControlStatus = nil
        player.replaceCurrentItem(with: item)
        observeEnd(of: item)
        observeFailures(of: item, episodeTitle: episode.title)
        if currentTime > 0 {
            player.seek(to: CMTime(seconds: currentTime, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.playImmediately(atRate: playbackRate)
        refreshLoadingState()
    }

    /// Play, after a pause. One made while the stream stood stalled makes the stream again.
    private func resumePlayer() {
        if resumeNeedsRebuild, let url = currentItemURL, !url.isFileURL {
            rebuildStalledStream()
        } else {
            resumeNeedsRebuild = false
            player.playImmediately(atRate: playbackRate)
        }
    }

    /// A change of speed while playing. Not `player.rate`, which has AVPlayer wait until it
    /// has buffered enough to keep up at the new speed: at 3× on a weak signal, never.
    private func setPlayerRate(_ rate: Float) {
        player.playImmediately(atRate: rate)
    }

    // MARK: - Load failures

    /// Watches the item for the two ways a stream dies: it never loads (status goes to
    /// `.failed`), or it loads and then drops partway (`failedToPlayToEndTime`). Without these
    /// AVPlayer just stops, `isLoading` stays set, and the spinner turns forever.
    private func observeFailures(of item: AVPlayerItem, episodeTitle: String) {
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self, weak item] _, _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, item.status == .failed else { return }
                self.handlePlaybackFailure(of: item, error: item.error, episodeTitle: episodeTitle)
            }
        }

        if let failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
        }
        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self, weak item] in
                guard let self, let item else { return }
                self.handlePlaybackFailure(of: item, error: error, episodeTitle: episodeTitle)
            }
        }
    }

    private func handlePlaybackFailure(
        of item: AVPlayerItem, error: Error?, episodeTitle: String, afterStall: Bool = false
    ) {
        // Only the item that's actually loaded; a late report from a replaced one is moot.
        guard item === player.currentItem else { return }
        // A stream that was playing, or one made again after a stall, failing as a lost
        // signal does: a stall, not a failure. The watch finds the audio standing, makes the
        // stream again and gives up in its own time. Anything else (the server turning the
        // link down, a file that won't decode) is a failure like any other.
        if !afterStall, isPlaying, currentItemAudioHasMoved || currentItemIsStallRebuild,
           (item.asset as? AVURLAsset)?.url.isFileURL == false,
           PlaybackFailure.isConnectionFailure(error) {
            currentItemIsStallRebuild = true
            return
        }
        forgetStall()
        player.pause()
        let wasPlaying = isPlaying
        isPlaying = false
        isRecovering = false
        if wasPlaying {
            endListeningSessionIfNeeded(wasCompletion: false)
        }
        updateNowPlayingInfo()

        let step = recovery.decide(
            for: currentEpisode,
            playing: (item.asset as? AVURLAsset)?.url,
            error: error,
            wasRequested: currentItemWasRequested
        )
        switch step {
        case .streamInstead(let episode):
            streamInstead(episode, autoplay: wasPlaying || currentItemWasRequested)
        case .refreshLink(let episode):
            retryWithFreshLink(episode, episodeTitle: episodeTitle, originalError: error)
        case .report:
            reportFailure(of: currentEpisode, episodeTitle: episodeTitle, error: error)
        case .wait:
            break
        }
    }

    /// Drops the download and plays the feed's link from the same spot.
    private func streamInstead(_ episode: PodcastEpisode, autoplay: Bool) {
        isRecovering = autoplay
        let resumeAt = currentTime
        let source = playbackSource
        Task { @MainActor [weak self, recovery] in
            let streamed = await recovery.episodeWithoutDownload(episode)
            guard let self, self.currentEpisode?.id == episode.id else { return }
            self.publishEpisodeListUpdate(streamed)
            self.player.replaceCurrentItem(with: nil)
            self.load(streamed, from: source, startAt: resumeAt, autoplay: autoplay)
        }
    }

    /// Fetches a fresh link for the episode and plays from the same spot with it. The spinner
    /// stays up throughout, so to the listener it's just a slower start.
    private func retryWithFreshLink(_ episode: PodcastEpisode, episodeTitle: String, originalError: Error?) {
        isRecovering = true
        let resumeAt = currentTime
        linkRefreshTask?.cancel()
        linkRefreshTask = Task { @MainActor [weak self, recovery] in
            let outcome = await recovery.freshLink(for: episode)
            guard let self, !Task.isCancelled, self.currentEpisode?.id == episode.id else { return }
            switch outcome {
            case .fresh(let refreshed):
                // The old item is dropped: `load` resumes a loaded item of the same episode,
                // and one that failed partway (`failedToPlayToEndTime`) is still `.readyToPlay`,
                // so the fresh link would never be used.
                self.player.replaceCurrentItem(with: nil)
                self.play(refreshed, startAt: resumeAt)
            case .unchanged:
                // The feed no longer lists the episode, or still lists the same link: either
                // way a retry would fail the same way.
                self.isRecovering = false
                self.reportFailure(of: episode, episodeTitle: episodeTitle, error: originalError)
            case .failed:
                // The show's refresh failed too, often for the same reason (the host is down or
                // slow), which says nothing about the link. Reported as the playback failed.
                self.isRecovering = false
                self.reportFailure(of: episode, episodeTitle: episodeTitle, error: originalError)
            }
        }
    }

    /// Publishes the failure, as the recovery describes it.
    private func reportFailure(of episode: PodcastEpisode?, episodeTitle: String, error: Error?) {
        Task { @MainActor [weak self, recovery] in
            if let episode, await self?.skipFailedContinuation(of: episode, error: error) == true {
                return
            }
            let failure = await recovery.failure(of: episode, titled: episodeTitle, error: error)
            self?.playbackFailure = failure
        }
    }
}


/// What happens when an episode ends (Settings' Continue Listening). Stored by number under
/// `PlayerController.continuesToNextEpisodeDefaultsKey`; 1 is what the old switch's "on" read
/// as, so a library that had it on is All Episodes.
public enum ContinuePlayback: Int, CaseIterable, Sendable {
    case off = 0
    case allEpisodes = 1
    case upNextOnly = 2

    public static func current(in defaults: UserDefaults) -> ContinuePlayback {
        ContinuePlayback(rawValue: defaults.integer(forKey: SyncedSettings.Key.continuesToNextEpisode)) ?? .off
    }
}
#endif
