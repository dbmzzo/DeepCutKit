// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The player and what serves it are Apple's frameworks: not built elsewhere.
#if canImport(AVFoundation)
import Foundation

/// What a download task carries in its `taskDescription`, so a task the system finished while
/// the app wasn't running still says which episode it was for and where its file goes.
public struct EpisodeDownloadTaskInfo: Codable, Equatable, Sendable {
    public let episodeID: Int64
    /// The audio link the download came from, recorded with it so a later link change can be
    /// told apart from this file.
    let originalAudioURL: String
    /// The file's name in `EpisodeDownloadStorage`'s directory, chosen before the download starts.
    let localFilename: String

    public var encoded: String {
        guard let data = try? JSONEncoder().encode(self) else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    public init(episodeID: Int64, originalAudioURL: String, localFilename: String) {
        self.episodeID = episodeID
        self.originalAudioURL = originalAudioURL
        self.localFilename = localFilename
    }

    public init?(encoded: String?) {
        guard let data = encoded?.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(Self.self, from: data)
        else {
            return nil
        }
        self = decoded
    }
}

/// A download that finished, or failed, with nothing in this process waiting on it: it was
/// started before the app was suspended and terminated, and the system carried it on.
struct DetachedEpisodeDownload: Sendable {
    let info: EpisodeDownloadTaskInfo
    /// The file's size once it's in place; nil when the download failed or was cancelled.
    let byteCount: Int64?

    init(info: EpisodeDownloadTaskInfo, byteCount: Int64?) {
        self.info = info
        self.byteCount = byteCount
    }
}

/// The one background `URLSession` every remote episode download runs on, so a download keeps
/// going when the app is suspended, and finishes even if the system terminates the app meanwhile
/// (it relaunches the app in the background to hand the file over).
///
/// A download started in this process is awaited as usual. One that finishes with nothing
/// waiting — the process it started in is gone — is handed to the detached completion handler,
/// which `EpisodeDownloadManager.attach(repository:)` sets once the library is open; until then
/// they queue. Either way the file is already in its final place by then: the system deletes its
/// temporary file as soon as the delegate call returns.
public final class EpisodeDownloadSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    /// Named for the host app, which is what the system hands back to it when a download
    /// finishes after the app was terminated.
    public static let identifier = EngineHost.identifier + ".episode-downloads"
    public static let shared = EpisodeDownloadSession()

    private let lock = NSLock()
    private var session: URLSession!
    /// Downloads this process is awaiting, by task identifier.
    private var waiters: [Int: CheckedContinuation<Int64, Error>] = [:]
    /// What `didFinishDownloadingTo` made of each task, settled when the task completes.
    private var finished: [Int: Result<Int64, Error>] = [:]
    private var progressHandlers: [Int64: @Sendable (Double) -> Void] = [:]
    private var lastProgressReport: [Int: UInt64] = [:]
    /// Tasks the size cap stopped, so their end reads as too large rather than as a cancel.
    private var stoppedAsTooLarge: Set<Int> = []
    private var detachedHandler: (@Sendable (DetachedEpisodeDownload) -> Void)?
    private var pendingDetached: [DetachedEpisodeDownload] = []
    /// The system's handler for a background relaunch's events. Static, so it's stored before
    /// `shared` creates the session and events start arriving.
    private static let eventsLock = NSLock()
    nonisolated(unsafe) private static var backgroundEventsCompletion: BackgroundEventsCompletion?

    /// UIKit's handler isn't typed as `Sendable`, but it's only ever called on the main queue,
    /// as UIKit asks, after crossing from the session's delegate queue in here.
    private struct BackgroundEventsCompletion: @unchecked Sendable {
        let call: () -> Void
    }

    private static let minProgressIntervalNanos: UInt64 = 50_000_000 // 20 Hz

    private override init() {
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        // No cookies kept or sent, as a host may set the shared storage to: said on
        // the session too, which has a configuration of its own.
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    /// Downloads to `info.localFilename` in the downloads directory and returns the file's size.
    /// Cancelling the calling task cancels the download.
    public func download(
        from sourceURL: URL,
        info: EpisodeDownloadTaskInfo,
        automatic: AutomaticDownloadNetwork? = nil,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> Int64 {
        let handle = DownloadTaskHandle()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var request = URLRequest(url: sourceURL)
                // One nobody asked for by hand waits for a network it may use, where it
                // would otherwise carry on over cellular once Wi-Fi is left behind.
                if let automatic {
                    request.allowsConstrainedNetworkAccess = false
                    request.allowsExpensiveNetworkAccess = automatic == .anyNetwork
                }
                let task = session.downloadTask(with: request)
                task.taskDescription = info.encoded
                lock.withLock {
                    waiters[task.taskIdentifier] = continuation
                    progressHandlers[info.episodeID] = onProgress
                }
                handle.register(task)
                task.resume()
            }
        } onCancel: {
            handle.cancel()
        }
    }

    /// Downloads a previous process started that are still running.
    func inFlightDownloads() async -> [(info: EpisodeDownloadTaskInfo, fraction: Double?)] {
        await session.allTasks.compactMap { task in
            guard task.state == .running || task.state == .suspended,
                  let info = EpisodeDownloadTaskInfo(encoded: task.taskDescription)
            else {
                return nil
            }
            let expected = task.countOfBytesExpectedToReceive
            let fraction = expected > 0 ? Double(task.countOfBytesReceived) / Double(expected) : nil
            return (info, fraction)
        }
    }

    func setProgressHandler(_ handler: (@Sendable (Double) -> Void)?, forEpisodeID episodeID: Int64) {
        lock.withLock {
            progressHandlers[episodeID] = handler
        }
    }

    /// Cancels the episode's download, whichever process started it.
    public func cancel(episodeID: Int64) async {
        for task in await session.allTasks
            where EpisodeDownloadTaskInfo(encoded: task.taskDescription)?.episodeID == episodeID {
            task.cancel()
        }
    }

    /// Receives detached downloads, starting with any that finished before it was set.
    func setDetachedCompletionHandler(_ handler: @escaping @Sendable (DetachedEpisodeDownload) -> Void) {
        let pending = lock.withLock {
            detachedHandler = handler
            defer { pendingDetached = [] }
            return pendingDetached
        }
        pending.forEach(handler)
    }

    /// From `application(_:handleEventsForBackgroundURLSession:completionHandler:)`. Touching
    /// `shared` recreates the session, which is what makes the system deliver its events; the
    /// handler is called once they've all arrived.
    public static func handleBackgroundEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Self.identifier else {
            completionHandler()
            return
        }
        eventsLock.withLock {
            backgroundEventsCompletion = BackgroundEventsCompletion(call: completionHandler)
        }
        _ = shared
    }

    // MARK: - URLSessionDownloadDelegate

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        // Audio that never ends would otherwise fill the device.
        if CappedDownloadGuard.isTooLarge(written: totalBytesWritten, expected: totalBytesExpectedToWrite) {
            lock.withLock { _ = stoppedAsTooLarge.insert(downloadTask.taskIdentifier) }
            downloadTask.cancel()
            return
        }
        guard totalBytesExpectedToWrite > 0,
              let info = EpisodeDownloadTaskInfo(encoded: downloadTask.taskDescription)
        else {
            return
        }
        let isComplete = totalBytesWritten >= totalBytesExpectedToWrite
        let now = DispatchTime.now().uptimeNanoseconds

        let handler: (@Sendable (Double) -> Void)? = lock.withLock {
            let last = lastProgressReport[downloadTask.taskIdentifier] ?? 0
            guard isComplete || (now &- last) >= Self.minProgressIntervalNanos else {
                return nil
            }
            lastProgressReport[downloadTask.taskIdentifier] = now
            return progressHandlers[info.episodeID]
        }
        handler?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // Background sessions follow redirects without asking, so the redirect rule can only be
        // applied here, by refusing to keep a file that ended up arriving from the local network.
        let result: Result<Int64, Error> =
            RedirectPolicy.allows(from: downloadTask.originalRequest?.url, to: downloadTask.response?.url)
                ? Self.placeFinishedFile(
                    at: location,
                    info: EpisodeDownloadTaskInfo(encoded: downloadTask.taskDescription),
                    response: downloadTask.response
                )
                : .failure(PodcastRepositoryError.episodeDownloadFailed)
        lock.withLock {
            finished[downloadTask.taskIdentifier] = result
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let info = EpisodeDownloadTaskInfo(encoded: task.taskDescription)
        let (waiter, placed, wasTooLarge) = lock.withLock {
            lastProgressReport[task.taskIdentifier] = nil
            if let info {
                progressHandlers[info.episodeID] = nil
            }
            return (
                waiters.removeValue(forKey: task.taskIdentifier),
                finished.removeValue(forKey: task.taskIdentifier),
                stoppedAsTooLarge.remove(task.taskIdentifier) != nil
            )
        }

        // The cap's own cancel read as the listener's, and the download vanished unexplained.
        let result: Result<Int64, Error> = if wasTooLarge {
            .failure(PodcastRepositoryError.episodeTooLarge)
        } else if let error {
            .failure(error)
        } else {
            placed ?? .failure(PodcastRepositoryError.episodeDownloadFailed)
        }

        if let waiter {
            waiter.resume(with: result)
            return
        }
        guard let info else {
            return
        }
        let detached = DetachedEpisodeDownload(info: info, byteCount: try? result.get())
        let handler: (@Sendable (DetachedEpisodeDownload) -> Void)? = lock.withLock {
            if detachedHandler == nil {
                pendingDetached.append(detached)
            }
            return detachedHandler
        }
        handler?(detached)
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let completion = Self.eventsLock.withLock {
            defer { Self.backgroundEventsCompletion = nil }
            return Self.backgroundEventsCompletion
        }
        if let completion {
            DispatchQueue.main.async { completion.call() }
        }
    }

    /// Moves a finished download to its final name, synchronously: the system deletes the file
    /// at `location` when the delegate call returns.
    static func placeFinishedFile(
        at location: URL,
        info: EpisodeDownloadTaskInfo?,
        response: URLResponse?
    ) -> Result<Int64, Error> {
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            return .failure(PodcastRepositoryError.episodeDownloadFailed)
        }
        guard let info,
              let destination = EpisodeDownloadStorage.localFileURL(filename: info.localFilename)
        else {
            return .failure(PodcastRepositoryError.episodeDownloadFailed)
        }

        do {
            let fileManager = FileManager.default
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? fileManager.removeItem(at: destination)
            try fileManager.moveItem(at: location, to: destination)
            let size = (try? fileManager.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            return .success(size)
        } catch {
            return .failure(error)
        }
    }
}

/// Thread-safe holder bridging Swift task cancellation to a `URLSessionDownloadTask`.
/// The download task is created inside the continuation closure but must be
/// cancellable from `withTaskCancellationHandler.onCancel`, which runs on an
/// arbitrary thread and may fire before the task is registered. The `isCancelled`
/// latch covers that race: a task registered after cancellation is cancelled on
/// arrival.
private final class DownloadTaskHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var isCancelled = false

    func register(_ task: URLSessionDownloadTask) {
        lock.lock()
        defer { lock.unlock() }
        if isCancelled {
            task.cancel()
        } else {
            self.task = task
        }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        isCancelled = true
        task?.cancel()
        task = nil
    }
}
#endif
