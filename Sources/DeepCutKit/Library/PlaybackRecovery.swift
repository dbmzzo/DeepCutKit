// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The player and what serves it are Apple's frameworks: not built elsewhere.
#if canImport(AVFoundation)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What to try when an episode's audio fails to load or stops partway, and the bookkeeping that
/// keeps each try to once per episode. The player does the pausing, reloading and publishing;
/// this decides, and does the fetching a decision needs.
struct PlaybackRecovery: Sendable {
    enum Step: Sendable {
        /// The downloaded file won't play (empty, cut short, not audio); the feed's link, which
        /// still works, is worth more: drop the download and stream instead.
        case streamInstead(PodcastEpisode)
        /// The server turned the link down — rather than the network failing — which usually
        /// means the link is stale: premium and ad-free feeds sign each episode's audio URL with
        /// a token that expires and is reissued every time the feed is fetched. Worth one
        /// refresh, for a library episode streamed from the web.
        case refreshLink(PodcastEpisode)
        /// Nothing left to try: tell the listener.
        case report
        /// Restored at launch and never asked to play: pressing play retries, and says so then.
        case wait
    }

    enum LinkOutcome: Sendable {
        case fresh(PodcastEpisode)
        /// The feed no longer lists the episode, or still lists the same link.
        case unchanged
        case failed(Error)
    }

    private let repository: PodcastRepository
    /// The episode whose downloaded file failed to play and was dropped for the stream: once
    /// per episode, so a stream that fails too is reported rather than retried.
    private var streamFallbackEpisodeID: Int64?
    /// The episode whose rejected link has already been answered with a feed refresh and retry,
    /// so a second rejection is reported instead of looping. Cleared once audio plays.
    private var linkRefreshRetriedEpisodeID: Int64?

    init(repository: PodcastRepository) {
        self.repository = repository
    }

    /// The step for a failure of `episode`, which was playing from `url` (nil when the item
    /// wasn't a URL asset). Records a stream fallback or a link refresh, so each happens once.
    mutating func decide(
        for episode: PodcastEpisode?,
        playing url: URL?,
        error: Error?,
        wasRequested: Bool
    ) -> Step {
        guard let episode else {
            return wasRequested ? .report : .wait
        }
        if let url, url.isFileURL,
           episode.previewFeedURL == nil,
           streamFallbackEpisodeID != episode.id,
           MediaURL.parse(episode.audioURL).map({ !$0.isFileURL }) == true {
            streamFallbackEpisodeID = episode.id
            return .streamInstead(episode)
        }
        if PlaybackFailure.isServerRejection(error),
           episode.previewFeedURL == nil,
           linkRefreshRetriedEpisodeID != episode.id,
           let url, !url.isFileURL {
            linkRefreshRetriedEpisodeID = episode.id
            return .refreshLink(episode)
        }
        return wasRequested ? .report : .wait
    }

    /// Audio is playing: a later rejection of this episode's link is worth a refresh again.
    mutating func audioDidPlay() {
        linkRefreshRetriedEpisodeID = nil
    }

    /// The episode with its download gone, from the library once the delete lands, and the file
    /// it saved as it streamed, which may be what failed.
    func episodeWithoutDownload(_ episode: PodcastEpisode) async -> PodcastEpisode {
        EpisodeStreamCache.removeFile(for: episode.id, in: repository.database.streamCacheDirectory)
        var streamed = ((try? await repository.deleteEpisodeDownload(episodeID: episode.id)) ?? nil) ?? episode
        streamed.download = nil
        return streamed
    }

    /// Re-fetches the episode's feed for a fresh audio link.
    func freshLink(for episode: PodcastEpisode) async -> LinkOutcome {
        do {
            try await repository.refreshShow(showID: episode.showID)
            guard let refreshed = try await repository.loadEpisode(episodeID: episode.id),
                  refreshed.audioURL != episode.audioURL
            else {
                return .unchanged
            }
            return .fresh(refreshed)
        } catch {
            return .failed(error)
        }
    }

    /// The failure for an alert, naming a pulled episode as such: a link the server rejects for
    /// an episode the feed no longer lists isn't missing, it's been taken down.
    func failure(of episode: PodcastEpisode?, titled title: String, error: Error?) async -> PlaybackFailure {
        guard let episode, episode.previewFeedURL == nil, PlaybackFailure.isServerRejection(error) else {
            return PlaybackFailure(episodeTitle: title, error: error)
        }
        let removed = await repository.isEpisodeRemovedFromFeed(episodeID: episode.id)
        return removed
            ? .removedByPublisher(episodeTitle: title)
            : PlaybackFailure(episodeTitle: title, error: error)
    }
}

/// A stream that couldn't load or stopped partway, described for an alert.
public struct PlaybackFailure: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let episodeTitle: String
    public let message: String
    /// Whether trying again could help. A pulled episode will fail the same way.
    public var canRetry = true

    public init(episodeTitle: String, error: Error?) {
        self.episodeTitle = episodeTitle
        message = Self.describe(error)
    }

    public init(episodeTitle: String, message: String) {
        self.episodeTitle = episodeTitle
        self.message = message
    }

    static func removedByPublisher(episodeTitle: String) -> PlaybackFailure {
        var failure = PlaybackFailure(
            episodeTitle: episodeTitle,
            message: String(localized: "The publisher removed this episode from the feed, so it can’t stream. If it comes back, it will play after the show refreshes.", bundle: .module)
        )
        failure.canRetry = false
        return failure
    }

    /// CoreMedia's codes for the server answering an HTTP request with an error status (404 and
    /// 403 among them), which AVFoundation reports in place of a URL error for media requests.
    private static let coreMediaHTTPErrorCodes: Set<Int> = [-12938, -12939, -12660, -12661]

    /// Whether the server answered and turned the link down, as opposed to the network failing
    /// to reach it. Only the former is worth fetching a fresh link for.
    static func isServerRejection(_ error: Error?) -> Bool {
        var current: NSError? = error.map { $0 as NSError }
        var depth = 0
        while let candidate = current, depth < 6 {
            if candidate.domain == NSURLErrorDomain {
                switch URLError.Code(rawValue: candidate.code) {
                case .fileDoesNotExist, .badServerResponse, .resourceUnavailable,
                     .noPermissionsToReadFile, .userAuthenticationRequired, .userCancelledAuthentication:
                    return true
                default:
                    return false
                }
            }
            if candidate.domain == "CoreMediaErrorDomain", coreMediaHTTPErrorCodes.contains(candidate.code) {
                return true
            }
            current = candidate.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    /// Whether the network failed to carry the audio, as a weak or lost signal does, rather
    /// than the server or the file being at fault. A stream that was playing and fails so is
    /// worth a new connection, not an alert.
    static func isConnectionFailure(_ error: Error?) -> Bool {
        var current: NSError? = error.map { $0 as NSError }
        var depth = 0
        while let candidate = current, depth < 6 {
            if candidate.domain == NSURLErrorDomain {
                switch URLError.Code(rawValue: candidate.code) {
                case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .timedOut,
                     .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
                     .internationalRoamingOff, .callIsActive:
                    return true
                default:
                    return false
                }
            }
            current = candidate.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    /// AVFoundation wraps the network error that actually happened, so dig down to the first
    /// `NSURLErrorDomain` error — that's the one that says whether the network, the host, or the
    /// file was the problem.
    static func describe(_ error: Error?) -> String {
        guard let error else {
            return String(localized: "The audio couldn’t be loaded.", bundle: .module)
        }
        var current: NSError? = error as NSError
        var depth = 0
        while let candidate = current, depth < 6 {
            if candidate.domain == NSURLErrorDomain {
                return describe(urlError: URLError(URLError.Code(rawValue: candidate.code)), host: (candidate.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.host())
            }
            current = candidate.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return String(localized: "This episode’s audio couldn’t be played.", bundle: .module)
    }

    static func describe(urlError: URLError, host: String?) -> String {
        let server = host.map { String(localized: "“\($0)”", bundle: .module, comment: "A server's name in quotation marks") } ?? String(localized: "the server", bundle: .module)
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
            return String(localized: "You’re not connected to the internet.", bundle: .module)
        case .cannotFindHost, .dnsLookupFailed:
            return String(localized: "Couldn’t find \(server). A DNS filter or content blocker on this network may be blocking it. Podcast audio often goes through tracking services.", bundle: .module)
        case .cannotConnectToHost, .secureConnectionFailed, .serverCertificateUntrusted:
            return String(localized: "Couldn’t connect to \(server). A VPN, firewall, or content blocker may be blocking it.", bundle: .module)
        case .timedOut:
            return String(localized: "The server took too long. Try again.", bundle: .module)
        case .fileDoesNotExist, .badServerResponse, .resourceUnavailable:
            return String(localized: "The audio file is missing on the server. The feed may have replaced it. Refresh the show, then try again.", bundle: .module)
        default:
            return ErrorAlert.message(for: urlError)
        }
    }
}
#endif
