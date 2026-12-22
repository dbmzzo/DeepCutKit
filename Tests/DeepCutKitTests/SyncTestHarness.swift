// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import SQLite3
import XCTest
@testable import DeepCutKit

/// What the sync tests share: libraries kept in step through a folder (`StoreSyncTransport` over
/// `FolderSyncStore`), as `StoreSyncTransportTests` do, and the feeds, devices and readings they use.
class SyncTestHarness: XCTestCase {
    var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appending(path: "breaker-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - Harness

    struct Device {
        var name: String
        var repository: PodcastRepository
        var transport: StoreSyncTransport
        var database: PodcastDatabase { repository.database }
    }

    static func url(_ show: String) -> String { "https://example.com/\(show).rss" }

    static func feed(_ show: String, episodes: Int = 4) -> ParsedFeed {
        ParsedFeed(
            title: "Show \(show)", author: nil, summary: nil, artworkURL: nil,
            episodes: (0 ..< episodes).map { index in
                ParsedEpisode(
                    guid: "\(show)-\(index)", title: "\(show) \(index)", description: "",
                    audioURL: "https://example.com/\(show)-\(index).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                    duration: 1800, artworkURL: nil
                )
            }
        )
    }

    /// A library whose feeds are made up from their names; the shows in `failing` can't be
    /// fetched.
    func device(_ name: String, failing: Set<String> = [], store: (any SyncStore)? = nil) async throws -> Device {
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { url, _ in
            let show = url.deletingPathExtension().lastPathComponent
            guard !failing.contains(show) else { throw URLError(.notConnectedToInternet) }
            return Self.feed(show)
        })
        return Device(
            name: name,
            repository: repository,
            transport: StoreSyncTransport(repository: repository, store: store ?? FolderSyncStore(folder: folder), pollEvery: nil)
        )
    }

    @discardableResult
    func follow(_ device: Device, _ shows: String...) async throws -> [Int64] {
        var ids: [Int64] = []
        for show in shows { ids.append(try await device.repository.importShow(from: Self.url(show)).id) }
        return ids
    }

    func showID(_ device: Device, _ show: String) async throws -> Int64? {
        try await device.database.showID(feedURL: Self.url(show))
    }

    func episodeID(_ device: Device, _ guid: String) async throws -> Int64 {
        let show = String(guid.split(separator: "-").first ?? "")
        let id = try await device.database.episodeID(feedURL: Self.url(show), episodeGUID: guid)
        return try XCTUnwrap(id, "\(guid) on \(device.name)")
    }

    /// An episode of a show that isn't followed, as an audition hands it over.
    func audition(_ guid: String) -> PodcastEpisode {
        let show = String(guid.split(separator: "-").first ?? "")
        let index = Int(guid.split(separator: "-").last ?? "") ?? 0
        return EphemeralPreviewEpisode.make(
            feedURL: Self.url(show), guid: guid, title: "\(show) \(index)", showTitle: "Show \(show)",
            episodeDescription: "", audioURL: "https://example.com/\(guid).mp3",
            publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)), duration: 1800,
            episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
    }

    /// A list that holds only what is added to it, as New List… makes one.
    func newList(_ device: Device, _ title: String, shows: Set<Int64> = []) async throws -> Int64 {
        try await device.repository.saveEpisodeList(
            title: title, showID: nil, selectedShowIDs: shows, sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
    }

    /// A list by its title, or by its sync id written `#sync:<id>` (two lists of one title).
    func listID(_ device: Device, _ title: String) async throws -> Int64? {
        if title.hasPrefix("#sync:") {
            return try await device.database.syncRows("SELECT id FROM episode_lists WHERE sync_id = ?;", [.text(String(title.dropFirst(6)))]) {
                sqlite3_column_int64($0, 0)
            }.first
        }
        return try await device.database.syncRows("SELECT id FROM episode_lists WHERE title = ? ORDER BY sync_id;", [.text(title)]) {
            sqlite3_column_int64($0, 0)
        }.first
    }

    /// A list's hand-added members in order (library and held alike), by GUID; and the ones
    /// taken out by hand, sorted.
    func members(_ device: Device, _ title: String) async throws -> (included: [String], excluded: [String]) {
        guard let id = try await listID(device, title) else { return ([], ["<no list>"]) }
        let rows = try await device.database.syncRows("""
        SELECT e.guid, m.disposition FROM episode_list_members m JOIN episodes e ON e.id = m.episode_id
        WHERE m.list_id = ?1 ORDER BY m.position, e.guid;
        """, [.int(id)]) { (Self.text($0, 0), Self.text($0, 1)) }
        return (rows.filter { $0.1 != "excluded" }.map(\.0), rows.filter { $0.1 == "excluded" }.map(\.0).sorted())
    }

    func listShows(_ device: Device, _ title: String) async throws -> [String] {
        guard let id = try await listID(device, title) else { return ["<no list>"] }
        return try await device.database.syncRows("""
        SELECT s.feed_url FROM episode_list_shows ls JOIN shows s ON s.id = ls.show_id WHERE ls.list_id = ? ORDER BY s.feed_url;
        """, [.int(id)]) { Self.text($0, 0) }
    }

    func shows(_ device: Device) async throws -> [String] {
        try await device.database.syncRows("SELECT feed_url FROM shows WHERE is_subscribed = 1 ORDER BY feed_url;") { Self.text($0, 0) }
    }

    /// Up Next's hand-picked episodes, by GUID.
    func upNext(_ device: Device) async throws -> [String] {
        let state = try await device.repository.playQueueState()
        var guids: [String] = []
        for id in state.handPicked {
            guids.append(try await device.repository.loadEpisode(episodeID: id)?.guid ?? "?\(id)")
        }
        return guids
    }

    func saved(_ device: Device) async throws -> [String] {
        try await device.database.syncRows("SELECT guid FROM episodes WHERE is_saved = 1;") { Self.text($0, 0) }.sorted()
    }

    func finished(_ device: Device) async throws -> [String] {
        try await device.database.syncRows("""
        SELECT e.guid FROM listen_states ls JOIN episodes e ON e.id = ls.episode_id WHERE ls.is_played = 1;
        """) { Self.text($0, 0) }.sorted()
    }

    static func text(_ statement: OpaquePointer?, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    func sync(_ devices: Device...) async {
        for device in devices { await device.transport.syncOnce() }
    }

    /// Rounds enough for every change to reach everyone.
    func settle(_ devices: [Device], rounds: Int = 3) async {
        for _ in 0 ..< rounds {
            for device in devices { await device.transport.syncOnce() }
        }
    }

    /// The folder store's file of a record.
    func recordFile(_ record: SyncRecordKey) -> URL {
        folder.appending(path: "records4/\(record.wireName).json")
    }

    func listRecordName(_ device: Device, _ title: String) async throws -> String {
        let found = try await listID(device, title)
        let id = try XCTUnwrap(found)
        let syncID = try await device.database.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(id)]) {
            Self.text($0, 0)
        }.first
        return "list-" + (try XCTUnwrap(syncID))
    }

}
