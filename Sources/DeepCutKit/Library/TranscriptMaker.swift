// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The player and what serves it are Apple's frameworks: not built elsewhere.
#if canImport(AVFoundation)
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Makes transcripts on the device, one at a time: the ones the reader asks for, and, with the
/// setting on, the ones episodes with their audio here are still without.
///
/// The audio is the episode's download, or the copy the player saved as it streamed; failing
/// both, a temporary download, made when the reader said yes to it and removed as soon as the
/// transcript is kept. Automatic ones use only what is here already, and only while the device
/// is charging, not in Low Power Mode and not hot.
@MainActor
@Observable
public final class TranscriptMaker {
    public static let shared = TranscriptMaker()

    /// Whether transcripts are made by themselves for downloaded episodes. This device's.
    public nonisolated static let automaticDefaultsKey = "transcripts.automatic"

    public nonisolated static var isAutomatic: Bool {
        get { EngineHost.defaults.bool(forKey: automaticDefaultsKey) }
        set { EngineHost.defaults.set(newValue, forKey: automaticDefaultsKey) }
    }

    /// Where a job is. An episode with no phase isn't being made.
    public enum Phase: Equatable, Sendable {
        case waiting
        case downloading(Double)
        case transcribing(Double)
    }

    /// The episodes being made or waiting, by id.
    public private(set) var phases: [Int64: Phase] = [:]
    /// Why the last try on an episode failed, until it is asked for again.
    public private(set) var failures: [Int64: String] = [:]

    private struct Job {
        let episode: PodcastEpisode
        let isAutomatic: Bool
    }

    @ObservationIgnored private var repository: PodcastRepository?
    @ObservationIgnored private var queue: [Job] = []
    @ObservationIgnored private var currentID: Int64?
    @ObservationIgnored private var currentTask: Task<Void, Never>?
    @ObservationIgnored private var isDraining = false
    @ObservationIgnored private var observers: [Any] = []
    @ObservationIgnored private var pending: Task<Void, Never>?
    /// Automatic tries that failed since launch: not made again until the next.
    @ObservationIgnored private var failedAutomatically: Set<Int64> = []
    #if os(iOS)
    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    #endif

    private init() {}

    private nonisolated static var temporaryDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("TranscriptSources", isDirectory: true)
    }

    /// Once the library is open. Clears what a killed run left, and starts the automatic ones
    /// when the setting is on and again as downloads and the device's state change.
    public func attach(repository: PodcastRepository) {
        self.repository = repository
        try? FileManager.default.removeItem(at: Self.temporaryDirectory)
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(for: EpisodeDownloadDidChange.self) { [weak self] _ in self?.automaticMayHaveWork() },
            center.addObserver(for: LibrarySyncDidApply.self) { [weak self] _ in self?.automaticMayHaveWork() },
            center.addObserver(for: EpisodeTranscriptDidChange.self) { [weak self] _ in self?.automaticMayHaveWork() },
        ]
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        observers.append(
            center.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.automaticMayHaveWork() }
            }
        )
        #endif
        automaticMayHaveWork()
    }

    // MARK: Asking

    /// Whether the episode's audio is on the device already: its download, or the copy saved
    /// as it streamed.
    public func hasLocalAudio(_ episode: PodcastEpisode) -> Bool {
        localAudio(for: episode) != nil
    }

    private func localAudio(for episode: PodcastEpisode) -> URL? {
        let playable = episode.playableAudioURL
        if let playable, playable.isFileURL { return playable }
        guard episode.id > 0, let directory = repository?.database.streamCacheDirectory else { return nil }
        return EpisodeStreamCache.fileURL(for: episode.id, in: directory)
    }

    /// How big the temporary download would be, when the host says.
    public func downloadSize(of episode: PodcastEpisode) async -> Int64? {
        guard let url = MediaURL.parse(episode.audioURL) else { return nil }
        return await EpisodeStreamCache.downloadSize(of: url)
    }

    /// Makes the episode's transcript: from its audio here, or from a temporary download
    /// (which the caller has offered to the reader first).
    public func make(_ episode: PodcastEpisode) {
        guard episode.id > 0, phases[episode.id] == nil, TranscriptGeneration.isAvailable else { return }
        failures[episode.id] = nil
        phases[episode.id] = .waiting
        queue.append(Job(episode: episode, isAutomatic: false))
        Task { await drain() }
    }

    /// Stops the episode's job, or takes it out of the line.
    public func cancel(episodeID: Int64) {
        if currentID == episodeID {
            currentTask?.cancel()
        } else if queue.contains(where: { $0.episode.id == episodeID }) {
            queue.removeAll { $0.episode.id == episodeID }
            phases[episodeID] = nil
        }
    }

    // MARK: Automatic

    /// The setting was changed, or something that could give it work did.
    public func automaticMayHaveWork() {
        guard repository != nil else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            await self?.runAutomatic()
        }
    }

    /// Whether the automatic run has anything it may do, whatever the device's state: the
    /// setting for every show, or a show switched on by itself.
    public func hasAutomaticWork() async -> Bool {
        guard TranscriptGeneration.isAvailable else { return false }
        if Self.isAutomatic { return true }
        return await repository?.hasTranscriptShows() ?? false
    }

    /// Whether automatic ones may run now: charging, not in Low Power Mode, not hot.
    var canRunAutomatically: Bool {
        let info = ProcessInfo.processInfo
        guard !info.isLowPowerModeEnabled, info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else {
            return false
        }
        #if os(iOS)
        let state = UIDevice.current.batteryState
        return state == .charging || state == .full
        #else
        return true
        #endif
    }

    /// Makes the transcripts of the downloaded episodes that have none, newest first, until
    /// there are none left or the device stops being fit for it. Returns when the line is empty.
    public func runAutomatic() async {
        guard TranscriptGeneration.isAvailable, canRunAutomatically, let repository else { return }
        // Every show's, or only the shows switched on one by one (a show's Make Transcripts
        // Automatically), with the setting for every show off.
        let everyShow = Self.isAutomatic
        let someShows = everyShow ? true : await repository.hasTranscriptShows()
        guard someShows else { return }
        let episodes = await repository.episodesAwaitingGeneratedTranscript(limit: 10, everyShow: everyShow)
        for episode in episodes where phases[episode.id] == nil && !failedAutomatically.contains(episode.id) {
            // Only what is here: nothing is downloaded for an automatic one.
            guard localAudio(for: episode) != nil else { continue }
            phases[episode.id] = .waiting
            queue.append(Job(episode: episode, isAutomatic: true))
        }
        await drain()
    }

    // MARK: Running

    private func drain() async {
        guard !isDraining else { return }
        isDraining = true
        beginKeepingAwake()
        defer {
            isDraining = false
            endKeepingAwake()
        }
        while !queue.isEmpty {
            let job = queue.removeFirst()
            // An automatic one waits if the device stopped being fit for it meanwhile; the next
            // change asks again.
            if job.isAutomatic, !canRunAutomatically {
                phases[job.episode.id] = nil
                continue
            }
            currentID = job.episode.id
            let task = Task { await self.perform(job) }
            currentTask = task
            await task.value
            currentTask = nil
            currentID = nil
        }
    }

    private func perform(_ job: Job) async {
        let episode = job.episode
        let id = episode.id
        guard let repository else {
            phases[id] = nil
            return
        }
        var temporaryFile: URL?
        defer {
            if let temporaryFile { try? FileManager.default.removeItem(at: temporaryFile.deletingLastPathComponent()) }
            phases[id] = nil
        }
        do {
            let file: URL
            if let local = localAudio(for: episode) {
                file = local
            } else {
                guard let source = MediaURL.parse(episode.audioURL) else { throw TranscriptGenerationError.unreadableAudio }
                phases[id] = .downloading(0)
                let fetched = try await Self.fetchAudio(from: source, episodeID: id) { fraction in
                    Task { @MainActor in
                        if case .downloading = TranscriptMaker.shared.phases[id] {
                            TranscriptMaker.shared.phases[id] = .downloading(fraction)
                        }
                    }
                }
                temporaryFile = fetched
                file = fetched
            }
            guard let locale = await TranscriptGeneration.supportedLocale() else {
                throw TranscriptGenerationError.unavailable
            }
            phases[id] = .transcribing(0)
            try await repository.generateTranscript(forEpisodeID: id, from: file, locale: locale) { fraction in
                Task { @MainActor in
                    if case .transcribing = TranscriptMaker.shared.phases[id] {
                        TranscriptMaker.shared.phases[id] = .transcribing(fraction)
                    }
                }
            }
            if !job.isAutomatic {
                SpokenOutcome.say(String(localized: "Transcript made", bundle: .module))
            }
        } catch is CancellationError {
            // Stopped by the reader.
        } catch {
            if job.isAutomatic { failedAutomatically.insert(id) }
            let words = (error as? LocalizedError)?.errorDescription
                ?? String(localized: "The transcript couldn’t be made.", bundle: .module)
            failures[id] = words
            if !job.isAutomatic { SpokenOutcome.say(words) }
        }
    }

    // MARK: Temporary audio

    /// Fetches the episode's audio into a file of its own under the temporary directory, for
    /// the caller to remove (with its folder) when done.
    nonisolated static func fetchAudio(
        from source: URL,
        episodeID: Int64,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let fileManager = FileManager.default
        let directory = temporaryDirectory.appendingPathComponent(String(episodeID), isDirectory: true)
        try? fileManager.removeItem(at: directory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let downloaded: URL
        let response: URLResponse
        do {
            (downloaded, response) = try await session.download(from: source, delegate: CappedDownloadGuard(onProgress: onProgress))
        } catch {
            try? fileManager.removeItem(at: directory)
            throw Task.isCancelled ? CancellationError() : TranscriptGenerationError.downloadFailed
        }
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            try? fileManager.removeItem(at: directory)
            throw TranscriptGenerationError.downloadFailed
        }
        var extensionSource = source
        if source.pathExtension.isEmpty, let suggested = response.suggestedFilename {
            extensionSource = URL(fileURLWithPath: suggested)
        }
        let file = directory.appendingPathComponent(
            EpisodeDownloadStorage.makeFilename(episodeID: episodeID, sourceURL: extensionSource),
            isDirectory: false
        )
        try fileManager.moveItem(at: downloaded, to: file)
        return file
    }

    // MARK: Staying awake

    /// A job is under way: the screen is kept on, and iOS is asked for the time to go on if the
    /// reader leaves the app.
    private func beginKeepingAwake() {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = true
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Transcript") { [weak self] in
                Task { @MainActor in self?.endBackgroundTask() }
            }
        }
        #endif
    }

    private func endKeepingAwake() {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = false
        endBackgroundTask()
        #endif
    }

    #if os(iOS)
    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
    #endif
}
#endif
