// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

final class ArchiveConfigTests: XCTestCase {
    private func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    func testAFileIsReadWithItsShowsAndWhatEachKeeps() throws {
        let config = try ArchiveConfig.parse("""
        # What home keeps.
        interval: 6h
        keep: 20   # unless a show says

        shows:
          - feed: https://example.com/one.xml
            name: "One: The Show"   # for me
            keep: all
          - feed: https://example.com/two.xml#part
            since: 2024-01-31
          - https://example.com/three.xml
          # - feed: https://example.com/not-this.xml
          - name: Four
            feed: 'https://example.com/four.xml?token=a b'
            keep: 3
        since: 2020-06-01
        """)
        XCTAssertEqual(config.interval, 21600)
        XCTAssertEqual(config.shows, [
            .init(feed: "https://example.com/one.xml", name: "One: The Show", keep: .all, since: day(2020, 6, 1)),
            .init(feed: "https://example.com/two.xml#part", keep: .newest(20), since: day(2024, 1, 31)),
            .init(feed: "https://example.com/three.xml", keep: .newest(20), since: day(2020, 6, 1)),
            .init(feed: "https://example.com/four.xml?token=a b", name: "Four", keep: .newest(3), since: day(2020, 6, 1)),
        ])
    }

    func testTheFilesLimitsAreRead() throws {
        let config = try ArchiveConfig.parse("""
        max_speed: 5MB/s
        max_per_check: 50
        hours: 01:00-07:30
        min_free: 1.5 TB
        shows:
        """)
        XCTAssertEqual(config.maxSpeed, 5_000_000)
        XCTAssertEqual(config.maxPerCheck, 50)
        XCTAssertEqual(config.hours, .init(start: 60, end: 450))
        XCTAssertEqual(config.minFree, 1_500_000_000_000)
        XCTAssertEqual(try ArchiveConfig.parse("max_speed: 500kb\nhours: 22-6\nmin_free: 1000\nshows:\n"),
                       ArchiveConfig(maxSpeed: 500_000, hours: .init(start: 1320, end: 360), minFree: 1000))
        let none = try ArchiveConfig.parse("shows:\n")
        XCTAssertNil(none.maxSpeed)
        XCTAssertNil(none.maxPerCheck)
        XCTAssertNil(none.hours)
        XCTAssertNil(none.minFree)

        for bad in ["max_speed: fast", "max_speed: 0MB", "max_per_check: 0", "max_per_check: few", "hours: 1", "hours: 25-3",
                    "hours: 1:75-2", "hours: night", "min_free: lots", "min_free: -5GB"] {
            XCTAssertThrowsError(try ArchiveConfig.parse(bad + "\nshows:\n"), bad) {
                XCTAssertEqual(($0 as? ArchiveConfigError)?.line, 1, bad)
            }
        }
    }

    func testHoursMayRunThroughMidnight() {
        let day = ArchiveConfig.Hours(start: 60, end: 420)
        XCTAssertFalse(day.contains(minuteOfDay: 59))
        XCTAssertTrue(day.contains(minuteOfDay: 60))
        XCTAssertTrue(day.contains(minuteOfDay: 419))
        XCTAssertFalse(day.contains(minuteOfDay: 420))
        let night = ArchiveConfig.Hours(start: 1320, end: 360)
        XCTAssertTrue(night.contains(minuteOfDay: 1380))
        XCTAssertTrue(night.contains(minuteOfDay: 0))
        XCTAssertTrue(night.contains(minuteOfDay: 359))
        XCTAssertFalse(night.contains(minuteOfDay: 360))
        XCTAssertFalse(night.contains(minuteOfDay: 720))
        XCTAssertTrue(ArchiveConfig.Hours(start: 0, end: 0).contains(minuteOfDay: 720))

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertTrue(day.contains(Date(timeIntervalSince1970: 3 * 3600), calendar: calendar))
        XCTAssertFalse(day.contains(Date(timeIntervalSince1970: 12 * 3600), calendar: calendar))
    }

    func testTheLeastAFileCanBe() throws {
        let config = try ArchiveConfig.parse("shows:\n- https://example.com/feed.xml\n")
        XCTAssertEqual(config.shows, [.init(feed: "https://example.com/feed.xml")])
        XCTAssertNil(config.interval)
        XCTAssertEqual(try ArchiveConfig.parse("shows:\n").shows, [])
        XCTAssertEqual(try ArchiveConfig.parse("interval: 90\nshows:\n").interval, 90)
    }

    func testWhatCantBeReadIsRefusedWithItsLine() {
        func line(_ text: String) -> Int? {
            do {
                _ = try ArchiveConfig.parse(text)
                return nil
            } catch {
                return (error as? ArchiveConfigError)?.line
            }
        }
        XCTAssertEqual(line("show:\n  - a\n"), 1)
        XCTAssertEqual(line("shows:\n  - feed: a\n    kept: 3\n"), 3)
        XCTAssertEqual(line("shows:\n  - feed: a\n    keep: some\n"), 3)
        XCTAssertEqual(line("shows:\n  - feed: a\n    keep: 0\n"), 3)
        XCTAssertEqual(line("shows:\n  - feed: a\n    since: January\n"), 3)
        XCTAssertEqual(line("shows:\n  - feed: a\n    since: 2024-13-01\n"), 3)
        XCTAssertEqual(line("interval: soon\nshows:\n"), 1)
        XCTAssertEqual(line("shows:\n\t- feed: a\n"), 2)
        XCTAssertEqual(line("shows:\n  - feed: a\n - feed: b\n"), 3)
        XCTAssertEqual(line("  feed: a\n"), 1)
        XCTAssertEqual(line("shows: [a, b]\n"), 1)
        // Numbers past what a count holds, or none at all, are refused with their line, never
        // taken: a size too big for 64 bits once stopped the program.
        XCTAssertEqual(line("max_speed: 99999999999999999999GB\nshows:\n"), 1)
        XCTAssertEqual(line("shows:\nmin_free: 1e400TB\n"), 2)
        XCTAssertEqual(line("min_free: 20000000TB\nshows:\n"), 1)
        XCTAssertEqual(line("min_free: 99999999999999999999\nshows:\n"), 1)
        XCTAssertEqual(line("max_speed: 0.0001B\nshows:\n"), 1)
        XCTAssertEqual(line("max_speed: nanMB\nshows:\n"), 1)
        XCTAssertEqual(line("interval: 1e400d\nshows:\n"), 1)
        XCTAssertEqual(line("interval: infh\nshows:\n"), 1)
        XCTAssertEqual(line("interval: 400d\nshows:\n"), 1)
        XCTAssertEqual(line("max_per_check: 99999999999999999999\nshows:\n"), 1)
        XCTAssertEqual(line("keep: 99999999999999999999\nshows:\n"), 1)
        XCTAssertEqual(line("since: 99999999999999999999-01-01\nshows:\n"), 1)
        XCTAssertEqual(line("hours: 99999999999999999999-1\nshows:\n"), 1)
        XCTAssertEqual(try ArchiveConfig.parse("min_free: 900000TB\nshows:\n").minFree, 900_000_000_000_000_000)
        // The file as a whole: no shows at all, and a show with no feed.
        XCTAssertEqual(line("interval: 6h\n"), 0)
        XCTAssertEqual(line("shows:\n  - name: Nameless\n"), 0)
        XCTAssertEqual(
            ArchiveConfigError(line: 3, message: "keep is “all” or a number of episodes.").errorDescription,
            "Line 3: keep is “all” or a number of episodes."
        )
    }
}
