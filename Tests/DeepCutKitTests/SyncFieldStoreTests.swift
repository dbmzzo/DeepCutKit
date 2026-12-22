// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Sync's core: the integer clock, values and
/// their one text, the one merge, the body codec, and the field store in the database with the
/// episode facts.
final class SyncFieldStoreTests: XCTestCase {
    private var folder: URL!
    private let now: Int64 = 1_763_700_000_000

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appending(path: "SyncFieldStoreTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func library(_ name: String = "a", device: Int64) async throws -> PodcastDatabase {
        let db = try PodcastDatabase(at: folder.appending(path: "\(name).sqlite"))
        try await db.setSyncDeviceIDForTesting(device)
        try await db.setSyncFieldNowForTesting(now)
        return db
    }

    // MARK: The clock

    func testTheClockIsMonotonicAndBoundedWhateverItsDeviceTimeDoes() {
        var rng = SeededGenerator(seed: 7)
        var clock = SyncHLC()
        var nowMs = now
        for _ in 0..<200_000 {
            let before = clock.last
            switch Int.random(in: 0..<6, using: &rng) {
            case 0: nowMs += Int64.random(in: 0...5, using: &rng)
            case 1: nowMs -= Int64.random(in: 0...(3 * SyncHLC.lead), using: &rng)
            case 2: nowMs += Int64.random(in: 0...(3 * SyncHLC.lead), using: &rng)
            case 3:
                let remote = Int64.random(in: 0...SyncStamp.ceiling, using: &rng)
                clock.observe(remote, nowMs: nowMs)
                XCTAssertLessThanOrEqual(clock.last, max(before, SyncHLC.bound(nowMs: nowMs)))
            default:
                let floor = Int64.random(in: 0...SyncStamp.ceiling, using: &rng)
                let s = clock.stamp(nowMs: nowMs, past: floor)
                XCTAssertGreaterThan(s, min(floor, SyncStamp.ceiling - 1))
                XCTAssertGreaterThan(clock.last, before)
                XCTAssertLessThanOrEqual(clock.last, max(before + 1, SyncHLC.bound(nowMs: nowMs)))
            }
            XCTAssertGreaterThanOrEqual(clock.last, before)
        }
    }

    func testThreeThousandStampsInOneMillisecondMoveTheCounterNotTheSeconds() {
        var clock = SyncHLC()
        var last: Int64 = 0
        for _ in 0..<3_000 {
            let s = clock.stamp(nowMs: now, past: 0)
            XCTAssertGreaterThan(s, last)
            last = s
        }
        XCTAssertEqual(last, now * 1000 + 2_999)
    }

    func testStampsAreSaneAndTheCeilingIsExactAsADouble() {
        XCTAssertEqual(SyncStamp.sane(-5), 0)
        XCTAssertEqual(SyncStamp.sane(.max), SyncStamp.ceiling)
        XCTAssertLessThan(SyncStamp.ceiling, Int64(1) << 53)
        XCTAssertEqual(Int64(Double(SyncStamp.ceiling - 1)), SyncStamp.ceiling - 1)
        var clock = SyncHLC()
        XCTAssertEqual(clock.stamp(nowMs: now, past: SyncStamp.ceiling), SyncStamp.ceiling, "the ceiling can't be passed; the device decides")
    }

    // MARK: Values, the merge and the body

    /// A date from the far future (a backup's, say) is the ceiling, not a trap.
    func testATimeFarPastTheCeilingBecomesTheCeiling() {
        XCTAssertEqual(PodcastDatabase.syncHLC(ofSeconds: 1e300), SyncStamp.ceiling)
        XCTAssertEqual(PodcastDatabase.syncHLC(ofSeconds: 1e13), SyncStamp.ceiling)
        XCTAssertEqual(PodcastDatabase.syncHLC(ofSeconds: -5), 0)
    }

    func testAValueHasOneTextAndReadsBackAsItself() throws {
        XCTAssertEqual(SyncValue.double(3), SyncValue.int(3))
        XCTAssertEqual(SyncValue.number(3.0).canonical, "3")
        XCTAssertEqual(SyncValue.number(.nan), .null)
        let values: [SyncValue] = [
            .null, .bool(true), .bool(false), .int(-12), .int(SyncStamp.ceiling), .double(1820.25), .double(1e-7),
            .string("Quote \" back\\slash \u{1} tab\t é 🎧"), .array([.int(1), .string("a"), .array([])]),
            .object(["b": .int(2), "a": .object(["z": .null])]), .stamp(SyncStamp(hlc: 1_763_700_000_123_004, device: 7))
        ]
        for value in values {
            XCTAssertEqual(try SyncValue.parse(value.canonical), value, value.canonical)
            XCTAssertEqual(try SyncValue.parse(value.canonical).canonical, value.canonical)
        }
        XCTAssertEqual(SyncValue.object(["b": .int(2), "a": .int(1)]).canonical, #"{"a":1,"b":2}"#)
        XCTAssertEqual(SyncValue.stamp(SyncStamp(hlc: 5, device: 2)).stampValue, SyncStamp(hlc: 5, device: 2))
    }

    func testTheMergeIsAJoin() {
        var rng = SeededGenerator(seed: 11)
        func field() -> SyncField {
            let values: [SyncValue] = [.bool(true), .bool(false), .int(3), .string("x")]
            return SyncField(value: values[Int.random(in: 0..<values.count, using: &rng)],
                             stamp: SyncStamp(hlc: Int64.random(in: 0...3, using: &rng), device: Int64.random(in: 1...2, using: &rng)))
        }
        func state() -> [String: SyncField] {
            var out: [String: SyncField] = [:]
            for name in ["a", "b", "c"] where Bool.random(using: &rng) { out[name] = field() }
            return out
        }
        for _ in 0..<20_000 {
            let (a, b, c) = (state(), state(), state())
            XCTAssertEqual(joinSyncFields(a, b), joinSyncFields(b, a))
            XCTAssertEqual(joinSyncFields(joinSyncFields(a, b), c), joinSyncFields(a, joinSyncFields(b, c)))
            XCTAssertEqual(joinSyncFields(a, a), a)
        }
    }

    func testABodyTravelsAsTheWireShapeAndBack() throws {
        let body = SyncBody(record: .episode(feedKey: "//host/feed?x=1", guid: "tag:é,2026:1"), fields: [
            "played": SyncField(value: .bool(true), stamp: SyncStamp(hlc: 1_763_700_000_123_004, device: 7)),
            "pos": SyncField(value: .number(1820), stamp: SyncStamp(hlc: 1_763_699_999_000_000, device: 3)),
            "cut": SyncField(value: .stamp(SyncStamp(hlc: 9, device: 1)), stamp: SyncStamp(hlc: 9, device: 1))
        ])
        let text = String(decoding: body.encoded(), as: UTF8.self)
        XCTAssertTrue(text.contains(#""played":[true,1763700000123004,7]"#), text)
        XCTAssertTrue(text.hasSuffix(#""v":4}"#), text)
        XCTAssertEqual(try SyncBody.decode(body.encoded()), body)
        XCTAssertEqual(body.record.wireName, SyncRecordKey.episode(feedKey: "//host/feed?x=1", guid: "tag:é,2026:1").wireName)
        XCTAssertNotEqual(body.record.wireName, SyncRecordKey.episode(feedKey: "//host/feed?x=1", guid: "other").wireName)

        XCTAssertThrowsError(try SyncBody.decode(Data(#"{"v":5,"r":["ep","f","g"],"f":{}}"#.utf8))) {
            XCTAssertEqual($0 as? SyncBody.DecodingError, .newerFormat(5))
        }
        XCTAssertThrowsError(try SyncBody.decode(Data(#"{"v":4,"r":["ep","f","g"],"f":{"x":[true,1]}}"#.utf8)))
        XCTAssertThrowsError(try SyncBody.decode(Data("not json".utf8)))
        let farOut = try SyncBody.decode(Data(#"{"v":4,"r":["show","f"],"f":{"sub":[true,99999999999999999,2]}}"#.utf8))
        XCTAssertEqual(farOut.fields["sub"]?.stamp.hlc, 99999999999999999, "decoding keeps the stamp as written")
        XCTAssertTrue(farOut.refusingFarFuture(nowMs: 1_763_700_000_000).fields.isEmpty,
                      "a field stamped more than a year past now is refused")
    }

    /// A stamp or device id from a store is bounded: a device id outside the range a library
    /// makes, or a negative stamp, is a malformed body.
    func testAStampOrDeviceFromAStoreIsBounded() throws {
        func decode(_ hlc: String, _ device: String) throws -> SyncBody {
            try SyncBody.decode(Data(#"{"v":4,"r":["show","f"],"f":{"sub":[true,\#(hlc),\#(device)]}}"#.utf8))
        }
        for (hlc, device) in [("5", "-1"), ("5", "\(Int64.max)"), ("5", "\(Int64(Int32.max) + 1)"), ("-1", "3"), ("\(Int64.min)", "3")] {
            XCTAssertThrowsError(try decode(hlc, device), "\(hlc)@\(device)") {
                guard case .malformed = $0 as? SyncBody.DecodingError else { return XCTFail("\($0)") }
            }
        }
        XCTAssertEqual(try decode("0", "0").fields["sub"]?.stamp, SyncStamp(hlc: 0, device: 0), "the legacy device is valid")
        XCTAssertEqual(try decode("5", "\(Int32.max)").fields["sub"]?.stamp.device, Int64(Int32.max))
    }

    /// iCloud's zone, once seen, is remembered so one found gone is known to have been deleted
    /// elsewhere; Reset Sync forgets it, as the zone may need making again after.
    func testTheZoneSeenMarkIsKeptAndResetSyncClearsIt() async throws {
        let db = try await library(device: 1)
        var seen = try await db.syncZoneSeen()
        XCTAssertFalse(seen)
        try await db.markSyncZoneSeen()
        try await db.markSyncZoneSeen()
        seen = try await db.syncZoneSeen()
        XCTAssertTrue(seen)
        try await db.resetSyncBookkeeping()
        seen = try await db.syncZoneSeen()
        XCTAssertFalse(seen)
    }

    /// A field a peer stamped more than a year past this device's time is malformed: it is
    /// never applied, and a write here doesn't have to pass it.
    func testAFieldStampedFarInTheFutureIsNeverApplied() async throws {
        let db = try await library(device: 3)
        let hostile = try SyncBody.decode(Data(
            #"{"v":4,"r":["ep","f","g"],"f":{"played":[true,\#(SyncStamp.ceiling),2147483647]}}"#.utf8
        ))
        let changed = try await db.mergeSyncBody(hostile, whole: false)
        XCTAssertFalse(changed)
        var facts = try await db.syncEpisodeFacts(feedKey: "f", guid: "g")
        XCTAssertFalse(facts.isPlayed, "a far-future field is not applied")
        let stamp = try await db.syncMarkPlayed(feedKey: "f", guid: "g", true)
        XCTAssertEqual(stamp?.hlc, now * 1000, "a write isn't put past a field it never took")
        try await db.mergeSyncBody(hostile, whole: true)
        facts = try await db.syncEpisodeFacts(feedKey: "f", guid: "g")
        XCTAssertTrue(facts.isPlayed)
        // Within a year it is read as any other.
        let near = SyncBody(record: .episode(feedKey: "f", guid: "g"), fields: [
            "played": SyncField(value: .bool(false), stamp: SyncStamp(hlc: (now + 300 * 86_400_000) * 1000, device: 9))
        ])
        try await db.mergeSyncBody(near, whole: false)
        facts = try await db.syncEpisodeFacts(feedKey: "f", guid: "g")
        XCTAssertFalse(facts.isPlayed)
    }

    // MARK: The field store

    func testEpisodeFactsAreWrittenStampedAndReadUnderTheShowsCut() async throws {
        let db = try await library(device: 1)
        let stamp = try await db.syncMarkPlayed(feedKey: "f", guid: "g", true)
        XCTAssertEqual(stamp, SyncStamp(hlc: now * 1000, device: 1))
        let unchanged = try await db.syncMarkPlayed(feedKey: "f", guid: "g", true)
        XCTAssertNil(unchanged, "nothing is written where it already reads so")
        try await db.syncSetSaved(feedKey: "f", guid: "g", true)
        try await db.syncRecordPlay(feedKey: "f", guid: "g", position: 61.5)
        let lastPlay = try await db.syncRecordPlay(feedKey: "f", guid: "g", position: 70)
        let heard = PodcastDatabase.syncSeconds(ofHLC: lastPlay.hlc)
        var facts = try await db.syncEpisodeFacts(feedKey: "f", guid: "g")
        XCTAssertEqual(facts, SyncEpisodeFacts(isPlayed: true, position: 70, isSaved: true, isHidden: false, playCount: 2,
                                               lastPlayed: heard), "when it was last heard is the latest play's stamp")

        try await db.syncFollow(feedKey: "f")
        try await db.syncUnfollow(feedKey: "f")
        facts = try await db.syncEpisodeFacts(feedKey: "f", guid: "g")
        XCTAssertEqual(facts, SyncEpisodeFacts(isSaved: true, playCount: 2, lastPlayed: heard),
                       "the cut hides the place and the finish; the saved mark, the play count and when it was heard stay")
        try await db.syncSetHidden(feedKey: "f", guid: "g", true)
        facts = try await db.syncEpisodeFacts(feedKey: "f", guid: "g")
        XCTAssertEqual(facts, SyncEpisodeFacts(isSaved: true, isHidden: true, playCount: 2, lastPlayed: heard),
                       "a write after the cut shows while the show is unfollowed")

        try await db.syncFollow(feedKey: "f")
        facts = try await db.syncEpisodeFacts(feedKey: "f", guid: "g")
        XCTAssertEqual(facts, SyncEpisodeFacts(isPlayed: true, position: 70, isSaved: true, isHidden: true, playCount: 2,
                                               lastPlayed: heard), "followed again, what the unfollow hid shows again")
    }

    func testAnUnfollowIsPutPastAFarAheadMarkItSaw() async throws {
        let fast = try await library("fast", device: 2)
        try await fast.setSyncFieldNowForTesting(now + 3 * SyncHLC.lead)
        try await fast.syncFollow(feedKey: "f")
        try await fast.syncMarkPlayed(feedKey: "f", guid: "g", true)

        let slow = try await library("slow", device: 1)
        for body in try await fast.unsentSyncBodies() { try await slow.mergeSyncBody(body, whole: false) }
        let clock = try await slow.syncFieldClock()
        XCTAssertEqual(clock.last, SyncHLC.bound(nowMs: now), "a fetched stamp moves the clock a day on, no further")
        let cut = try await slow.syncUnfollow(feedKey: "f")
        let mark = try await fast.syncField(.episode(feedKey: "f", guid: "g"), "played")
        XCTAssertGreaterThan(try XCTUnwrap(cut), try XCTUnwrap(mark).stamp)
        let facts = try await slow.syncEpisodeFacts(feedKey: "f", guid: "g")
        XCTAssertFalse(facts.isPlayed)
    }

    func testPlayCountsAreEachDevicesOwnAndAddUp() async throws {
        let a = try await library("a", device: 1)
        let b = try await library("b", device: 2)
        try await a.syncRecordPlay(feedKey: "f", guid: "g", position: 1)
        try await b.syncRecordPlay(feedKey: "f", guid: "g", position: 2)
        try await b.syncRecordPlay(feedKey: "f", guid: "g", position: 3)
        for body in try await a.unsentSyncBodies() { try await b.mergeSyncBody(body, whole: false) }
        for body in try await b.unsentSyncBodies() { try await a.mergeSyncBody(body, whole: false) }
        let countA = try await a.syncEpisodeFacts(feedKey: "f", guid: "g").playCount
        let countB = try await b.syncEpisodeFacts(feedKey: "f", guid: "g").playCount
        XCTAssertEqual(countA, 3)
        XCTAssertEqual(countB, 3)
        let stateA = try await a.allSyncFields()
        let stateB = try await b.allSyncFields()
        XCTAssertEqual(stateA, stateB)
    }

    func testWhatGoesUpIsWhatTheStoreIsntKnownToHold() async throws {
        let db = try await library(device: 1)
        try await db.syncMarkPlayed(feedKey: "f", guid: "g", true)
        try await db.syncSetSaved(feedKey: "f", guid: "g", true)
        var unsent = try await db.unsentSyncBodies()
        XCTAssertEqual(unsent.count, 1)
        XCTAssertEqual(Set(unsent[0].fields.keys), ["played", "saved"])
        let sentCopy = unsent[0]

        // The store takes it; then a saved mark is taken off before the answer is read.
        try await db.syncSetSaved(feedKey: "f", guid: "g", false)
        try await db.markSyncBodySent(sentCopy)
        unsent = try await db.unsentSyncBodies()
        XCTAssertEqual(unsent.map { Set($0.fields.keys) }, [["saved"]], "the later write keeps its mark to send")
        let saveOff = unsent[0]
        try await db.markSyncBodySent(saveOff)
        unsent = try await db.unsentSyncBodies()
        XCTAssertEqual(unsent, [])

        // The store is put back to the first copy: the newer save goes up again.
        try await db.mergeSyncBody(sentCopy, whole: true)
        unsent = try await db.unsentSyncBodies()
        XCTAssertEqual(unsent.map { Set($0.fields.keys) }, [["saved"]])
        try await db.markSyncBodySent(unsent[0])

        // The store loses the record's played field: a whole copy without it sends it again.
        let partial = SyncBody(record: sentCopy.record, fields: ["saved": saveOff.fields["saved"]!])
        let changed = try await db.mergeSyncBody(partial, whole: true)
        XCTAssertFalse(changed)
        unsent = try await db.unsentSyncBodies()
        XCTAssertEqual(unsent.map { Set($0.fields.keys) }, [["played"]])
    }

    func testTheDeviceAndItsClockAreKeptWithTheLibrary() async throws {
        let file = folder.appending(path: "kept.sqlite")
        let first = try PodcastDatabase(at: file)
        try await first.setSyncFieldNowForTesting(now)
        let device = try await first.syncDeviceID()
        let stamp = try await first.syncMarkPlayed(feedKey: "f", guid: "g", true)

        let again = try PodcastDatabase(at: file)
        try await again.setSyncFieldNowForTesting(now - SyncHLC.lead)
        let sameDevice = try await again.syncDeviceID()
        XCTAssertEqual(sameDevice, device)
        let later = try await again.syncMarkPlayed(feedKey: "f", guid: "g", false)
        XCTAssertGreaterThan(try XCTUnwrap(later), try XCTUnwrap(stamp), "opened again with its time set back, still later")
        let fresh = try PodcastDatabase(at: folder.appending(path: "fresh.sqlite"))
        let freshDevice = try await fresh.syncDeviceID()
        XCTAssertNotEqual(freshDevice, device)
    }

    /// A known kind with the wrong number of key parts is refused on the wire; one of a kind
    /// this build doesn't know is kept and inert, as before.
    func testARecordKeyOfTheWrongShapeIsRefused() throws {
        for key in [#"["list"]"#, #"["ep","x"]"#, #"["ep"]"#, #"["show"]"#, #"["show","a","b"]"#, #"["upnext","x"]"#,
                    #"["totals","1"]"#, #"["showtotals"]"#, #"["prefs","x"]"#, #"["history","x"]"#] {
            XCTAssertThrowsError(try SyncBody.decode(Data(#"{"v":4,"r":\#(key),"f":{}}"#.utf8)), key) {
                guard case .malformed? = $0 as? SyncBody.DecodingError else { return XCTFail("\($0)") }
            }
        }
        for key in [#"["list","id"]"#, #"["ep","f","g"]"#, #"["show","f"]"#, #"["upnext"]"#, #"["totals","1","2024-01-01"]"#,
                    #"["showtotals","1"]"#, #"["prefs"]"#, #"["history"]"#, #"["future","a","b","c"]"#] {
            XCTAssertNoThrow(try SyncBody.decode(Data(#"{"v":4,"r":\#(key),"f":{}}"#.utf8)), key)
        }
    }

    /// A row of the wrong shape already stored (by an earlier build, or one that got past a
    /// reader) is passed over, not indexed into.
    func testAStoredRecordKeyOfTheWrongShapeDoesNotTrapAReader() async throws {
        let db = try PodcastDatabase(preview: ())
        for record in ["list", "show", "ep", "ep\u{1F}x"] {
            try await db.syncRun(
                "INSERT INTO sync_fields (record, field, value, hlc, device, sent) VALUES (?, 'x', '1', 5, 1, 1);",
                [.text(record)]
            )
        }
        let lists = try await db.allSyncListFields()
        XCTAssertTrue(lists.isEmpty)
        try await db.projectSyncRecords([SyncRecordKey(kind: "show", parts: []), SyncRecordKey(kind: "ep", parts: ["x"])])
        try await db.projectSyncLists(nil)
    }
}

/// A small seeded generator (SplitMix64), so a failing run comes back the same.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
