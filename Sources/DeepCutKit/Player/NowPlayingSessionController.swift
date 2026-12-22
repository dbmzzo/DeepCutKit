// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The player and what serves it are Apple's frameworks: not built elsewhere.
#if canImport(AVFoundation)
import Foundation
import NowPlaying
import Observation

/// Bounded LRU-ish cache: insertion-ordered, evicting oldest past `limit`.
private struct NowPlayingBoundedCache<Key: Hashable, Value> {
    private var storage: [Key: Value] = [:]
    private var insertionOrder: [Key] = []
    let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    subscript(key: Key) -> Value? {
        get { storage[key] }
        set {
            if let newValue {
                if storage[key] == nil {
                    insertionOrder.append(key)
                }
                storage[key] = newValue
                while insertionOrder.count > limit {
                    let evict = insertionOrder.removeFirst()
                    storage.removeValue(forKey: evict)
                }
            } else if storage.removeValue(forKey: key) != nil,
                      let idx = insertionOrder.firstIndex(of: key) {
                insertionOrder.remove(at: idx)
            }
        }
    }
}

/// What the system reads to render Now Playing. `MediaSession` has no "push an
/// update" call — it observes this object — so it must be `@Observable` or the
/// lock screen silently goes stale.
@Observable
@MainActor
final class NowPlayingSessionRepresentable: MediaSessionRepresentable {
    let id: String
    var content: (any MediaContentRepresentable)?
    var playbackSnapshot: MediaPlaybackSnapshot?
    var commands: [MediaCommand] = []

    init(id: String) {
        self.id = id
    }
}

/// Owns the app's `MediaSession`: the iOS 27 replacement for hand-assembling an
/// `MPNowPlayingInfoCenter` dictionary and juggling `MPRemoteCommandCenter`
/// targets. Content, playback state and commands are declared on a representable
/// the framework observes, so there is nothing to write through and no observer
/// tokens to tear down.
@MainActor
final class NowPlayingSessionController {
    /// Mirrors the shape `PlayerController` already builds, so its call sites
    /// don't change.
    struct PlaybackSnapshot: Sendable {
        let currentTime: Double
        let duration: Double
        let isPlaying: Bool
        let playbackRate: Float

        init(currentTime: Double, duration: Double, isPlaying: Bool, playbackRate: Float) {
            self.currentTime = currentTime
            self.duration = duration
            self.isPlaying = isPlaying
            self.playbackRate = playbackRate
        }
    }

    /// Remote-control callbacks. These return nothing: the old
    /// `MPRemoteCommandHandlerStatus` had no counterpart here, and `MediaCommand`
    /// signals failure by throwing instead.
    struct Handlers: Sendable {
        let play: @MainActor () -> Void
        let pause: @MainActor () -> Void
        let togglePlayPause: @MainActor () -> Void
        let seek: @MainActor (TimeInterval) -> Void
        let skip: @MainActor (TimeInterval) -> Void
        let changeRate: @MainActor (Float) -> Void

        init(
            play: @escaping @MainActor () -> Void,
            pause: @escaping @MainActor () -> Void,
            togglePlayPause: @escaping @MainActor () -> Void,
            seek: @escaping @MainActor (TimeInterval) -> Void,
            skip: @escaping @MainActor (TimeInterval) -> Void,
            changeRate: @escaping @MainActor (Float) -> Void
        ) {
            self.play = play
            self.pause = pause
            self.togglePlayPause = togglePlayPause
            self.seek = seek
            self.skip = skip
            self.changeRate = changeRate
        }
    }

    private let repository: PodcastRepository
    private let representable = NowPlayingSessionRepresentable(
        id: EngineHost.identifier + ".playback"
    )
    private var session: MediaSession<NowPlayingSessionRepresentable>?
    private var metadataTask: Task<Void, Never>?
    private var currentEpisode: PodcastEpisode?
    private var playbackSnapshot = PlaybackSnapshot(
        currentTime: 0,
        duration: 0,
        isPlaying: false,
        playbackRate: 1.0
    )
    private var showTitleCacheByID = NowPlayingBoundedCache<Int64, String>(limit: 64)
    private var nowPlayingShowTitle: String?
    private var publishedContentIdentity: ContentIdentity?

    /// Everything `PodcastContent` is built from. `publish()` runs on every time
    /// tick (~1/s), but the content only changes when one of these does — and
    /// reassigning it needlessly would churn an `@Observable` the system is
    /// watching, and hand it a fresh artwork provider each second.
    private struct ContentIdentity: Equatable {
        let episodeID: Int64
        let showName: String
        let duration: Double
        let artworkURL: String?
    }

    init(repository: PodcastRepository) {
        self.repository = repository
    }

    /// The system's Now Playing (the lock screen's, Control Center's, a paired watch's) shows this
    /// session. The session is observable, so reading this tracks it.
    var isSystemPrimary: Bool {
        #if os(iOS)
        session?.isSystemPrimary ?? false
        #else
        false
        #endif
    }

    deinit {
        metadataTask?.cancel()
    }

    // MARK: - Session

    func configureIfNeeded(
        supportedPlaybackRates: [Float],
        handlers: Handlers
    ) {
        guard session == nil else {
            return
        }

        representable.commands = Self.commands(
            supportedPlaybackRates: supportedPlaybackRates,
            handlers: handlers
        )

        let session = MediaSession(representable)
        self.session = session

        Task {
            do {
                try await session.requestToBecomeApplicationPrimary()
            } catch {
                // Losing the request costs us Now Playing, not playback, so keep going.
                IndexingLog.log.error(
                    "MediaSession requestToBecomeApplicationPrimary failed: \(String(describing: error), privacy: .public)"
                )
            }
        }
    }

    private static func commands(
        supportedPlaybackRates: [Float],
        handlers: Handlers
    ) -> [MediaCommand] {
        [
            .play { handlers.play() },
            .pause { handlers.pause() },
            .togglePlayPause { handlers.togglePlayPause() },
            .seekToPosition { position in handlers.seek(position) },
            .skipForward(preferredIntervals: [30]) { interval in
                handlers.skip(interval)
            },
            .skipBackward(preferredIntervals: [15]) { interval in
                handlers.skip(-interval)
            },
            // AirPods double-click maps to next track; for spoken audio, treat it
            // as a forward skip.
            .next { handlers.skip(30) },
            // AirPods triple-click maps to previous track; likewise a back skip.
            .previous { handlers.skip(-15) },
            .changePlaybackRate(supported: supportedPlaybackRates) { rate in
                handlers.changeRate(rate)
            },
        ]
    }

    // MARK: - Content

    func update(
        episode: PodcastEpisode?,
        snapshot: PlaybackSnapshot
    ) {
        if currentEpisode?.id != episode?.id {
            nowPlayingShowTitle = nil
        }
        currentEpisode = episode
        playbackSnapshot = snapshot
        publish()
    }

    func refreshContext(for episode: PodcastEpisode) {
        currentEpisode = episode
        nowPlayingShowTitle = showTitleCacheByID[episode.showID]
        publish()

        metadataTask?.cancel()
        metadataTask = Task { [weak self] in
            await self?.resolveShowTitle(for: episode)
        }
    }

    private func publish() {
        guard let episode = currentEpisode else {
            publishedContentIdentity = nil
            representable.content = nil
            representable.playbackSnapshot = MediaPlaybackSnapshot(state: .stopped)
            return
        }

        let totalDuration = playbackSnapshot.duration > 0
            ? playbackSnapshot.duration
            : (episode.duration ?? 0)
        let showName = nowPlayingShowTitle ?? episode.showTitle ?? ""
        let identity = ContentIdentity(
            episodeID: episode.id,
            showName: showName,
            duration: totalDuration,
            artworkURL: episode.displayArtworkURL
        )

        if identity != publishedContentIdentity {
            publishedContentIdentity = identity
            representable.content = PodcastContent(
                id: String(episode.id),
                episodeTitle: episode.title,
                showName: showName,
                releaseDate: episode.publishedAt,
                type: .audio,
                duration: totalDuration > 0 ? .finite(totalDuration) : nil,
                artwork: Self.artwork(for: episode)
            )
        }

        representable.playbackSnapshot = MediaPlaybackSnapshot(
            state: playbackSnapshot.isPlaying
                ? .playing(rate: playbackSnapshot.playbackRate)
                : .paused,
            defaultPlaybackRate: playbackSnapshot.playbackRate,
            elapsedTime: max(0, playbackSnapshot.currentTime),
            timestamp: Date()
        )
    }

    /// The framework pulls artwork on demand at the size it wants, so there is no
    /// prefetch and no decoded-image cache to keep — `URLSession`'s own cache
    /// covers repeat requests.
    private static func artwork(for episode: PodcastEpisode) -> Artwork? {
        // The episode's own art, then its show's where that fails to load: a publisher's
        // episode art can fail where the show's loads (expiring links).
        var candidates: [URL] = []
        for raw in [episode.episodeArtworkURL, episode.showArtworkURL] {
            if let raw, let url = MediaURL.parse(raw), !candidates.contains(url) { candidates.append(url) }
        }
        guard let first = candidates.first else { return nil }
        let urls = candidates

        return Artwork(id: first.absoluteString) { _ in
            for artworkURL in urls {
                let request = URLRequest(
                    url: artworkURL,
                    cachePolicy: .returnCacheDataElseLoad,
                    timeoutInterval: 15
                )
                // Capped like the library's artwork: the URL is the feed's, and a reply that
                // never ends would otherwise be held whole in memory.
                guard let (data, response) = try? await CappedFetch.data(for: request, limit: CappedFetch.artworkLimit, kind: .linked)
                else { continue }
                if let httpResponse = response as? HTTPURLResponse,
                   !(200 ..< 300).contains(httpResponse.statusCode) {
                    continue
                }
                if let representation = try? ArtworkRepresentation(data: data) { return representation }
            }
            throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable
        }
    }

    private func resolveShowTitle(for episode: PodcastEpisode) async {
        if let cachedTitle = showTitleCacheByID[episode.showID] {
            guard currentEpisode?.id == episode.id else {
                return
            }

            nowPlayingShowTitle = cachedTitle
            publish()
            return
        }

        // An episode auditioned from an unfollowed show has no `shows` row to look up;
        // its show title rides along on the episode itself.
        let showTitle = (try? await repository.loadShow(showID: episode.showID))?.title
            ?? episode.showTitle
        guard let title = showTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty
        else {
            return
        }

        showTitleCacheByID[episode.showID] = title

        guard currentEpisode?.id == episode.id else {
            return
        }

        nowPlayingShowTitle = title
        publish()
    }
}
#endif
