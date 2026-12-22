// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The player and what serves it are Apple's frameworks: not built elsewhere.
#if canImport(AVFoundation)
import Accessibility
import Combine
import Foundation

/// App-wide owner of episode downloads and download removals, whichever screen starts them.
///
/// Every list, the library's expanded rows and the episode page go through here, so an episode
/// has at most one operation in flight and every screen agrees on it: a download started in one
/// list shows Cancel Download in another, rather than offering Download again. Two downloads of
/// one episode wrote two files under different names, and whichever saved its record last left
/// the other on disk with nothing pointing to it.
///
/// Each finished operation's updated episode goes out as `EpisodeDownloadDidChange`, so every open
/// screen can show it, not only the one that started it.
///
/// The work belongs to this object, not to the screen, so leaving a screen doesn't stop a
/// download; Cancel does. Remote downloads run on `EpisodeDownloadSession`'s background session,
/// so leaving the app doesn't stop one either, and `attach(repository:)` picks up any that
/// outlived the last run.
///
/// Use ``shared`` and call ``attach(repository:session:)`` once the library is open; then
/// ``download(episodeID:keeping:automatic:repository:onError:)``, ``removeDownload`` and
/// ``cancel(episodeID:)`` (or ``toggle``), and read `fractionByEpisodeID` for progress. On
/// the Mac the background session is the process's own and ends with it.
@MainActor
@Observable
public final class EpisodeDownloadManager {
    public static let shared = EpisodeDownloadManager()

    /// Progress of in-flight downloads, keyed by episode id. A view that reads this depends on
    /// every download's progress; list rows use `fractionPublisher` instead.
    public private(set) var fractionByEpisodeID: [Int64: Double] = [:] {
        didSet { fractionSubject.send(fractionByEpisodeID) }
    }

    /// `fractionByEpisodeID` as it changes, starting with its current value. Per-row leaf views
    /// take their own episode's entry from it with `.onReceive`, so a download only re-renders its
    /// own row; observing the dictionary would re-render every visible row on each tick.
    public var fractionPublisher: AnyPublisher<[Int64: Double], Never> {
        fractionSubject.eraseToAnyPublisher()
    }

    private let fractionSubject = CurrentValueSubject<[Int64: Double], Never>([:])

    /// Episodes with a download or a removal in flight.
    public private(set) var activeEpisodeIDs: Set<Int64> = []

    @ObservationIgnored private var tasks: [Int64: Task<Void, Never>] = [:]
    /// Downloads a previous run of the app started that are still going on the background
    /// session. No task here owns them; the session reports their end.
    @ObservationIgnored private var reattachedEpisodeIDs: Set<Int64> = []
    /// Downloads from a previous run that have ended in this one, so a listing of running tasks
    /// taken just before one ended doesn't put it back.
    @ObservationIgnored private var endedDetachedEpisodeIDs: Set<Int64> = []
    @ObservationIgnored private var session: EpisodeDownloadSession?

    public init() {}

    /// Connects the background session to the library once it's open: a download that finished
    /// while the app wasn't running is recorded, and one still running shows as in flight again,
    /// with its progress and Cancel.
    public func attach(repository: PodcastRepository, session: EpisodeDownloadSession = .shared) {
        self.session = session
        session.setDetachedCompletionHandler { [weak self] ended in
            Task { @MainActor [weak self] in
                let episodeID = ended.info.episodeID
                self?.endedDetachedEpisodeIDs.insert(episodeID)
                let updated = await repository.recordDetachedDownload(ended)
                guard let self else { return }
                // Said only for one this run showed in flight, not for one that ended before launch.
                let wasInFlight = self.activeEpisodeIDs.contains(episodeID)
                if self.tasks[episodeID] == nil {
                    self.finish(episodeID: episodeID)
                }
                if let updated {
                    await repository.logActivity(.downloaded, episodeID: episodeID)
                    // The transcript too, if the feed names one, so it's there offline. On its own:
                    // the download is done whether or not this lands.
                    Task { await repository.keepTranscript(forEpisodeID: episodeID) }
                    NotificationCenter.default.post(EpisodeDownloadDidChange(episode: updated))
                    if wasInFlight { Self.announceFinished(updated) }
                }
            }
        }
        Task { [weak self] in
            for download in await session.inFlightDownloads() {
                self?.reattach(episodeID: download.info.episodeID, fraction: download.fraction, session: session)
            }
        }
    }

    private func reattach(episodeID: Int64, fraction: Double?, session: EpisodeDownloadSession) {
        guard !activeEpisodeIDs.contains(episodeID), !endedDetachedEpisodeIDs.contains(episodeID) else {
            return
        }
        reattachedEpisodeIDs.insert(episodeID)
        activeEpisodeIDs.insert(episodeID)
        setProgress(fraction ?? 0, for: episodeID)
        session.setProgressHandler(progressReporter(for: episodeID), forEpisodeID: episodeID)
    }

    /// Downloads the episode, or removes its download if it has one.
    public func toggle(
        _ episode: PodcastEpisode,
        repository: PodcastRepository,
        onError: @escaping (String) -> Void
    ) {
        if episode.isDownloaded {
            removeDownload(episodeID: episode.id, of: episode, repository: repository, onError: onError)
        } else {
            download(episodeID: episode.id, keeping: episode, repository: repository, onError: onError)
        }
    }

    /// `keeping` is the episode itself where it was drawn from a feed and has no row yet: its
    /// row is made first, and the download is that row's.
    public func download(
        episodeID: Int64,
        keeping outside: PodcastEpisode? = nil,
        automatic: AutomaticDownloadNetwork? = nil,
        repository: PodcastRepository,
        onError: @escaping (String) -> Void
    ) {
        if let outside, outside.isPreview {
            Task { [weak self] in
                do {
                    let kept = try await repository.keepEpisode(outside)
                    self?.download(episodeID: kept.id, automatic: automatic, repository: repository, onError: onError)
                } catch {
                    onError(error.localizedDescription)
                }
            }
            return
        }
        guard episodeID > 0 else { return }
        let reportProgress = progressReporter(for: episodeID)
        start(episodeID: episodeID, announces: automatic == nil, onError: onError) { [weak self] in
            self?.setProgress(0, for: episodeID)
            do {
                // Marked before it starts, so one that lands after a relaunch is still a
                // rule's. Asked for by hand, it is the reader's from here on.
                if automatic != nil {
                    try await repository.markAutoDownload(episodeID: episodeID)
                } else {
                    await repository.forgetAutoDownload(episodeID: episodeID)
                }
                let episode = try await repository.downloadEpisode(
                    episodeID: episodeID,
                    automatic: automatic,
                    onProgress: reportProgress
                )
                await repository.logActivity(.downloaded, episodeID: episodeID)
                // The transcript too, if the feed names one, so it's there offline. On its
                // own: the download is done whether or not this lands.
                Task { await repository.keepTranscript(forEpisodeID: episodeID) }
                return episode
            } catch {
                if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                    await repository.logActivity(
                        .downloadFailed(reason: Self.activityReason(for: error)),
                        episodeID: episodeID
                    )
                }
                throw error
            }
        }
    }

    public func removeDownload(
        episodeID: Int64,
        of _: PodcastEpisode? = nil,
        repository: PodcastRepository,
        onError: @escaping (String) -> Void
    ) {
        start(episodeID: episodeID, onError: onError) {
            let episode = try await repository.deleteEpisodeDownload(episodeID: episodeID)
            await repository.logActivity(.downloadRemoved, episodeID: episodeID)
            return episode
        }
    }

    /// A rule's download that no rule wants any more. Not logged one by one, not spoken, and
    /// the episode isn't remembered as passed over: a rule that wants it again fetches it.
    func removeAutomaticDownload(episodeID: Int64, repository: PodcastRepository) {
        start(episodeID: episodeID, announces: false, onError: { _ in }) {
            let episode = try await repository.deleteEpisodeDownload(episodeID: episodeID)
            await repository.forgetAutoDownload(episodeID: episodeID)
            return episode
        }
    }

    /// Cancels an in-flight operation. The repository removes a partial file; the task's `defer`
    /// clears the progress ring and the in-flight flag. A download from a previous run is
    /// cancelled on the session, whose report of it ending clears them.
    public func cancel(episodeID: Int64) {
        if let task = tasks[episodeID] {
            task.cancel()
        } else if reattachedEpisodeIDs.contains(episodeID), let session {
            Task {
                await session.cancel(episodeID: episodeID)
            }
        }
    }

    private func progressReporter(for episodeID: Int64) -> @Sendable (Double) -> Void {
        { [weak self] fraction in
            Task { @MainActor [weak self] in
                self?.setProgress(fraction, for: episodeID)
            }
        }
    }

    private func start(
        episodeID: Int64,
        announces: Bool = true,
        onError: @escaping (String) -> Void,
        operation: @escaping @MainActor () async throws -> PodcastEpisode?
    ) {
        guard !activeEpisodeIDs.contains(episodeID) else {
            return
        }

        activeEpisodeIDs.insert(episodeID)
        tasks[episodeID] = Task { @MainActor [weak self] in
            defer { self?.finish(episodeID: episodeID) }

            do {
                if let updated = try await operation() {
                    NotificationCenter.default.post(EpisodeDownloadDidChange(episode: updated))
                    if announces { Self.announceFinished(updated) }
                }
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .cancelled {
                return
            } catch {
                onError(Self.failureMessage(for: error))
            }
        }
    }

    /// What VoiceOver hears when a download lands: the control it was on may be off screen, and
    /// the row's ring just vanished. Nothing for a removal. A failure goes out as a toast.
    nonisolated static func finishedAnnouncement(for episode: PodcastEpisode) -> String? {
        episode.isDownloaded ? String(localized: "Downloaded \(episode.title)", bundle: .module) : nil
    }

    private static func announceFinished(_ episode: PodcastEpisode) {
        if let message = finishedAnnouncement(for: episode) {
            AccessibilityNotification.Announcement(message).post()
        }
    }

    private func finish(episodeID: Int64) {
        tasks[episodeID] = nil
        reattachedEpisodeIDs.remove(episodeID)
        activeEpisodeIDs.remove(episodeID)
        if fractionByEpisodeID[episodeID] != nil {
            fractionByEpisodeID[episodeID] = nil
        }
    }

    /// Progress arrives through a hop to the main actor, so a report can land after its download
    /// finished; it's dropped then, rather than leaving a ring up over a finished row.
    private func setProgress(_ fraction: Double, for episodeID: Int64) {
        guard activeEpisodeIDs.contains(episodeID) else {
            return
        }
        let clamped = min(max(fraction, 0), 1)
        if fractionByEpisodeID[episodeID] != clamped {
            fractionByEpisodeID[episodeID] = clamped
        }
    }

    /// Why a download failed, in a line for Activity. The player's wording for the same errors
    /// is about playing ("couldn't be played") and runs to a paragraph.
    /// What a failed download says: in a download's words, short, with the reason Activity
    /// logs. Playback's sentences ("The audio couldn’t be loaded.") read wrong for a download.
    nonisolated static func failureMessage(for error: Error) -> String {
        let reason = activityReason(for: error)
        let generic = String(localized: "Couldn’t download", bundle: .module)
        if reason == generic || reason == String(localized: "Too large to download", bundle: .module) { return reason }
        return String(localized: "Couldn’t download: \(reason)", bundle: .module, comment: "A failed download's toast, with why: “Couldn’t download: Server not found”.")
    }

    nonisolated static func activityReason(for error: Error) -> String {
        if case PodcastRepositoryError.episodeTooLarge = error {
            return String(localized: "Too large to download", bundle: .module)
        }
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            return String(localized: "Not connected to the internet", bundle: .module)
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost:
            return String(localized: "Server not found", bundle: .module)
        case .timedOut:
            return String(localized: "Took too long", bundle: .module)
        default:
            return String(localized: "Couldn’t download", bundle: .module)
        }
    }
}
#endif
