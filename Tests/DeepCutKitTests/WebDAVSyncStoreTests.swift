// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// A WebDAV server that is a dictionary: enough of PROPFIND, GET, PUT, DELETE and MKCOL,
/// with ETags and the two conditions a save is made under, to hold the store to them.
final class FakeWebDAVServer: URLProtocol, @unchecked Sendable {
    struct Request: Equatable {
        var method: String
        var path: String
    }

    struct State {
        var files: [String: (data: Data, etag: String)] = [:]
        var folders: Set<String> = ["/dav/"]
        var requests: [Request] = []
        var authorizations: Set<String> = []
        var counter = 0
        /// Writes turned down because the file had changed.
        var refusals = 0
        /// The sign-in the server takes; nil takes any.
        var expected: String?
        /// Leaves the ETag out of a PUT's answer, as some servers do.
        var namesNoETagOnPut = false
        /// Names no file's ETag in a listing.
        var listsNoETags = false
        /// Writes whatever `If-Match` or `If-None-Match` says, as Go's `x/net/webdav` does
        /// (hacdias/webdav, rclone's `serve webdav`).
        var ignoresPreconditions = false
        /// As Apache: for this many requests after a file is written its ETag is marked
        /// weak, and no write conditional on it is taken.
        var requestsAFileStaysFresh = 0
        var fresh: [String: Int] = [:]
        /// Run once, just before the next PUT is weighed: another device getting in first.
        var beforeNextPut: (@Sendable (inout State) -> Void)?
        /// Run once, just before the next DELETE: another device acting in the middle of one.
        var beforeNextDelete: (@Sendable (inout State) -> Void)?
        /// How long each request takes, as a server across the internet: the answer is
        /// made at the end of it.
        var latency: TimeInterval = 0
        /// Requests under way, and the most there were at once.
        var inFlight = 0
        var mostInFlight = 0
        /// Files whose GET, or PUT, fails with a 500, as a server having trouble.
        var failsReads: Set<String> = []
        var failsWrites: Set<String> = []
        /// Answers this many GETs and PUTs of files of records 423 Locked, as Nextcloud does
        /// while another write to the file lands.
        var locksNext = 0
        /// Answers a share of requests oddly, as a server under strain or behind a proxy may:
        /// nil, every request as it should be.
        var faults: Faults?
        /// Odd answers to the next requests of a method to files of records, in order: the
        /// status, and whether the write is made first (`faults`, one at a time).
        var oddNext: [(method: String, status: Int, afterWriting: Bool)] = []

        /// The odd answers `faults` gives, from its own seeded numbers.
        struct Faults {
            /// The share of reads (PROPFIND, GET) and of writes (PUT, DELETE) answered oddly.
            var readRate = 0.0
            var writeRate = 0.0
            /// What an odd answer is: a status, or `transportError` (the connection lost).
            var statuses: [Int] = Self.everyStatus
            /// The share of odd write answers given after the write was made: the server wrote
            /// the file and then answered something else, or the answer never came.
            var afterWriting = 0.5
            /// The share of successful PUTs and GETs answered without an ETag.
            var dropsETag = 0.0
            var random: UInt64
            /// How many of each were given, by method and status.
            var given: [String: Int] = [:]

            static let transportError = -1
            static let everyStatus = [301, 302, 401, 403, 404, 409, 412, 423, 500, 503, 507, transportError]

            mutating func roll() -> Double {
                random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Double(random >> 11) / Double(1 << 53)
            }
        }

        mutating func put(_ path: String, _ data: Data) {
            counter += 1
            files[path] = (data, "\"v\(counter)\"")
            if requestsAFileStaysFresh > 0 { fresh[path] = requestsAFileStaysFresh }
        }

        /// The file's ETag as the server would say it now.
        mutating func said(_ path: String) -> String? {
            guard let etag = files[path]?.etag else { return nil }
            guard let left = fresh[path], left > 0 else { return etag }
            fresh[path] = left - 1
            return "W/" + etag
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var state = State()

    static func reset() {
        lock.withLock { state = State() }
    }

    static func with<T>(_ body: (inout State) -> T) -> T {
        lock.withLock { body(&state) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private func body() -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }

    override func startLoading() {
        let url = request.url!
        let sent = body()
        let latency = Self.with { state in
            state.inFlight += 1
            state.mostInFlight = max(state.mostInFlight, state.inFlight)
            return state.latency
        }
        let answer = { [self] in
            let (status, headers, data) = Self.respond(
                method: request.httpMethod ?? "GET", path: url.path(percentEncoded: false),
                headers: request.allHTTPHeaderFields ?? [:], body: sent
            )
            Self.with { $0.inFlight -= 1 }
            if status == State.Faults.transportError {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        if latency > 0 {
            nonisolated(unsafe) let later = answer
            DispatchQueue.global().asyncAfter(deadline: .now() + latency) { later() }
        } else {
            answer()
        }
    }

    /// The server's answer to one request, by whatever carried it: this protocol in-process,
    /// or `LocalHTTPServer` for a program run from a test.
    static func respond(method: String, path: String, headers: [String: String], body sent: Data) -> (Int, [String: String], Data) {
        let header: (String) -> String? = { name in headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value }
        return Self.with { state in
            state.requests.append(Request(method: method, path: path))
            let authorization = header("Authorization") ?? ""
            state.authorizations.insert(authorization)
            if let expected = state.expected, authorization != expected { return (401, [:], Data()) }
            if state.locksNext > 0, method == "GET" || method == "PUT", path.hasSuffix(".bin") || path.hasSuffix(".json"),
               !path.hasSuffix(WebDAVSyncStore.metaName) {
                state.locksNext -= 1
                return (423, [:], Data())
            }
            if let index = state.oddNext.firstIndex(where: { $0.method == method }),
               path.hasSuffix(".bin") || path.hasSuffix(".json"), !path.hasSuffix(WebDAVSyncStore.metaName) {
                let odd = state.oddNext.remove(at: index)
                if odd.afterWriting { _ = handle(method: method, path: path, header: header, sent: sent, state: &state) }
                return (odd.status, [:], Data())
            }
            guard var faults = state.faults, ["PROPFIND", "GET", "PUT", "DELETE"].contains(method) else {
                return handle(method: method, path: path, header: header, sent: sent, state: &state)
            }
            defer { state.faults = faults }
            let isWrite = method == "PUT" || method == "DELETE"
            if faults.roll() < (isWrite ? faults.writeRate : faults.readRate) {
                let status = faults.statuses[Int(faults.roll() * Double(faults.statuses.count)) % faults.statuses.count]
                faults.given["\(method) \(status)", default: 0] += 1
                if isWrite, faults.roll() < faults.afterWriting {
                    _ = handle(method: method, path: path, header: header, sent: sent, state: &state)
                }
                return (status, [:], Data())
            }
            var answer = handle(method: method, path: path, header: header, sent: sent, state: &state)
            if (200 ..< 300).contains(answer.0), method == "PUT" || method == "GET", faults.roll() < faults.dropsETag {
                answer.1["ETag"] = nil
            }
            return answer
        }
    }

    private static func handle(
        method: String, path: String, header: (String) -> String?, sent: Data, state: inout State
    ) -> (Int, [String: String], Data) {
        switch method {
        case "PROPFIND":
            guard state.folders.contains(path) else { return (404, [:], Data()) }
            var xml = "<?xml version=\"1.0\"?><d:multistatus xmlns:d=\"DAV:\">"
            xml += "<d:response><d:href>\(path)</d:href><d:propstat><d:prop/></d:propstat></d:response>"
            if header("Depth") == "1" {
                for name in state.files.keys.sorted() where name.hasPrefix(path) && !name.dropFirst(path.count).contains("/") {
                    let etag = state.listsNoETags ? "" : (state.said(name) ?? "").replacingOccurrences(of: "\"", with: "&quot;")
                    xml += "<d:response><d:href>\(name)</d:href><d:propstat><d:prop><d:getetag>\(etag)</d:getetag></d:prop>"
                    xml += "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
                }
            }
            return (207, [:], Data((xml + "</d:multistatus>").utf8))
        case "MKCOL":
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            guard state.folders.contains("/" + parent + "/") else { return (409, [:], Data()) }
            state.folders.insert(path)
            return (201, [:], Data())
        case "GET":
            if state.failsReads.contains(path) { return (500, [:], Data()) }
            guard let file = state.files[path] else { return (404, [:], Data()) }
            return (200, ["ETag": state.said(path) ?? file.etag], file.data)
        case "PUT":
            if let before = state.beforeNextPut {
                state.beforeNextPut = nil
                before(&state)
            }
            let folder = path.split(separator: "/").dropLast().joined(separator: "/")
            guard state.folders.contains("/" + folder + "/") else { return (409, [:], Data()) }
            if state.failsWrites.contains(path) { return (500, [:], Data()) }
            let existing = state.files[path]
            let saidNow = state.said(path)
            if let match = header("If-Match"), saidNow != match, !state.ignoresPreconditions {
                state.refusals += 1
                return (412, [:], Data())
            }
            if header("If-None-Match") == "*", existing != nil, !state.ignoresPreconditions {
                return (412, [:], Data())
            }
            state.put(path, sent)
            return (existing == nil ? 201 : 204, state.namesNoETagOnPut ? [:] : ["ETag": state.files[path]!.etag], Data())
        case "DELETE":
            if let before = state.beforeNextDelete {
                state.beforeNextDelete = nil
                before(&state)
            }
            if let match = header("If-Match"), state.files[path] != nil, state.said(path) != match, !state.ignoresPreconditions {
                return (412, [:], Data())
            }
            guard state.files.removeValue(forKey: path) != nil else { return (404, [:], Data()) }
            return (204, [:], Data())
        default:
            return (405, [:], Data())
        }
    }
}

extension SyncBody {
    /// The test record's name.
    var name: String { record.parts.first ?? "" }
}

final class WebDAVSyncStoreTests: XCTestCase {
    private let account = WebDAVAccount(
        folder: URL(string: "https://dav.example/dav/DeepCut")!, user: "reader", password: "secret"
    )
    private let feedURL = "https://example.com/alpha.rss"

    override func setUp() {
        FakeWebDAVServer.reset()
    }

    private func connect(passphrase: String? = "open sesame", account: WebDAVAccount? = nil) async throws -> WebDAVConnection {
        try await WebDAVSyncStore.connect(
            to: account ?? self.account, passphrase: passphrase, rounds: 1000, protocolClasses: [FakeWebDAVServer.self]
        )
    }

    private func store(_ connection: WebDAVConnection) -> WebDAVSyncStore {
        WebDAVSyncStore(account: account, connection: connection, protocolClasses: [FakeWebDAVServer.self])
    }

    private func record(_ name: String, _ words: String = "first", at hlc: Int64 = 1, device: Int64 = 1) -> SyncBody {
        SyncBody(record: SyncRecordKey(kind: "test", parts: [name]),
                 fields: ["w": SyncField(value: .string(words), stamp: SyncStamp(hlc: hlc, device: device))])
    }

    private func puts() -> [String] {
        FakeWebDAVServer.with { $0.requests.filter { $0.method == "PUT" }.map(\.path) }
    }

    private func gets() -> [String] {
        FakeWebDAVServer.with { $0.requests.filter { $0.method == "GET" && !$0.path.hasSuffix("deepcut.json") }.map(\.path) }
    }

    // MARK: - Connecting

    /// A server (hacdias/webdav) wrote over a file under a condition it should have
    /// refused, so two devices' saves would undo each other with no error.
    /// Connect tries it on a file of its own, takes that away, and refuses the server.
    func testAServerThatIgnoresConditionalWritesIsRefusedAtConnect() async throws {
        FakeWebDAVServer.with { $0.ignoresPreconditions = true }
        do {
            _ = try await connect()
            XCTFail("connected to a server that writes over a file when told not to")
        } catch {
            XCTAssertEqual(error as? SyncStoreError, .conditionalWritesIgnored)
        }
        let left = FakeWebDAVServer.with { Array($0.files.keys) }
        XCTAssertEqual(left, [], "nothing is left in the folder, the probe nor a copy")

        // A server that honours them is tried the same way and taken.
        FakeWebDAVServer.with { $0.ignoresPreconditions = false }
        _ = try await connect()
        let probes = FakeWebDAVServer.with { $0.files.keys.filter { $0.contains("probe") } }
        XCTAssertEqual(probes, [])
    }

    func testConnectingMakesTheFolderAndStartsACopyAnotherDeviceJoins() async throws {
        let first = try await connect()
        XCTAssertNotNil(first.key)
        let folders = FakeWebDAVServer.with { $0.folders }
        XCTAssertTrue(folders.contains("/dav/DeepCut/"))

        let second = try await connect()
        XCTAssertEqual(second, first)

        // The sign-in went with every request, and no other.
        let basic = "Basic " + Data("reader:secret".utf8).base64EncodedString()
        XCTAssertEqual(FakeWebDAVServer.with { $0.authorizations }, [basic])
    }

    func testAWrongPassphraseAndAMissingOneAreToldApart() async throws {
        _ = try await connect()
        await XCTAssertThrows(SyncStoreError.wrongKey) { _ = try await self.connect(passphrase: "open says me") }
        await XCTAssertThrows(WebDAVSyncError.passphraseNeeded) { _ = try await self.connect(passphrase: nil) }
    }

    /// The meta file is read before anything is sealed: a stretching count out of reason is
    /// an unreadable copy, not a trap or a Connect that never ends.
    func testAMetaFileNamingRoundsOutOfReasonIsUnreadable() async throws {
        _ = try await connect()
        let path = "/dav/DeepCut/deepcut.json"
        for rounds in [-1, 0, 5_000_000_000, 2_000_000_000] {
            var meta = try WebDAVSyncStore.readMeta(try XCTUnwrap(FakeWebDAVServer.with { $0.files[path]?.data }))
            meta.encryption?.rounds = rounds
            let data = try JSONEncoder().encode(meta)
            FakeWebDAVServer.with { $0.put(path, data) }
            await XCTAssertThrows(WebDAVSyncError.unreadable) { _ = try await self.connect() }
        }
    }

    func testAPlainCopyRefusesAPassphraseAndIsReadableOnTheServer() async throws {
        let connection = try await connect(passphrase: nil)
        XCTAssertNil(connection.key)
        await XCTAssertThrows(WebDAVSyncError.copyNotEncrypted) { _ = try await self.connect() }

        let store = store(connection)
        _ = try await store.merge([record("setting-a", "in the clear")])
        let file = try XCTUnwrap(FakeWebDAVServer.with { $0.files.first { $0.key.hasSuffix(".json") && !$0.key.hasSuffix("deepcut.json") } })
        XCTAssertTrue(String(decoding: file.value.data, as: UTF8.self).contains("in the clear"))
    }

    func testAnEncryptedCopyShowsTheServerNothingOfARecord() async throws {
        let store = store(try await connect())
        _ = try await store.merge([record("setting-a", "kept to myself")])
        let files = FakeWebDAVServer.with { $0.files }
        XCTAssertEqual(files.count, 2)
        for (path, file) in files where !path.hasSuffix("deepcut.json") {
            XCTAssertTrue(path.hasSuffix(".bin"))
            let text = String(decoding: file.data, as: UTF8.self)
            XCTAssertFalse(text.contains("kept to myself"))
            XCTAssertFalse(text.contains("setting-a"))
        }
    }

    func testARefusedSignInIsSaidAsThat() async throws {
        FakeWebDAVServer.with { $0.expected = "Basic nobody" }
        await XCTAssertThrows(SyncStoreError.signInRefused) { _ = try await self.connect() }
    }

    func testPlainHTTPIsForTheHomeNetworkOnly() async throws {
        for address in ["http://192.168.1.20/dav", "http://nas.local:5005/dav", "http://10.0.0.2/x", "http://172.20.1.1/x", "https://example.com/dav"] {
            XCTAssertTrue(WebDAVSyncStore.isAllowed(URL(string: address)!), address)
        }
        for address in ["http://example.com/dav", "http://172.32.0.1/x", "http://192.169.1.1/x", "ftp://192.168.1.2/x", "http://1.2.3/x"] {
            XCTAssertFalse(WebDAVSyncStore.isAllowed(URL(string: address)!), address)
        }
        let outside = WebDAVAccount(folder: URL(string: "http://example.com/dav/DeepCut")!, user: "reader", password: "secret")
        await XCTAssertThrows(WebDAVSyncError.addressNotSecure) { _ = try await self.connect(account: outside) }
        XCTAssertTrue(FakeWebDAVServer.with { $0.requests }.isEmpty)
    }

    /// Over http a server's Basic challenge is declined, so the password never travels as
    /// it is, and the server's next offer, Digest, is asked for; over https Basic is
    /// answered. Put to the delegate itself: a challenge a `URLProtocol`
    /// raises is never answered back to it by the session, so the fake server can't.
    func testBasicIsDeclinedOverPlainHTTP() async throws {
        func answer(_ method: String, scheme: String) async -> (URLSession.AuthChallengeDisposition, Bool) {
            let delegate = WebDAVSessionDelegate(
                user: "reader", password: "secret", host: "nas.local", answersBasic: scheme == "https"
            )
            let space = URLProtectionSpace(
                host: "nas.local", port: scheme == "https" ? 443 : 80, protocol: scheme, realm: "dav",
                authenticationMethod: method
            )
            let challenge = URLAuthenticationChallenge(
                protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
                failureResponse: nil, error: nil, sender: NoSender()
            )
            let task = URLSession.shared.dataTask(with: URL(string: "\(scheme)://nas.local/dav/")!)
            let (disposition, _) = await delegate.urlSession(URLSession.shared, task: task, didReceive: challenge)
            return (disposition, delegate.declinedBasic)
        }
        let basicOverHTTP = await answer(NSURLAuthenticationMethodHTTPBasic, scheme: "http")
        XCTAssertEqual(basicOverHTTP.0, .rejectProtectionSpace)
        XCTAssertTrue(basicOverHTTP.1)
        let digestOverHTTP = await answer(NSURLAuthenticationMethodHTTPDigest, scheme: "http")
        XCTAssertEqual(digestOverHTTP.0, .useCredential)
        XCTAssertFalse(digestOverHTTP.1)
        let basicOverHTTPS = await answer(NSURLAuthenticationMethodHTTPBasic, scheme: "https")
        XCTAssertEqual(basicOverHTTPS.0, .useCredential)
        XCTAssertFalse(basicOverHTTPS.1)
    }

    /// Over http the sign-in is never sent unasked, so a server that only takes Basic turns
    /// every request away.
    func testNoSignInIsSentUnaskedOverPlainHTTP() async throws {
        let home = WebDAVAccount(folder: URL(string: "http://nas.local/dav/DeepCut")!, user: "reader", password: "secret")
        _ = try await connect(account: home)
        XCTAssertEqual(FakeWebDAVServer.with { $0.authorizations }, [""])
    }

    // MARK: - Saving and fetching

    func testASaveIsFetchedByAnotherDeviceOnceAndItsOwnNeedsNoRead() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let laptop = store(connection)
        _ = try await phone.merge([record("setting-a")])

        let first = try await laptop.changes(since: nil)
        XCTAssertEqual(first.bodies, [record("setting-a")])
        XCTAssertEqual(first.wholeGroups, [phone.group(of: record("setting-a").record)])
        // Nothing has changed: one PROPFIND and no file read.
        let before = gets().count
        let second = try await laptop.changes(since: first.cursor)
        XCTAssertTrue(second.bodies.isEmpty)
        XCTAssertTrue(second.wholeGroups.isEmpty)
        XCTAssertEqual(gets().count, before)

        // The phone's own save comes back to it at most the once, and reads no file.
        let own = try await phone.changes(since: nil)
        XCTAssertEqual(own.bodies.count, 1)
        XCTAssertEqual(gets().count, before)
        let again = try await phone.changes(since: own.cursor)
        XCTAssertTrue(again.bodies.isEmpty)
    }

    func testOnlyAChangedFileIsReadAndHandedOverWhole() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let laptop = store(connection)
        let names = (0 ..< 60).map { "setting-\($0)" }
        let answers = try await phone.merge(names.map { record($0) })
        XCTAssertEqual(answers, names.map { record($0) })
        var cursor = try await laptop.changes(since: nil)
        XCTAssertEqual(cursor.bodies.count, 60)
        cursor = try await laptop.changes(since: cursor.cursor)

        _ = try await phone.merge([record(names[7], "second", at: 5)])
        let before = gets().count
        let next = try await laptop.changes(since: cursor.cursor)
        let group = phone.group(of: record(names[7]).record)
        XCTAssertEqual(next.wholeGroups, [group])
        XCTAssertEqual(Set(next.bodies.map(\.name)), Set(names.filter { phone.group(of: record($0).record) == group }))
        XCTAssertEqual(next.bodies.first { $0.name == names[7] }, record(names[7], "second", at: 5))
        XCTAssertEqual(gets().count, before + 1)
    }

    func testARoundThatFailedToApplyIsHandedTheSameAgain() async throws {
        let connection = try await connect()
        _ = try await store(connection).merge([record("setting-a")])
        let laptop = store(connection)
        // The cursor of the first fetch is never come back with: the transport's apply failed.
        let lost = try await laptop.changes(since: nil)
        XCTAssertEqual(lost.bodies.count, 1)
        let again = try await laptop.changes(since: nil)
        XCTAssertEqual(again.bodies, lost.bodies)
    }

    /// The store keeps the join of what it is sent, field by field: a later stamp wins, an
    /// older one changes nothing, another field is kept beside it; each merge answers with the
    /// record as it now stands.
    func testAMergeJoinsFieldByFieldAndAnswersWithTheCopy() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let laptop = store(connection)
        _ = try await phone.merge([record("setting-a", "first", at: 3)])
        _ = try await laptop.changes(since: nil)
        let refusedBefore = FakeWebDAVServer.with { $0.refusals }

        _ = try await phone.merge([record("setting-a", "the phone's", at: 5)])
        // The laptop still holds the file as it first read it: the server turns its write
        // down, it reads the file again and joins into the phone's copy.
        var theirs = record("setting-a", "the laptop's, older", at: 4)
        theirs.fields["other"] = SyncField(value: .bool(true), stamp: SyncStamp(hlc: 4, device: 2))
        let answer = try await laptop.merge([theirs])
        XCTAssertEqual(answer.first?.fields["w"]?.value, .string("the phone's"))
        XCTAssertEqual(answer.first?.fields["other"]?.value, .bool(true))
        XCTAssertEqual(FakeWebDAVServer.with { $0.refusals } - refusedBefore, 1)
        let onServer = try await store(connection).changes(since: nil).bodies
        XCTAssertEqual(onServer, answer)
        // Nothing new: nothing written.
        let puts = puts().count
        _ = try await laptop.merge([record("setting-a", "the phone's", at: 5)])
        XCTAssertEqual(self.puts().count, puts)
    }

    func testManyRecordsOfOneFileAreWrittenInOnePut() async throws {
        let store = store(try await connect())
        let names = (0 ..< 400).map { "setting-\($0)" }
        let groups = Set(names.map { store.group(of: record($0).record) })
        let before = puts().count
        _ = try await store.merge(names.map { record($0) })
        XCTAssertEqual(puts().count - before, groups.count)
        XCTAssertLessThanOrEqual(groups.count, 256)
        XCTAssertTrue(puts().allSatisfy { !$0.contains("/dav/DeepCut/r4-") || $0.hasSuffix(".bin") })
    }

    // MARK: - Several files at once

    /// Against a Nextcloud server, a second away a request, 1,606 records took 328 s to
    /// send first and 271 s to fetch, one file after another. The files of a
    /// save and of a fetch go several at once, and no more than `concurrentRequests`.
    func testTheFilesOfAFirstSendAndFetchGoSeveralAtOnce() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let laptop = store(connection)
        let names = (0 ..< 2_000).map { "setting-\($0)" }
        let files = Set(names.map { phone.group(of: record($0).record) }).count
        XCTAssertEqual(files, 256)
        let latency = 0.1
        FakeWebDAVServer.with { $0.latency = latency }
        let clock = ContinuousClock()

        var answers: [SyncBody] = []
        let sending = try await clock.measure { answers = try await phone.merge(names.map { record($0) }) }
        XCTAssertEqual(answers.count, names.count)
        var fetched: [SyncBody] = []
        let fetching = try await clock.measure { fetched = try await laptop.changes(since: nil).bodies }
        XCTAssertEqual(Set(fetched.map(\.name)), Set(names))

        let oneByOne = Duration.seconds(Double(files) * latency)
        XCTAssertLessThan(sending, oneByOne * 0.3, "sent in \(sending)")
        XCTAssertLessThan(fetching, oneByOne * 0.3, "fetched in \(fetching)")
        let most = FakeWebDAVServer.with { $0.mostInFlight }
        XCTAssertGreaterThan(most, 1)
        XCTAssertLessThanOrEqual(most, WebDAVSyncStore.concurrentRequests)
    }

    /// Two devices writing the same files in the same instant, each several at once: every
    /// write turned down is read again and joined again, and nothing either sent is lost.
    func testConcurrentWritersStillMeetAtEachFileAndLoseNothing() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let laptop = store(connection)
        FakeWebDAVServer.with { $0.latency = 0.02 }
        let phoneNames = (0 ..< 300).map { "setting-phone-\($0)" }
        let laptopNames = (0 ..< 300).map { "setting-laptop-\($0)" }
        let phoneBodies = phoneNames.map { record($0) }
        let laptopBodies = laptopNames.map { record($0) }
        async let first = phone.merge(phoneBodies)
        async let second = laptop.merge(laptopBodies)
        _ = try await (first, second)
        XCTAssertGreaterThan(FakeWebDAVServer.with { $0.refusals }, 0, "the two never met at a file")
        let everything = try await store(connection).changes(since: nil).bodies
        XCTAssertEqual(Set(everything.map(\.name)), Set(phoneNames + laptopNames))
    }

    /// A file locked while another write lands (423, Nextcloud) is read and written again an
    /// instant later, not a round that fails.
    func testAFileLockedBrieflyIsTriedAgain() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let laptop = store(connection)
        _ = try await phone.merge([record("setting-a")])
        // The PUT locked, then the read before the next try locked too.
        FakeWebDAVServer.with { $0.locksNext = 2 }
        _ = try await phone.merge([record("setting-a", "second", at: 5)])
        FakeWebDAVServer.with { $0.locksNext = 1 }
        let fetched = try await laptop.changes(since: nil).bodies
        XCTAssertEqual(fetched, [record("setting-a", "second", at: 5)])
    }

    // MARK: - Odd answers

    /// A file the listing names, answered 404 when read, is a fetch that failed, not a file
    /// with nothing new: the cursor went past it and its records were never handed over.
    func testAListedFileAnswered404WhenReadFailsTheFetch() async throws {
        let connection = try await connect()
        _ = try await store(connection).merge([record("setting-a")])
        let laptop = store(connection)
        FakeWebDAVServer.with { $0.oddNext = [("GET", 404, false)] }
        var cursor: Data?
        do {
            let fetched = try await laptop.changes(since: nil)
            cursor = fetched.cursor
            XCTAssertEqual(fetched.bodies.map(\.name), ["setting-a"], "went past a file it never read")
        } catch {
            XCTAssertEqual(error as? WebDAVSyncError, .unexpectedAnswer(404))
        }
        let next = try await laptop.changes(since: cursor).bodies
        if cursor == nil { XCTAssertEqual(next.map(\.name), ["setting-a"]) }
    }

    /// A read answered with something `check` lets by but that isn't the file (a 412, a 2xx
    /// with no body) is a read that failed, not a damaged file.
    func testAReadAnsweredWithoutTheFileIsNotADamagedFile() async throws {
        let connection = try await connect()
        _ = try await store(connection).merge([record("setting-a")])
        for status in [412, 204] {
            let laptop = store(connection)
            FakeWebDAVServer.with { $0.oddNext = [("GET", status, false)] }
            do {
                let fetched = try await laptop.changes(since: nil)
                XCTAssertEqual(fetched.bodies.map(\.name), ["setting-a"], "\(status): went past a file it never read")
            } catch {
                XCTAssertEqual(error as? WebDAVSyncError, .unexpectedAnswer(status))
                let again = try await laptop.changes(since: nil).bodies
                XCTAssertEqual(again.map(\.name), ["setting-a"])
            }
        }
    }

    /// Delete Server Data whose first write, the marker in the meta file's place, is turned
    /// down is a deletion that failed, not one done.
    func testADeletionWhoseMarkerIsTurnedDownFails() async throws {
        let connection = try await connect()
        let phone = store(connection)
        _ = try await phone.merge([record("setting-a")])
        FakeWebDAVServer.with { $0.faults = .init(writeRate: 1, statuses: [412], afterWriting: 0, random: 1) }
        do {
            try await phone.deleteEverything()
            XCTFail("a deletion nothing of which was made went through")
        } catch {
            XCTAssertEqual(error as? WebDAVSyncError, .unexpectedAnswer(412))
        }
        FakeWebDAVServer.with { $0.faults = nil }
        let fetched = try await store(connection).changes(since: nil).bodies
        XCTAssertEqual(fetched.map(\.name), ["setting-a"], "the copy is as it was")
    }

    /// A save whose file is answered 404 when read is written as new, which the server holding
    /// the file turns down; read then, the file keeps what it had (it was written over, losing
    /// another device's records, an earlier design asked for it as new).
    func testASaveWhoseFileIsAnswered404KeepsWhatTheFileHad() async throws {
        let connection = try await connect()
        let a = record("setting-a")
        let group = store(connection).group(of: a.record)
        let b = try XCTUnwrap((1 ..< 5000).map { record("setting-\($0)") }.first { store(connection).group(of: $0.record) == group })
        _ = try await store(connection).merge([a])
        // The app opened again: the store reads the file before it writes over it.
        let relaunched = store(connection)
        FakeWebDAVServer.with { $0.oddNext = [("GET", 404, false)] }
        _ = try await relaunched.merge([b])
        let fetched = try await store(connection).changes(since: nil).bodies
        XCTAssertEqual(Set(fetched.map(\.name)), [a.name, b.name])
    }

    /// A fetch whose one file fails fails whole, handing nothing over and keeping no cursor;
    /// the next reads only what it didn't get.
    func testAFetchThatFailsPartwayReadsOnlyWhatItLackedNextTime() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let laptop = store(connection)
        let names = (0 ..< 400).map { "setting-\($0)" }
        _ = try await phone.merge(names.map { record($0) })
        let files = Set(names.map { phone.group(of: record($0).record) }).sorted()
        let broken = "/dav/DeepCut/r4-\(files[files.count / 2]).bin"
        FakeWebDAVServer.with { $0.failsReads = [broken] }

        let before = gets().count
        do {
            _ = try await laptop.changes(since: nil)
            XCTFail("a fetch with a file it couldn't read went through")
        } catch {
            XCTAssertEqual(error as? WebDAVSyncError, .unexpectedAnswer(500))
        }
        let readFirst = Set(gets().dropFirst(before)).subtracting([broken])
        XCTAssertFalse(readFirst.isEmpty)
        FakeWebDAVServer.with { $0.failsReads = [] }
        let middle = gets().count
        let fetched = try await laptop.changes(since: nil)
        XCTAssertEqual(Set(fetched.bodies.map(\.name)), Set(names))
        let readAgain = Set(gets().dropFirst(middle))
        XCTAssertTrue(readAgain.contains(broken))
        XCTAssertTrue(readAgain.isDisjoint(with: readFirst), "read again: \(readAgain.intersection(readFirst).sorted())")
    }

    /// A merge whose one file fails throws, once the others have landed. Asked again, only the
    /// file that failed is written: joining the others again changes nothing.
    func testAMergeThatFailsPartwayWritesOnlyWhatFailedWhenAskedAgain() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let names = (0 ..< 400).map { "setting-\($0)" }
        let files = Set(names.map { phone.group(of: record($0).record) }).sorted()
        let broken = "/dav/DeepCut/r4-\(files[3]).bin"
        FakeWebDAVServer.with { $0.failsWrites = [broken] }
        await XCTAssertThrows(WebDAVSyncError.unexpectedAnswer(500)) {
            _ = try await phone.merge(names.map { self.record($0) })
        }
        let written = Set(puts()).subtracting([broken])
        XCTAssertGreaterThan(written.count, 1)

        FakeWebDAVServer.with { $0.failsWrites = [] }
        let before = puts().count
        let answers = try await phone.merge(names.map { record($0) })
        XCTAssertEqual(answers, names.map { record($0) })
        let writtenNow = Set(puts().dropFirst(before))
        XCTAssertTrue(writtenNow.contains(broken))
        XCTAssertTrue(writtenNow.isDisjoint(with: written), "joined again: \(writtenNow.intersection(written).sorted())")
        let onServer = try await store(connection).changes(since: nil).bodies
        XCTAssertEqual(Set(onServer.map(\.name)), Set(names))
    }

    func testAFileChangedBetweenTheReadAndTheWriteKeepsBothDevicesRecords() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let laptop = store(connection)
        // Two records the store keeps in one file.
        let first = record("setting-0")
        let group = phone.group(of: first.record)
        let second = try XCTUnwrap((1 ..< 5000).map { record("setting-\($0)") }.first { phone.group(of: $0.record) == group })
        _ = try await phone.merge([first])
        _ = try await laptop.changes(since: nil)

        // As the laptop's write is about to land, the phone's lands first.
        let changed = record("setting-0", "changed meanwhile", at: 9)
        let racing = try await store(connection).sealedFile(adding: changed)
        let path = "/dav/DeepCut/" + racing.name
        FakeWebDAVServer.with { $0.beforeNextPut = { $0.put(path, racing.data) } }
        _ = try await laptop.merge([second])

        let all = try await store(connection).changes(since: nil).bodies
        XCTAssertEqual(Set(all), [changed, second])
        // And the laptop is handed the phone's change, which it read only to write past.
        let fetched = try await laptop.changes(since: nil)
        XCTAssertTrue(fetched.bodies.contains(changed))
    }

    func testAServerThatNamesNoETagOnASaveIsReadAgainBeforeTheNext() async throws {
        FakeWebDAVServer.with { $0.namesNoETagOnPut = true }
        let store = store(try await connect())
        _ = try await store.merge([record("setting-a")])
        _ = try await store.merge([record("setting-a", "second", at: 5)])
        let all = try await self.store(try await connect()).changes(since: nil)
        XCTAssertEqual(all.bodies, [record("setting-a", "second", at: 5)])
    }

    func testAFileJustWrittenIsWrittenAgainOnceTheServerTakesTheCondition() async throws {
        FakeWebDAVServer.with {
            $0.requestsAFileStaysFresh = 3
            $0.namesNoETagOnPut = true
        }
        let connection = try await connect()
        let store = store(connection)
        _ = try await store.merge([record("setting-a")])
        // Straight after: the server calls the file's ETag weak and turns the write down.
        _ = try await store.merge([record("setting-a", "second", at: 5)])
        XCTAssertGreaterThan(FakeWebDAVServer.with { $0.refusals }, 0)

        // Weak or not, it is the one copy to a device that fetched it meanwhile.
        FakeWebDAVServer.with { $0.requestsAFileStaysFresh = 1 }
        let laptop = self.store(connection)
        _ = try await store.merge([record("setting-b")])
        let fetched = try await laptop.changes(since: nil)
        XCTAssertEqual(Set(fetched.bodies.map(\.name)), ["setting-a", "setting-b"])
        let before = gets().count
        let again = try await laptop.changes(since: fetched.cursor)
        XCTAssertTrue(again.bodies.isEmpty)
        XCTAssertEqual(gets().count, before)
    }

    /// Against a server of one's own, when asked for: `DEEPCUT_WEBDAV_TEST_URL` (an empty
    /// folder to use and clear), `_USER` and `_PASSWORD` in the environment.
    func testAgainstARealServer() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["DEEPCUT_WEBDAV_TEST_URL"].flatMap(URL.init(string:)) else {
            throw XCTSkip("No server named.")
        }
        let account = WebDAVAccount(
            folder: address, user: environment["DEEPCUT_WEBDAV_TEST_USER"] ?? "",
            password: environment["DEEPCUT_WEBDAV_TEST_PASSWORD"] ?? ""
        )
        let connection = try await WebDAVSyncStore.connect(to: account, passphrase: "open sesame")
        let phone = WebDAVSyncStore(account: account, connection: connection)
        let laptop = WebDAVSyncStore(account: account, connection: connection)
        addTeardownBlock { try? await phone.deleteEverything() }

        // Many at once, then the same files again at once, which a server may turn down.
        let names = (0 ..< 300).map { "live-\($0)" }
        _ = try await phone.merge(names.map { record($0) })
        _ = try await phone.merge([record(names[0], "second", at: 5)])

        var fetched = try await laptop.changes(since: nil)
        XCTAssertEqual(fetched.bodies.count, 300)
        fetched = try await laptop.changes(since: fetched.cursor)
        XCTAssertTrue(fetched.bodies.isEmpty)

        // Joined into a copy since changed: the later field stands.
        let answer = try await laptop.merge([record(names[0], "the laptop's, older", at: 4)])
        XCTAssertEqual(answer, [record(names[0], "second", at: 5)])

        // Deleted, its marker stays: the copy is gone for another device, not missing.
        try await phone.deleteEverything()
        await XCTAssertThrows(SyncStoreError.copyDeleted) { _ = try await laptop.changes(since: nil) }
    }

    /// A folder or a meta file that isn't there is a round that failed, tried again: only
    /// another copy's id says this one is gone.
    func testACopyNotFoundIsAFailedRoundAndAnotherCopysIdIsADeletion() async throws {
        let connection = try await connect()
        let phone = store(connection)
        _ = try await phone.merge([record("setting-a")])
        let laptop = store(connection)
        let first = try await laptop.changes(since: nil)
        XCTAssertEqual(first.bodies.count, 1)

        // The share not mounted: the folder not found.
        FakeWebDAVServer.with { _ = $0.folders.remove("/dav/DeepCut/") }
        await XCTAssertThrows(WebDAVSyncError.folderNotFound) { _ = try await laptop.changes(since: first.cursor) }
        FakeWebDAVServer.with { _ = $0.folders.insert("/dav/DeepCut/") }

        // The folder there and its meta file not.
        let meta = "/dav/DeepCut/deepcut.json"
        let kept = FakeWebDAVServer.with { $0.files.removeValue(forKey: meta) }
        await XCTAssertThrows(WebDAVSyncError.copyMissing) { _ = try await laptop.changes(since: first.cursor) }
        // Back, the copy goes on where it was.
        FakeWebDAVServer.with { $0.files[meta] = kept }
        let again = try await laptop.changes(since: first.cursor)
        XCTAssertTrue(again.bodies.isEmpty)

        // Another copy's id in its place: this copy is gone.
        var read = try WebDAVSyncStore.readMeta(kept!.data)
        read.id = UUID().uuidString
        let replaced = try JSONEncoder().encode(read)
        FakeWebDAVServer.with { $0.put(meta, replaced) }
        await XCTAssertThrows(SyncStoreError.copyDeleted) { _ = try await laptop.changes(since: again.cursor) }
    }

    func testDeletingTheCopyLeavesTheFoldersOtherFilesAndTurnsOtherDevicesAway() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let laptop = store(connection)
        _ = try await phone.merge([record("setting-a")])
        _ = try await laptop.changes(since: nil)
        FakeWebDAVServer.with { $0.put("/dav/DeepCut/holiday.jpg", Data("mine".utf8)) }

        try await phone.deleteEverything()
        // The copy's files go; its deletion's marker stays in the meta file's place, for the
        // next Connect to clear and start over.
        XCTAssertEqual(FakeWebDAVServer.with { $0.files.keys.sorted() }, ["/dav/DeepCut/deepcut.json", "/dav/DeepCut/holiday.jpg"])
        let marker = try FakeWebDAVServer.with { $0.files["/dav/DeepCut/deepcut.json"]?.data }.map(WebDAVSyncStore.readMeta)
        XCTAssertEqual(marker?.deleting, true)
        // Another device is told the copy was deleted, as iCloud's is.
        await XCTAssertThrows(SyncStoreError.copyDeleted) { _ = try await laptop.changes(since: nil) }

        // Started again from another device, it is another copy: not the laptop's, which
        // is told so.
        _ = try await connect()
        await XCTAssertThrows(SyncStoreError.copyDeleted) { _ = try await laptop.changes(since: nil) }
    }

    /// A deletion that stopped after marking the copy deleted leaves files of records behind:
    /// a copy started afresh doesn't read them as its own. A deletion
    /// marks the meta file before anything goes, so this is told from a meta file that is
    /// only missing for now, whose files are never deleted.
    func testFilesLeftFromADeletionThatStoppedPartwayAreNotTheNextCopys() async throws {
        let connection = try await connect(passphrase: nil)
        let old = store(connection)
        _ = try await old.merge([record("setting-a", "deleted")])
        let records = FakeWebDAVServer.with { $0.files.filter { !$0.key.hasSuffix("deepcut.json") } }
        try await old.deleteEverything()
        // As it stood after its first step: the marker written, the files of records not yet gone.
        FakeWebDAVServer.with { state in
            for (path, file) in records { state.put(path, file.data) }
            let marker = WebDAVSyncStore.Meta(format: WebDAVSyncStore.format, id: "gone", encryption: nil, deleting: true)
            state.put("/dav/DeepCut/deepcut.json", try! JSONEncoder().encode(marker))
        }
        // Another device still synced with it is told it was deleted.
        await XCTAssertThrows(SyncStoreError.copyDeleted) { _ = try await self.store(connection).changes(since: nil) }

        let fresh = store(try await connect(passphrase: nil))
        let fetched = try await fresh.changes(since: nil)
        XCTAssertTrue(fetched.bodies.isEmpty)
        XCTAssertEqual(FakeWebDAVServer.with { Array($0.files.keys) }, ["/dav/DeepCut/deepcut.json"])
    }

    /// Files of records with no meta file beside them, and no marker of a deletion, are a
    /// copy whose meta file is missing for now: Connect says so and deletes nothing, and a
    /// host that remembers a copy there doesn't start one in an empty folder either.
    func testAFolderWithoutItsMetaFileIsNotStartedAgain() async throws {
        let first = store(try await connect(passphrase: nil))
        _ = try await first.merge([record("setting-a")])
        let kept = FakeWebDAVServer.with { $0.files.removeValue(forKey: "/dav/DeepCut/deepcut.json") }
        let before = FakeWebDAVServer.with { $0.files.keys.sorted() }
        await XCTAssertThrows(WebDAVSyncError.metaFileMissing) { _ = try await self.connect(passphrase: nil) }
        XCTAssertEqual(FakeWebDAVServer.with { $0.files.keys.sorted() }, before)
        XCTAssertNotNil(kept)

        FakeWebDAVServer.reset()
        await XCTAssertThrows(WebDAVSyncError.copyMissing) {
            _ = try await WebDAVSyncStore.connect(
                to: self.account, passphrase: nil, rounds: 1000, protocolClasses: [FakeWebDAVServer.self], startsCopy: false
            )
        }
        XCTAssertTrue(FakeWebDAVServer.with { $0.files.isEmpty })
    }

    func testAFileSealedWithAnotherKeyIsAWrongPassphrase() async throws {
        let connection = try await connect()
        _ = try await store(connection).merge([record("setting-a")])
        let stranger = store(WebDAVConnection(storeID: connection.storeID, key: Data(repeating: 7, count: 32)))
        await XCTAssertThrows(SyncStoreError.wrongKey) { _ = try await stranger.changes(since: nil) }
        // Nor does it write over the copy's files, even as the first thing it does.
        let another = store(WebDAVConnection(storeID: connection.storeID, key: Data(repeating: 7, count: 32)))
        await XCTAssertThrows(SyncStoreError.wrongKey) { _ = try await another.merge([self.record("setting-a", "mine")]) }
    }

    /// A damaged file (a failed upload left empty, a partial write) is not a wrong passphrase
    /// and doesn't stop sync: it hands nothing over but says it was read whole, so every
    /// device sends its records of it again, and the next save writes it afresh, encrypted or
    /// plain.
    func testADamagedFileHandsNothingOverAndIsWrittenAfresh() async throws {
        for passphrase in ["open sesame", nil] {
            FakeWebDAVServer.reset()
            let connection = try await connect(passphrase: passphrase)
            let a = record("setting-a")
            _ = try await store(connection).merge([a])
            let group = store(connection).group(of: a.record)
            let path = "/dav/DeepCut/r4-\(group).\(passphrase == nil ? "json" : "bin")"
            FakeWebDAVServer.with { $0.put(path, Data("half a file".utf8)) }

            let laptop = store(connection)
            let fetched = try await laptop.changes(since: nil)
            XCTAssertTrue(fetched.bodies.isEmpty)
            XCTAssertEqual(fetched.wholeGroups, [group])
            // Written afresh by the next merge to it, over the damaged copy.
            _ = try await laptop.merge([a])
            let after = try await store(connection).changes(since: nil).bodies
            XCTAssertEqual(after, [a])
        }
    }

    /// A file served again from before (a backup put back) is read and handed over whole,
    /// not refused: what it lacks goes up again from the devices that have it.
    func testAFileServedAgainFromBeforeIsHandedOverWhole() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let a = record("setting-a")
        let group = phone.group(of: a.record)
        let b = try XCTUnwrap((1 ..< 5000).map { record("setting-\($0)") }.first { phone.group(of: $0.record) == group })
        _ = try await phone.merge([a])
        let path = "/dav/DeepCut/r4-\(group).bin"
        let old = try XCTUnwrap(FakeWebDAVServer.with { $0.files[path]?.data })
        let laptop = store(connection)
        let first = try await laptop.changes(since: nil)
        _ = try await phone.merge([b, record("setting-a", "second", at: 5)])
        _ = try await laptop.changes(since: first.cursor)

        FakeWebDAVServer.with { $0.put(path, old) }
        let served = try await laptop.changes(since: nil)
        XCTAssertEqual(served.bodies, [a])
        XCTAssertEqual(served.wholeGroups, [group])
    }

    /// A file of records gone from the listing (deleted by hand, a server put back from an
    /// older backup) is handed over whole, as the folder store does: what it held goes up again.
    func testAFileGoneFromTheListingIsHandedOverWhole() async throws {
        let connection = try await connect()
        let phone = store(connection)
        let a = record("setting-a")
        _ = try await phone.merge([a])
        let group = phone.group(of: a.record)
        let laptop = store(connection)
        let first = try await laptop.changes(since: nil)

        FakeWebDAVServer.with { $0.files["/dav/DeepCut/r4-\(group).bin"] = nil }
        let served = try await laptop.changes(since: first.cursor)
        XCTAssertEqual(served.wholeGroups, [group])
    }

    /// Files carry no number (stage 8): one a stage-6 or stage-7 build numbered is read as any
    /// other, and written again without its number.
    func testAFileStillNumberedIsReadAndWrittenWithoutItsNumber() async throws {
        let connection = try await connect(passphrase: nil)
        let phone = store(connection)
        let a = record("setting-a")
        _ = try await phone.merge([a])
        let path = "/dav/DeepCut/r4-\(phone.group(of: a.record)).json"
        let written = try XCTUnwrap(FakeWebDAVServer.with { $0.files[path]?.data })
        XCTAssertFalse(String(decoding: written, as: UTF8.self).contains("generation"))
        var numbered = String(decoding: written, as: UTF8.self)
        numbered = "{\"generation\":1790000000000," + numbered.dropFirst()
        FakeWebDAVServer.with { $0.put(path, Data(numbered.utf8)) }

        let laptop = store(connection)
        let fetched = try await laptop.changes(since: nil)
        XCTAssertEqual(fetched.bodies, [a])
        _ = try await laptop.merge([record("setting-a", "second", at: 5)])
        let after = try XCTUnwrap(FakeWebDAVServer.with { $0.files[path]?.data })
        XCTAssertFalse(String(decoding: after, as: UTF8.self).contains("generation"))
    }

    /// A sign-in written into the address is taken out of it: left in, the system answered a
    /// server's request for Basic with it over plain http, past the store's own rule Where no sign-in is given, it is the sign-in.
    func testASignInInTheAddressIsTakenOutOfIt() throws {
        let given = WebDAVAccount(folder: URL(string: "http://tester:s3cret@192.168.1.20/dav/")!, user: "", password: "")
        XCTAssertEqual(given.folder.absoluteString, "http://192.168.1.20/dav/")
        XCTAssertEqual(given.user, "tester")
        XCTAssertEqual(given.password, "s3cret")
        let named = WebDAVAccount(folder: URL(string: "https://someone:else@dav.example/dav/")!, user: "reader", password: "secret")
        XCTAssertEqual(named.folder.absoluteString, "https://dav.example/dav/")
        XCTAssertEqual(named.user, "reader")
        XCTAssertEqual(named.password, "secret")
    }

    /// A copy at a format past this build's is told it needs an update.
    func testACopyAtALaterFormatNeedsAnUpdate() async throws {
        let connection = try await connect()
        let metaPath = "/dav/DeepCut/deepcut.json"
        var meta = try WebDAVSyncStore.readMeta(try XCTUnwrap(FakeWebDAVServer.with { $0.files[metaPath]?.data }))
        XCTAssertEqual(meta.format, 3)
        meta.format = WebDAVSyncStore.format + 1
        let later = try JSONEncoder().encode(meta)
        FakeWebDAVServer.with { $0.put(metaPath, later) }
        await XCTAssertThrows(SyncStoreError.needsUpdate) { _ = try await self.store(connection).changes(since: nil) }
        await XCTAssertThrows(SyncStoreError.needsUpdate) { _ = try await self.connect() }
    }

    // MARK: - Two libraries

    private func feed() -> ParsedFeed {
        ParsedFeed(
            title: "Alpha Show", author: nil, summary: nil, artworkURL: nil,
            episodes: (0 ..< 3).map { index in
                ParsedEpisode(
                    guid: "alpha-\(index)", title: "Alpha \(index)", description: "Description \(index)",
                    audioURL: "https://example.com/alpha-\(index).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                    duration: 1800, artworkURL: nil
                )
            }
        )
    }

    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [String] = []
        func add(_ report: SyncReport) {
            lock.withLock { kept.append(String(describing: report)) }
        }
        var all: [String] { lock.withLock { kept } }
    }

    private func device(_ connection: WebDAVConnection, reports: Reports? = nil) async throws -> (repository: PodcastRepository, transport: StoreSyncTransport) {
        let feed = feed()
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in feed })
        let transport = StoreSyncTransport(repository: repository, store: store(connection), pollEvery: nil) { report in
            reports?.add(report)
        }
        return (repository, transport)
    }

    private func episodes(_ repository: PodcastRepository) async throws -> [PodcastEpisode] {
        try await repository.loadEpisodes(EpisodeQuerySpec())
    }

    func testTwoLibrariesStayInStepThroughTheServer() async throws {
        let connection = try await connect()
        let phone = try await device(connection)
        let laptop = try await device(connection)

        _ = try await phone.repository.importShow(from: feedURL)
        let went = await phone.transport.syncOnce()
        XCTAssertTrue(went)
        await laptop.transport.syncOnce()
        let shows = try await laptop.repository.loadShows()
        XCTAssertEqual(shows.map(\.title), ["Alpha Show"])

        // Finished on the laptop: finished on the phone after a round each.
        let onLaptop = try await episodes(laptop.repository)
        let finished = try XCTUnwrap(onLaptop.first { $0.guid == "alpha-1" })
        try await laptop.repository.setPlayed(episodeID: finished.id, isPlayed: true)
        await laptop.transport.syncOnce()
        await phone.transport.syncOnce()
        let onPhone = try await episodes(phone.repository)
        XCTAssertEqual(onPhone.filter(\.state.isPlayed).map(\.guid), ["alpha-1"])

        // Settled: another round each writes nothing and reads no file.
        await laptop.transport.syncOnce()
        let before = FakeWebDAVServer.with { $0.requests.count }
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()
        let after = FakeWebDAVServer.with { $0.requests }
        XCTAssertEqual(after.count, before + 2)
        XCTAssertTrue(after.suffix(2).allSatisfy { $0.method == "PROPFIND" })

        // Unfollowed on the laptop: gone from the phone, which first saved it.
        try await laptop.repository.deleteShow(showID: try XCTUnwrap(shows.first).id)
        await laptop.transport.syncOnce()
        await phone.transport.syncOnce()
        let left = try await phone.repository.loadShows()
        XCTAssertTrue(left.isEmpty)
    }

    func testTheSameRecordChangedOnBothKeepsTheLaterAndBothAgree() async throws {
        let connection = try await connect()
        let phone = try await device(connection)
        let laptop = try await device(connection)
        _ = try await phone.repository.importShow(from: feedURL)
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()

        // Both mark the same episode before either hears of the other's.
        let phoneRows = try await episodes(phone.repository)
        let phoneEpisode = try XCTUnwrap(phoneRows.first { $0.guid == "alpha-0" })
        let laptopRows = try await episodes(laptop.repository)
        let laptopEpisode = try XCTUnwrap(laptopRows.first { $0.guid == "alpha-0" })
        try await phone.repository.setPlayed(episodeID: phoneEpisode.id, isPlayed: true)
        try await Task.sleep(for: .milliseconds(20))
        try await laptop.repository.setPlayed(episodeID: laptopEpisode.id, isPlayed: true)
        try await laptop.repository.setPlayed(episodeID: laptopEpisode.id, isPlayed: false)

        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()
        await phone.transport.syncOnce()

        // The laptop chose last: unplayed on both.
        let phoneNow = try await episodes(phone.repository).first { $0.guid == "alpha-0" }
        let laptopNow = try await episodes(laptop.repository).first { $0.guid == "alpha-0" }
        XCTAssertEqual(phoneNow?.state.isPlayed, false)
        XCTAssertEqual(laptopNow?.state.isPlayed, false)
    }

    func testASaveLostToAnotherDevicesWriteOfTheSameFileIsMergedInTheSameRound() async throws {
        let connection = try await connect()
        let phone = try await device(connection)
        let laptop = try await device(connection)
        _ = try await phone.repository.importShow(from: feedURL)
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()

        let phoneRows = try await episodes(phone.repository)
        let phoneEpisode = try XCTUnwrap(phoneRows.first { $0.guid == "alpha-2" })
        let laptopRows = try await episodes(laptop.repository)
        let laptopEpisode = try XCTUnwrap(laptopRows.first { $0.guid == "alpha-2" })
        try await phone.repository.setPlayed(episodeID: phoneEpisode.id, isPlayed: true)
        try await Task.sleep(for: .milliseconds(20))
        try await laptop.repository.setPlayed(episodeID: laptopEpisode.id, isPlayed: true)
        try await laptop.repository.setPlayed(episodeID: laptopEpisode.id, isPlayed: false)

        // The laptop has fetched and is about to write when the phone's whole round lands:
        // the laptop's save meets the phone's copy, which is merged there and then, the
        // laptop's later choice standing and going up in the same round.
        let phoneTransport = phone.transport
        let racing = StoreSyncTransport(
            repository: laptop.repository,
            store: InterruptedStore(store: store(connection)) { await phoneTransport.syncOnce() },
            pollEvery: nil
        )
        let went = await racing.syncOnce()
        XCTAssertTrue(went)
        await phone.transport.syncOnce()

        let phoneNow = try await episodes(phone.repository).first { $0.guid == "alpha-2" }
        let laptopNow = try await episodes(laptop.repository).first { $0.guid == "alpha-2" }
        XCTAssertEqual(phoneNow?.state.isPlayed, false)
        XCTAssertEqual(laptopNow?.state.isPlayed, false)
    }

    func testADeletedCopyTurnsSyncOffAndARefusedSignInIsReported() async throws {
        let connection = try await connect()
        let reports = Reports()
        let phone = try await device(connection, reports: reports)
        _ = try await phone.repository.importShow(from: feedURL)
        await phone.transport.syncOnce()

        FakeWebDAVServer.with { $0.expected = "Basic nobody" }
        let refused = await phone.transport.syncOnce()
        XCTAssertFalse(refused)
        XCTAssertEqual(reports.all.last, String(describing: SyncReport.state(.signInRefused)))

        FakeWebDAVServer.with { $0.expected = nil }
        try await store(connection).deleteEverything()
        // A copy whose meta file is missing for now (its deletion's marker taken away by
        // hand here) is a failed round.
        FakeWebDAVServer.with { $0.files["/dav/DeepCut/deepcut.json"] = nil }
        let missing = await phone.transport.syncOnce()
        XCTAssertFalse(missing)
        XCTAssertEqual(reports.all.last, String(describing: SyncReport.state(.failed)))

        // Another copy started in its place is what turns sync off.
        _ = try await connect()
        let gone = await phone.transport.syncOnce()
        XCTAssertFalse(gone)
        XCTAssertEqual(reports.all.last, String(describing: SyncReport.disabled(.serverDataDeleted)))
        // The library is as it was.
        let shows = try await phone.repository.loadShows()
        XCTAssertEqual(shows.count, 1)
    }
}

/// A store another device gets to between this one's fetch and its first save.
private actor InterruptedStore: SyncStore {
    private let store: WebDAVSyncStore
    private var interruption: (@Sendable () async -> Void)?

    init(store: WebDAVSyncStore, interruption: @escaping @Sendable () async -> Void) {
        self.store = store
        self.interruption = interruption
    }

    func changes(since cursor: Data?) async throws -> SyncStoreFetch {
        try await store.changes(since: cursor)
    }

    func merge(_ bodies: [SyncBody]) async throws -> [SyncBody] {
        if let interruption {
            self.interruption = nil
            await interruption()
        }
        return try await store.merge(bodies)
    }

    func deleteEverything() async throws { try await store.deleteEverything() }
    nonisolated func group(of record: SyncRecordKey) -> String { store.group(of: record) }
}

private final class NoSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}

private func XCTAssertThrows<E: Error & Equatable>(
    _ expected: E, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void
) async {
    do {
        try await body()
        XCTFail("Nothing was thrown", file: file, line: line)
    } catch let error as E {
        XCTAssertEqual(error, expected, file: file, line: line)
    } catch {
        XCTFail("Threw \(error)", file: file, line: line)
    }
}
