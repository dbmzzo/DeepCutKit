// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CCurlFetch)
import CCurlFetch
#endif

/// Why an episode's audio couldn't be fetched to a file.
public enum EpisodeFileDownloadError: ReaderFacingError, Equatable {
    /// The episode names no audio that can be fetched.
    case noAudio
    /// More than an episode's file may be.
    case tooLarge
    /// A redirect led somewhere a fetch may not go.
    case redirectRefused
    /// The server answered with this status.
    case http(Int)
    /// The file came slower than a fetch may: it would take too long to be worth waiting for.
    case tooSlow
    /// Taking it would leave less room on the disk than was asked for.
    case noRoom

    public var errorDescription: String? {
        switch self {
        case .noAudio: String(localized: "The episode has no audio to download.", bundle: .module)
        case .tooLarge: String(localized: "The audio file is too large.", bundle: .module)
        case .redirectRefused: String(localized: "The audio’s address redirects somewhere that can’t be followed.", bundle: .module)
        case let .http(status): String(localized: "The server answered \(status).", bundle: .module)
        case .tooSlow: String(localized: "The audio arrived too slowly.", bundle: .module)
        case .noRoom: String(localized: "Taking the audio would leave less room on the disk than asked for.", bundle: .module)
        }
    }
}

/// Fetches a file straight to disk, a piece at a time, in this process: for a host with no
/// background session to hand a download to. The body is written beside its destination as
/// `<name>.part` and moved into place only when whole, so a file under its own name is
/// always complete. Redirects go by `RedirectPolicy`, and a body past `limit` is given up.
///
/// Besides a silence of a minute, a fetch ends when it comes slower than `Slowest`: a server
/// that sends a byte every few seconds never falls silent, and would hold a host that
/// fetches one file after another for good.
enum EpisodeFileDownload {
    struct Fetched: Sendable {
        var byteCount: Int64
        /// SHA-256 of the bytes written, in hex.
        var sha256: String
        /// The body's first bytes, for telling what it is.
        var head = Data()
        /// The type the server gave the body, where it gave one.
        var mediaType: String?
        /// The file's name, once it is in place.
        var name = ""
    }

    /// The slowest a fetch may come: fewer than `bytes` in any `window` of seconds, counted
    /// window by window, ends it. Over the whole fetch this is a deadline that grows with the
    /// file, a window's length past its size at the floor's speed.
    struct Slowest: Sendable, Equatable {
        var bytes: Int64
        var window: TimeInterval

        /// 4 KB a second over each minute: a quarter of the speed speech in MP3 plays at
        /// (128 kbps), far under any working connection, and a three-hour episode inside
        /// about twelve hours.
        static let standard = Slowest(bytes: 4_000 * 60, window: 60)

        /// The floor under a speed cap: half the cap where that is lower, so a fetch held
        /// to a slow cap isn't taken for one that is slow by itself.
        func under(cap bytesPerSecond: Int64?) -> Slowest {
            guard let bytesPerSecond, bytesPerSecond > 0 else { return self }
            let most = Int64(Double(bytesPerSecond) / 2 * window)
            return Slowest(bytes: max(1, min(bytes, most)), window: window)
        }

        /// The floor as a speed, for curl.
        var bytesPerSecond: Int64 { max(1, Int64(Double(bytes) / window)) }
    }

    /// The room a fetch must leave on its disk: it ends as soon as what it has taken, or what
    /// the server says is coming, would leave less than `floor`. The disk is asked again
    /// every few megabytes, and the bytes taken between are counted against what it said.
    struct Room: Sendable {
        var floor: Int64
        var folder: URL
        var freeSpace: @Sendable (URL) -> Int64? = Room.freeBytes

        /// How far a fetch goes on what the disk last said before asking it again.
        static let askEvery: Int64 = 4_000_000

        /// The room left on the disk that holds `folder`, or the nearest folder above it that is there.
        @Sendable static func freeBytes(at folder: URL) -> Int64? {
            var url = folder
            while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url = url.deletingLastPathComponent() }
            let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
            return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
        }
    }

    /// No cookies taken or sent, and nothing kept in the URL cache: the file is the copy.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        // Silence, not the whole fetch: a long episode on a slow line takes what it takes.
        configuration.timeoutIntervalForRequest = 60
        #if canImport(Darwin)
        return URLSession(configuration: configuration)
        #else
        return TaskDelegateRouter.session(configuration)
        #endif
    }()

    static func partURL(for destination: URL) -> URL {
        destination.appendingPathExtension("part")
    }

    static func fetch(
        _ source: URL,
        to destination: URL,
        limit: Int64 = CappedDownloadGuard.maxEpisodeBytes,
        bytesPerSecond: Int64? = nil,
        room: Room? = nil,
        slowest: Slowest = .standard
    ) async throws -> Fetched {
        var fetched = try await fetchPart(
            source, to: partURL(for: destination), limit: limit, bytesPerSecond: bytesPerSecond, room: room, slowest: slowest
        )
        try place(partURL(for: destination), at: destination)
        fetched.name = destination.lastPathComponent
        return fetched
    }

    /// Fetches into `folder` as `<stem>.part`, then names the file for what came: `named`
    /// is handed the fetch and gives the file's name.
    static func fetch(
        _ source: URL,
        toFolder folder: URL,
        stem: String,
        limit: Int64 = CappedDownloadGuard.maxEpisodeBytes,
        bytesPerSecond: Int64? = nil,
        room: Room? = nil,
        slowest: Slowest = .standard,
        named: (Fetched) -> String
    ) async throws -> Fetched {
        let part = folder.appendingPathComponent(stem + ".part")
        var fetched = try await fetchPart(source, to: part, limit: limit, bytesPerSecond: bytesPerSecond, room: room, slowest: slowest)
        fetched.name = named(fetched)
        try place(part, at: folder.appendingPathComponent(fetched.name))
        return fetched
    }

    private static func place(_ part: URL, at destination: URL) throws {
        let fileManager = FileManager.default
        do {
            try? fileManager.removeItem(at: destination)
            try fileManager.moveItem(at: part, to: destination)
        } catch {
            try? fileManager.removeItem(at: part)
            throw error
        }
    }

    private static func fetchPart(
        _ source: URL, to part: URL, limit: Int64, bytesPerSecond: Int64?, room: Room?, slowest: Slowest
    ) async throws -> Fetched {
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: part)
        do {
            if source.isFileURL {
                return try copy(source, to: part, limit: limit, room: room)
            }
            return try await stream(
                source, to: part, limit: limit, bytesPerSecond: bytesPerSecond,
                watch: FetchWatch(room: room), slowest: slowest.under(cap: bytesPerSecond)
            )
        } catch {
            try? fileManager.removeItem(at: part)
            throw error
        }
    }

    private static func copy(_ source: URL, to part: URL, limit: Int64, room: Room?) throws -> Fetched {
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        guard Int64(data.count) <= limit else { throw EpisodeFileDownloadError.tooLarge }
        if let failure = FetchWatch(room: room).failure(expecting: Int64(data.count)) { throw failure }
        try data.write(to: part)
        return Fetched(
            byteCount: Int64(data.count), sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            head: data.prefix(FetchWatch.headLength)
        )
    }

    private static func stream(
        _ source: URL, to part: URL, limit: Int64, bytesPerSecond: Int64?, watch: FetchWatch, slowest: Slowest
    ) async throws -> Fetched {
        guard FileManager.default.createFile(atPath: part.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: part)
        #if canImport(CCurlFetch)
        // The open Foundation can't hold a task back (a suspended one starts again from its
        // first byte when resumed), so a fetch with a cap is curl's own there.
        if let bytesPerSecond, bytesPerSecond > 0 {
            return try await paced(source, into: handle, limit: limit, bytesPerSecond: bytesPerSecond, watch: watch, slowest: slowest)
        }
        #endif
        var request = URLRequest(url: source)
        // As it is stored: URLSession would otherwise unpack a compressed body unasked.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        #if !canImport(Darwin)
        request.setValue(PodcastIndexSearchService.userAgent, forHTTPHeaderField: "User-Agent")
        #endif
        let delegate = FileDownloadDelegate(
            handle: handle, limit: limit, bytesPerSecond: bytesPerSecond, watch: watch, slowest: slowest
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                #if canImport(Darwin)
                task.delegate = delegate
                #else
                TaskDelegateRouter.shared.attach(delegate, to: task)
                #endif
                delegate.start(task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}

#if canImport(CCurlFetch)
extension EpisodeFileDownload {
    /// A fetch held to a speed by curl, which reads the connection no faster than the cap
    /// so that the server slows down. Redirects are followed here, one request each, so
    /// every hop is asked of `RedirectPolicy` as the session's are.
    private static func paced(
        _ source: URL, into handle: FileHandle, limit: Int64, bytesPerSecond: Int64, watch: FetchWatch, slowest: Slowest
    ) async throws -> Fetched {
        let fetch = PacedFetch(handle: handle, limit: limit, watch: watch, slowest: slowest)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // curl blocks its thread for the length of the file.
                Thread.detachNewThread {
                    let result = Result { try fetch.run(source, bytesPerSecond: bytesPerSecond) }
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            fetch.cancel()
        }
    }
}

/// One paced fetch's file, count and digest. Written by curl's thread alone; only the
/// cancel flag is set from another.
private final class PacedFetch: @unchecked Sendable {
    private let handle: FileHandle
    private let limit: Int64
    private let watch: FetchWatch
    private let slowest: EpisodeFileDownload.Slowest
    private let lock = NSLock()
    private var isCancelled = false
    private var hasher = SHA256()
    private var written: Int64 = 0
    private var head = Data()
    private var failure: Error?

    init(handle: FileHandle, limit: Int64, watch: FetchWatch, slowest: EpisodeFileDownload.Slowest) {
        self.handle = handle
        self.limit = limit
        self.watch = watch
        self.slowest = slowest
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        lock.unlock()
    }

    fileprivate var shouldStop: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCancelled
    }

    fileprivate func take(_ bytes: UnsafePointer<CChar>, _ count: Int) -> Int {
        written += Int64(count)
        guard written <= limit else {
            failure = EpisodeFileDownloadError.tooLarge
            return 0
        }
        if let roomFailure = watch.failure(afterTaking: written) {
            failure = roomFailure
            return 0
        }
        let data = Data(bytes: bytes, count: count)
        if head.count < FetchWatch.headLength { head.append(data.prefix(FetchWatch.headLength - head.count)) }
        hasher.update(data: data)
        do {
            try handle.write(contentsOf: data)
        } catch {
            failure = error
            return 0
        }
        return count
    }

    func run(_ source: URL, bytesPerSecond: Int64) throws -> EpisodeFileDownload.Fetched {
        defer { try? handle.close() }
        var url = source
        let context = Unmanaged.passUnretained(self).toOpaque()
        // As many hops as a session follows before it gives up.
        var redirect = [CChar](repeating: 0, count: 8192)
        for _ in 0 ..< 16 {
            // curl ends a transfer that averages under the floor for a window: a silence as
            // much as a trickle.
            let result = deepcut_fetch(
                url.absoluteString, PodcastIndexSearchService.userAgent, bytesPerSecond, limit,
                slowest.bytesPerSecond, Int(slowest.window),
                { bytes, count, context in
                    guard let bytes, let context else { return 0 }
                    return Unmanaged<PacedFetch>.fromOpaque(context).takeUnretainedValue().take(bytes, count)
                },
                { context in
                    guard let context else { return 1 }
                    return Unmanaged<PacedFetch>.fromOpaque(context).takeUnretainedValue().shouldStop ? 1 : 0
                },
                context, &redirect, redirect.count
            )
            if shouldStop { throw CancellationError() }
            if let failure { throw failure }
            // A timeout once the server has answered is the floor's, not the connection's.
            if result.code == 28, result.status != 0 { throw EpisodeFileDownloadError.tooSlow }
            guard result.code == 0 else { throw Self.error(forCurlCode: result.code) }
            let status = Int(result.status)
            if (300 ..< 400).contains(status) {
                let target = String(decoding: redirect.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                guard let next = URL(string: target), RedirectPolicy.allows(from: url, to: next) else {
                    throw EpisodeFileDownloadError.redirectRefused
                }
                url = next
                continue
            }
            guard (200 ..< 300).contains(status) else { throw EpisodeFileDownloadError.http(status) }
            return EpisodeFileDownload.Fetched(
                byteCount: written,
                sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
                head: head
            )
        }
        throw URLError(.httpTooManyRedirects)
    }

    /// curl's failures as the session's own, so a host tells them apart as it already does.
    private static func error(forCurlCode code: Int32) -> Error {
        switch code {
        case 63: return EpisodeFileDownloadError.tooLarge
        case 6: return URLError(.cannotFindHost)
        case 7: return URLError(.cannotConnectToHost)
        case 28: return URLError(.timedOut)
        case 35, 51, 58, 59, 60, 77: return URLError(.secureConnectionFailed)
        case 18, 52, 55, 56, 92: return URLError(.networkConnectionLost)
        case 47: return URLError(.httpTooManyRedirects)
        default:
            return URLError(.unknown, userInfo: [NSLocalizedDescriptionKey: String(cString: deepcut_fetch_message(code))])
        }
    }
}
#endif

/// What a fetch checks as its body comes, the same on either path: the room it must leave.
final class FetchWatch: @unchecked Sendable {
    static let headLength = 16
    private let room: EpisodeFileDownload.Room?
    private let lock = NSLock()
    /// What the disk last said, and how much had been taken then.
    private var measured: (free: Int64, taken: Int64)?

    init(room: EpisodeFileDownload.Room?) {
        self.room = room
    }

    /// Why a body the server says is `length` long can't be taken, or nil.
    func failure(expecting length: Int64) -> Error? {
        guard let room, length > 0, let free = room.freeSpace(room.folder) else { return nil }
        return free - length < room.floor ? EpisodeFileDownloadError.noRoom : nil
    }

    /// Why the fetch must stop with `taken` bytes written, or nil.
    func failure(afterTaking taken: Int64) -> Error? {
        guard let room else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if measured == nil || taken - (measured?.taken ?? 0) >= EpisodeFileDownload.Room.askEvery {
            guard let free = room.freeSpace(room.folder) else { return nil }
            measured = (free, taken)
        }
        guard let measured else { return nil }
        return measured.free - (taken - measured.taken) < room.floor ? EpisodeFileDownloadError.noRoom : nil
    }
}

/// Writes one task's body to a file and finishes exactly once.
private final class FileDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let handle: FileHandle
    private let limit: Int64
    private let lock = NSLock()
    private var hasher = SHA256()
    private var written: Int64 = 0
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<EpisodeFileDownload.Fetched, Error>?
    private var isCancelled = false
    /// The most to take in a second, where there is a cap, and when the body began.
    private let bytesPerSecond: Int64?
    private var began: Date?
    private var isHeldBack = false
    private let watch: FetchWatch
    private let slowest: EpisodeFileDownload.Slowest
    private var head = Data()
    private var mediaType: String?
    /// The window being counted for the floor: when it began and what had been written then.
    private var window: (start: Date, written: Int64) = (Date(), 0)
    private var floorTimer: DispatchSourceTimer?

    #if canImport(Darwin)
    private static let suspendingResumesInPlace = true
    #else
    private static let suspendingResumesInPlace = false
    #endif

    init(
        handle: FileHandle, limit: Int64, bytesPerSecond: Int64? = nil,
        watch: FetchWatch = FetchWatch(room: nil), slowest: EpisodeFileDownload.Slowest = .standard
    ) {
        self.handle = handle
        self.limit = limit
        self.bytesPerSecond = bytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
        self.watch = watch
        self.slowest = slowest
    }

    /// Looks a few times a window at how much came in the window now ending. Under the
    /// floor, the fetch fails as too slow. A task held back for a cap counts too: the floor
    /// sits under half the cap.
    private func watchTheFloor() {
        let timer = DispatchSource.makeTimerSource(queue: .global())
        let every = max(0.05, slowest.window / 4)
        timer.schedule(deadline: .now() + every, repeating: every)
        timer.setEventHandler { [weak self] in self?.checkTheFloor() }
        lock.lock()
        window = (Date(), written)
        floorTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func checkTheFloor() {
        lock.lock()
        let now = Date()
        guard continuation != nil, now.timeIntervalSince(window.start) >= slowest.window else {
            lock.unlock()
            return
        }
        let came = written - window.written
        window = (now, written)
        let task = task
        lock.unlock()
        guard came < slowest.bytes else { return }
        finish(.failure(EpisodeFileDownloadError.tooSlow))
        task?.cancel()
    }

    /// How long to stop taking the body so that what is written keeps to the cap, once it is
    /// a quarter of a second ahead. The task is suspended for it, so the server is made to
    /// wait rather than the bytes being held here.
    ///
    /// Only where a suspended task picks up where it stopped. The open Foundation suspends a
    /// task by taking its transfer away and resumes it by starting the request again, so the
    /// body would arrive from its first byte each time and never end: there the cap is kept
    /// over the whole file instead, by the wait at its end.
    private func holdBackIfAhead(_ task: URLSessionDataTask) {
        guard let bytesPerSecond else { return }
        lock.lock()
        let began = began ?? Date()
        self.began = began
        guard Self.suspendingResumesInPlace else {
            lock.unlock()
            return
        }
        let ahead = Double(written) / Double(bytesPerSecond) - Date().timeIntervalSince(began)
        guard ahead > 0.25, !isHeldBack, continuation != nil else {
            lock.unlock()
            return
        }
        isHeldBack = true
        lock.unlock()
        task.suspend()
        DispatchQueue.global().asyncAfter(deadline: .now() + ahead) { [self] in
            lock.lock()
            isHeldBack = false
            lock.unlock()
            task.resume()
        }
    }

    func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<EpisodeFileDownload.Fetched, Error>) {
        lock.lock()
        if isCancelled {
            lock.unlock()
            try? handle.close()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.task = task
        self.continuation = continuation
        lock.unlock()
        watchTheFloor()
        task.resume()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let task = task
        lock.unlock()
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard RedirectPolicy.allows(from: response.url, to: request.url) else {
            finish(.failure(EpisodeFileDownloadError.redirectRefused))
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            finish(.failure(EpisodeFileDownloadError.http(http.statusCode)))
            completionHandler(.cancel)
            return
        }
        // A declared length past the limit fails before any body arrives.
        if response.expectedContentLength > limit {
            finish(.failure(EpisodeFileDownloadError.tooLarge))
            completionHandler(.cancel)
            return
        }
        // A declared length that would leave too little room fails before any body too.
        if let failure = watch.failure(expecting: response.expectedContentLength) {
            finish(.failure(failure))
            completionHandler(.cancel)
            return
        }
        lock.lock()
        mediaType = response.mimeType
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard continuation != nil else {
            lock.unlock()
            return
        }
        written += Int64(data.count)
        let isTooLarge = written > limit
        var failure: Error? = isTooLarge ? nil : watch.failure(afterTaking: written)
        if !isTooLarge, failure == nil {
            if head.count < FetchWatch.headLength { head.append(data.prefix(FetchWatch.headLength - head.count)) }
            hasher.update(data: data)
            do { try handle.write(contentsOf: data) } catch { failure = error }
        }
        lock.unlock()
        if isTooLarge {
            finish(.failure(EpisodeFileDownloadError.tooLarge))
            dataTask.cancel()
        } else if let failure {
            finish(.failure(failure))
            dataTask.cancel()
        } else {
            holdBackIfAhead(dataTask)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        lock.lock()
        // The body is whole: the wait below for a cap is no slowness.
        floorTimer?.cancel()
        floorTimer = nil
        let fetched = EpisodeFileDownload.Fetched(
            byteCount: written,
            sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
            head: head,
            mediaType: mediaType
        )
        // What had been read before the task was held back still arrives at once, so the end
        // waits out what the whole file is owed: over the fetch, the cap is kept.
        var owed: TimeInterval = 0
        if let bytesPerSecond, let began {
            owed = Double(written) / Double(bytesPerSecond) - Date().timeIntervalSince(began)
        }
        lock.unlock()
        guard owed > 0 else {
            finish(.success(fetched))
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + owed) { [self] in finish(.success(fetched)) }
    }

    private func finish(_ result: Result<EpisodeFileDownload.Fetched, Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        let timer = floorTimer
        floorTimer = nil
        lock.unlock()
        timer?.cancel()
        guard let continuation else { return }
        try? handle.close()
        continuation.resume(with: result)
    }
}
