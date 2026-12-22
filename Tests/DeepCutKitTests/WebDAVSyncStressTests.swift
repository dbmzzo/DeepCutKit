// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Two libraries changing things and syncing in the same instant, and a library of
/// thousands of records: against the fake server always, and against a real one when
/// `DEEPCUT_WEBDAV_TEST_URL`, `_USER` and `_PASSWORD` name a folder to use and clear.
final class WebDAVSyncStressTests: XCTestCase {
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
    }

    private struct Device {
        var name: String
        var repository: PodcastRepository
        var transport: StoreSyncTransport
    }

    override func setUp() {
        FakeWebDAVServer.reset()
    }

    private static let fakeAccount = WebDAVAccount(
        folder: URL(string: "https://dav.example/dav/DeepCut")!, user: "reader", password: "secret"
    )

    private var realAccount: WebDAVAccount? {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["DEEPCUT_WEBDAV_TEST_URL"].flatMap(URL.init(string:)) else { return nil }
        return WebDAVAccount(
            folder: address, user: environment["DEEPCUT_WEBDAV_TEST_USER"] ?? "",
            password: environment["DEEPCUT_WEBDAV_TEST_PASSWORD"] ?? ""
        )
    }

    private func feed(_ count: Int) -> ParsedFeed {
        ParsedFeed(
            title: "Alpha Show", author: nil, summary: nil, artworkURL: nil,
            episodes: (0 ..< count).map { index in
                ParsedEpisode(
                    guid: "alpha-\(index)", title: "Alpha \(index)", description: "",
                    audioURL: "https://example.com/alpha-\(index).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_500_000_000 + index * 86_400)),
                    duration: 1800, artworkURL: nil
                )
            }
        )
    }

    private func device(_ name: String, episodes: Int, store: WebDAVSyncStore) async throws -> Device {
        let feed = feed(episodes)
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in feed })
        return Device(name: name, repository: repository, transport: StoreSyncTransport(repository: repository, store: store, pollEvery: nil))
    }

    /// Every episode by its GUID: finished or not, saved or not.
    private func portrait(_ device: Device, episodes: Int) async throws -> [String: String] {
        let rows = try await device.repository.loadEpisodes(EpisodeQuerySpec(page: EpisodeQuerySpec.Page(limit: episodes + 10)))
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.guid, "\($0.state.isPlayed ? "finished" : "unplayed")\($0.isSaved ? " saved" : "")") })
    }

    private func ids(_ device: Device, episodes: Int) async throws -> [String: Int64] {
        let rows = try await device.repository.loadEpisodes(EpisodeQuerySpec(page: EpisodeQuerySpec.Page(limit: episodes + 10)))
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.guid, $0.id) })
    }

    private func twoWriters(
        episodes: Int, rounds: Int, perRound: Int, seed: UInt64, makeStore: () -> WebDAVSyncStore
    ) async throws {
        var random = Generator(state: seed)
        let phone = try await device("phone", episodes: episodes, store: makeStore())
        let laptop = try await device("laptop", episodes: episodes, store: makeStore())
        _ = try await phone.repository.importShow(from: "https://example.com/alpha.rss")
        let started = await phone.transport.syncOnce()
        XCTAssertTrue(started)
        let joined = await laptop.transport.syncOnce()
        XCTAssertTrue(joined)
        let phoneIDs = try await ids(phone, episodes: episodes)
        let laptopIDs = try await ids(laptop, episodes: episodes)
        XCTAssertEqual(laptopIDs.count, episodes)

        // What each episode must end as where only one device ever touched it.
        var lastChoice: [String: (device: String, finished: Bool)] = [:]
        var touchedByBoth: Set<String> = []
        for round in 0 ..< rounds {
            for (device, rowIDs) in [(phone, phoneIDs), (laptop, laptopIDs)] {
                let guids = (0 ..< perRound).map { _ in "alpha-\(Int.random(in: 0 ..< episodes, using: &random))" }
                let finished = Bool.random(using: &random)
                try await device.repository.setPlayed(episodeIDs: Set(guids).compactMap { rowIDs[$0] }, isPlayed: finished)
                for guid in Set(guids) {
                    if let earlier = lastChoice[guid], earlier.device != device.name { touchedByBoth.insert(guid) }
                    lastChoice[guid] = (device.name, finished)
                }
                // One a round is saved too, a second kind of record in the same files.
                if let guid = guids.first, let id = rowIDs[guid] {
                    try await device.repository.setEpisodeSaved(episodeID: id, isSaved: round % 2 == 0)
                }
            }
            // Both at once: each fetches, then writes files the other is writing.
            async let first = phone.transport.syncOnce()
            async let second = laptop.transport.syncOnce()
            let went = await (first, second)
            let phoneFailure = await phone.transport.lastFailure.map { String(describing: $0) } ?? "none"
            let laptopFailure = await laptop.transport.lastFailure.map { String(describing: $0) } ?? "none"
            XCTAssertTrue(went.0, "the phone's round \(round), seed \(seed): \(phoneFailure)")
            XCTAssertTrue(went.1, "the laptop's round \(round), seed \(seed): \(laptopFailure)")
        }
        // Settled in turn, each hears the other out.
        for _ in 0 ..< 3 {
            let a = await phone.transport.syncOnce()
            let b = await laptop.transport.syncOnce()
            XCTAssertTrue(a && b)
        }

        let onPhone = try await portrait(phone, episodes: episodes)
        let onLaptop = try await portrait(laptop, episodes: episodes)
        let differing = onPhone.filter { onLaptop[$0.key] != $0.value }.keys.sorted()
        XCTAssertTrue(differing.isEmpty, "seed \(seed): \(differing.count) differ, first \(differing.prefix(5).map { "\($0): phone \(onPhone[$0] ?? "-"), laptop \(onLaptop[$0] ?? "-")" })")
        // Nothing one device alone decided was lost on the way.
        for (guid, choice) in lastChoice where !touchedByBoth.contains(guid) {
            let expected = choice.finished ? "finished" : "unplayed"
            XCTAssertTrue(onPhone[guid]?.hasPrefix(expected) == true, "seed \(seed): \(guid) should be \(expected), is \(onPhone[guid] ?? "missing")")
        }
        // And a round with nothing to say writes nothing.
        let pending = try await phone.repository.database.unsentSyncBodies().count
        let pendingThere = try await laptop.repository.database.unsentSyncBodies().count
        XCTAssertEqual(pending + pendingThere, 0)
    }

    func testTwoDevicesWritingAtOnceEndUpAlike() async throws {
        let connection = try await WebDAVSyncStore.connect(
            to: Self.fakeAccount, passphrase: "open sesame", rounds: 1000, protocolClasses: [FakeWebDAVServer.self]
        )
        // One seed here, as the waits between tries make each a few seconds; the real
        // server's run is the longer one.
        for seed: UInt64 in [1] {
            FakeWebDAVServer.with { state in
                state.files = state.files.filter { $0.key.hasSuffix("deepcut.json") }
            }
            try await twoWriters(episodes: 120, rounds: 5, perRound: 25, seed: seed) {
                WebDAVSyncStore(account: Self.fakeAccount, connection: connection, protocolClasses: [FakeWebDAVServer.self])
            }
        }
        XCTAssertGreaterThan(FakeWebDAVServer.with { $0.refusals }, 0, "the two never met at a file")
    }

    func testTwoDevicesWritingAtOnceOnARealServer() async throws {
        guard let account = realAccount else { throw XCTSkip("No server named.") }
        let connection = try await WebDAVSyncStore.connect(to: account, passphrase: "open sesame")
        addTeardownBlock { try? await WebDAVSyncStore(account: account, connection: connection).deleteEverything() }
        try await twoWriters(episodes: 300, rounds: 6, perRound: 40, seed: 7) {
            WebDAVSyncStore(account: account, connection: connection)
        }
    }

    /// A library of thousands: the first upload, another device's first fetch, and a
    /// relaunch with nothing new, each timed and printed.
    func testALargeLibraryOnARealServer() async throws {
        guard let account = realAccount else { throw XCTSkip("No server named.") }
        let count = Int(ProcessInfo.processInfo.environment["DEEPCUT_WEBDAV_TEST_EPISODES"] ?? "") ?? 5000
        let connection = try await WebDAVSyncStore.connect(to: account, passphrase: "open sesame")
        addTeardownBlock { try? await WebDAVSyncStore(account: account, connection: connection).deleteEverything() }
        let clock = ContinuousClock()

        let phone = try await device("phone", episodes: count, store: WebDAVSyncStore(account: account, connection: connection))
        _ = try await phone.repository.importShow(from: "https://example.com/alpha.rss")
        let rowIDs = try await ids(phone, episodes: count)
        try await phone.repository.setPlayed(episodeIDs: Array(rowIDs.values.prefix(count * 4 / 5)), isPlayed: true)
        let waiting = try await phone.repository.database.unsentSyncBodies().count

        var went = true
        let upload = await clock.measure { went = await phone.transport.syncOnce() }
        XCTAssertTrue(went)

        let laptop = try await device("laptop", episodes: count, store: WebDAVSyncStore(account: account, connection: connection))
        let download = await clock.measure { went = await laptop.transport.syncOnce() }
        XCTAssertTrue(went)
        let onPhone = try await portrait(phone, episodes: count)
        let onLaptop = try await portrait(laptop, episodes: count)
        XCTAssertEqual(onLaptop, onPhone)
        XCTAssertEqual(onLaptop.values.filter { $0.hasPrefix("finished") }.count, count * 4 / 5)

        // The app opened again: a new transport and store over the same library.
        let relaunched = StoreSyncTransport(
            repository: phone.repository, store: WebDAVSyncStore(account: account, connection: connection), pollEvery: nil
        )
        let idle = await clock.measure { went = await relaunched.syncOnce() }
        XCTAssertTrue(went)
        let one = try XCTUnwrap(rowIDs["alpha-1"])
        try await phone.repository.setPlayed(episodeID: one, isPlayed: false)
        let small = await clock.measure { went = await relaunched.syncOnce() }
        XCTAssertTrue(went)

        print("LARGE LIBRARY: \(count) episodes, \(waiting) records waiting; first upload \(upload), another device's first fetch \(download), a relaunch with nothing new \(idle), one change \(small)")
    }
}
