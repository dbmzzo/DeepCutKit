// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The player and what serves it are Apple's frameworks: not built elsewhere.
#if canImport(AVFoundation)
import Foundation
import Network

/// Episodes saved whole as they stream, so a skip lands in a file instead of waiting on a fresh
/// request to the podcast's host, which often runs through several tracking redirects.
///
/// The player asks for the episode it's streaming as playback starts; only that one downloads,
/// and switching to another episode stops it. Share Clip asks for the episode it's cutting, and
/// takes the same file or joins the same download. Once the file is in, the player moves onto it at
/// its next skip or pause, where the switch isn't heard. A file is cleared three days after the
/// episode last played, unless the host's "keep episodes you play" setting is on: then it becomes the
/// episode's download as well, and the library shows it as downloaded.
///
/// Never in Low Data Mode, and on cellular only while Settings allows it; on a network it may not
/// use, the download waits for one it may.
@MainActor
public final class EpisodeStreamCache {
    /// The host's "keep episodes you play" setting. Off by default.
    public nonisolated static let keepsEpisodesDefaultsKey = "streamCache.keepsEpisodes"
    /// Settings' "Save Over Cellular". On by default.
    public nonisolated static let usesCellularDefaultsKey = "streamCache.usesCellular"
    /// How long after the episode last played its file stays.
    nonisolated static let lifetime: TimeInterval = 3 * 24 * 60 * 60
    /// The host's "clear a day after finishing" setting. Off by default.
    public nonisolated static let clearsFinishedDefaultsKey = "streamCache.clearsFinished"
    /// How long a finished episode's file stays under that setting, from when it last played.
    nonisolated static let finishedLifetime: TimeInterval = 24 * 60 * 60

    private nonisolated static let directoryName = "EpisodeStreamCache"

    private let repository: PodcastRepository
    /// The player's downloads: never in Low Data Mode, and it waits for a network it may use.
    private let session: URLSession
    /// Downloads asked for outright (Share Clip): on whatever network there is, as a tap on
    /// Download is.
    private let requestedSession: URLSession
    private let directory: URL?
    private let isPlayableAudio: @Sendable (URL) async -> Bool

    /// One episode on its way. The player and Share Clip share it: whichever asks second joins
    /// the download the first began.
    @MainActor
    private final class Download {
        let episodeID: Int64
        var task: Task<URL?, Never>?
        /// The player asked for it, so switching episodes stops it. One only Share Clip asked for
        /// stops when the sheet does.
        var isPlayers = false
        /// The player's, held back on a network it may not use.
        var isWaitingForNetwork = false
        var fraction: Double = 0
        /// The player's, told once the file is in place.
        var onReady: [@MainActor (URL) -> Void] = []
        /// Share Clip's, waiting on it, each told how far along it is.
        var observers: [UUID: @MainActor (Double) -> Void] = [:]

        init(episodeID: Int64) {
            self.episodeID = episodeID
        }

        func report(_ fraction: Double) {
            self.fraction = fraction
            if fraction > 0 { isWaitingForNetwork = false }
            for observer in observers.values { observer(fraction) }
        }
    }

    private var downloads: [Int64: Download] = [:]

    public init(
        repository: PodcastRepository,
        configuration: URLSessionConfiguration = .default,
        directory: URL? = EpisodeStreamCache.directoryURL(),
        isPlayableAudio: @escaping @Sendable (URL) async -> Bool = PodcastRepository.isPlayableAudioFile
    ) {
        self.repository = repository
        self.directory = directory
        self.isPlayableAudio = isPlayableAudio
        // The caller's own object is left as it was given.
        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.urlCache = nil
        // Each session copies the configuration as it's made, so the second keeps its defaults.
        requestedSession = URLSession(configuration: configuration)
        configuration.allowsConstrainedNetworkAccess = false
        configuration.waitsForConnectivity = true
        session = URLSession(configuration: configuration)
        if let directory {
            Self.removeExpired(in: directory)
            if directory == Self.directoryURL() { StreamCacheIndex.shared.reload() }
        }
        Task { await self.removeFinished() }
    }

    /// Under the host's "clear a day after finishing", clears the files of episodes finished
    /// a day or more ago. One started again is no longer finished, so it stays; playing it
    /// starts its day over too (`markPlayed`).
    public func removeFinished(keeping episodeID: Int64? = nil, now: Date = .now) async {
        guard EngineHost.defaults.bool(forKey: Self.clearsFinishedDefaultsKey), let directory else { return }
        let files = await Task.detached { Self.storedFiles(in: directory) }.value
        guard !files.isEmpty,
              let episodes = try? await repository.loadEpisodes(ids: files.map(\.episodeID))
        else { return }
        let finished = Set(episodes.filter { $0.state.isPlayed && $0.id != episodeID }.map(\.id))
        guard !finished.isEmpty else { return }
        await Task.detached { Self.removeFinished(in: directory, finished: finished, now: now) }.value
        if directory == Self.directoryURL() { StreamCacheIndex.shared.reload() }
    }

    /// Downloads the episode from `sourceURL` unless it's saved or on its way already, and
    /// stops any other episode's download. `onReady` gets the file once it's in place.
    func cache(_ episode: PodcastEpisode, from sourceURL: URL, onReady: @escaping @MainActor (URL) -> Void) {
        guard Self.fileURL(for: episode.id, in: directory) == nil, directory != nil else { return }
        cancel(except: episode.id)
        if let existing = downloads[episode.id] {
            // On its way for the player already; or for Share Clip, and now the player's too.
            guard !existing.isPlayers else { return }
            existing.isPlayers = true
            existing.onReady.append(onReady)
            return
        }
        let download = start(episodeID: episode.id, from: sourceURL, onAnyNetwork: false)
        download?.isPlayers = true
        download?.onReady.append(onReady)
    }

    /// The episode's audio as a file, for Share Clip: the saved one, else the download already
    /// on its way for the player, else one begun here, which the player then has too. Nil when
    /// it couldn't be fetched, or the asking task was cancelled.
    ///
    /// Share Clip used to fetch a copy of its own and delete it on closing, so an episode that
    /// was playing was downloaded twice at once, and again each time the sheet opened.
    public func file(
        for episode: PodcastEpisode,
        from sourceURL: URL,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async -> URL? {
        if let saved = Self.fileURL(for: episode.id, in: directory) {
            return saved
        }
        // The player's download held back on a network it may not use would keep the sheet
        // waiting; a clip was asked for outright, so it starts over on the network there is.
        if let existing = downloads[episode.id], !existing.isWaitingForNetwork {
            if let url = await wait(on: existing, onProgress: onProgress) {
                return url
            }
            // That one failed; one more try from here.
            if Task.isCancelled { return nil }
        }
        let stale = downloads[episode.id]
        if let stale { stop(stale) }
        guard let download = start(episodeID: episode.id, from: sourceURL, onAnyNetwork: true) else { return nil }
        if let stale {
            download.isPlayers = stale.isPlayers
            download.onReady = stale.onReady
        }
        return await wait(on: download, onProgress: onProgress)
    }

    /// Stops the player's download under way, if there is one. One Share Clip is waiting on
    /// carries on as the sheet's own.
    public func cancel() {
        cancel(except: nil)
    }

    private func cancel(except episodeID: Int64?) {
        for download in downloads.values where download.isPlayers && download.episodeID != episodeID {
            if download.observers.isEmpty {
                stop(download)
            } else {
                download.isPlayers = false
                download.onReady = []
            }
        }
    }

    private func stop(_ download: Download) {
        download.task?.cancel()
        if downloads[download.episodeID] === download {
            downloads[download.episodeID] = nil
        }
    }

    /// Waits for a download on Share Clip's behalf. If the sheet goes away first, a download
    /// nobody else wants stops with it.
    private func wait(on download: Download, onProgress: @escaping @MainActor (Double) -> Void) async -> URL? {
        guard let task = download.task else { return nil }
        let token = UUID()
        download.observers[token] = onProgress
        onProgress(download.fraction)
        return await withTaskCancellationHandler {
            let url = await task.value
            download.observers[token] = nil
            return Task.isCancelled ? nil : url
        } onCancel: {
            Task { @MainActor in
                download.observers[token] = nil
                if !download.isPlayers, download.observers.isEmpty {
                    self.stop(download)
                }
            }
        }
    }

    private func start(episodeID: Int64, from sourceURL: URL, onAnyNetwork: Bool) -> Download? {
        guard let directory else { return nil }
        var request = URLRequest(url: sourceURL)
        request.allowsCellularAccess = onAnyNetwork
            || EngineHost.defaults.object(forKey: Self.usesCellularDefaultsKey) as? Bool ?? true
        let session = onAnyNetwork ? requestedSession : session
        let download = Download(episodeID: episodeID)
        let watcher = CappedDownloadGuard(
            onProgress: { fraction in Task { @MainActor in download.report(fraction) } },
            onWaitingForConnectivity: { Task { @MainActor in download.isWaitingForNetwork = true } }
        )
        download.task = Task { [repository, isPlayableAudio] in
            defer {
                // Not a replacement a later call for the same episode installed.
                if self.downloads[episodeID] === download { self.downloads[episodeID] = nil }
            }
            guard let (location, response) = try? await session.download(for: request, delegate: watcher) else {
                return nil
            }
            guard !Task.isCancelled,
                  (response as? HTTPURLResponse).map({ (200 ..< 300).contains($0.statusCode) }) ?? false,
                  RedirectPolicy.allows(from: sourceURL, to: response.url)
            else {
                try? FileManager.default.removeItem(at: location)
                return nil
            }

            let destination = directory.appendingPathComponent(
                EpisodeDownloadStorage.makeFilename(episodeID: episodeID, sourceURL: sourceURL),
                isDirectory: false
            )
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: location, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: location)
                return nil
            }
            // A host that answers with something other than audio would otherwise only fail at
            // the next skip, when the player moves onto the file.
            guard await isPlayableAudio(destination) else {
                try? FileManager.default.removeItem(at: destination)
                return nil
            }
            if directory == Self.directoryURL() { StreamCacheIndex.shared.insert(episodeID) }

            if EngineHost.defaults.bool(forKey: Self.keepsEpisodesDefaultsKey),
               let kept = try? await repository.adoptStreamCacheFile(destination, episodeID: episodeID) {
                NotificationCenter.default.post(EpisodeDownloadDidChange(episode: kept))
            }
            for ready in download.onReady { ready(destination) }
            return destination
        }
        downloads[episodeID] = download
        return download
    }

    // MARK: - Files

    public nonisolated static func directoryURL(fileManager: FileManager = .default) -> URL? {
        fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// The episode's saved file, if it has one.
    public nonisolated static func fileURL(for episodeID: Int64, in directory: URL? = directoryURL()) -> URL? {
        guard let directory,
              let name = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?
                .first(where: { EpisodeDownloadStorage.episodeID(fromFilename: $0) == episodeID })
        else { return nil }
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    /// Starts the file's three days over: the episode is playing.
    public nonisolated static func markPlayed(_ fileURL: URL, at date: Date = .now) {
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fileURL.path)
    }

    /// Removes the episode's saved file, which failed to play.
    nonisolated static func removeFile(for episodeID: Int64, in directory: URL? = directoryURL()) {
        if let fileURL = fileURL(for: episodeID, in: directory) {
            try? FileManager.default.removeItem(at: fileURL)
        }
        if directory == directoryURL() {
            Task { @MainActor in StreamCacheIndex.shared.remove(episodeID) }
        }
    }

    /// One episode's saved copy, as Storage lists it.
    public struct StoredFile: Sendable, Hashable, Identifiable {
        public let episodeID: Int64
        public let byteCount: Int64
        /// When the episode last played, which starts its three days.
        public let lastPlayed: Date
        public var id: Int64 { episodeID }
        /// When it clears itself.
        public var clears: Date { lastPlayed.addingTimeInterval(EpisodeStreamCache.lifetime) }
    }

    /// The cache's own files, most recently played first. A file kept as a download is the
    /// download's (a hard link), so it isn't listed here.
    public nonisolated static func storedFiles(in directory: URL? = directoryURL()) -> [StoredFile] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .linkCountKey, .contentModificationDateKey]
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        else { return [] }
        return files.compactMap { url -> StoredFile? in
            guard let episodeID = EpisodeDownloadStorage.episodeID(fromFilename: url.lastPathComponent),
                  let values = try? url.resourceValues(forKeys: keys),
                  (values.linkCount ?? 1) <= 1
            else { return nil }
            return StoredFile(
                episodeID: episodeID,
                byteCount: Int64(values.fileSize ?? 0),
                lastPlayed: values.contentModificationDate ?? .distantPast
            )
        }
        .sorted { $0.lastPlayed > $1.lastPlayed }
    }

    /// Clears one episode's saved copy, asked for from Storage.
    public nonisolated static func removeStoredFile(for episodeID: Int64) {
        removeFile(for: episodeID)
    }

    /// What the cache takes up on its own. A file kept as a download is a second name for the
    /// download's file (a hard link), so its bytes are the download's and aren't counted here.
    public nonisolated static func storedByteCount(in directory: URL? = directoryURL()) -> Int64 {
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey, .linkCountKey]
              )
        else { return 0 }
        return files.reduce(0) { total, url in
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .linkCountKey]),
                  (values.linkCount ?? 1) <= 1
            else { return total }
            return total + Int64(values.fileSize ?? 0)
        }
    }

    /// Clears every saved file but `keeping`'s (the player's, which may be reading it). A file
    /// kept as a download loses only its second name; the download stays.
    public nonisolated static func removeAll(keeping episodeID: Int64?, in directory: URL? = directoryURL()) {
        let fileManager = FileManager.default
        guard let directory, let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where episodeID == nil || EpisodeDownloadStorage.episodeID(fromFilename: name) != episodeID {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name, isDirectory: false))
        }
        if directory == directoryURL() {
            Task { @MainActor in StreamCacheIndex.shared.reload() }
        }
    }

    /// Clears the files of the `finished` episodes that last played more than a day ago.
    nonisolated static func removeFinished(in directory: URL, finished: Set<Int64>, now: Date = .now) {
        for file in storedFiles(in: directory)
        where finished.contains(file.episodeID) && now.timeIntervalSince(file.lastPlayed) > finishedLifetime {
            if let url = fileURL(for: file.episodeID, in: directory) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Clears files whose episode last played more than `lifetime` ago. A file kept as a
    /// download is a second name for that download's file, so clearing it here leaves the
    /// download be.
    nonisolated static func removeExpired(in directory: URL, now: Date = .now) {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names {
            let url = directory.appendingPathComponent(name, isDirectory: false)
            guard let modified = (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > lifetime
            else { continue }
            try? fileManager.removeItem(at: url)
        }
    }
}

// MARK: - Which episodes are saved

/// The episodes with a file in the stream cache, so a row can say "Keep Download" without listing
/// the cache's folder each time it's drawn: a tap on it adopts that file, with nothing fetched
/// (`PodcastRepository.downloadEpisode`). Read once from the folder, then kept as files land and
/// go. Only the app's own folder: a cache made over another (the tests') leaves it alone.
@MainActor
@Observable
public final class StreamCacheIndex {
    public static let shared = StreamCacheIndex()

    private var episodeIDs: Set<Int64>

    private init() {
        episodeIDs = Self.read()
    }

    public func contains(_ episodeID: Int64) -> Bool {
        episodeIDs.contains(episodeID)
    }

    public func reload() {
        episodeIDs = Self.read()
    }

    public func insert(_ episodeID: Int64) {
        episodeIDs.insert(episodeID)
    }

    public func remove(_ episodeID: Int64) {
        episodeIDs.remove(episodeID)
    }

    private static func read() -> Set<Int64> {
        guard let directory = EpisodeStreamCache.directoryURL(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return [] }
        return Set(names.compactMap(EpisodeDownloadStorage.episodeID(fromFilename:)))
    }
}

// MARK: - The network there is

extension EpisodeStreamCache {
    /// Why the cache wouldn't download on the network there is now. Share Clip, which downloads
    /// anyway because it was asked to, asks first when there's one.
    public enum NetworkRestriction: Equatable, Sendable {
        case lowDataMode
        /// On cellular, with Settings' "Save Over Cellular" off.
        case cellularOff
    }

    public nonisolated static func restriction(isConstrained: Bool, isCellular: Bool, usesCellular: Bool) -> NetworkRestriction? {
        if isConstrained { return .lowDataMode }
        if isCellular, !usesCellular { return .cellularOff }
        return nil
    }

    /// How big the episode is, as its host says when asked with a HEAD, which fetches none of
    /// it. Nil if the host doesn't say within a few seconds: the question is asked without it.
    public nonisolated static func downloadSize(
        of sourceURL: URL,
        session: URLSession = .shared,
        timeout: TimeInterval = 4
    ) async -> Int64? {
        var request = URLRequest(url: sourceURL)
        request.httpMethod = "HEAD"
        request.timeoutInterval = timeout
        // Uncompressed, so the length is the file's.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        guard let (_, response) = try? await session.data(for: request, delegate: CappedDownloadGuard()),
              let http = response as? HTTPURLResponse,
              (200 ..< 300).contains(http.statusCode),
              RedirectPolicy.allows(from: sourceURL, to: http.url),
              http.expectedContentLength > 0
        else { return nil }
        return http.expectedContentLength
    }

    /// The restriction on the network in use now; nil on one the cache downloads on freely, and
    /// with no network at all, where there's nothing to warn about.
    public nonisolated static func currentNetworkRestriction() async -> NetworkRestriction? {
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        // The monitor's first report is the path as it stands.
        for await path in monitor {
            guard path.status == .satisfied else { return nil }
            return restriction(
                isConstrained: path.isConstrained,
                isCellular: path.usesInterfaceType(.cellular),
                usesCellular: EngineHost.defaults.object(forKey: usesCellularDefaultsKey) as? Bool ?? true
            )
        }
        return nil
    }
}
#endif
