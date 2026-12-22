// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

/// Where sync stands, for Settings to say.
public enum LibrarySyncState: Equatable, Sendable {
    case off
    case syncing
    case upToDate(Date)
    /// The round went through, but `files` of the store's files couldn't be read (damaged):
    /// what they hold is missing here until a device that has it sends it again.
    case partlyRead(Date, files: Int)
    /// Not signed in to iCloud.
    case noAccount
    /// Signed in, but iCloud can't be used now: restricted on this device, or not answering.
    case unavailable
    /// Switched off here because the iCloud account changed: one person's library is never
    /// merged into another account without being asked.
    case accountChanged
    /// Switched off here because the iCloud copy was deleted, from this device or another.
    case cloudDataDeleted
    /// A newer Deep Cut changed how the library is kept in iCloud; this one has to be updated.
    case needsUpdate
    /// The reader's own server turned the sign-in down.
    case signInRefused
    /// The reader's own server signs in only with Basic, which is answered over https alone.
    case httpsNeeded
    /// The server's copy is encrypted with another passphrase than this device has.
    case wrongPassphrase
    /// Switched off here because the copy on the reader's own server was deleted.
    case serverDataDeleted
    case failed
}

/// What carries the library's records to wherever the copy is kept, and back: iCloud in the
/// DeepCut app, a folder or any other ``SyncStore`` through ``StoreSyncTransport`` (the one a
/// host starts with). What to send and what a fetched record means are the database's to say;
/// a transport only moves records and reports how it went through its `report` callback.
public protocol SyncTransport: Sendable {
    func start() async
    func stop() async
    /// Hands what's waiting to the transport; `now` asks for it to go at once.
    func sendLocalChanges(now: Bool) async
    func fetchNow() async
    /// Removes the copy this transport keeps. Every device keeps its own library.
    func deleteRemoteCopy() async throws
}

/// What a transport tells `LibrarySync`.
public enum SyncReport: Sendable {
    case state(LibrarySyncState)
    /// Changes from another device are in the library.
    case applied
    /// Sync has to stop: the account changed, or the remote copy is gone.
    case disabled(LibrarySyncState)
}

/// Makes the transport once sync is turned on, and not before.
public typealias SyncTransportMaker = @MainActor (PodcastRepository, @escaping @Sendable (SyncReport) async -> Void) -> any SyncTransport

/// Sync as a host sees it: the switch, the status, and when to send. Off until the reader
/// turns it on, and no transport is made until then, so a build without the iCloud
/// entitlement (the simulator's, the tests') never reaches for a container it can't open.
///
/// To turn sync on with a store of your own, folder or WebDAV: set `makeTransport` once at
/// launch to a closure that returns a ``StoreSyncTransport`` over the store and passes the
/// closure's `report` on to it, call ``attach(repository:)`` with the open library, then
/// `await setOn(true)`. It then sends changes shortly after they are made and fetches on a
/// timer. `state` says how it stands; the on/off choice is kept in `defaults`. A host that
/// wants a single round, as the command-line tool does, can skip this and call
/// ``StoreSyncTransport/syncOnce()`` itself.
@MainActor
@Observable
public final class LibrarySync {
    public static let shared = LibrarySync()
    /// Per device: whether this device syncs is not itself synced.
    public static let isOnDefaultsKey = "sync.isOn"

    public private(set) var isOn: Bool
    public private(set) var state: LibrarySyncState = .off

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var repository: PodcastRepository?
    @ObservationIgnored private var engine: (any SyncTransport)?
    /// Set once at launch, before `attach`: which transport this app syncs through.
    @ObservationIgnored public var makeTransport: SyncTransportMaker?
    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var pendingKick: Task<Void, Never>?
    @ObservationIgnored private let settings: SyncedSettings
    @ObservationIgnored private var defaultsObserver: (any NSObjectProtocol)?

    public init(defaults: UserDefaults = EngineHost.defaults) {
        self.defaults = defaults
        settings = SyncedSettings(defaults: defaults)
        isOn = defaults.bool(forKey: Self.isOnDefaultsKey)
    }

    /// The library is open: sync picks up where it left off, if it's on.
    public func attach(repository: PodcastRepository) {
        self.repository = repository
        if observers.isEmpty {
            // Changes worth sending soon rather than at the next minute's check. Playback
            // positions are not among them: a session being recorded is the pause or the end.
            observers = [
                NotificationCenter.default.addObserver(for: EpisodeLibraryDidChange.self) { [weak self] _ in self?.kick() },
                NotificationCenter.default.addObserver(for: ShowUnfollowed.self) { [weak self] _ in self?.kick() },
                NotificationCenter.default.addObserver(for: EpisodeMarkedPlayed.self) { [weak self] _ in self?.kick() },
                NotificationCenter.default.addObserver(for: EpisodeListenStateReset.self) { [weak self] _ in self?.kick() },
                NotificationCenter.default.addObserver(for: EpisodeBookmarksDidChange.self) { [weak self] _ in self?.kick() },
                NotificationCenter.default.addObserver(for: ListeningSessionRecorded.self) { [weak self] _ in self?.kick() }
            ]
        }
        // the settings are fields whether sync is on or off.
        let database = repository.database
        Task { await settings.attach(to: database) }
        observeSettings(database)
        if isOn {
            Task { await start() }
        }
    }

    private func observeSettings(_ database: PodcastDatabase) {
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if await self.settings.mirrorChanges(into: database) {
                    self.kick()
                }
            }
        }
    }

    public func setOn(_ isOn: Bool) async {
        guard isOn != self.isOn else { return }
        self.isOn = isOn
        if isOn {
            await start()
            // Saved only once the engine is up. A build without the iCloud entitlement dies
            // reaching for its container, and a switch saved before that died again at every
            // launch. The start may also have ended in sync being switched off again.
            guard self.isOn else { return }
            defaults.set(true, forKey: Self.isOnDefaultsKey)
            await repository?.logActivity(.syncTurnedOn)
        } else {
            defaults.set(false, forKey: Self.isOnDefaultsKey)
            await repository?.logActivity(.syncTurnedOff)
            // What this device knows of the copy (its cursor and change tags) is kept, so
            // turning sync back on picks up where it left off. `resetSync` is the way out of
            // anything stale.
            await stop(leaving: .off)
        }
    }

    /// Forgets what this device knows of the copy (its cursor and change tags) and sends every
    /// field again: the way out of anything stale. Nothing in the library or the copy is
    /// deleted, and nothing removed comes back (a removal is a field like any other).
    public func resetSync() async {
        let wasOn = isOn
        if wasOn { await stop(leaving: .syncing) }
        try? await repository?.database.resetSyncBookkeeping()
        if wasOn { await start() }
    }

    /// Something changed in the library: hand it to the engine, an instant later so a burst of
    /// changes goes as one.
    func kick() {
        guard engine != nil, pendingKick == nil else { return }
        pendingKick = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.pendingKick = nil
            await self.engine?.sendLocalChanges(now: false)
        }
    }

    /// Leaving the screen: send what's waiting while the app still can.
    public func flush() async {
        await engine?.sendLocalChanges(now: true)
    }

    /// Back on screen: a push may have been missed while the app was away.
    public func appBecameActive() {
        guard let engine else { return }
        Task { await engine.fetchNow() }
    }

    /// Removes the library's copy from iCloud and turns sync off, here and (as each hears of it)
    /// on the reader's other devices. Every device keeps its own library.
    public func deleteCloudData(leaving reason: LibrarySyncState = .cloudDataDeleted) async throws {
        guard let repository else { return }
        guard let engine = self.engine ?? makeTransport?(repository, { _ in }) else { return }
        try await engine.deleteRemoteCopy()
        await disable(reason)
    }

    /// A round now, waited for: the reader's Sync Now, and the background check of a
    /// transport nothing pushes to.
    public func syncNow() async {
        await engine?.fetchNow()
    }

    private func start() async {
        guard let repository, engine == nil, let makeTransport else { return }
        state = .syncing
        let database = repository.database
        // The settings are fields whether sync is on or not: a preference fetched
        // just before the app last closed takes effect.
        await settings.applyMirrored(from: database)
        observeSettings(database)
        let engine = makeTransport(repository) { [weak self] event in
            await self?.handle(event)
        }
        self.engine = engine
        await engine.start()
    }

    private func stop(leaving state: LibrarySyncState) async {
        pendingKick?.cancel()
        pendingKick = nil
        await engine?.stop()
        engine = nil
        self.state = state
    }

    private func handle(_ event: SyncReport) async {
        switch event {
        case .state(let state):
            // A stopped engine's last words don't overwrite why it was stopped.
            if isOn { self.state = state }
            switch state {
            case .noAccount: await repository?.logActivity(.syncStopped(.noAccount))
            case .unavailable: await repository?.logActivity(.syncStopped(.unavailable))
            case .needsUpdate: await repository?.logActivity(.syncStopped(.needsUpdate))
            default: break
            }
        case .applied:
            guard isOn, let repository else { return }
            await settings.applyMirrored(from: repository.database)
            await repository.logActivity(.syncApplied)
            NotificationCenter.default.post(EpisodeLibraryDidChange())
            NotificationCenter.default.post(LibrarySyncDidApply())
        case .disabled(let reason):
            await disable(reason)
        }
    }

    /// Sync is over until the reader turns it on again, and for a reason (another account, the
    /// iCloud copy deleted) that means what this device knew of the server no longer holds: it's
    /// forgotten, and the next start merges afresh.
    private func disable(_ reason: LibrarySyncState) async {
        isOn = false
        defaults.set(false, forKey: Self.isOnDefaultsKey)
        await stop(leaving: reason)
        try? await repository?.database.resetSyncBookkeeping()
        switch reason {
        case .accountChanged: await repository?.logActivity(.syncStopped(.accountChanged))
        case .cloudDataDeleted: await repository?.logActivity(.syncStopped(.cloudDataDeleted))
        case .serverDataDeleted: await repository?.logActivity(.syncStopped(.serverDataDeleted))
        default: break
        }
    }
}
