// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Two libraries kept in step through a folder, with no CloudKit anywhere: the transport
/// and the store the package offers in iCloud's place.
final class StoreSyncTransportTests: XCTestCase {
    private let feedURL = "https://example.com/alpha.rss"
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appending(path: "sync-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A file of records that can't be read is not an absent one: saving over it would replace
    /// what other devices put in it.
    func testAFolderFileThatCannotBeReadIsNotWrittenOver() async throws {
        let store = FolderSyncStore(folder: folder)
        let record = SyncRecordKey.episode(feedKey: "k", guid: "g")
        func body(_ value: Bool, _ hlc: Int64) -> SyncBody {
            SyncBody(record: record, fields: ["played": SyncField(value: .bool(value), stamp: SyncStamp(hlc: hlc, device: 1))])
        }
        _ = try await store.merge([body(true, 5)])
        let file = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: folder.appending(path: FolderSyncStore.recordsFolderName), includingPropertiesForKeys: nil).first
        )
        let before = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        do {
            _ = try await store.merge([body(false, 9)])
            XCTFail("the save went over a file it could not read")
        } catch {}
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    /// A record a later build wrote is not a damaged one to write afresh: the store needs an
    /// update, and the file is left as it is.
    func testAFolderRecordOfALaterFormatIsNotWrittenOver() async throws {
        let store = FolderSyncStore(folder: folder)
        let record = SyncRecordKey.episode(feedKey: "k", guid: "g")
        let body = SyncBody(record: record, fields: ["played": SyncField(value: .bool(true), stamp: SyncStamp(hlc: 5, device: 1))])
        _ = try await store.merge([body])
        let file = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: folder.appending(path: FolderSyncStore.recordsFolderName), includingPropertiesForKeys: nil).first
        )
        let later = Data(#"{"v":99,"r":["ep","k","g"],"f":{}}"#.utf8)
        try later.write(to: file)

        do {
            _ = try await store.merge([body])
            XCTFail("the save went over a record of a later format")
        } catch SyncStoreError.needsUpdate {}
        XCTAssertEqual(try Data(contentsOf: file), later)
    }

    private func feed(episodes: Int = 3) -> ParsedFeed {
        ParsedFeed(
            title: "Alpha Show", author: nil, summary: nil, artworkURL: nil,
            episodes: (0 ..< episodes).map { index in
                ParsedEpisode(
                    guid: "alpha-\(index)", title: "Alpha \(index)", description: "Description \(index)",
                    audioURL: "https://example.com/alpha-\(index).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                    duration: 1800, artworkURL: nil
                )
            }
        )
    }

    private func device() throws -> (repository: PodcastRepository, transport: StoreSyncTransport) {
        let feed = feed()
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in feed })
        let transport = StoreSyncTransport(repository: repository, store: FolderSyncStore(folder: folder), pollEvery: nil)
        return (repository, transport)
    }

    private func episodes(_ repository: PodcastRepository) async throws -> [PodcastEpisode] {
        try await repository.loadEpisodes(EpisodeQuerySpec())
    }

    func testAFollowAndAFinishedMarkCrossTheFolder() async throws {
        let phone = try device()
        let laptop = try device()

        _ = try await phone.repository.importShow(from: feedURL)
        let ok = await phone.transport.syncOnce()
        XCTAssertTrue(ok)
        await laptop.transport.syncOnce()

        let shows = try await laptop.repository.loadShows()
        XCTAssertEqual(shows.map(\.title), ["Alpha Show"])
        let onLaptop = try await episodes(laptop.repository)
        XCTAssertEqual(onLaptop.count, 3)

        // Finished on the laptop: finished on the phone after a round each.
        let finished = try XCTUnwrap(onLaptop.first { $0.guid == "alpha-1" })
        try await laptop.repository.setPlayed(episodeID: finished.id, isPlayed: true)
        await laptop.transport.syncOnce()
        await phone.transport.syncOnce()

        let onPhone = try await episodes(phone.repository)
        XCTAssertEqual(onPhone.filter(\.state.isPlayed).map(\.guid), ["alpha-1"])
    }

    func testAnUnfollowCrossesAndARoundWithNothingNewSendsNothing() async throws {
        let phone = try device()
        let laptop = try device()
        let show = try await phone.repository.importShow(from: feedURL)
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()

        // Settled: another round each writes no file.
        func stamp() throws -> [String: Date] {
            let files = try FileManager.default.contentsOfDirectory(
                at: folder.appending(path: "records4"), includingPropertiesForKeys: [.contentModificationDateKey]
            )
            return try Dictionary(uniqueKeysWithValues: files.map {
                ($0.lastPathComponent, try XCTUnwrap($0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate))
            })
        }
        await phone.transport.syncOnce()
        let before = try stamp()
        await laptop.transport.syncOnce()
        await phone.transport.syncOnce()
        XCTAssertEqual(try stamp(), before)

        try await phone.repository.deleteShow(showID: show.id)
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()
        let left = try await laptop.repository.loadShows()
        XCTAssertTrue(left.isEmpty)
    }

    /// The device that first saved a show has not fetched its own save back when the other
    /// removes it: the removal still reaches it. (Found with the command-line tool.)
    func testAnUnfollowByTheOtherDeviceReachesTheOneThatFollowed() async throws {
        let phone = try device()
        let laptop = try device()
        _ = try await phone.repository.importShow(from: feedURL)
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()

        let onLaptop = try await laptop.repository.loadShows()
        try await laptop.repository.deleteShow(showID: try XCTUnwrap(onLaptop.first).id)
        await laptop.transport.syncOnce()
        await phone.transport.syncOnce()

        let left = try await phone.repository.loadShows()
        XCTAssertTrue(left.isEmpty)
    }

    func testTheSameRecordChangedOnBothKeepsTheLaterAndBothAgree() async throws {
        let phone = try device()
        let laptop = try device()
        _ = try await phone.repository.importShow(from: feedURL)
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()

        // Both mark the same episode before either hears of the other's.
        let phoneRows = try await episodes(phone.repository)
        let laptopRows = try await episodes(laptop.repository)
        let phoneEpisode = try XCTUnwrap(phoneRows.first { $0.guid == "alpha-0" })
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

    /// What the reader marked outlives the follow: a saved episode is kept when its
    /// show is unfollowed, as the same row, and is the show's own again when it is
    /// followed again. An episode with nothing kept goes with the show.
    func testASavedEpisodeIsKeptThroughAnUnfollow() async throws {
        let phone = try device()
        var show = try await phone.repository.importShow(from: feedURL)
        let listed = try await episodes(phone.repository)
        let marked = try XCTUnwrap(listed.first { $0.guid == "alpha-0" })
        try await phone.repository.setEpisodeSaved(episodeID: marked.id, isSaved: true)

        try await phone.repository.deleteShow(showID: show.id)
        var kept = try await phone.repository.database.unfollowedGroupEpisodes()
        XCTAssertEqual(kept.map(\.guid), ["alpha-0"])
        XCTAssertEqual(kept.first?.id, marked.id, "the same row")
        XCTAssertEqual(kept.first?.isSaved, true)
        XCTAssertEqual(kept.first?.previewFeedURL, feedURL)
        let rows = try await phone.repository.database.syncRows("SELECT COUNT(*) FROM episodes;") { sqlite3_column_int64($0, 0) }
        XCTAssertEqual(rows, [1], "the rest went with the show")

        show = try await phone.repository.importShow(from: feedURL)
        let again = try await episodes(phone.repository)
        let row = try XCTUnwrap(again.first { $0.guid == "alpha-0" })
        XCTAssertEqual(row.id, marked.id)
        XCTAssertTrue(row.isSaved)
        XCTAssertNil(row.previewFeedURL)
        kept = try await phone.repository.database.unfollowedGroupEpisodes()
        XCTAssertEqual(kept.map(\.guid), [])
    }

    /// The device following an unfollow writes no list field of its own: the reader's later
    /// untick on the device that unfollowed would be overwritten by the follower's newer stamp.
    func testFollowingAnUnfollowDoesNotOverwriteALaterEditToAList() async throws {
        let phone = try device()
        let laptop = try device()
        let show = try await phone.repository.importShow(from: feedURL)
        let listID = try await phone.repository.database.saveEpisodeList(
            title: "Keepers", showID: nil, selectedShowIDs: [show.id], sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()
        await phone.transport.syncOnce()

        try await phone.repository.deleteShow(showID: show.id)
        try await phone.repository.database.updateEpisodeListUnfollowedShows(id: listID, keys: [])
        await phone.transport.syncOnce()

        await laptop.transport.syncOnce()
        await laptop.transport.syncOnce()
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()

        let onPhone = try await phone.repository.database.loadEpisodeLists().first { $0.id == listID }
        XCTAssertEqual(onPhone?.unfollowedShowKeys ?? [], [])
        let onLaptop = try await laptop.repository.database.loadEpisodeLists().first { $0.title == "Keepers" }
        XCTAssertEqual(onLaptop?.unfollowedShowKeys ?? [], [])
    }

    /// The device following a follow writes no list field either: the held episodes it
    /// turns into members are already in the lists' fields, and a stamp of its own would sit
    /// over a later edit made on the device that followed.
    func testFollowingAFollowStampsNoListFieldAndKeepsALaterEdit() async throws {
        let phone = try device()
        let laptop = try device()
        let show = try await phone.repository.importShow(from: feedURL)
        let listID = try await phone.repository.database.saveEpisodeList(
            title: "Keepers", showID: nil, selectedShowIDs: [show.id], sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        let all = try await episodes(phone.repository)
        let kept = try XCTUnwrap(all.first { $0.guid == "alpha-0" })
        let other = try XCTUnwrap(all.first { $0.guid == "alpha-1" })
        _ = try await phone.repository.addEpisodesToList(listID: listID, episodeIDs: [kept.id, other.id])
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()
        await phone.transport.syncOnce()

        // Unfollowed on the phone and followed by the laptop: both hold the episodes by hand.
        try await phone.repository.deleteShow(showID: show.id)
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()
        await phone.transport.syncOnce()

        // Followed again on the phone, which spends the list's pick; before the laptop hears,
        // the laptop picks the show again (its own, later edit), and the phone edits the list too.
        _ = try await phone.repository.importShow(from: feedURL)
        let back = try await episodes(phone.repository)
        let dropped = try XCTUnwrap(back.first { $0.guid == "alpha-1" })
        try await phone.repository.removeEpisodeFromList(listID: listID, episodeID: dropped.id)
        let key = FeedIdentity.key(for: feedURL)
        let laptopList = try await laptop.repository.database.loadEpisodeLists().first { $0.title == "Keepers" }
        let laptopListID = try XCTUnwrap(laptopList).id
        try await laptop.repository.updateEpisodeListUnfollowedShows(id: laptopListID, keys: [])
        try await laptop.repository.updateEpisodeListUnfollowedShows(id: laptopListID, keys: [key])
        let laptopOwn = try await ownStamps(laptop.repository.database)
        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()

        func mine(_ db: PodcastDatabase) async throws -> [String: String] {
            let shapes = try await db.syncListTableShapes().filter { !$0.key.hasPrefix("system:") }
            return try XCTUnwrap(shapes.first).value.shape.members
        }
        let followed = try await ownStamps(laptop.repository.database)
        XCTAssertEqual(followed, laptopOwn, "the follower stamped list fields")

        await phone.transport.syncOnce()
        await laptop.transport.syncOnce()
        let onPhone = try await mine(phone.repository.database)
        let onLaptop = try await mine(laptop.repository.database)
        XCTAssertEqual(onLaptop, onPhone)
        let element = PodcastDatabase.syncListElement(feedKey: FeedIdentity.key(for: feedURL), guid: "alpha-1")
        XCTAssertEqual(onLaptop[element], "out")
    }

    /// Every list field this device stamped, with the stamp.
    private func ownStamps(_ db: PodcastDatabase) async throws -> [String: SyncStamp] {
        let device = try await db.syncDeviceID()
        var out: [String: SyncStamp] = [:]
        for (record, fields) in try await db.allSyncFields(kind: "list") {
            for (name, field) in fields where field.stamp.device == device { out[record.storageKey + "/" + name] = field.stamp }
        }
        return out
    }

    /// A cancelled poll loop makes no further round: the sleep's cancel was swallowed and a
    /// round ran after the reader turned sync off.
    func testNoRoundRunsAfterStop() async throws {
        let parsed = feed()
        let store = CountingStore(base: FolderSyncStore(folder: folder))
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in parsed })
        let transport = StoreSyncTransport(repository: repository, store: store, pollEvery: .milliseconds(50))
        await transport.start()
        try await Task.sleep(for: .milliseconds(10))
        await transport.stop()
        let atStop = store.fetches
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(store.fetches, atStop)
    }
}

private final class CountingStore: SyncStore, @unchecked Sendable {
    let base: FolderSyncStore
    private let lock = NSLock()
    private var count = 0
    init(base: FolderSyncStore) { self.base = base }
    var fetches: Int { lock.withLock { count } }
    func changes(since cursor: Data?) async throws -> SyncStoreFetch {
        lock.withLock { count += 1 }
        return try await base.changes(since: cursor)
    }
    func merge(_ bodies: [SyncBody]) async throws -> [SyncBody] { try await base.merge(bodies) }
    func deleteEverything() async throws { try await base.deleteEverything() }
}
