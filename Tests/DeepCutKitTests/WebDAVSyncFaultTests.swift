// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Two and three libraries writing at once to a server that answers a share of requests
/// oddly (every status a server or a proxy in front of one might give, the connection lost,
/// a write made and then answered with an error, an answer with no ETag), then settling with
/// the server well again: all must agree, and nothing one device alone decided may be lost.
///
/// A handful of seeds run in the suite; `DEEPCUT_FAULT_SEEDS` ("1-500", "7,12") runs more,
/// and `DEEPCUT_FAULT_ROUNDS` sets the rounds each.
final class WebDAVSyncFaultTests: XCTestCase {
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
        var rowIDs: [String: Int64] = [:]
    }

    private static let account = WebDAVAccount(
        folder: URL(string: "https://dav.example/dav/DeepCut")!, user: "reader", password: "secret"
    )

    private var pause: Duration = .zero

    override func setUp() {
        FakeWebDAVServer.reset()
        pause = WebDAVSyncStore.retryPause
        WebDAVSyncStore.retryPause = .milliseconds(5)
    }

    override func tearDown() {
        WebDAVSyncStore.retryPause = pause
        FakeWebDAVServer.reset()
    }

    private static var seeds: [UInt64] {
        guard let text = ProcessInfo.processInfo.environment["DEEPCUT_FAULT_SEEDS"] else { return [1, 2, 3] }
        return text.split(separator: ",").flatMap { part -> [UInt64] in
            let ends = part.split(separator: "-").compactMap { UInt64($0.trimmingCharacters(in: .whitespaces)) }
            if ends.count == 2 { return Array(ends[0] ... ends[1]) }
            return ends
        }
    }

    private static var rounds: Int {
        Int(ProcessInfo.processInfo.environment["DEEPCUT_FAULT_ROUNDS"] ?? "") ?? 6
    }

    /// `DEEPCUT_FAULT_RATE` scales the shares of odd answers (1: 8% of reads, 12% of
    /// writes); `DEEPCUT_FAULT_STATUSES` ("404,500") limits what they are.
    private static var faults: FakeWebDAVServer.State.Faults {
        let environment = ProcessInfo.processInfo.environment
        let scale = Double(environment["DEEPCUT_FAULT_RATE"] ?? "") ?? 1
        var faults = FakeWebDAVServer.State.Faults(readRate: 0.08 * scale, writeRate: 0.12 * scale, dropsETag: 0.1 * min(scale, 1), random: 0)
        if let statuses = environment["DEEPCUT_FAULT_STATUSES"] {
            faults.statuses = statuses.split(separator: ",").compactMap { Int($0) }
        }
        if let after = environment["DEEPCUT_FAULT_AFTER"].flatMap(Double.init) { faults.afterWriting = after }
        return faults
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

    private func device(_ name: String, episodes: Int, connection: WebDAVConnection) async throws -> Device {
        let feed = feed(episodes)
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in feed })
        let store = WebDAVSyncStore(account: Self.account, connection: connection, protocolClasses: [FakeWebDAVServer.self])
        return Device(name: name, repository: repository, transport: StoreSyncTransport(repository: repository, store: store, pollEvery: nil))
    }

    private func rows(_ device: Device, episodes: Int) async throws -> [PodcastEpisode] {
        try await device.repository.loadEpisodes(EpisodeQuerySpec(page: EpisodeQuerySpec.Page(limit: episodes + 10)))
    }

    /// Every episode by its GUID: finished or not, saved or not.
    private func portrait(_ device: Device, episodes: Int) async throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try await rows(device, episodes: episodes).map {
            ($0.guid, "\($0.state.isPlayed ? "finished" : "unplayed")\($0.isSaved ? " saved" : "")")
        })
    }

    /// Fails the test, rather than hanging it, if `work` takes longer than `seconds`.
    private func withDeadline(_ seconds: Double, _ label: String, _ work: @escaping @Sendable () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { try await work(); return true }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); return false }
            let finished = try await group.next() ?? false
            group.cancelAll()
            if !finished { XCTFail("\(label) took longer than \(seconds) s") }
        }
    }

    /// One seed's run: `count` libraries, `rounds` rounds of each marking and saving at
    /// random and all syncing at once against a faulty server, then settling with it well.
    /// Returns what went wrong, empty when nothing did.
    private func run(seed: UInt64, devices count: Int, episodes: Int, rounds: Int, faults: FakeWebDAVServer.State.Faults) async throws -> [String] {
        FakeWebDAVServer.reset()
        var random = Generator(state: seed)
        let connection = try await WebDAVSyncStore.connect(
            to: Self.account, passphrase: seed % 2 == 0 ? nil : "open sesame", rounds: 1000, protocolClasses: [FakeWebDAVServer.self]
        )
        var devices: [Device] = []
        for index in 0 ..< count {
            devices.append(try await device("device \(index)", episodes: episodes, connection: connection))
        }
        _ = try await devices[0].repository.importShow(from: "https://example.com/alpha.rss")
        for device in devices {
            let went = await device.transport.syncOnce()
            guard went else { return ["seed \(seed): \(device.name) couldn't join"] }
        }
        for index in devices.indices {
            devices[index].rowIDs = Dictionary(uniqueKeysWithValues: try await rows(devices[index], episodes: episodes).map { ($0.guid, $0.id) })
            guard devices[index].rowIDs.count == episodes else { return ["seed \(seed): \(devices[index].name) has \(devices[index].rowIDs.count) episodes"] }
        }

        var lastChoice: [String: (device: String, finished: Bool)] = [:]
        var lastSave: [String: (device: String, on: Bool)] = [:]
        var touchedByMore: Set<String> = []
        var savedByMore: Set<String> = []
        var faults = faults
        faults.random = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        FakeWebDAVServer.with { $0.faults = faults }
        for round in 0 ..< rounds {
            for device in devices {
                let guids = Set((0 ..< 6).map { _ in "alpha-\(Int.random(in: 0 ..< episodes, using: &random))" })
                let finished = Bool.random(using: &random)
                try await device.repository.setPlayed(episodeIDs: guids.compactMap { device.rowIDs[$0] }, isPlayed: finished)
                for guid in guids {
                    if let earlier = lastChoice[guid], earlier.device != device.name { touchedByMore.insert(guid) }
                    lastChoice[guid] = (device.name, finished)
                }
                let guid = "alpha-\(Int.random(in: 0 ..< episodes, using: &random))"
                let on = Bool.random(using: &random)
                if let id = device.rowIDs[guid] {
                    try await device.repository.setEpisodeSaved(episodeID: id, isSaved: on)
                    if let earlier = lastSave[guid], earlier.device != device.name { savedByMore.insert(guid) }
                    lastSave[guid] = (device.name, on)
                }
            }
            // All at once, against a server that now and then answers oddly: rounds may fail.
            await withTaskGroup(of: Void.self) { group in
                for device in devices {
                    group.addTask { _ = await device.transport.syncOnce() }
                }
            }
            _ = round
        }
        let given = FakeWebDAVServer.with { state -> [String: Int] in
            let given = state.faults?.given ?? [:]
            state.faults = nil
            return given
        }
        var problems: [String] = []
        // Settled in turn with the server well: every round goes through, and each hears the
        // others out.
        for pass in 0 ..< 4 {
            for device in devices {
                if await !device.transport.syncOnce() {
                    let failure = await device.transport.lastFailure.map { String(describing: $0) } ?? "?"
                    problems.append("seed \(seed): \(device.name)'s settling round \(pass) failed: \(failure)")
                }
            }
        }
        let portraits = try await devices.asyncMap { try await self.portrait($0, episodes: episodes) }
        for (device, portrait) in zip(devices.dropFirst(), portraits.dropFirst()) {
            let differing = portraits[0].filter { portrait[$0.key] != $0.value }.keys.sorted()
            if !differing.isEmpty {
                problems.append("seed \(seed): \(devices[0].name) and \(device.name) differ on \(differing.count), first \(differing.prefix(4).map { "\($0): \(portraits[0][$0] ?? "-") / \(portrait[$0] ?? "-")" })")
            }
        }
        for (guid, choice) in lastChoice where !touchedByMore.contains(guid) {
            let expected = choice.finished ? "finished" : "unplayed"
            for (device, portrait) in zip(devices, portraits) where portrait[guid]?.hasPrefix(expected) != true {
                problems.append("seed \(seed): \(guid) was left \(expected) by \(choice.device) alone, is \(portrait[guid] ?? "missing") on \(device.name)")
            }
        }
        for (guid, choice) in lastSave where !savedByMore.contains(guid) {
            for (device, portrait) in zip(devices, portraits) where portrait[guid]?.hasSuffix(" saved") != choice.on {
                problems.append("seed \(seed): \(guid)'s save was left \(choice.on ? "on" : "off") by \(choice.device) alone, is \(portrait[guid] ?? "missing") on \(device.name)")
            }
        }
        for device in devices {
            let pending = try await device.repository.database.unsentSyncBodies().count
            if pending > 0 { problems.append("seed \(seed): \(device.name) still has \(pending) to send") }
        }
        if !problems.isEmpty {
            problems.append("seed \(seed): odd answers given: \(given.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: ", "))")
        }
        return problems
    }

    private func runSeeds(devices: Int) async throws {
        let seeds = Self.seeds
        let rounds = Self.rounds
        var failed: [UInt64] = []
        for seed in seeds {
            let box = ProblemBox()
            try await withDeadline(120, "seed \(seed)") {
                let found = try await self.run(
                    seed: seed, devices: devices, episodes: 40, rounds: rounds,
                    faults: Self.faults
                )
                await box.set(found)
            }
            let problems = await box.problems
            for problem in problems { XCTFail(problem) }
            if !problems.isEmpty { failed.append(seed) }
        }
        print("FAULT RUNS: \(devices) devices, \(seeds.count) seeds × \(rounds) rounds, failed: \(failed)")
    }

    /// A saved mark's first save that the server made but answered with an error (or whose
    /// answer never came) left the device believing the record had never reached the store.
    /// Taken off before the next round, its removal was dropped as for a record only this
    /// device had, so the copy on the server stood: every device, this one included once it
    /// read the file back, ended with the saved mark on (random fault runs, seed 14 and others).
    func testASaveTakenOffAfterASaveWhoseAnswerWasLostStaysOff() async throws {
        for status in [403, FakeWebDAVServer.State.Faults.transportError, 500, 503] {
            FakeWebDAVServer.reset()
            let connection = try await WebDAVSyncStore.connect(
                to: Self.account, passphrase: "open sesame", rounds: 1000, protocolClasses: [FakeWebDAVServer.self]
            )
            let phone = try await device("phone", episodes: 3, connection: connection)
            let laptop = try await device("laptop", episodes: 3, connection: connection)
            _ = try await phone.repository.importShow(from: "https://example.com/alpha.rss")
            let joined = await phone.transport.syncOnce()
            let laptopJoined = await laptop.transport.syncOnce()
            XCTAssertTrue(joined && laptopJoined)
            let phoneRows = try await rows(phone, episodes: 3)
            let id = try XCTUnwrap(phoneRows.first { $0.guid == "alpha-1" }?.id)

            try await phone.repository.setEpisodeSaved(episodeID: id, isSaved: true)
            // Every write of the round is made and answered oddly, the saved mark's file's among them.
            FakeWebDAVServer.with { $0.oddNext = Array(repeating: ("PUT", status, true), count: 50) }
            let failed = await phone.transport.syncOnce()
            FakeWebDAVServer.with { $0.oddNext = [] }
            XCTAssertFalse(failed, "\(status): the round whose write was answered oddly went through")
            try await phone.repository.setEpisodeSaved(episodeID: id, isSaved: false)
            for _ in 0 ..< 2 {
                let a = await phone.transport.syncOnce()
                let b = await laptop.transport.syncOnce()
                XCTAssertTrue(a && b)
            }
            let onPhone = try await portrait(phone, episodes: 3)
            let onLaptop = try await portrait(laptop, episodes: 3)
            XCTAssertEqual(onPhone["alpha-1"], "unplayed", "\(status): the phone")
            XCTAssertEqual(onLaptop["alpha-1"], "unplayed", "\(status): the laptop")
        }
    }

    func testTwoDevicesWritingAtOnceThroughOddAnswersEndUpAlike() async throws {
        try await runSeeds(devices: 2)
    }

    func testThreeDevicesWritingAtOnceThroughOddAnswersEndUpAlike() async throws {
        try await runSeeds(devices: 3)
    }
}

private actor ProblemBox {
    var problems: [String] = []
    func set(_ found: [String]) { problems = found }
}

private extension Array {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var mapped: [T] = []
        for element in self { mapped.append(try await transform(element)) }
        return mapped
    }
}
extension WebDAVSyncFaultTests: @unchecked Sendable {}
