// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// listening as day and show totals, Clear Listening History as a cut, and
/// the synced preferences and settings as `prefs` fields.
final class SyncListeningTests: XCTestCase {
    private let feedURL = "https://example.com/feed.rss"
    private var feedKey: String { FeedIdentity.key(for: feedURL) }
    private let start = Date(timeIntervalSince1970: 1_763_700_000)

    private func library(device: Int64) async throws -> PodcastDatabase {
        try await Self.library(device: device, feedURL: feedURL)
    }

    private static func library(device: Int64, feedURL: String) async throws -> PodcastDatabase {
        let db = try PodcastDatabase(preview: ())
        try await db.setSyncDeviceIDForTesting(device)
        _ = try await db.upsertFeed(feedURL: feedURL, feed: ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: [
            ParsedEpisode(guid: "a", title: "a", description: "", audioURL: "https://example.com/a.mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 3_600, artworkURL: nil)
        ]))
        return db
    }

    private func listen(_ db: PodcastDatabase, seconds: Double, at date: Date? = nil) async throws {
        let id = try await db.episodeID(feedURL: feedURL, episodeGUID: "a")
        let begun = date ?? start
        try await db.recordListeningSession(episodeID: try XCTUnwrap(id), startedAt: begun,
                                            endedAt: begun.addingTimeInterval(seconds), listenedSeconds: seconds, wasCompletion: false)
    }

    /// Hands every listening record (and the prefs) of `from` to `to`, as a store would.
    private func deliver(_ from: PodcastDatabase, to: PodcastDatabase) async throws {
        try await Self.deliver(from, to: to)
    }

    private static func deliver(_ from: PodcastDatabase, to: PodcastDatabase) async throws {
        var records: [SyncRecordKey] = [.history, .prefs]
        for kind in ["totals", "showtotals"] { records += try await from.allSyncFields(kind: kind).keys }
        for record in records {
            guard let body = try await from.syncBody(of: record) else { continue }
            try await to.mergeSyncBody(body, whole: false)
            try await to.projectSyncRecords([record])
        }
    }

    func testASessionCountsOnItsDayAndItsShowAndTheSessionStaysHere() async throws {
        let db = try await library(device: 1)
        try await listen(db, seconds: 90.4)
        try await listen(db, seconds: 30)
        let day = PodcastDatabase.syncListeningDay(start)
        let days = try await db.syncListeningDays()
        XCTAssertEqual(days, [day: 120])
        let shows = try await db.syncShowListening()
        XCTAssertEqual(shows, [feedKey: 120])
        // The show's time on the Listening screen is the show's total.
        let listening = try await db.loadShowListening()
        XCTAssertEqual(listening.first?.totalSeconds, 120)
    }

    func testTotalsAddUpAcrossDevicesAndAClearCutsThemEverywhere() async throws {
        let a = try await library(device: 1), b = try await library(device: 2)
        try await listen(a, seconds: 60)
        try await listen(b, seconds: 40)
        try await deliver(a, to: b)
        try await deliver(b, to: a)
        let sumA = try await a.syncListeningTotal(), sumB = try await b.syncListeningTotal()
        XCTAssertEqual(sumA, 100)
        XCTAssertEqual(sumB, 100)
        let showsB = try await b.syncShowListening()
        XCTAssertEqual(showsB[feedKey], 100)

        // b listens again before it hears of a's clear: those seconds go with the rest.
        try await a.clearListeningHistory()
        try await listen(b, seconds: 15)
        try await deliver(a, to: b)
        try await deliver(b, to: a)
        let clearedA = try await a.syncListeningTotal(), clearedB = try await b.syncListeningTotal()
        XCTAssertEqual(clearedA, 0)
        XCTAssertEqual(clearedB, 0)
        let sessions = try await a.syncRows("SELECT COUNT(*) FROM listen_sessions;") { sqlite3_column_int64($0, 0) }.first
        XCTAssertEqual(sessions, 0, "a's own sessions went with the clear")
        // Listening after the clear counts from nothing, on either device.
        try await listen(b, seconds: 20)
        try await listen(a, seconds: 5)
        try await deliver(a, to: b)
        try await deliver(b, to: a)
        let afterA = try await a.syncListeningTotal(), afterB = try await b.syncListeningTotal()
        XCTAssertEqual(afterA, 25)
        XCTAssertEqual(afterB, 25)
        let showsA = try await a.syncShowListening()
        XCTAssertEqual(showsA[feedKey], 25)
    }

    func testAClearWithNothingToClearWritesNothing() async throws {
        let db = try await library(device: 1)
        let cleared = try await db.syncClearListeningHistory()
        XCTAssertNil(cleared)
    }

    func testTheSummaryReadsEveryDevicesDaysAndThisDevicesSessions() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_763_700_000)
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        let sample = ListeningSample(episodeID: 1, showID: 1, startedAt: now.addingTimeInterval(-60), listenedSeconds: 50,
                                     wasCompletion: true, heardRanges: [])
        let summary = ListeningSummary.make(samples: [sample], period: .week, dayTotals: [today: 300, yesterday: 120],
                                            now: now, calendar: calendar)
        XCTAssertEqual(summary.totalSeconds, 420, "every device's time")
        XCTAssertEqual(summary.activeDayCount, 2)
        XCTAssertEqual(summary.buckets.first { $0.start == today }?.seconds, 300)
        XCTAssertEqual(summary.episodeCount, 1, "this device's sessions")
        XCTAssertEqual(summary.finishedCount, 1)
    }

    func testALibraryPreferenceIsAFieldAndItsRowTheProjection() async throws {
        let a = try await library(device: 1), b = try await library(device: 2)
        try await a.saveLibraryPreference(key: PodcastDatabase.showsSortOptionPrefKey, value: "title")
        let field = try await a.syncField(.prefs, PodcastDatabase.showsSortOptionPrefKey)?.value
        XCTAssertEqual(field, .string("title"))
        var mismatches = try await a.syncPrefsProjectionMismatches()
        XCTAssertEqual(mismatches, [])
        // Another device takes it, into its table.
        try await deliver(a, to: b)
        let onB = try await b.loadLibraryPreference(key: PodcastDatabase.showsSortOptionPrefKey)
        XCTAssertEqual(onB, "title")
        // A removal is a field too.
        try await b.deleteLibraryPreference(key: PodcastDatabase.showsSortOptionPrefKey)
        try await deliver(b, to: a)
        let gone = try await a.loadLibraryPreference(key: PodcastDatabase.showsSortOptionPrefKey)
        XCTAssertNil(gone)
        mismatches = try await a.syncPrefsProjectionMismatches()
        XCTAssertEqual(mismatches, [])
        // The device's own keys stay rows alone.
        try await a.saveLibraryPreference(key: PodcastDatabase.removedDefaultListsPrefKey, value: "latest")
        let own = try await a.syncField(.prefs, PodcastDatabase.removedDefaultListsPrefKey)
        XCTAssertNil(own)
    }

    func testASyncedPreferenceWrittenOutsideAnOperationIsRefused() async throws {
        let db = try await library(device: 1)
        do {
            try await db.syncRun("INSERT INTO library_prefs (key, value) VALUES ('shows.sortOption', 'title');")
            XCTFail("the guard let it through")
        } catch {}
        try await db.syncRun("INSERT OR REPLACE INTO library_prefs (key, value) VALUES ('lists.defaults.seeded', '1');")
    }

    func testALibraryFromBeforeKeepsItsPreferences() async throws {
        let db = try await library(device: 1)
        try await db.saveLibraryPreference(key: PodcastDatabase.showsFilterOptionPrefKey, value: "unplayed")
        try await db.forgetSyncPrefsSeedForTesting()
        let prefs = try await db.syncPrefs()
        XCTAssertEqual(prefs[PodcastDatabase.showsFilterOptionPrefKey], .string("unplayed"))
        let field = try await db.syncField(.prefs, PodcastDatabase.showsFilterOptionPrefKey)
        XCTAssertEqual(field?.stamp, SyncStamp(hlc: 1, device: 0), "seeded under anything written since")
    }

    func testSettingsAreFieldsAndTravel() async throws {
        let a = try await library(device: 1), b = try await library(device: 2)
        let title = try PropertyListSerialization.data(fromPropertyList: "Pods", format: .binary, options: 0)
        let rate = try PropertyListSerialization.data(fromPropertyList: 1.5, format: .binary, options: 0)
        let next = try PropertyListSerialization.data(fromPropertyList: true, format: .binary, options: 0)
        try await a.setSyncSetting(key: SyncedSettings.Key.libraryTitle, value: title)
        try await a.setSyncSetting(key: SyncedSettings.Key.playbackRate, value: rate)
        try await a.setSyncSetting(key: SyncedSettings.Key.continuesToNextEpisode, value: next)
        // Seeding never overwrites a field.
        let other = try PropertyListSerialization.data(fromPropertyList: "Other", format: .binary, options: 0)
        try await a.seedSyncSetting(key: SyncedSettings.Key.libraryTitle, value: other)
        try await deliver(a, to: b)
        let settings = try await b.syncSettings()
        func value(_ key: String) throws -> Any? {
            try settings[key].map { try PropertyListSerialization.propertyList(from: $0, format: nil) }
        }
        XCTAssertEqual(try value(SyncedSettings.Key.libraryTitle) as? String, "Pods")
        XCTAssertEqual(try value(SyncedSettings.Key.playbackRate) as? Double, 1.5)
        XCTAssertEqual(try value(SyncedSettings.Key.continuesToNextEpisode) as? Bool, true)
        // Not in the library's preferences table.
        let row = try await b.loadLibraryPreference(key: SyncedSettings.Key.libraryTitle)
        XCTAssertNil(row)
    }

    @MainActor
    func testSyncedSettingsSeedApplyAndMirror() async throws {
        let a = try await Self.library(device: 1, feedURL: "https://example.com/feed.rss")
        let b = try await Self.library(device: 2, feedURL: "https://example.com/feed.rss")
        let suite = "synced-settings-\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suite + "a"))
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suite + "b"))
        defer {
            defaultsA.removePersistentDomain(forName: suite + "a")
            defaultsB.removePersistentDomain(forName: suite + "b")
        }
        defaultsA.set("Mine", forKey: SyncedSettings.Key.libraryTitle)
        let settingsA = SyncedSettings(defaults: defaultsA), settingsB = SyncedSettings(defaults: defaultsB)
        await settingsA.attach(to: a)
        await settingsB.attach(to: b)
        try await Self.deliver(a, to: b)
        await settingsB.applyMirrored(from: b)
        XCTAssertEqual(defaultsB.string(forKey: SyncedSettings.Key.libraryTitle), "Mine")
        // A change on b is written and reaches a.
        defaultsB.set("Ours", forKey: SyncedSettings.Key.libraryTitle)
        let mirrored = await settingsB.mirrorChanges(into: b)
        XCTAssertTrue(mirrored)
        try await Self.deliver(b, to: a)
        await settingsA.applyMirrored(from: a)
        XCTAssertEqual(defaultsA.string(forKey: SyncedSettings.Key.libraryTitle), "Ours")
    }

    /// A show's own speed is a field of its record: set on one device it is the other's, taken
    /// away it is gone there too, and a speed a device held before speeds synced gives way to
    /// one written since.
    func testAShowsOwnSpeedSyncs() async throws {
        let a = try await library(device: 1), b = try await library(device: 2)
        let record = SyncRecordKey.show(feedKey: feedKey)
        func showID(_ db: PodcastDatabase) async throws -> Int64 {
            let id = try await db.showID(feedURL: feedURL)
            return try XCTUnwrap(id)
        }
        func hand(_ from: PodcastDatabase, to: PodcastDatabase) async throws {
            let body = try await from.syncBody(of: record)
            try await to.mergeSyncBody(try XCTUnwrap(body), whole: false)
        }
        let idA = try await showID(a), idB = try await showID(b)

        // b held 2× from before speeds synced; a sets 1.3×, which is the later write.
        let seeded = try await b.syncShowSpeeds(seeding: [idB: 2])
        XCTAssertEqual(seeded, [idB: 2])
        try await a.syncSetShowSpeed(showID: idA, rate: 1.3)
        try await hand(a, to: b)
        let taken = try await b.syncShowSpeeds(seeding: [idB: 2])
        XCTAssertEqual(taken, [idB: 1.3], "the seeded speed gives way and is not seeded again")

        try await b.syncSetShowSpeed(showID: idB, rate: nil)
        try await hand(b, to: a)
        let cleared = try await a.syncShowSpeeds(seeding: [idA: 1.3])
        XCTAssertEqual(cleared, [:], "taken away elsewhere, it is not brought back from this device's copy")
    }
}
