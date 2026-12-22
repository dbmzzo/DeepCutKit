// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if DEBUG
import Compression
import XCTest
@testable import DeepCutKit

// Deliberately local rather than reaching into the archive's own private helpers:
// a test that forces production code to widen its access has changed the thing it
// is meant to be checking. These also act as an independent implementation.
private extension Data {
    mutating func putUInt16LE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    mutating func putUInt32LE(_ value: UInt32) {
        for shift in stride(from: 0, through: 24, by: 8) {
            append(UInt8((value >> UInt32(shift)) & 0xFF))
        }
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | (UInt32(self[offset + $1]) << UInt32($1 * 8)) }
    }
}

private func crc32(_ data: Data) -> UInt32 {
    var checksum: UInt32 = 0xFFFF_FFFF
    for byte in data {
        checksum ^= UInt32(byte)
        for _ in 0..<8 {
            checksum = (checksum & 1) == 1 ? (checksum >> 1) ^ 0xEDB8_8320 : checksum >> 1
        }
    }
    return checksum ^ 0xFFFF_FFFF
}

final class DeepCutLibraryArchiveTests: XCTestCase {
    private func entry(_ name: String, _ text: String) -> DeepCutLibraryArchive.Entry {
        DeepCutLibraryArchive.Entry(filename: name, data: Data(text.utf8))
    }

    /// The compression method each entry was actually written with, read back out of
    /// the central directory. Writing is per-entry, so a test can't assume.
    private func methods(in archive: Data) -> [String: UInt16] {
        var result: [String: UInt16] = [:]
        let end = archive.count - 22
        let count = Int(archive.readUInt16LE(at: end + 10))
        var offset = Int(archive.readUInt32LE(at: end + 16))
        for _ in 0..<count {
            let method = archive.readUInt16LE(at: offset + 10)
            let nameLength = Int(archive.readUInt16LE(at: offset + 28))
            let extraLength = Int(archive.readUInt16LE(at: offset + 30))
            let commentLength = Int(archive.readUInt16LE(at: offset + 32))
            let nameStart = offset + 46
            let name = String(
                data: archive.subdata(in: nameStart..<(nameStart + nameLength)),
                encoding: .utf8
            )
            result[name ?? ""] = method
            offset = nameStart + nameLength + extraLength + commentLength
        }
        return result
    }

    // MARK: - Round trip

    func testRoundTripPreservesEveryEntryExactly() throws {
        let entries = [
            entry("subscriptions.opml", String(repeating: "<outline xmlUrl=\"https://example.com/a\"/>\n", count: 200)),
            entry("listening-data.json", String(repeating: "{\"episodeGUID\":\"abc\",\"positionSeconds\":12}", count: 500)),
            entry("custom-lists.json", "{\"format\":\"deepcut-lists\",\"version\":3}"),
        ]

        let archive = try DeepCutLibraryArchive.makeArchive(entries: entries)
        let read = try DeepCutLibraryArchive.readArchive(archive)

        XCTAssertEqual(read.count, entries.count)
        for original in entries {
            XCTAssertEqual(read[original.filename], original.data, original.filename)
        }
    }

    /// The point of the exercise: repetitive JSON like a real listening history has to
    /// come out dramatically smaller than it went in.
    func testRepetitiveContentIsDeflatedNotStored() throws {
        let payload = String(repeating: "{\"episodeGUID\":\"abc\",\"listenedSeconds\":42}", count: 2_000)
        let original = Data(payload.utf8)
        let archive = try DeepCutLibraryArchive.makeArchive(
            entries: [entry("listening-data.json", payload)]
        )

        XCTAssertEqual(methods(in: archive)["listening-data.json"], DeepCutLibraryArchive.deflateMethod)
        XCTAssertLessThan(archive.count, original.count / 4)
        XCTAssertEqual(try DeepCutLibraryArchive.readArchive(archive)["listening-data.json"], original)
    }

    /// Deflating incompressible bytes makes them bigger, so those fall back to stored
    /// rather than being written at a loss.
    func testIncompressibleContentFallsBackToStored() throws {
        var random = Data(count: 4_096)
        random.withUnsafeMutableBytes { buffer in
            for index in 0..<buffer.count {
                buffer[index] = UInt8.random(in: 0...255)
            }
        }

        let archive = try DeepCutLibraryArchive.makeArchive(
            entries: [DeepCutLibraryArchive.Entry(filename: "noise.bin", data: random)]
        )

        XCTAssertEqual(methods(in: archive)["noise.bin"], DeepCutLibraryArchive.storedMethod)
        XCTAssertEqual(try DeepCutLibraryArchive.readArchive(archive)["noise.bin"], random)
    }

    func testEmptyEntryIsStoredAndReadsBackEmpty() throws {
        let archive = try DeepCutLibraryArchive.makeArchive(
            entries: [DeepCutLibraryArchive.Entry(filename: "empty.json", data: Data())]
        )

        XCTAssertEqual(methods(in: archive)["empty.json"], DeepCutLibraryArchive.storedMethod)
        XCTAssertEqual(try DeepCutLibraryArchive.readArchive(archive)["empty.json"], Data())
    }

    // MARK: - Backward compatibility

    /// The reason the reader still accepts method 0: every backup written before
    /// compression existed is stored, and those files are sitting in people's iCloud
    /// Drive. This builds one by hand rather than trusting the current writer, which
    /// now deflates anything worth deflating.
    func testStoredArchivesWrittenBeforeCompressionStillImport() throws {
        let payload = Data(#"{"format":"deepcut-lists","version":3}"#.utf8)
        let name = Data("custom-lists.json".utf8)
        let checksum = crc32(payload)
        let size = UInt32(payload.count)

        var archive = Data()
        archive.putUInt32LE(0x0403_4B50)
        archive.putUInt16LE(20)
        archive.putUInt16LE(0x0800)
        archive.putUInt16LE(0)          // stored
        archive.putUInt16LE(0)
        archive.putUInt16LE(0)
        archive.putUInt32LE(checksum)
        archive.putUInt32LE(size)
        archive.putUInt32LE(size)
        archive.putUInt16LE(UInt16(name.count))
        archive.putUInt16LE(0)
        archive.append(name)
        archive.append(payload)

        var central = Data()
        central.putUInt32LE(0x0201_4B50)
        central.putUInt16LE(20)
        central.putUInt16LE(20)
        central.putUInt16LE(0x0800)
        central.putUInt16LE(0)          // stored
        central.putUInt16LE(0)
        central.putUInt16LE(0)
        central.putUInt32LE(checksum)
        central.putUInt32LE(size)
        central.putUInt32LE(size)
        central.putUInt16LE(UInt16(name.count))
        central.putUInt16LE(0)
        central.putUInt16LE(0)
        central.putUInt16LE(0)
        central.putUInt16LE(0)
        central.putUInt32LE(0)
        central.putUInt32LE(0)
        central.append(name)

        let centralOffset = UInt32(archive.count)
        archive.append(central)
        archive.putUInt32LE(0x0605_4B50)
        archive.putUInt16LE(0)
        archive.putUInt16LE(0)
        archive.putUInt16LE(1)
        archive.putUInt16LE(1)
        archive.putUInt32LE(UInt32(central.count))
        archive.putUInt32LE(centralOffset)
        archive.putUInt16LE(0)

        XCTAssertEqual(try DeepCutLibraryArchive.readArchive(archive)["custom-lists.json"], payload)
    }

    func testUnknownCompressionMethodIsRejected() throws {
        // Start from a valid archive and flip only the central directory's method.
        var archive = try DeepCutLibraryArchive.makeArchive(
            entries: [entry("custom-lists.json", "{}")]
        )
        let end = archive.count - 22
        let centralOffset = Int(archive.readUInt32LE(at: end + 16))
        archive[centralOffset + 10] = 99   // bzip2-ish; not something we write

        XCTAssertThrowsError(try DeepCutLibraryArchive.readArchive(archive)) { error in
            guard case DeepCutLibraryArchive.Error.unsupportedCompression = error else {
                return XCTFail("Expected unsupportedCompression, got \(error)")
            }
        }
    }

    func testEntryDeclaringMoreThanTheCapIsRejectedBeforeInflating() throws {
        // A real deflate bomb: 100 MB of zeros packed into about 100 KB, which would
        // inflate cleanly if nothing checked its declared size first.
        let unpacked = 100 * 1024 * 1024
        let archive = try XCTUnwrap(deflateBomb(filename: "listening-data.json", unpackedSize: unpacked))
        XCTAssertLessThan(archive.count, 1024 * 1024)

        XCTAssertThrowsError(try DeepCutLibraryArchive.readArchive(archive)) { error in
            guard case DeepCutLibraryArchive.Error.invalidArchive = error else {
                return XCTFail("Expected invalidArchive, got \(error)")
            }
        }
    }

    /// One deflated entry of `unpackedSize` zero bytes, with an honest header.
    private func deflateBomb(filename: String, unpackedSize: Int) -> Data? {
        let source = [UInt8](repeating: 0, count: unpackedSize)
        var packed = [UInt8](repeating: 0, count: unpackedSize / 100)
        let packedCount = compression_encode_buffer(&packed, packed.count, source, source.count, nil, COMPRESSION_ZLIB)
        guard packedCount > 0 else { return nil }
        let name = Data(filename.utf8)

        var archive = Data()
        archive.putUInt32LE(0x0403_4B50)
        archive.putUInt16LE(20)
        archive.putUInt16LE(0)
        archive.putUInt16LE(8)
        archive.putUInt32LE(0)  // time and date
        archive.putUInt32LE(0)  // checksum, which reading doesn't check
        archive.putUInt32LE(UInt32(packedCount))
        archive.putUInt32LE(UInt32(unpackedSize))
        archive.putUInt16LE(UInt16(name.count))
        archive.putUInt16LE(0)
        archive.append(name)
        archive.append(contentsOf: packed.prefix(packedCount))

        let centralOffset = archive.count
        archive.putUInt32LE(0x0201_4B50)
        archive.putUInt16LE(20)
        archive.putUInt16LE(20)
        archive.putUInt16LE(0)
        archive.putUInt16LE(8)
        archive.putUInt32LE(0)
        archive.putUInt32LE(0)
        archive.putUInt32LE(UInt32(packedCount))
        archive.putUInt32LE(UInt32(unpackedSize))
        archive.putUInt16LE(UInt16(name.count))
        archive.putUInt16LE(0)  // extra
        archive.putUInt16LE(0)  // comment
        archive.putUInt16LE(0)  // disk
        archive.putUInt16LE(0)  // internal attributes
        archive.putUInt32LE(0)  // external attributes
        archive.putUInt32LE(0)  // local header offset
        archive.append(name)
        let centralSize = archive.count - centralOffset

        archive.putUInt32LE(0x0605_4B50)
        archive.putUInt16LE(0)
        archive.putUInt16LE(0)
        archive.putUInt16LE(1)
        archive.putUInt16LE(1)
        archive.putUInt32LE(UInt32(centralSize))
        archive.putUInt32LE(UInt32(centralOffset))
        archive.putUInt16LE(0)
        return archive
    }

    func testEntryUnderTheCapIsAccepted() throws {
        let text = String(repeating: "{\"a\":1}", count: 500)
        let archive = try DeepCutLibraryArchive.makeArchive(entries: [entry("listening-data.json", text)])

        XCTAssertEqual(try DeepCutLibraryArchive.readArchive(archive)["listening-data.json"], Data(text.utf8))
    }

    // MARK: - Timestamps

    func testEntriesCarryTheModificationDateInMSDOSForm() throws {
        var components = DateComponents()
        components.year = 2026
        components.month = 10
        components.day = 17
        components.hour = 14
        components.minute = 35
        components.second = 44
        let instant = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: components))

        let archive = try DeepCutLibraryArchive.makeArchive(
            entries: [entry("custom-lists.json", "{}")],
            modifiedAt: instant
        )

        // Decode straight out of the central directory, the way an unzip would.
        let end = archive.count - 22
        let centralOffset = Int(archive.readUInt32LE(at: end + 16))
        let time = archive.readUInt16LE(at: centralOffset + 12)
        let date = archive.readUInt16LE(at: centralOffset + 14)

        XCTAssertEqual(Int(date >> 9) + 1980, 2026)
        XCTAssertEqual(Int((date >> 5) & 0xF), 10)
        XCTAssertEqual(Int(date & 0x1F), 17)
        XCTAssertEqual(Int(time >> 11), 14)
        XCTAssertEqual(Int((time >> 5) & 0x3F), 35)
        // Two-second resolution: 44 and 45 both store as 22.
        XCTAssertEqual(Int(time & 0x1F) * 2, 44)
    }

    /// The local header has to agree with the central directory, or tools report a
    /// mismatch even though the payload is fine.
    func testLocalHeaderTimestampMatchesTheCentralDirectory() throws {
        let archive = try DeepCutLibraryArchive.makeArchive(entries: [entry("a.json", "{}")])

        let end = archive.count - 22
        let centralOffset = Int(archive.readUInt32LE(at: end + 16))
        let localOffset = Int(archive.readUInt32LE(at: centralOffset + 42))

        XCTAssertEqual(archive.readUInt16LE(at: localOffset + 10), archive.readUInt16LE(at: centralOffset + 12))
        XCTAssertEqual(archive.readUInt16LE(at: localOffset + 12), archive.readUInt16LE(at: centralOffset + 14))
    }

    /// A date the DOS format cannot represent writes zeroes rather than wrapping into
    /// a nonsense year.
    func testDatesOutsideTheDOSRangeFallBackToZero() {
        let tooEarly = Date(timeIntervalSince1970: 0)   // 1970
        XCTAssertEqual(DeepCutLibraryArchive.dosTimestamp(for: tooEarly).time, 0)
        XCTAssertEqual(DeepCutLibraryArchive.dosTimestamp(for: tooEarly).date, 0)
    }
}
#endif

/// Backups and the Activity log keep the keys they were written with, from when following was
/// called subscribing.
final class FollowRenameStoredKeysTests: XCTestCase {
    func testAListBackupRowReadsAndWritesItsOlderKeys() throws {
        let json = #"{"title":"L","sortOption":"newestFirst","filterOption":"all","downloadedOnly":false,"showHidden":false,"searchText":"","subscribedOnly":true,"includesUnsubscribed":true,"unsubscribedShows":["k"]}"#
        let row = try JSONDecoder().decode(LibraryListsBackup.EpisodeListRow.self, from: Data(json.utf8))
        XCTAssertEqual(row.followedOnly, true)
        XCTAssertEqual(row.includesUnfollowed, true)
        XCTAssertEqual(row.unfollowedShows, ["k"])
        let written = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
        XCTAssertTrue(written.contains("\"subscribedOnly\""), written)
        XCTAssertTrue(written.contains("\"unsubscribedShows\""), written)
        XCTAssertFalse(written.contains("followedOnly"), written)
    }

    func testActivityEventsKeepTheirOlderKeys() throws {
        let old = try JSONDecoder().decode(ActivityEvent.self, from: Data(#"{"subscribed":{}}"#.utf8))
        XCTAssertEqual(old, .followed)
        let written = String(decoding: try JSONEncoder().encode(ActivityEvent.unfollowed), as: UTF8.self)
        XCTAssertTrue(written.contains("unsubscribed"), written)
    }
}
