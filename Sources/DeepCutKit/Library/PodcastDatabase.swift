// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum PodcastDatabaseError: LocalizedError, Sendable {
    case databasePath
    case openFailure(String)
    case sqlite(message: String)

    public var errorDescription: String? {
        switch self {
        case .databasePath:
            return "Unable to locate application support directory for the database."
        case let .openFailure(message):
            return "Failed to open database: \(message)"
        case let .sqlite(message):
            return "Database error: \(message)"
        }
    }
}

    /// The library: one SQLite file holding shows, episodes, lists, listening, Up Next and the
    /// sync fields, behind an actor. Open it with ``init(at:)``, naming the file; the schema is created
    /// or brought up to date as it opens.
    ///
    /// Every method is actor-isolated, so call it with `await` from anywhere; the SQLite handle
    /// is never exposed. Most hosts don't call the database directly but go through
    /// ``PodcastRepository``, which adds fetching and orchestration, and read episodes with an
    /// ``EpisodeQuerySpec``. A write to a synced fact (finished, save, list, Up Next) goes
    /// through the database's own operations, which stamp it for sync. The database does no
    /// network or interface work.
    public actor PodcastDatabase {
    nonisolated(unsafe) let db: OpaquePointer
    /// How deep in sync's projections this actor is (`withSyncProjecting`): the write guard's
    /// flag is set while above 0.
    var syncProjectionDepth = 0
    /// How deep in a list write site (`withSyncListWrites`): the outermost turns the tables'
    /// changes into operations.
    var syncListWriteDepth = 0
    /// The members a write site moved by hand (a drag), as sync elements: they take the new
    /// order keys, and the members round them keep theirs, as the model's move writes the
    /// moved member's key alone. Set inside `withSyncListWrites`, cleared as it ends.
    var syncListMovedElements: Set<String> = []
    /// Whether this library's lists have their fields (`seedSyncListFieldsIfNeeded`).
    var syncListsSeeded = false
    /// Whether Up Next's fields were seeded from its table, read once.
    var syncUpNextSeeded = false
    /// Whether the synced preferences have their fields (`seedSyncPrefsIfNeeded`).
    var syncPrefsSeeded = false
    /// How deep in a batch of episode writes (`withSyncEpisodeBatch`), and whether Up Next
    /// is owed a projection at its end: one mark among thousands doesn't re-read all of Up Next.
    var syncBatchDepth = 0
    var syncUpNextOwed = false
    /// The feeds whose follow this device couldn't follow (the feed wouldn't fetch): an
    /// episode of one with no row here is drawn from its snapshot meanwhile (`canMakeRow`).
    var syncFeedsUnfetchable: Set<String> = []
    /// A statement set to fail, for a test (`failNextStatementForTesting`); nil otherwise.
    var injectedFailure: InjectedFailure?
    /// Where this library's streamed audio is saved. Files there are named by row id, which is
    /// each library file's own, so a library keeps its cache beside its file unless its host
    /// names another folder; the in-memory ones use the process's cache folder.
    public nonisolated let streamCacheDirectory: URL?

    /// Not available: a library is a file the host names, with ``init(at:)``. Without one, a
    /// host could open, or create, another app's library by mistake.
    @available(*, unavailable, message: "Name the library's file: PodcastDatabase(at:)")
    public init() throws {
        fatalError("PodcastDatabase() is unavailable; use PodcastDatabase(at:)")
    }

    /// A library in the file at `url`, made (with its folder) if it isn't there. Streamed audio
    /// is cached in `streamCacheDirectory`, by default beside the file in `<url>.streamcache`:
    /// its files are named by row id, which is each library file's own, so two libraries never
    /// share a cache folder. Throws ``PodcastDatabaseError`` if the file can't be opened.
    public init(at url: URL, streamCacheDirectory: URL? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle,
                              SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK,
              let opened = handle else {
            let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
            sqlite3_close(handle)
            throw PodcastDatabaseError.openFailure(message)
        }
        db = opened
        self.streamCacheDirectory = streamCacheDirectory ?? url.appendingPathExtension("streamcache")
        try Self.configureDatabase(on: db)
    }

#if DEBUG
    /// In-memory database for Xcode Previews. Full schema, no migration, no disk I/O.
    public init(preview _: Void) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(":memory:", &handle,
                              SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK,
              let opened = handle else {
            throw PodcastDatabaseError.openFailure("Preview in-memory open failed")
        }
        db = opened
        #if canImport(AVFoundation)
        streamCacheDirectory = EpisodeStreamCache.directoryURL()
        #else
        streamCacheDirectory = FileManager.default.temporaryDirectory
        #endif
        try Self.configureDatabase(on: db, progress: { _, _ in })
    }
#endif

    deinit {
        sqlite3_close(db)
    }

    func execute(_ sql: String) throws {
        try Self.execute(sql: sql, on: db)
    }

    /// Runs `body` in a transaction, or as part of the one already open, so a write that keeps
    /// itself all-or-nothing can also be one step of a bigger one, like an import. A failure
    /// anywhere rolls back the outermost transaction.
    func inTransaction<T>(_ body: () throws -> T) throws -> T {
        guard sqlite3_get_autocommit(db) != 0 else {
            return try body()
        }
        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Runs `body` here, on the database's own executor, as one transaction: for a caller whose
    /// writes have to land together or not at all, with nobody else's in between.
    func transaction<T: Sendable>(_ body: @Sendable (isolated PodcastDatabase) throws -> T) throws -> T {
        try inTransaction { try body(self) }
    }

    nonisolated static func execute(
        sql: String,
        on db: OpaquePointer,
        ignoringDuplicateColumn: Bool = false
    ) throws {
        var errorMessage: UnsafeMutablePointer<Int8>?
        if sqlite3_exec(db, sql, nil, nil, &errorMessage) != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? "Unknown SQLite error"
            sqlite3_free(errorMessage)

            if ignoringDuplicateColumn, message.lowercased().contains("duplicate column name") {
                return
            }

            throw PodcastDatabaseError.sqlite(message: message)
        }
    }

    func prepare(sql: String, into statement: inout OpaquePointer?) throws {
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) != SQLITE_OK {
            throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Steps a read: true for a row, false at its end. Anything else (busy, I/O, interrupted)
    /// throws: ending the loop quietly returned fewer rows, or a count of 0.
    func nextRow(_ statement: OpaquePointer?) throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    func stepDone(_ statement: OpaquePointer?) throws {
        if sqlite3_step(statement) != SQLITE_DONE {
            throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    func bind(text: String?, to statement: OpaquePointer?, at index: Int32) {
        guard let text else {
            sqlite3_bind_null(statement, index)
            return
        }
        sqlite3_bind_text(statement, index, text, -1, SQLITE_TRANSIENT)
    }

    func bind(optionalInt value: Int?, to statement: OpaquePointer?, at index: Int32) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        sqlite3_bind_int64(statement, index, Int64(value))
    }

    func string(from statement: OpaquePointer?, column: Int32) -> String {
        guard let cString = sqlite3_column_text(statement, column) else {
            return ""
        }
        return String(cString: cString)
    }

    func optionalString(from statement: OpaquePointer?, column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else {
            return nil
        }
        return string(from: statement, column: column)
    }

    func optionalDouble(from statement: OpaquePointer?, column: Int32) -> Double? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_double(statement, column)
    }

    func date(from statement: OpaquePointer?, column: Int32) -> Date {
        Date(timeIntervalSince1970: sqlite3_column_double(statement, column))
    }

    func optionalDate(from statement: OpaquePointer?, column: Int32) -> Date? {
        guard let value = optionalDouble(from: statement, column: column) else {
            return nil
        }
        return Date(timeIntervalSince1970: value)
    }
}

/// A statement made to fail partway, for a test: SQLite's progress handler runs every
/// virtual-machine step while one is installed, and this one answers "stop" once, after
/// `afterOps` steps, which fails the running statement with `SQLITE_INTERRUPT`.
final class InjectedFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int

    init(afterOps: Int) { remaining = afterOps }

    func shouldAbort() -> Bool {
        lock.withLock {
            guard remaining >= 0 else { return false }
            if remaining == 0 { remaining = -1; return true }
            remaining -= 1
            return false
        }
    }
}

extension PodcastDatabase {
    /// The next statement (read or write) fails after `afterOps` steps of its own, once.
    /// Inert until a test calls it; `clearInjectedFailureForTesting` takes the handler off.
    func failNextStatementForTesting(afterOps: Int = 0) {
        let failure = InjectedFailure(afterOps: afterOps)
        injectedFailure = failure
        sqlite3_progress_handler(db, 1, { context in
            Unmanaged<InjectedFailure>.fromOpaque(context!).takeUnretainedValue().shouldAbort() ? 1 : 0
        }, Unmanaged.passUnretained(failure).toOpaque())
    }

    func clearInjectedFailureForTesting() {
        sqlite3_progress_handler(db, 0, nil, nil)
        injectedFailure = nil
    }
}
