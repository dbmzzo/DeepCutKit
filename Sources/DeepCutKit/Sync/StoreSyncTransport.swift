// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(OSLog)
import OSLog
#endif

/// What a store hands over from a fetch.
public struct SyncStoreFetch: Sendable {
    /// Each the store's whole copy of a record that changed since the cursor (a device's own
    /// saves may come back to it; merged, they change nothing).
    var bodies: [SyncBody]
    /// Groups (`SyncStore.group(of:)`) the store read whole: a record of one of them that
    /// isn't among `bodies` isn't in the store, and this device sends it again.
    var wholeGroups: Set<String>
    /// To ask with next time.
    var cursor: Data
    /// How many of the store's files couldn't be read (damaged): said, not silently passed
    /// over, as what they hold is missing until another device sends it again.
    var unreadableFiles: Int

    public init(bodies: [SyncBody], wholeGroups: Set<String> = [], cursor: Data, unreadableFiles: Int = 0) {
        self.bodies = bodies
        self.wholeGroups = wholeGroups
        self.cursor = cursor
        self.unreadableFiles = unreadableFiles
    }
}

/// Somewhere a library's records are kept for its other devices to read (sync,
/// `Docs/SyncModel.md`, "Wire shape"): it keeps, for each record, the
/// join of every body it is sent, and never deletes one (a removal is a field). It reads
/// records only to join them; `StoreSyncTransport` does the rest.
///
/// To write one, keep each record's body as `body.encoded()` under `body.record`, join what
/// arrives with what is held (`joined(with:)`, which is the whole merge), and answer a fetch
/// with every body that changed since the cursor you hand out. `FolderSyncStore` is a complete
/// example.
public protocol SyncStore: Sendable {
    /// What has changed since `cursor` (nil: everything there is).
    func changes(since cursor: Data?) async throws -> SyncStoreFetch
    /// Joins each body into the store's copy of its record, and answers with each copy as it
    /// now stands, in the order asked. A failure may leave some joined: joining again is
    /// harmless.
    func merge(_ bodies: [SyncBody]) async throws -> [SyncBody]
    func deleteEverything() async throws
    /// Records with the same answer are kept together: the transport sends them together.
    func group(of record: SyncRecordKey) -> String
}

extension SyncStore {
    public func group(of record: SyncRecordKey) -> String { "" }
}

/// Why a store can't be synced with, where the reason is one sync itself has to act on or
/// say. Anything else a store throws is a round that failed and is tried again.
public enum SyncStoreError: Error, LocalizedError, ReaderFacingError, Equatable {
    /// Another copy has been started in the place of the one this device synced with: the
    /// one thing a store says that turns sync off. A copy merely not found is a failed round.
    case copyDeleted
    case signInRefused
    /// The server signs in only with Basic, and the address is plain http: the password
    /// would travel as it is.
    case httpsNeeded
    /// The copy is encrypted with another key than this device has.
    case wrongKey
    /// A newer build keeps the copy in a way this one can't read.
    case needsUpdate
    /// The server writes a file over another device's change when asked not to (a PUT under
    /// `If-Match` or `If-None-Match` it should refuse): two devices' saves would undo each
    /// other with no error. Found at Connect, which refuses it.
    case conditionalWritesIgnored

    public var errorDescription: String? {
        switch self {
        case .copyDeleted: String(localized: "The server’s copy was deleted.", bundle: .module)
        case .signInRefused: String(localized: "The server refused the sign-in.", bundle: .module)
        case .httpsNeeded: String(localized: "This server needs an https address to sign in.", bundle: .module)
        case .wrongKey: String(localized: "Wrong passphrase.", bundle: .module)
        case .needsUpdate: String(localized: "\(EngineHost.name) needs an update to sync with this copy.", bundle: .module)
        case .conditionalWritesIgnored:
            String(localized: "This server can’t keep two devices’ changes apart, so it can’t be used for sync.", bundle: .module)
        }
    }
}


/// Sync through any `SyncStore`: a round fetches what changed and merges it whole, follows
/// the follows it brought, sends what is unsent grouped by the store's groups, merges
/// the store's answers, and fetches again past its own saves. The same steps the app's
/// iCloud transport takes, without CloudKit.
///
/// Make one over a store (`FolderSyncStore(folder:)`, or a ``WebDAVSyncStore`` after
/// ``WebDAVSyncStore/connect(to:passphrase:startsCopy:)``) and either hand it to ``LibrarySync``
/// or call ``syncOnce()``; asking for a round while one runs makes one more after it. It never deletes a library's data: only `deleteRemoteCopy()`
/// removes what the store holds.
public actor StoreSyncTransport: SyncTransport {
    private let repository: PodcastRepository
    private let database: PodcastDatabase
    private let store: any SyncStore
    private let report: @Sendable (SyncReport) async -> Void
    private let pollEvery: Duration?
    private let sendAfter: Duration?
    private var pollTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var isRunning = false
    private var isSyncing = false
    private var isAskedAgain = false
    /// Feeds (by key) that couldn't be fetched since this transport was made: not tried again
    /// until the next.
    private var failedFollows: Set<String> = []
    /// Why the last round failed; nil once one goes through. For a host that says it in words
    /// of its own (a tool, which has no Settings to show a state in).
    public private(set) var lastFailure: (any Error)?
    /// How many of the store's files the last round couldn't read; 0 when it read them all.
    public private(set) var lastUnreadableFiles = 0

    /// `pollEvery` nil: nothing happens on its own, only when asked (`syncOnce`). `sendAfter`:
    /// how soon after a change in the library a round is made for it (nil: at the next one).
    public init(
        repository: PodcastRepository,
        store: any SyncStore,
        pollEvery: Duration? = .seconds(60),
        sendAfter: Duration? = nil,
        report: @escaping @Sendable (SyncReport) async -> Void = { _ in }
    ) {
        self.repository = repository
        database = repository.database
        self.store = store
        self.pollEvery = pollEvery
        self.sendAfter = sendAfter
        self.report = report
    }

    public func start() async {
        guard !isRunning else { return }
        isRunning = true
        await syncOnce()
        guard let pollEvery else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                // A cancel ends the sleep early: no round after stop.
                guard (try? await Task.sleep(for: pollEvery)) != nil else { return }
                await self?.syncOnce()
            }
        }
    }

    public func stop() {
        pollTask?.cancel()
        pollTask = nil
        sendTask?.cancel()
        sendTask = nil
        isRunning = false
    }

    public func sendLocalChanges(now: Bool) async {
        if now {
            await syncOnce()
        } else {
            guard let sendAfter, isRunning, sendTask == nil else { return }
            sendTask = Task { [weak self] in
                try? await Task.sleep(for: sendAfter)
                guard !Task.isCancelled else { return }
                await self?.sendWaiting()
            }
        }
    }

    private func sendWaiting() async {
        sendTask = nil
        await syncOnce()
    }

    public func fetchNow() async {
        await syncOnce()
    }

    public func deleteRemoteCopy() async throws {
        try await store.deleteEverything()
    }

    /// One round: fetch, then send. Returns whether it went through. Asked for while one is
    /// under way, it is made straight after that one, which answers for both.
    @discardableResult
    public func syncOnce() async -> Bool {
        guard !isSyncing else {
            isAskedAgain = true
            return true
        }
        isSyncing = true
        defer { isSyncing = false }
        var went = await round()
        while isAskedAgain, went {
            isAskedAgain = false
            went = await round()
        }
        isAskedAgain = false
        return went
    }

    private func round() async -> Bool {
        await report(.state(.syncing))
        lastUnreadableFiles = 0
        do {
            var applied = try await pull()
            let sent = try await push()
            if sent.applied { applied = true }
            // What was just sent is fetched past now, so the next round doesn't read it back.
            if sent.anything, try await pull() { applied = true }
            if applied { await report(.applied) }
            if lastUnreadableFiles > 0 {
                await repository.logActivity(.syncFilesUnreadable(count: lastUnreadableFiles))
                await report(.state(.partlyRead(Date(), files: lastUnreadableFiles)))
            } else {
                await report(.state(.upToDate(Date())))
            }
            lastFailure = nil
            return true
        } catch SyncStoreError.copyDeleted {
            lastFailure = SyncStoreError.copyDeleted
            await report(.disabled(.serverDataDeleted))
            return false
        } catch {
            lastFailure = error
            await repository.logActivity(.syncFailed(reason: error.localizedDescription))
            switch error as? SyncStoreError {
            case .signInRefused: await report(.state(.signInRefused))
            case .httpsNeeded: await report(.state(.httpsNeeded))
            case .wrongKey: await report(.state(.wrongPassphrase))
            case .needsUpdate: await report(.state(.needsUpdate))
            default: await report(.state(.failed))
            }
            return false
        }
    }

    private static let log = Logger(subsystem: EngineHost.identifier, category: "Sync")

    /// Whether anything fetched changed the library.
    private func pull() async throws -> Bool {
        let fetched = try await store.changes(since: try await database.syncCursor())
        lastUnreadableFiles = max(lastUnreadableFiles, fetched.unreadableFiles)
        let store = store
        var applied = try await database.takeSyncBodies(fetched.bodies, wholeGroups: fetched.wholeGroups) { store.group(of: $0) }
        let followed = try await repository.followSyncFollows(skipping: failedFollows)
        failedFollows = followed.failed
        if followed.changed { applied = true }
        // Only now: a round that failed above fetches the same changes again.
        try await database.saveSyncCursor(fetched.cursor)
        return applied
    }

    /// How many records are handed to the store at a time. A store writes the groups of one
    /// batch several at once, so a batch should span many.
    private static let batchSize = 2_000

    /// Whether the store's answers changed the library, and whether anything was sent.
    private func push() async throws -> (applied: Bool, anything: Bool) {
        let unsent = try await database.unsentSyncBodies()
        guard !unsent.isEmpty else { return (false, false) }
        // Records the store keeps together go together, so each of its files is written once.
        let sorted = unsent.map { (group: store.group(of: $0.record), body: $0) }
            .sorted { ($0.group, $0.body.record) < ($1.group, $1.body.record) }
        var applied = false
        var start = 0
        while start < sorted.count {
            var end = min(start + Self.batchSize, sorted.count)
            // Short of a whole group, the batch stops where the last whole one did.
            if end < sorted.count, sorted[end].group == sorted[end - 1].group,
               let cut = sorted[start ..< end].lastIndex(where: { $0.group != sorted[end].group }) {
                end = cut + 1
            }
            let answers = try await store.merge(sorted[start ..< end].map(\.body))
            if try await database.takeSyncBodies(answers) { applied = true }
            start = end
        }
        return (applied, true)
    }
}
