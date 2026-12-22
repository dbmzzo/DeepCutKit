// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import XCTest
@testable import DeepCutKit

/// Up Next's hand-picked episodes on two devices kept in step through a folder: what was
/// picked and its order travel, what follows each device's own list does not.
final class UpNextSyncTests: XCTestCase {
    private let feedURL = "https://example.com/alpha.rss"
    private var folder: URL!

    private struct Device {
        var repository: PodcastRepository
        var transport: StoreSyncTransport
    }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "upnext-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func device(feedWorks: Bool = true) async throws -> Device {
        let feed = ParsedFeed(
            title: "Alpha Show", author: nil, summary: nil, artworkURL: nil,
            episodes: (0 ..< 6).map { index in
                ParsedEpisode(
                    guid: "alpha-\(index)", title: "Alpha \(index)", description: "",
                    audioURL: "https://example.com/alpha-\(index).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                    duration: 1800, artworkURL: nil
                )
            }
        )
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in
            guard feedWorks else { throw URLError(.notConnectedToInternet) }
            return feed
        })
        return Device(
            repository: repository,
            transport: StoreSyncTransport(repository: repository, store: FolderSyncStore(folder: folder), pollEvery: nil)
        )
    }

    /// Two devices with the show, in step.
    private func pair() async throws -> (phone: Device, laptop: Device) {
        let phone = try await device()
        let laptop = try await device()
        _ = try await phone.repository.importShow(from: feedURL)
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()
        return (phone, laptop)
    }

    private func id(_ guid: String, on device: Device) async throws -> Int64 {
        let rows = try await device.repository.loadEpisodes(EpisodeQuerySpec())
        return try XCTUnwrap(rows.first { $0.guid == guid }?.id, guid)
    }

    /// The hand-picked episodes by GUID, in order.
    private func picked(on device: Device) async throws -> [String] {
        let state = try await device.repository.playQueueState()
        var guids: [String] = []
        for id in state.handPicked {
            let episode = try await device.repository.loadEpisode(episodeID: id)
            guids.append(episode?.guid ?? "?")
        }
        return guids
    }

    private func settle(_ first: Device, _ second: Device) async {
        await first.transport.syncOnce()
        await second.transport.syncOnce()
        await first.transport.syncOnce()
    }

    func testWhatIsPickedAndItsOrderCross() async throws {
        let (phone, laptop) = try await pair()
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-1", on: phone)], atFront: false)
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-4", on: phone)], atFront: false)
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-2", on: phone)], atFront: true)
        await settle(phone, laptop)
        let there = try await picked(on: laptop)
        XCTAssertEqual(there, ["alpha-2", "alpha-1", "alpha-4"])

        // Reordered and one taken out on the laptop: so on the phone.
        let state = try await laptop.repository.playQueueState()
        _ = try await laptop.repository.reorderQueue(to: Array(state.handPicked.reversed()))
        _ = try await laptop.repository.dequeue(episodeIDs: [try await id("alpha-1", on: laptop)])
        await settle(laptop, phone)
        let back = try await picked(on: phone)
        XCTAssertEqual(back, ["alpha-4", "alpha-2"])

        // Cleared on the phone: empty on the laptop.
        try await phone.repository.clearQueue()
        await settle(phone, laptop)
        let cleared = try await picked(on: laptop)
        XCTAssertTrue(cleared.isEmpty)
    }

    func testWhatFollowsFromADevicesOwnListStaysItsOwn() async throws {
        let (phone, laptop) = try await pair()
        let following = [try await id("alpha-3", on: laptop), try await id("alpha-5", on: laptop)]
        _ = try await laptop.repository.database.setQueueFromSource(following)
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-0", on: phone)], atFront: false)
        // And one of the laptop's own following episodes is picked on the phone.
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-5", on: phone)], atFront: false)
        await settle(phone, laptop)

        let there = try await laptop.repository.playQueueState()
        let pickedThere = try await picked(on: laptop)
        XCTAssertEqual(pickedThere, ["alpha-0", "alpha-5"])
        XCTAssertEqual(there.fromSource, [following[0]])
        // The phone hears nothing of what follows on the laptop.
        let here = try await phone.repository.playQueueState()
        XCTAssertTrue(here.fromSource.isEmpty)
    }

    /// A finished entry is hidden, not taken out : marked unplayed on any
    /// device, it comes back in its place on both.
    func testAFinishedEpisodeLeavesBothAndComesBackOnBothWhenMarkedUnplayed() async throws {
        let (phone, laptop) = try await pair()
        let one = try await id("alpha-1", on: phone)
        _ = try await phone.repository.enqueue(episodeIDs: [one, try await id("alpha-2", on: phone)], atFront: false)
        await settle(phone, laptop)

        try await laptop.repository.setPlayed(episodeID: try await id("alpha-1", on: laptop), isPlayed: true)
        await settle(laptop, phone)
        let onPhone = try await picked(on: phone)
        let onLaptop = try await picked(on: laptop)
        XCTAssertEqual(onPhone, ["alpha-2"])
        XCTAssertEqual(onLaptop, ["alpha-2"])

        try await phone.repository.setPlayed(episodeID: one, isPlayed: false)
        await settle(phone, laptop)
        await settle(laptop, phone)
        let later = try await picked(on: phone)
        let laterThere = try await picked(on: laptop)
        XCTAssertEqual(later, ["alpha-1", "alpha-2"])
        XCTAssertEqual(laterThere, ["alpha-1", "alpha-2"])
    }

    /// Up Next is a stamped set: two devices' adds both stand, in one
    /// order on both, and a settled round writes nothing.
    func testChangedOnBothBothStandAndASettledRoundSendsNothing() async throws {
        let (phone, laptop) = try await pair()
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-1", on: phone)], atFront: false)
        try await Task.sleep(for: .milliseconds(20))
        _ = try await laptop.repository.enqueue(episodeIDs: [try await id("alpha-3", on: laptop)], atFront: false)
        await settle(phone, laptop)
        await settle(laptop, phone)
        let onPhone = try await picked(on: phone)
        let onLaptop = try await picked(on: laptop)
        XCTAssertEqual(Set(onPhone), ["alpha-1", "alpha-3"])
        XCTAssertEqual(onLaptop, onPhone)

        // Nothing left to say, and saying nothing changes no file.
        func stamps() throws -> [String: Date] {
            let files = try FileManager.default.contentsOfDirectory(
                at: folder.appending(path: "records4"), includingPropertiesForKeys: [.contentModificationDateKey]
            )
            return try Dictionary(uniqueKeysWithValues: files.map {
                ($0.lastPathComponent, try XCTUnwrap($0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate))
            })
        }
        let before = try stamps()
        await settle(phone, laptop)
        await settle(laptop, phone)
        XCTAssertEqual(try stamps(), before)
        let waiting = try await phone.repository.database.unsentSyncBodies().count
        XCTAssertEqual(waiting, 0)
    }

    func testAnEpisodeFromOutsideTheLibraryCrossesWithWhatItIsPlayedFrom() async throws {
        let (phone, laptop) = try await pair()
        let outside = EphemeralPreviewEpisode.make(
            feedURL: "https://example.com/other.rss", guid: "other-1", title: "From Elsewhere", showTitle: "Other Show",
            episodeDescription: "", audioURL: "https://example.com/other-1.mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_500_000), duration: 900,
            episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
        _ = try await phone.repository.enqueue([outside], atFront: false)
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-0", on: phone)], atFront: false)
        await settle(phone, laptop)

        // On the laptop it is a row made from its snapshot, of a show that isn't followed.
        let state = try await laptop.repository.playQueueState()
        let first = try XCTUnwrap(state.handPicked.first)
        XCTAssertGreaterThan(first, 0)
        let arrived = try await laptop.repository.loadEpisode(episodeID: first)
        XCTAssertEqual(arrived?.previewFeedURL, "https://example.com/other.rss")
        XCTAssertEqual(arrived?.title, "From Elsewhere")
        XCTAssertEqual(arrived?.audioURL, "https://example.com/other-1.mp3")
        XCTAssertEqual(arrived?.showTitle, "Other Show")
        let all = try await picked(on: laptop)
        XCTAssertEqual(all, ["other-1", "alpha-0"])
    }

    func testAnEpisodeOfAShowNotHereYetWaitsAndIsNotLostToAnEditMadeMeanwhile() async throws {
        let phone = try await device()
        // The tablet can't fetch the feed, so the show doesn't arrive with its record.
        let tablet = try await device(feedWorks: false)
        _ = try await phone.repository.importShow(from: feedURL)
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-1", on: phone)], atFront: false)
        await settle(phone, tablet)
        // drawn from the episode's snapshot meanwhile.
        let waiting = try await tablet.repository.playQueueState()
        XCTAssertEqual(waiting.handPicked.count, 1)

        // What the tablet puts up next meanwhile takes the phone's pick away nowhere, and the
        // pick shows on the tablet once its show does.
        let outside = EphemeralPreviewEpisode.make(
            feedURL: "https://example.com/other.rss", guid: "other-1", title: "From Elsewhere", showTitle: "Other Show",
            episodeDescription: "", audioURL: "https://example.com/other-1.mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_500_000), duration: 900,
            episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
        _ = try await tablet.repository.enqueue([outside], atFront: true)
        await settle(tablet, phone)
        let still = try await picked(on: phone)
        XCTAssertEqual(still, ["other-1", "alpha-1"])
    }

    func testAQueueMadeWhileSyncWasOffGoesUpWhenItComesOn() async throws {
        let (phone, laptop) = try await pair()
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-4", on: phone)], atFront: false)
        await settle(phone, laptop)
        let there = try await picked(on: laptop)
        XCTAssertEqual(there, ["alpha-4"])
    }

    func testItIsOneRecordAndAnEmptyQueueIsSentNotRemoved() async throws {
        let (phone, laptop) = try await pair()
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-1", on: phone)], atFront: false)
        await settle(phone, laptop)
        try await laptop.repository.clearQueue()
        let waiting = try await laptop.repository.database.unsentSyncBodies()
        XCTAssertEqual(waiting.map(\.record), [.upNext])
        XCTAssertEqual(waiting.first?.fields.values.map(\.value), [.bool(false)], "an entry taken out is a field, not a removal")
        await settle(laptop, phone)
        let here = try await picked(on: phone)
        XCTAssertTrue(here.isEmpty)
    }

    /// A store put back to an older copy of a record (a restore, a snapshot rolled back) does
    /// not move a device that has the newer one backwards.
    func testAnOlderCopyPutBackOnTheStoreIsNotTaken() async throws {
        let (phone, laptop) = try await pair()
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-1", on: phone)], atFront: false)
        await settle(phone, laptop)
        let file = folder.appending(path: "records4/\(SyncRecordKey.upNext.wireName).json")
        let older = try Data(contentsOf: file)

        try await Task.sleep(for: .milliseconds(20))
        _ = try await phone.repository.enqueue(episodeIDs: [try await id("alpha-2", on: phone)], atFront: false)
        await settle(phone, laptop)
        let before = try await picked(on: laptop)
        XCTAssertEqual(before, ["alpha-1", "alpha-2"])

        try older.write(to: file)
        await settle(laptop, phone)
        let onLaptop = try await picked(on: laptop)
        let onPhone = try await picked(on: phone)
        XCTAssertEqual(onLaptop, ["alpha-1", "alpha-2"])
        XCTAssertEqual(onPhone, ["alpha-1", "alpha-2"])
    }
    /// Finished episodes put up next on one device (which marks them unplayed there) are up
    /// next on the other, whatever order the store hands the records over in: the queue is
    /// applied after the listening states that unmark them.
    func testFinishedEpisodesPutUpNextCrossWhateverTheRecordsOrder() async throws {
        let (phone, laptop) = try await pair()
        let guids = (0 ..< 6).map { "alpha-\($0)" }
        for guid in guids {
            try await phone.repository.setPlayed(episodeID: try await id(guid, on: phone), isPlayed: true)
        }
        await settle(phone, laptop)
        for guid in guids {
            _ = try await laptop.repository.enqueue(episodeIDs: [try await id(guid, on: laptop)], atFront: false)
        }
        await settle(laptop, phone)
        await settle(phone, laptop)
        let onPhone = try await picked(on: phone)
        let onLaptop = try await picked(on: laptop)
        XCTAssertEqual(onLaptop, guids)
        XCTAssertEqual(onPhone, guids)
    }
}
