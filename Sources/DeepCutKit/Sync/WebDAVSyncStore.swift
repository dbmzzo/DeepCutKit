// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(CommonCrypto)
import CommonCrypto
#else
import _CryptoExtras
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif
#if canImport(os)
import os
#endif

/// A folder on a WebDAV server and the sign-in for it.
public struct WebDAVAccount: Sendable, Equatable {
    public var folder: URL
    public var user: String
    public var password: String

    /// A user name and password written into the address are taken out of it, and are the
    /// sign-in where none is given: left in, the system's networking answered a server's
    /// request for Basic with them over plain http, whatever this store allows.
    public init(folder: URL, user: String, password: String) {
        let found = Self.signIn(in: folder)
        self.folder = found.folder
        self.user = user.isEmpty ? found.user ?? "" : user
        self.password = user.isEmpty && password.isEmpty ? found.password ?? "" : password
    }

    /// The address without a user name or password, and those it held.
    public static func signIn(in address: URL) -> (folder: URL, user: String?, password: String?) {
        guard var parts = URLComponents(url: address, resolvingAgainstBaseURL: false),
              parts.user != nil || parts.password != nil
        else { return (address, nil, nil) }
        let user = parts.user
        let password = parts.password
        parts.user = nil
        parts.password = nil
        return (parts.url ?? address, user, password)
    }
}

/// What connecting to a server's copy gives: which copy it is, and the key it is encrypted
/// with (nil: it is kept as plain JSON).
public struct WebDAVConnection: Sendable, Equatable {
    public let storeID: String
    public let key: Data?

    public init(storeID: String, key: Data?) {
        self.storeID = storeID
        self.key = key
    }
}

public enum WebDAVSyncError: Error, LocalizedError, ReaderFacingError, Equatable {
    /// Plain http to anywhere but the reader's own network.
    case addressNotSecure
    case folderNotFound
    /// The server's copy is encrypted and no passphrase was given.
    case passphraseNeeded
    /// The server's copy is plain and encryption was asked for.
    case copyNotEncrypted
    /// The server names no ETags, so one copy of a file can't be told from the next.
    case noVersions
    case unexpectedAnswer(Int)
    /// Another device kept changing the same file through every try.
    case busy
    /// A file of the copy isn't what this app writes.
    case unreadable
    /// The folder answers but the copy's own file isn't in it: deleted, or a share not yet
    /// mounted. A round that failed, never a reason to turn sync off.
    case copyMissing
    /// Connecting, the folder holds a copy's files of records and not its meta file, and no
    /// sign of a deletion: nothing is deleted or started in its place.
    case metaFileMissing

    public var errorDescription: String? {
        switch self {
        case .addressNotSecure:
            String(localized: "Use an https address. http works only for a server on your own network.", bundle: .module)
        case .folderNotFound:
            String(localized: "Couldn’t find that folder on the server.", bundle: .module)
        case .passphraseNeeded:
            String(localized: "The server’s copy is encrypted. Enter its passphrase.", bundle: .module)
        case .copyNotEncrypted:
            String(localized: "The server’s copy isn’t encrypted. Turn off Encrypt to sync with it.", bundle: .module)
        case .noVersions:
            String(localized: "This server doesn’t say when a file has changed, so it can’t be synced with.", bundle: .module)
        case .unexpectedAnswer(let status):
            String(localized: "The server answered \(status).", bundle: .module)
        case .busy:
            String(localized: "The server’s copy kept changing. Try again.", bundle: .module)
        case .unreadable:
            String(localized: "Couldn’t read the server’s copy.", bundle: .module)
        case .copyMissing:
            String(localized: "The server’s copy isn’t there. If it was deleted, connect again to start a new one.", bundle: .module)
        case .metaFileMissing:
            String(localized: "The folder holds a copy’s files but not its deepcut.json, so it wasn’t used. If the copy was deleted, delete what is left of it in the folder and connect again.", bundle: .module)
        }
    }
}

/// A `SyncStore` that is a folder on a WebDAV server: a Nextcloud, a NAS, anything that
/// speaks WebDAV and names ETags.
///
/// The folder holds `deepcut.json`, which says which copy this is, its format and how it is
/// encrypted, and up to 256 files of records (`r4-00` … `r4-ff`), each record in the file its
/// key's digest picks. A record is its body (`SyncBody`), the join of every body sent
/// to it. A check is one PROPFIND of the folder and a GET of each file whose ETag has changed,
/// six at a time; a save reads the file (or has it), joins each body into its record and
/// writes it back under `If-Match` (`If-None-Match: *` for a new one), so a file another
/// device changed meanwhile is read again and joined again rather than written over.
///
/// With a key, each file is sealed (AES-GCM, the file's name bound in) before it leaves the
/// device, and the server sees only sizes and times. Without one the files are plain JSON:
/// whoever can read the folder can read what was listened to.
///
/// Every file read is handed over whole (`SyncStoreFetch.wholeGroups`; a listed file that can't
/// be found is a failed read, not an empty one), so a record a device
/// sent that a file no longer holds goes up again from that device: a copy served again from a
/// backup, or a damaged file (one that won't open or read, written afresh by the next save),
/// heals from the libraries, with no refusal rule. Files carry no number: the join makes one
/// needless.
public actor WebDAVSyncStore: SyncStore {
    static let metaName = "deepcut.json"
    /// Fixed storage names, not a version of anything the reader sees: the meta file's format
    /// number (a build that finds a higher one is told it needs an update) and the prefix of
    /// the files of records. Changing either means a new copy on every server.
    static let format = 3
    private static let log = Logger(subsystem: EngineHost.identifier, category: "Sync")
    static let keyRounds = 600_000
    static let filePrefix = "r4-"

    let client: WebDAVClient
    private let storeID: String
    private let key: SymmetricKey?
    private var buckets: [String: Bucket] = [:]
    /// The files of records the folder had when last listed: one not among them is written
    /// as new without being asked for first.
    private var listed: Set<String>?
    /// The meta file's ETag as last checked against `storeID`.
    private var checkedMetaETag: String?
    /// Files of records read by a fetch that then failed (another file's read did), each
    /// under the ETag the listing named it by: the next fetch takes one from here if the
    /// listing still names it so, rather than reading it again.
    private var readAhead: [String: (listed: String, read: ReadFile)] = [:]

    /// How many of the copy's files are asked for at once, in a fetch and in a save. Six is
    /// what browsers open to one host and URLSession's own limit for one (set to match in
    /// `WebDAVClient`).
    static let concurrentRequests = 6

    /// The wait before a write turned down (412, 423) or a locked read is tried again, longer
    /// each time: Apache takes no condition on a file written within the last second. Shorter
    /// in tests that turn writes down by the hundred.
    nonisolated(unsafe) static var retryPause: Duration = .milliseconds(400)

    /// A file as read: its records (none for a damaged file), its ETag, and whether it was
    /// damaged (it won't open or read), to be written afresh.
    typealias ReadFile = (bodies: [SyncRecordKey: SyncBody], etag: String?, damaged: Bool)

    public init(account: WebDAVAccount, connection: WebDAVConnection) {
        self.init(account: account, connection: connection, protocolClasses: nil)
    }

    init(account: WebDAVAccount, connection: WebDAVConnection, protocolClasses: [AnyClass]?) {
        client = WebDAVClient(account: account, protocolClasses: protocolClasses)
        storeID = connection.storeID
        key = connection.key.map { SymmetricKey(data: $0) }
    }

    // MARK: - The files

    struct Meta: Codable {
        struct Encryption: Codable {
            var kdf = "pbkdf2-sha256"
            var rounds: Int
            var salt: Data
            /// A known word sealed with the key, to tell a wrong passphrase at once.
            var check: Data
        }

        var format: Int
        var id: String
        var encryption: Encryption?
        /// Written first when a copy is deleted, so a deletion that stops partway is told from
        /// a meta file that is missing for now: the files left beside it are cleared before a
        /// new copy is started, and nothing else ever clears them.
        var deleting: Bool?
    }

    /// What this device knows of one file of records.
    private struct Bucket {
        /// The file as last read or written (empty for a damaged one, to be written over), and
        /// the server's ETag for that copy; nil: not held.
        var bodies: [SyncRecordKey: SyncBody]?
        var etag: String?
        /// The copy held is a damaged file's, held empty: written afresh even with nothing new.
        var damaged = false
    }

    private struct Cursor: Codable {
        var id: String
        var etags: [String: String]
    }

    private static let checkWord = Data("deepcut".utf8)

    private var fileExtension: String { key == nil ? "json" : "bin" }

    private func fileName(_ bucket: String) -> String { "\(Self.filePrefix)\(bucket).\(fileExtension)" }

    static func bucket(of record: SyncRecordKey) -> String {
        SHA256.hash(data: Data(record.storageKey.utf8)).prefix(1).map { String(format: "%02x", $0) }.joined()
    }

    public nonisolated func group(of record: SyncRecordKey) -> String {
        Self.bucket(of: record)
    }

    /// One of the files of records (`r4-xx.ext`).
    private static func isBucketFile(_ name: String, extension ext: String) -> Bool {
        guard name.hasPrefix(filePrefix) else { return false }
        let stem = name.dropFirst(filePrefix.count)
        let parts = stem.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 2 && parts[1] == ext && parts[0].count == 2
            && parts[0].allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    private static func isAnyBucketFile(_ name: String) -> Bool {
        isBucketFile(name, extension: "json") || isBucketFile(name, extension: "bin")
    }

    /// A file of records as written.
    func encode(_ bodies: [SyncRecordKey: SyncBody], bucket: String) throws -> Data {
        let top: [String: SyncValue] = ["records": .array(bodies.keys.sorted().compactMap { bodies[$0]?.value })]
        let plain = Data(SyncValue.object(top).canonical.utf8)
        guard let key else { return plain }
        return try Self.seal(plain, with: key, bound: fileName(bucket))
    }

    func decode(_ data: Data, bucket: String) throws -> [SyncRecordKey: SyncBody] {
        let plain = if let key { try Self.open(data, with: key, bound: fileName(bucket)) } else { data }
        guard case .object(let top)? = try? SyncValue.parse(plain), case .array(let records)? = top["records"] else {
            throw WebDAVSyncError.unreadable
        }
        var bodies: [SyncRecordKey: SyncBody] = [:]
        for record in records {
            let body: SyncBody
            do {
                body = try SyncBody.decode(Data(record.canonical.utf8)).refusingFarFuture(nowMs: SyncStamp.systemNowMs())
            } catch SyncBody.DecodingError.newerFormat {
                throw SyncStoreError.needsUpdate
            } catch {
                throw WebDAVSyncError.unreadable
            }
            bodies[body.record] = bodies[body.record].map { $0.joined(with: body) } ?? body
        }
        return bodies
    }

    /// Runs `work` for each file, `concurrentRequests` at a time. What finished is handed
    /// back whether or not another failed: after a failure nothing more is started, what is
    /// under way is let finish, and the first failure comes back with it. Cancelled (the app
    /// put away), what wasn't started is a failure too. The work's own changes to the actor's
    /// state are made on the actor, between its requests, one file's at a time.
    static func eachFile<T: Sendable>(
        _ files: [String], _ work: @escaping @Sendable (String) async throws -> T
    ) async -> (done: [String: T], failure: (any Error)?) {
        var done: [String: T] = [:]
        var failure: (any Error)?
        var waiting = files[...]
        await withTaskGroup(of: (String, Result<T, any Error>).self) { group in
            func start(_ file: String) {
                group.addTask {
                    do { return (file, .success(try await work(file))) } catch { return (file, .failure(error)) }
                }
            }
            for _ in 0 ..< Self.concurrentRequests {
                guard let file = waiting.popFirst() else { break }
                start(file)
            }
            while let (file, result) = await group.next() {
                switch result {
                case .success(let value): done[file] = value
                case .failure(let error): if failure == nil { failure = error }
                }
                if failure == nil, !Task.isCancelled, let next = waiting.popFirst() { start(next) }
            }
        }
        if failure == nil, !waiting.isEmpty { failure = CancellationError() }
        return (done, failure)
    }

    static func readMeta(_ data: Data) throws -> Meta {
        guard let meta = try? JSONDecoder().decode(Meta.self, from: data) else { throw WebDAVSyncError.unreadable }
        return meta
    }

    static func seal(_ data: Data, with key: SymmetricKey, bound name: String) throws -> Data {
        guard let sealed = try AES.GCM.seal(data, using: key, authenticating: Data(name.utf8)).combined else {
            throw CocoaError(.coderInvalidValue)
        }
        return sealed
    }

    static func open(_ data: Data, with key: SymmetricKey, bound name: String) throws -> Data {
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: Data(name.utf8))
        } catch {
            throw SyncStoreError.wrongKey
        }
    }

    /// The key-stretching counts a copy's meta file may name.
    static let roundsTaken = 1 ... 10_000_000

    static func deriveKey(passphrase: String, salt: Data, rounds: Int) -> Data {
        let password = Array(passphrase.precomposedStringWithCanonicalMapping.utf8)
        #if canImport(CommonCrypto)
        var derived = [UInt8](repeating: 0, count: 32)
        let saltBytes = [UInt8](salt)
        password.withUnsafeBufferPointer { passwordBuffer in
            passwordBuffer.withMemoryRebound(to: CChar.self) { chars in
                _ = CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2), chars.baseAddress, chars.count,
                    saltBytes, saltBytes.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds),
                    &derived, derived.count
                )
            }
        }
        return Data(derived)
        #else
        // The same PBKDF2-HMAC-SHA256, from swift-crypto. Its rounds are checked by `roundsTaken`.
        let key = try? KDF.Insecure.PBKDF2.deriveKey(
            from: password, salt: [UInt8](salt), using: .sha256, outputByteCount: 32, unsafeUncheckedRounds: rounds
        )
        return key?.withUnsafeBytes { Data($0) } ?? Data(count: 32)
        #endif
    }

    // MARK: - Connecting

    /// Whether an address may be synced with: https anywhere, http only on the reader's own
    /// network, where a NAS often has no certificate a phone will take.
    public static func isAllowed(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": url.host() != nil
        case "http": isOnLocalNetwork(url)
        default: false
        }
    }

    static func isOnLocalNetwork(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased(), !host.isEmpty else { return false }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa") {
            return true
        }
        let parts = host.split(separator: ".").compactMap { UInt8($0) }
        if parts.count == 4, host.split(separator: ".").count == 4 {
            return parts[0] == 10 || parts[0] == 127
                || (parts[0] == 172 && (16 ... 31).contains(parts[1]))
                || (parts[0] == 192 && parts[1] == 168)
                || (parts[0] == 169 && parts[1] == 254)
        }
        if host.contains(":") {
            return host == "::1" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd")
        }
        return false
    }

    /// Finds the server's copy, or starts one where the folder has none: `passphrase` nil
    /// starts it plain. An existing copy decides for itself: an encrypted one needs its
    /// passphrase, a plain one refuses one.
    ///
    /// A copy is started only in a folder that holds none of a copy's files. One that holds
    /// files of records and no meta file is a copy whose meta file is missing for now (a share
    /// half-mounted, a sync client mid-write): `metaFileMissing`, and nothing is deleted. With
    /// `startsCopy` false a folder with no copy is that too: for a host that remembers having
    /// synced with a copy at this address.
    public static func connect(to account: WebDAVAccount, passphrase: String?, startsCopy: Bool = true) async throws -> WebDAVConnection {
        try await connect(to: account, passphrase: passphrase, rounds: keyRounds, protocolClasses: nil, startsCopy: startsCopy)
    }

    static func connect(
        to account: WebDAVAccount, passphrase: String?, rounds: Int, protocolClasses: [AnyClass]?, startsCopy: Bool = true
    ) async throws -> WebDAVConnection {
        guard isAllowed(account.folder) else { throw WebDAVSyncError.addressNotSecure }
        let client = WebDAVClient(account: account, protocolClasses: protocolClasses)
        let passphrase = passphrase.flatMap { $0.isEmpty ? nil : $0 }

        // The folder itself is made if its parent is there.
        let folder = try await client.send("PROPFIND", "", headers: ["Depth": "0"], body: WebDAVClient.etagQuery)
        if folder.status == 404 {
            let made = try await client.send("MKCOL", "")
            guard (200 ..< 300).contains(made.status) else { throw WebDAVSyncError.folderNotFound }
        } else {
            try WebDAVClient.check(folder.status)
        }
        try await probeConditionalWrites(with: client)

        for _ in 0 ..< 3 {
            let found = try await client.send("GET", metaName)
            var replacing = false
            if found.status == 200, try readMeta(found.data).deleting == true {
                // A deletion that stopped partway: what it left is not the next copy's.
                guard startsCopy else { throw WebDAVSyncError.copyMissing }
                try await removeFiles(with: client, includingMeta: false)
                replacing = true
            } else if found.status == 200 {
                let meta = try readMeta(found.data)
                guard meta.format <= format else { throw SyncStoreError.needsUpdate }
                guard let encryption = meta.encryption else {
                    guard passphrase == nil else { throw WebDAVSyncError.copyNotEncrypted }
                    return WebDAVConnection(storeID: meta.id, key: nil)
                }
                guard let passphrase else { throw WebDAVSyncError.passphraseNeeded }
                // Read from the server unsealed: a count out of reason would trap or never end.
                guard roundsTaken.contains(encryption.rounds) else { throw WebDAVSyncError.unreadable }
                let key = deriveKey(passphrase: passphrase, salt: encryption.salt, rounds: encryption.rounds)
                guard (try? open(encryption.check, with: SymmetricKey(data: key), bound: metaName)) == checkWord else {
                    throw SyncStoreError.wrongKey
                }
                return WebDAVConnection(storeID: meta.id, key: key)
            }
            if !replacing {
                guard found.status == 404 else {
                    try WebDAVClient.check(found.status)
                    throw WebDAVSyncError.unexpectedAnswer(found.status)
                }
                // Not found by asking for it: the folder's listing decides. Files of records
                // without a meta file are a copy whose meta file is missing for now, never
                // a reason to delete them or start another.
                let listing = try await client.send("PROPFIND", "", headers: ["Depth": "1"], body: WebDAVClient.etagQuery)
                try WebDAVClient.check(listing.status)
                let files = WebDAVListing.parse(listing.data).keys
                if files.contains(metaName) { continue }
                guard !files.contains(where: isAnyBucketFile) else {
                    throw WebDAVSyncError.metaFileMissing
                }
                guard startsCopy else { throw WebDAVSyncError.copyMissing }
            }
            var meta = Meta(format: format, id: UUID().uuidString, encryption: nil)
            var key: Data?
            if let passphrase {
                let salt = Data((0 ..< 16).map { _ in UInt8.random(in: .min ... .max) })
                let derived = deriveKey(passphrase: passphrase, salt: salt, rounds: rounds)
                meta.encryption = Meta.Encryption(
                    rounds: rounds, salt: salt,
                    check: try seal(checkWord, with: SymmetricKey(data: derived), bound: metaName)
                )
                key = derived
            }
            // Over a deletion's marker as it stands; anywhere else, only where there is none yet.
            let condition = replacing ? [:] : ["If-None-Match": "*"]
            let put = try await client.send("PUT", metaName, headers: condition, body: try JSONEncoder().encode(meta))
            if (200 ..< 300).contains(put.status) {
                return WebDAVConnection(storeID: meta.id, key: key)
            }
            // Another device started the copy in the same instant: read theirs.
            guard put.status == 412 else {
                try WebDAVClient.check(put.status)
                throw WebDAVSyncError.unexpectedAnswer(put.status)
            }
        }
        throw WebDAVSyncError.busy
    }

    /// Every save is a PUT the server must refuse if another device wrote the file since
    /// (`If-Match`), or if it is there already (`If-None-Match: *`). A server that writes
    /// anyway (Go's `x/net/webdav`, behind hacdias/webdav, rclone's `serve webdav` and Caddy's
    /// WebDAV) would let two devices' saves undo each other in
    /// silence: tried on a file of its own in the folder, taken away again, and refused.
    static func probeConditionalWrites(with client: WebDAVClient) async throws {
        let probe = "deepcut-probe-\(UUID().uuidString.lowercased()).tmp"
        let made = try await client.send("PUT", probe, headers: ["If-None-Match": "*"], body: Data("probe".utf8))
        try WebDAVClient.check(made.status)
        guard (200 ..< 300).contains(made.status) else { throw WebDAVSyncError.unexpectedAnswer(made.status) }
        var ignored = false
        do {
            let overExisting = try await client.send("PUT", probe, headers: ["If-None-Match": "*"], body: Data("again".utf8))
            let overStale = try await client.send(
                "PUT", probe, headers: ["If-Match": "\"deepcut-probe-no-such-version\""], body: Data("stale".utf8)
            )
            ignored = (200 ..< 300).contains(overExisting.status) || (200 ..< 300).contains(overStale.status)
        } catch {
            _ = try? await client.send("DELETE", probe)
            throw error
        }
        _ = try? await client.send("DELETE", probe)
        if ignored {
            log.error("The server wrote over a file under a condition it should have refused: not used for sync")
            throw SyncStoreError.conditionalWritesIgnored
        }
    }

    // MARK: - Fetching

    public func changes(since cursor: Data?) async throws -> SyncStoreFetch {
        let held = cursor.flatMap { try? JSONDecoder().decode(Cursor.self, from: $0) }
            .flatMap { $0.id == storeID ? $0 : nil }
        let seen = held?.etags ?? [:]
        let listing = try await list()
        // Every changed file not held as it stands is read first, several at once. One read
        // that fails fails the fetch before anything is handed over, and what was read is
        // kept for the next (`readAhead`).
        let changed = listing.filter { $0.value != seen[$0.key] }
        let toRead = changed.keys.filter { bucket in
            if readAhead[bucket]?.listed == listing[bucket] { return false }
            if let state = buckets[bucket], state.etag == listing[bucket], state.bodies != nil { return false }
            return true
        }
        let (read, failure) = await Self.eachFile(toRead.sorted()) { bucket in try await self.readListedBucket(bucket) }
        for (bucket, file) in read { readAhead[bucket] = (listing[bucket] ?? "", file) }
        if let failure { throw failure }

        var bodies: [SyncBody] = []
        var unreadable = 0
        for bucket in changed.keys.sorted() {
            var state = buckets[bucket] ?? Bucket()
            if !(state.etag == listing[bucket] && state.bodies != nil) {
                // This device's own last save needs no reading; anything else was read above.
                guard let ahead = readAhead.removeValue(forKey: bucket) else { continue }
                state.bodies = ahead.read.bodies
                state.etag = ahead.read.etag
                state.damaged = ahead.read.damaged
                if ahead.read.damaged { unreadable += 1 }
            }
            bodies += (state.bodies ?? [:]).keys.sorted().compactMap { state.bodies?[$0] }
            buckets[bucket] = state
        }
        let next = Cursor(id: storeID, etags: listing)
        return SyncStoreFetch(bodies: bodies, wholeGroups: Set(changed.keys).union(seen.keys.filter { listing[$0] == nil }),
                              cursor: try JSONEncoder().encode(next), unreadableFiles: unreadable)
    }

    /// The folder's files of records and their ETags, once the copy is seen to be the one
    /// this device connected to.
    ///
    /// Only another copy's id in the meta file says this one is gone for good. A folder or a
    /// meta file that isn't there is a round that failed, however long it lasts: a NAS volume
    /// not yet mounted, a share renamed and back, a proxy's page all look like it. A copy
    /// deleted from another device is told when a device connects again and starts a new one.
    private func list() async throws -> [String: String] {
        let answer = try await client.send("PROPFIND", "", headers: ["Depth": "1"], body: WebDAVClient.etagQuery)
        try WebDAVClient.check(answer.status)
        let files = WebDAVListing.parse(answer.data)
        guard let meta = files[Self.metaName] else { throw WebDAVSyncError.copyMissing }
        if meta.isEmpty { throw WebDAVSyncError.noVersions }
        if meta != checkedMetaETag {
            let found = try await client.send("GET", Self.metaName)
            if found.status == 404 { throw WebDAVSyncError.copyMissing }
            try WebDAVClient.check(found.status)
            let read = try Self.readMeta(found.data)
            guard read.format <= Self.format else { throw SyncStoreError.needsUpdate }
            // Deleted and started again from another device: not the copy this one knows.
            guard read.id == storeID else { throw SyncStoreError.copyDeleted }
            // The key is tried here, on the copy's check word, and nowhere else: past this a
            // file that won't open is a damaged file, not a wrong passphrase.
            if let key {
                guard let check = read.encryption?.check,
                      (try? Self.open(check, with: key, bound: Self.metaName)) == Self.checkWord
                else { throw SyncStoreError.wrongKey }
            }
            checkedMetaETag = meta
        }
        var listing: [String: String] = [:]
        for (name, etag) in files where Self.isBucketFile(name, extension: fileExtension) {
            guard !etag.isEmpty else { throw WebDAVSyncError.noVersions }
            listing[String(name.dropFirst(Self.filePrefix.count).prefix(2))] = etag
        }
        listed = Set(listing.keys)
        return listing
    }

    /// A file the listing just named. Not found, it is a read that failed, not a file with
    /// nothing in it: files of records are never deleted but with the copy, and a server
    /// under strain (Nextcloud) now and then answers 404 for one that is there.
    private func readListedBucket(_ bucket: String) async throws -> ReadFile {
        guard let read = try await readBucket(bucket) else { throw WebDAVSyncError.unexpectedAnswer(404) }
        return read
    }

    private func readBucket(_ bucket: String) async throws -> ReadFile? {
        var answer = try await client.send("GET", fileName(bucket))
        // Locked while another device's write lands: asked again an instant later, as a
        // write turned down is.
        for attempt in 1 ..< 5 where answer.status == 423 {
            try await Task.sleep(for: Self.retryPause * attempt)
            answer = try await client.send("GET", fileName(bucket))
        }
        if answer.status == 404 { return nil }
        // A read is the file only on a 200: another answer that `check` lets by (a 412, a
        // 2xx with no body) is not a damaged file to write afresh.
        guard answer.status == 200 else {
            try WebDAVClient.check(answer.status)
            throw WebDAVSyncError.unexpectedAnswer(answer.status)
        }
        // The key was proven on the copy's check word, so a file that won't open or read (a
        // failed upload, a partial write, an edit by hand) is damaged: it hands nothing over,
        // so every device's records of it go up again, and the next save writes it afresh.
        do {
            return (try decode(answer.data, bucket: bucket), answer.etag, false)
        } catch SyncStoreError.needsUpdate {
            // A later build's record: not damaged, and not to be written over.
            throw SyncStoreError.needsUpdate
        } catch {
            Self.log.error("File \(bucket, privacy: .public) is damaged: written afresh by the next save")
            return ([:], answer.etag, true)
        }
    }

    // MARK: - Saving

    /// Joins each body into its record's file, each file written once, several files at once.
    /// A file that fails fails the merge once the files under way have landed; joining what
    /// they wrote again next time is harmless.
    public func merge(_ bodies: [SyncBody]) async throws -> [SyncBody] {
        // Never written to before the copy and the key are seen to be the ones connected to.
        if checkedMetaETag == nil { _ = try await list() }
        let byBucket = Dictionary(grouping: bodies.indices, by: { Self.bucket(of: bodies[$0].record) })
        let (done, failure) = await Self.eachFile(byBucket.keys.sorted()) { bucket in
            try await self.mergeFile(bucket, byBucket[bucket, default: []].map { bodies[$0] })
        }
        if let failure { throw failure }
        return bodies.map { body in done[Self.bucket(of: body.record)]?[body.record] ?? body }
    }

    /// Joins bodies of one file into it, and answers with their records as the file now has
    /// them. Read (or as held), joined, and written back only over the copy that was read;
    /// where another device got there first, read again and joined again. A join that leaves
    /// the file as it was writes nothing.
    private func mergeFile(_ bucket: String, _ incoming: [SyncBody]) async throws -> [SyncRecordKey: SyncBody] {
        var state = buckets[bucket] ?? Bucket()
        defer { buckets[bucket] = state }
        for attempt in 0 ..< 5 {
            // Turned down: another device's write, or a server that takes no condition on
            // a file it wrote within the last second. An instant longer each time covers both.
            if attempt > 0 { try await Task.sleep(for: Self.retryPause * attempt) }
            if state.bodies == nil, attempt == 0, listed?.contains(bucket) == false {
                // Not there when the folder was last listed: written as new, which the
                // server turns down if another device has made it since.
                state.bodies = [:]
                state.etag = nil
            } else if state.bodies == nil || state.etag == nil {
                if let read = try await readBucket(bucket) {
                    guard read.etag != nil else { throw WebDAVSyncError.noVersions }
                    state.bodies = read.bodies
                    state.etag = read.etag
                    state.damaged = read.damaged
                } else {
                    // Not found (or answered so): written as new under `If-None-Match`, which
                    // a server holding the file after all turns down, and it is then read.
                    state.bodies = [:]
                    state.etag = nil
                    state.damaged = false
                }
            }
            let before = state.bodies ?? [:]
            var after = before
            for body in incoming.map({ $0.refusingFarFuture(nowMs: SyncStamp.systemNowMs()) }) {
                after[body.record] = after[body.record].map { $0.joined(with: body) } ?? body
            }
            // A damaged file is held empty: written afresh even with nothing new.
            guard after != before || (state.damaged && state.etag != nil) else { return after }

            let condition = state.etag.map { ["If-Match": $0] } ?? ["If-None-Match": "*"]
            let put = try await client.send(
                "PUT", fileName(bucket), headers: condition, body: try encode(after, bucket: bucket)
            )
            // 423: the file is locked while another write to it lands (Nextcloud): read again
            // and tried again, as for 412.
            if put.status == 412 || put.status == 423 {
                state.bodies = nil
                state.etag = nil
                continue
            }
            guard (200 ..< 300).contains(put.status) else {
                // Made or not, the file is no longer surely the copy held: read again next time.
                state.bodies = nil
                state.etag = nil
                try WebDAVClient.check(put.status)
                throw WebDAVSyncError.unexpectedAnswer(put.status)
            }
            state.bodies = after
            state.damaged = false
            listed?.insert(bucket)
            readAhead[bucket] = nil
            // A server that doesn't name the new copy in its answer is asked at the next save.
            state.etag = put.etag
            if put.etag == nil { state.bodies = nil }
            return after
        }
        throw WebDAVSyncError.busy
    }

    /// Removes this copy's own files and nothing else the folder holds. A marker goes in the
    /// meta file's place first, so a device that looks meanwhile sees the copy gone, not half
    /// of it, and stays: the next Connect clears whatever a save landing meanwhile left beside
    /// it and starts the next copy over it. A device that started the next copy while this ran
    /// keeps it: its meta file is not deleted, nor a file of records written since the folder
    /// was listed (deleting the meta file at the end would take the next copy's, and
    /// a file left with no meta file would bar every Connect).
    public func deleteEverything() async throws {
        // A save made meanwhile looks for the copy first, and finds it gone.
        buckets = [:]
        listed = nil
        checkedMetaETag = nil
        readAhead = [:]
        // Marked first: other devices see another copy's id and turn sync off, and a deletion
        // that stops partway is told by it, not by a meta file that is merely missing.
        let marker = Meta(format: Self.format, id: UUID().uuidString, encryption: nil, deleting: true)
        let marked = try await client.send("PUT", Self.metaName, body: try JSONEncoder().encode(marker))
        try WebDAVClient.check(marked.status)
        // Made only on a 2xx: `check` lets a 412 by, which here is a marker never written.
        guard (200 ..< 300).contains(marked.status) else { throw WebDAVSyncError.unexpectedAnswer(marked.status) }
        try await Self.removeFiles(with: client, includingMeta: false, asListed: true)
    }

    /// Deletes the copy's files of records, and its meta file first where asked. `asListed`:
    /// each only as the listing found it (`If-Match`), so one written since is left.
    private static func removeFiles(with client: WebDAVClient, includingMeta: Bool, asListed: Bool = false) async throws {
        let answer = try await client.send("PROPFIND", "", headers: ["Depth": "1"], body: WebDAVClient.etagQuery)
        if answer.status == 404 { return }
        try WebDAVClient.check(answer.status)
        let listing = WebDAVListing.parse(answer.data)
        let files = listing.keys
        let ours = files.filter(isAnyBucketFile)
        let meta = includingMeta && files.contains(metaName) ? [metaName] : []
        let remove: @Sendable (String) async throws -> Void = { name in
            let condition = asListed ? listing[name].flatMap { $0.isEmpty ? nil : ["If-Match": $0] } ?? [:] : [:]
            let deleted = try await client.send("DELETE", name, headers: condition)
            if asListed, deleted.status == 412 { return }
            guard deleted.status == 404 || (200 ..< 300).contains(deleted.status) else {
                try WebDAVClient.check(deleted.status)
                throw WebDAVSyncError.unexpectedAnswer(deleted.status)
            }
        }
        // The meta file first and alone; then the files of records, several at once.
        for name in meta { try await remove(name) }
        let (_, failure) = await eachFile(ours.sorted(), remove)
        if let failure { throw failure }
    }
}

// MARK: - The requests

struct WebDAVClient: Sendable {
    struct Answer: Sendable {
        var status: Int
        var data: Data
        var etag: String?
    }

    static let etagQuery = Data("""
    <?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:getetag/></d:prop></d:propfind>
    """.utf8)

    private let folder: URL
    private let session: URLSession
    private let authorization: String?
    private let user: String
    private let password: String

    init(account: WebDAVAccount, protocolClasses: [AnyClass]?) {
        // Never with a sign-in in it, however the account was changed after it was made.
        var folder = WebDAVAccount.signIn(in: account.folder).folder
        if !folder.absoluteString.hasSuffix("/") {
            folder = URL(string: folder.absoluteString + "/") ?? folder
        }
        self.folder = folder
        // Nothing of a visit is kept: no cookies, no cache, and a sign-in the server asked
        // for only in memory, for as long as this session lasts.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.httpMaximumConnectionsPerHost = WebDAVSyncStore.concurrentRequests
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        // Each request has a delegate of its own (`send`), which answers the sign-in.
        #if canImport(Darwin)
        session = URLSession(configuration: configuration)
        #else
        // The open Foundation never calls a delegate handed to `data(for:delegate:)` for a
        // sign-in or a redirect: it asks the session's. So the session's is the router, and
        // each request's delegate is attached to its task (`routed`).
        session = TaskDelegateRouter.session(configuration)
        #endif
        user = account.user
        password = account.password
        // Sent unasked only where the connection hides it. Over plain http the server asks
        // first, and only Digest is answered, so the password itself never travels.
        if folder.scheme?.lowercased() == "https", !account.user.isEmpty {
            authorization = "Basic " + Data("\(account.user):\(account.password)".utf8).base64EncodedString()
        } else {
            authorization = nil
        }
    }

    func send(_ method: String, _ path: String, headers: [String: String] = [:], body: Data? = nil) async throws -> Answer {
        guard WebDAVSyncStore.isAllowed(folder) else { throw WebDAVSyncError.addressNotSecure }
        guard let url = path.isEmpty ? folder : URL(string: path, relativeTo: folder) else {
            throw WebDAVSyncError.folderNotFound
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        // Compressed on the way, some servers name a different ETag than they list.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        if method == "PROPFIND" { request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type") }
        if method == "PUT" { request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let delegate = WebDAVSessionDelegate(
            user: user, password: password, host: folder.host(),
            answersBasic: folder.scheme?.lowercased() == "https"
        )
        let (data, response): (Data, URLResponse)
        #if canImport(Darwin)
        if let body {
            (data, response) = try await session.upload(for: request, from: body, delegate: delegate)
        } else {
            (data, response) = try await session.data(for: request, delegate: delegate)
        }
        #else
        do {
            (data, response) = try await routed(request, body: body, delegate: delegate)
        } catch {
            // The open Foundation cancels a request whose sign-in is turned down, where Apple's
            // asks for the server's next offer and then answers with the 401: what was
            // turned down says why.
            if delegate.declinedBasic { throw SyncStoreError.httpsNeeded }
            if delegate.rejectedSignIn { throw SyncStoreError.signInRefused }
            throw error
        }
        #endif
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        // Turned away after Basic, and only Basic, was declined over http: the server can't
        // be signed in to without sending the password as it is.
        if http.statusCode == 401, delegate.declinedBasic { throw SyncStoreError.httpsNeeded }
        // Nextcloud and ownCloud also name it as `OC-ETag`, which a proxy that drops or
        // rewrites the ETag of a PUT's answer leaves alone.
        let etag = http.value(forHTTPHeaderField: "ETag") ?? http.value(forHTTPHeaderField: "OC-ETag")
        return Answer(status: http.statusCode, data: data, etag: etag.map(Self.strong))
    }

    #if !canImport(Darwin)
    /// One request sent through the router, so its own delegate answers its sign-in and its
    /// redirects, and gathers its answer.
    private func routed(_ request: URLRequest, body: Data?, delegate: WebDAVSessionDelegate) async throws -> (Data, URLResponse) {
        let started = OSAllocatedUnfairLock<URLSessionTask?>(initialState: nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task: URLSessionTask = if let body {
                    session.uploadTask(with: request, from: body)
                } else {
                    session.dataTask(with: request)
                }
                delegate.answer(to: continuation)
                TaskDelegateRouter.shared.attach(delegate, to: task)
                started.withLock { $0 = task }
                task.resume()
            }
        } onCancel: {
            started.withLock { $0 }?.cancel()
        }
    }
    #endif

    /// An ETag without the mark some servers put on one for a file written within the last
    /// second (Apache's `W/`): the same copy is named with it and, an instant later, without.
    static func strong(_ etag: String) -> String {
        etag.hasPrefix("W/") ? String(etag.dropFirst(2)) : etag
    }

    /// The answers that mean the same whatever was asked.
    static func check(_ status: Int) throws {
        switch status {
        case 401, 403: throw SyncStoreError.signInRefused
        case 404, 409: throw WebDAVSyncError.folderNotFound
        case 200 ..< 300, 412: return
        default: throw WebDAVSyncError.unexpectedAnswer(status)
        }
    }
}

/// Answers one request's sign-in (Digest, and Basic only over https, where the connection
/// hides the password), and follows a redirect only within the same host and never from
/// https down to http.
final class WebDAVSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let user: String
    private let password: String
    private let host: String?
    private let answersBasic: Bool
    private let declined = OSAllocatedUnfairLock(initialState: false)
    private let rejected = OSAllocatedUnfairLock(initialState: false)

    init(user: String, password: String, host: String?, answersBasic: Bool) {
        self.user = user
        self.password = password
        self.host = host
        self.answersBasic = answersBasic
    }

    /// Whether the server asked for Basic over http and was turned down.
    var declinedBasic: Bool { declined.withLock { $0 } }

    /// Whether any sign-in the server asked for was turned down.
    var rejectedSignIn: Bool { rejected.withLock { $0 } }

    /// The answer to a sign-in the server asks for.
    func disposition(for challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let method = challenge.protectionSpace.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest else {
            return (.performDefaultHandling, nil)
        }
        guard challenge.previousFailureCount == 0, !user.isEmpty, challenge.protectionSpace.host == host else {
            rejected.withLock { $0 = true }
            return (.rejectProtectionSpace, nil)
        }
        // Over http Basic would send the password as it is, to whoever answers the name.
        // Declined, the server's next offer (Digest) is asked for, if it makes one.
        if method == NSURLAuthenticationMethodHTTPBasic, !answersBasic {
            declined.withLock { $0 = true }
            rejected.withLock { $0 = true }
            return (.rejectProtectionSpace, nil)
        }
        return (.useCredential, URLCredential(user: user, password: password, persistence: .forSession))
    }

    /// The request a redirect leads to, where it may be followed: the same host, and never
    /// from https down to http.
    static func followed(_ request: URLRequest, from task: URLSessionTask) -> URLRequest? {
        guard let from = task.originalRequest?.url, let to = request.url,
              from.host() == to.host(), from.scheme == to.scheme || to.scheme == "https"
        else { return nil }
        return request
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        disposition(for: challenge)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        Self.followed(request, from: task)
    }

    #if !canImport(Darwin)
    /// The answer gathered as it comes, and who waits for it: the open Foundation hands a
    /// routed task's body to its delegate, not to the caller.
    private struct Waiting {
        var body = Data()
        var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    }

    private let waiting = OSAllocatedUnfairLock(initialState: Waiting())

    func answer(to continuation: CheckedContinuation<(Data, URLResponse), Error>) {
        waiting.withLock { $0.continuation = continuation }
    }

    // The open Foundation's protocol has only the completion handlers' forms.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let answer = self.disposition(for: challenge)
        completionHandler(answer.0, answer.1)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(Self.followed(request, from: task))
    }
    #endif
}

#if !canImport(Darwin)
extension WebDAVSessionDelegate: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        waiting.withLock { $0.body.append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (body, continuation) = waiting.withLock { state in
            defer { state.continuation = nil }
            return (state.body, state.continuation)
        }
        if let error {
            continuation?.resume(throwing: error)
        } else if let response = task.response {
            continuation?.resume(returning: (body, response))
        } else {
            continuation?.resume(throwing: URLError(.badServerResponse))
        }
    }
}
#endif

/// A PROPFIND's answer read for each file's name and ETag (empty where it names none).
enum WebDAVListing {
    static func parse(_ data: Data) -> [String: String] {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        parser.parse()
        return reader.files
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var files: [String: String] = [:]
        private var text = ""
        private var href: String?
        private var etag: String?

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
            qualifiedName: String?, attributes: [String: String] = [:]
        ) {
            text = ""
            if elementName == "response" {
                href = nil
                etag = nil
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch elementName {
            case "href": href = value
            case "getetag": etag = value
            case "response":
                // A folder's own entry ends in a slash and has no last part worth keeping.
                if let href, !href.hasSuffix("/"),
                   let name = (href.removingPercentEncoding ?? href).split(separator: "/").last {
                    files[String(name)] = WebDAVClient.strong(etag ?? "")
                }
            default: break
            }
        }
    }
}

extension WebDAVSyncStore {
    /// For tests: the file of `body`'s record as another device would write it with `body`
    /// joined in, without writing it, and its name.
    func sealedFile(adding body: SyncBody) async throws -> (name: String, data: Data) {
        let bucket = Self.bucket(of: body.record)
        let read = try await readBucket(bucket)
        var bodies = read?.bodies ?? [:]
        bodies[body.record] = bodies[body.record].map { $0.joined(with: body) } ?? body
        return (fileName(bucket), try encode(bodies, bucket: bucket))
    }
}
