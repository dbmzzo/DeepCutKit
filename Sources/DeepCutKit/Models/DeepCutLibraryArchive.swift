// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(Compression)
import Compression
#endif
import Foundation

public enum DeepCutLibraryArchive: Sendable {
    /// The file name inside backups: `subscriptions.opml`, from when following was called subscribing.
    nonisolated static let followsFilename = "subscriptions.opml"
    nonisolated static let listeningDataFilename = "listening-data.json"
    nonisolated static let customListsFilename = "custom-lists.json"

    public struct ImportResult: Sendable {
        public let opml: OPMLImportResult
        let listeningData: ListeningDataImportResult
        let customLists: LibraryListsImportResult

        public init(
            opml: OPMLImportResult,
            listeningData: ListeningDataImportResult,
            customLists: LibraryListsImportResult
        ) {
            self.opml = opml
            self.listeningData = listeningData
            self.customLists = customLists
        }
    }

    public enum Error: Swift.Error, Sendable {
        case invalidArchive
        case missingRequiredFile(String)
        case unsupportedCompression
    }

    public struct Entry: Sendable {
        public let filename: String
        public let data: Data

        public init(filename: String, data: Data) {
            self.filename = filename
            self.data = data
        }
    }

    nonisolated static func makeArchive(entries: [Entry], modifiedAt: Date = Date()) throws -> Data {
        var archive = Data()
        var centralDirectory = Data()
        let (dosTime, dosDate) = dosTimestamp(for: modifiedAt)

        for entry in entries {
            let nameData = Data(entry.filename.utf8)
            let localHeaderOffset = UInt32(archive.count)
            // The checksum and the uncompressed size always describe the original
            // bytes, whatever we end up storing.
            let checksum = CRC32.checksum(entry.data)
            let uncompressedSize = UInt32(entry.data.count)

            let payload: Data
            let method: UInt16
            if let deflated = deflate(entry.data), deflated.count < entry.data.count {
                payload = deflated
                method = Self.deflateMethod
            } else {
                // Empty, tiny or already-compressed input: deflating it would fail or
                // make it bigger, and storing stays readable by every unzip there is.
                payload = entry.data
                method = Self.storedMethod
            }
            let compressedSize = UInt32(payload.count)

            archive.appendUInt32LE(0x0403_4B50)
            archive.appendUInt16LE(20)
            archive.appendUInt16LE(0x0800)
            archive.appendUInt16LE(method)
            archive.appendUInt16LE(dosTime)
            archive.appendUInt16LE(dosDate)
            archive.appendUInt32LE(checksum)
            archive.appendUInt32LE(compressedSize)
            archive.appendUInt32LE(uncompressedSize)
            archive.appendUInt16LE(UInt16(nameData.count))
            archive.appendUInt16LE(0)
            archive.append(nameData)
            archive.append(payload)

            centralDirectory.appendUInt32LE(0x0201_4B50)
            centralDirectory.appendUInt16LE(20)
            centralDirectory.appendUInt16LE(20)
            centralDirectory.appendUInt16LE(0x0800)
            centralDirectory.appendUInt16LE(method)
            centralDirectory.appendUInt16LE(dosTime)
            centralDirectory.appendUInt16LE(dosDate)
            centralDirectory.appendUInt32LE(checksum)
            centralDirectory.appendUInt32LE(compressedSize)
            centralDirectory.appendUInt32LE(uncompressedSize)
            centralDirectory.appendUInt16LE(UInt16(nameData.count))
            centralDirectory.appendUInt16LE(0)
            centralDirectory.appendUInt16LE(0)
            centralDirectory.appendUInt16LE(0)
            centralDirectory.appendUInt16LE(0)
            centralDirectory.appendUInt32LE(0)
            centralDirectory.appendUInt32LE(localHeaderOffset)
            centralDirectory.append(nameData)
        }

        let centralDirectoryOffset = UInt32(archive.count)
        archive.append(centralDirectory)
        archive.appendUInt32LE(0x0605_4B50)
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(UInt16(entries.count))
        archive.appendUInt16LE(UInt16(entries.count))
        archive.appendUInt32LE(UInt32(centralDirectory.count))
        archive.appendUInt32LE(centralDirectoryOffset)
        archive.appendUInt16LE(0)

        return archive
    }

    /// A real backup is a few MB. A zip names its own unpacked sizes, so without a cap a small
    /// hostile file could ask for gigabytes before anything checks it.
    public nonisolated static let maxUncompressedBytes = 64 * 1024 * 1024

    nonisolated static func readArchive(_ data: Data) throws -> [String: Data] {
        guard let end = findEndOfCentralDirectory(in: data) else {
            throw Error.invalidArchive
        }

        let entryCount = Int(try data.uint16LE(at: end + 10))
        let centralDirectoryOffset = Int(try data.uint32LE(at: end + 16))
        var offset = centralDirectoryOffset
        var entries: [String: Data] = [:]
        var totalUncompressed = 0

        for _ in 0..<entryCount {
            guard try data.uint32LE(at: offset) == 0x0201_4B50 else {
                throw Error.invalidArchive
            }

            let compressionMethod = try data.uint16LE(at: offset + 10)
            guard compressionMethod == Self.storedMethod || compressionMethod == Self.deflateMethod else {
                throw Error.unsupportedCompression
            }

            let compressedSize = Int(try data.uint32LE(at: offset + 20))
            let uncompressedSize = Int(try data.uint32LE(at: offset + 24))
            let filenameLength = Int(try data.uint16LE(at: offset + 28))
            let extraLength = Int(try data.uint16LE(at: offset + 30))
            let commentLength = Int(try data.uint16LE(at: offset + 32))
            let localHeaderOffset = Int(try data.uint32LE(at: offset + 42))
            let filenameStart = offset + 46
            let filenameEnd = filenameStart + filenameLength

            guard filenameEnd <= data.count,
                  let filename = String(data: data.subdata(in: filenameStart..<filenameEnd), encoding: .utf8)
            else {
                throw Error.invalidArchive
            }

            guard try data.uint32LE(at: localHeaderOffset) == 0x0403_4B50 else {
                throw Error.invalidArchive
            }

            let localFilenameLength = Int(try data.uint16LE(at: localHeaderOffset + 26))
            let localExtraLength = Int(try data.uint16LE(at: localHeaderOffset + 28))
            let dataStart = localHeaderOffset + 30 + localFilenameLength + localExtraLength
            let dataEnd = dataStart + compressedSize
            guard dataStart >= 0, dataEnd <= data.count else {
                throw Error.invalidArchive
            }

            // Checked before inflating, per entry and across them, so nothing is allocated for
            // a size past the cap.
            let unpackedSize = compressionMethod == Self.deflateMethod ? uncompressedSize : compressedSize
            totalUncompressed += unpackedSize
            guard unpackedSize <= maxUncompressedBytes, totalUncompressed <= maxUncompressedBytes else {
                throw Error.invalidArchive
            }

            let stored = data.subdata(in: dataStart..<dataEnd)
            if compressionMethod == Self.deflateMethod {
                guard let expanded = inflate(stored, uncompressedSize: uncompressedSize) else {
                    throw Error.invalidArchive
                }
                entries[filename] = expanded
            } else {
                entries[filename] = stored
            }
            offset = filenameEnd + extraLength + commentLength
        }

        return entries
    }

    /// Zip stores modification time in the MS-DOS format: local time with no zone,
    /// two-second resolution, and an epoch of 1980. Entries used to be written with
    /// zeroes here, which every tool renders as "00-00-1980".
    ///
    /// Dates the format cannot hold fall back to zeroes rather than wrapping into a
    /// nonsense year — the same thing we wrote before, and harmless.
    nonisolated static func dosTimestamp(for date: Date) -> (time: UInt16, date: UInt16) {
        let calendar = Calendar(identifier: .gregorian)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard let year = parts.year, (1980...2107).contains(year),
              let month = parts.month, let day = parts.day,
              let hour = parts.hour, let minute = parts.minute, let second = parts.second
        else {
            return (0, 0)
        }

        let time = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (time, dosDate)
    }

    nonisolated static let storedMethod: UInt16 = 0
    nonisolated static let deflateMethod: UInt16 = 8

    /// Zip's method 8 is *raw* DEFLATE with no zlib wrapper, which is exactly what
    /// Apple's confusingly named COMPRESSION_ZLIB produces and consumes.
    private nonisolated static func deflate(_ data: Data) -> Data? {
        #if canImport(Compression)
        guard !data.isEmpty else {
            return nil
        }

        var destination = Data(count: data.count)
        let written = destination.withUnsafeMutableBytes { destinationBuffer -> Int in
            guard let destinationBase = destinationBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return 0
            }
            return data.withUnsafeBytes { sourceBuffer -> Int in
                guard let sourceBase = sourceBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_encode_buffer(
                    destinationBase,
                    data.count,
                    sourceBase,
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }

        // 0 means either failure or "did not fit in the space given", and the caller
        // treats both the same way: store the entry instead.
        guard written > 0 else {
            return nil
        }
        return destination.prefix(written)
        #else
        // No DEFLATE here: the entry is stored as it is.
        return nil
        #endif
    }

    private nonisolated static func inflate(_ data: Data, uncompressedSize: Int) -> Data? {
        #if canImport(Compression)
        guard uncompressedSize > 0 else {
            return Data()
        }

        var destination = Data(count: uncompressedSize)
        let written = destination.withUnsafeMutableBytes { destinationBuffer -> Int in
            guard let destinationBase = destinationBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return 0
            }
            return data.withUnsafeBytes { sourceBuffer -> Int in
                guard let sourceBase = sourceBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_decode_buffer(
                    destinationBase,
                    uncompressedSize,
                    sourceBase,
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }

        // The buffer is the declared size, so output can't run past it. A short read means
        // the entry disagrees with its own header: treat it as corrupt
        // rather than handing back a truncated file.
        guard written == uncompressedSize else {
            return nil
        }
        return destination
        #else
        // No DEFLATE here: a compressed entry can't be read, and is taken for a damaged one.
        return uncompressedSize > 0 ? nil : Data()
        #endif
    }

    private nonisolated static func findEndOfCentralDirectory(in data: Data) -> Int? {
        guard data.count >= 22 else {
            return nil
        }

        let minimumOffset = max(0, data.count - 65_557)
        var offset = data.count - 22
        while offset >= minimumOffset {
            if (try? data.uint32LE(at: offset)) == 0x0605_4B50 {
                return offset
            }
            offset -= 1
        }
        return nil
    }
}

private enum CRC32 {
    private nonisolated static let table: [UInt32] = (0..<256).map { value in
        var checksum = UInt32(value)
        for _ in 0..<8 {
            if checksum & 1 == 1 {
                checksum = (checksum >> 1) ^ 0xEDB8_8320
            } else {
                checksum >>= 1
            }
        }
        return checksum
    }

    nonisolated static func checksum(_ data: Data) -> UInt32 {
        var checksum: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let index = Int((checksum ^ UInt32(byte)) & 0xFF)
            checksum = (checksum >> 8) ^ table[index]
        }
        return checksum ^ 0xFFFF_FFFF
    }
}

private extension Data {
    mutating func appendUInt16LE(_ value: UInt16) {
        append(UInt8(value & 0x00FF))
        append(UInt8((value & 0xFF00) >> 8))
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        append(UInt8(value & 0x0000_00FF))
        append(UInt8((value & 0x0000_FF00) >> 8))
        append(UInt8((value & 0x00FF_0000) >> 16))
        append(UInt8((value & 0xFF00_0000) >> 24))
    }

    func uint16LE(at offset: Int) throws -> UInt16 {
        guard offset >= 0, offset + 2 <= count else {
            throw DeepCutLibraryArchive.Error.invalidArchive
        }
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func uint32LE(at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset + 4 <= count else {
            throw DeepCutLibraryArchive.Error.invalidArchive
        }
        return UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}

extension DeepCutLibraryArchive.ImportResult {
    /// What the import brought that the library didn't have, in a sentence or two, then any
    /// feeds that didn't come across on lines of their own after a blank line.
    public var summary: String {
        let addedShows = opml.addedCount
        let addedLists = customLists.importedEpisodeLists
        let states = listeningData.changedEpisodeStates
        let mergedHistory = states > 0 || listeningData.importedSessions > 0

        var added: [String] = []
        if addedShows > 0 { added.append(String(localized: "\(addedShows) shows", bundle: .module)) }
        if addedLists > 0 { added.append(String(localized: "\(addedLists) lists", bundle: .module)) }

        var message: String
        if added.isEmpty, !mergedHistory {
            message = String(localized: "Nothing new to add.", bundle: .module)
        } else if added.isEmpty {
            message = states > 0
                ? String(localized: "Merged listening history for \(String(localized: "\(states) episodes", bundle: .module)).", bundle: .module)
                : String(localized: "Merged listening history.", bundle: .module)
        } else {
            let list = added.formatted(.list(type: .and))
            message = if !mergedHistory {
                String(localized: "Added \(list).", bundle: .module, comment: "What an import added: \"Added 3 shows and 1 list.\"")
            } else if states > 0 {
                String(localized: "Added \(list), and merged listening history for \(String(localized: "\(states) episodes", bundle: .module)).", bundle: .module)
            } else {
                String(localized: "Added \(list), and merged listening history.", bundle: .module)
            }
        }
        let alreadyHere = opml.alreadyPresentCount
        if alreadyHere > 0, added.isEmpty == false || mergedHistory {
            message += " " + (addedShows > 0
                ? String(localized: "\(alreadyHere) were already here.", bundle: .module, comment: "Shows an import skipped, after \"Added N shows.\"")
                : String(localized: "\(alreadyHere) shows were already here.", bundle: .module))
        }

        let loops = customLists.skippedLoopingSources
        if loops > 0 {
            message += " " + String(localized: "\(loops) lists were skipped: they would have included themselves.", bundle: .module)
        }
        let unreadable = customLists.unreadableLists
        if unreadable > 0 {
            message += " " + String(
                localized: "\(unreadable) lists couldn’t be read and were skipped.", bundle: .module,
                comment: "Lists a backup held that were unreadable (a wrong type, or an option from a newer app)."
            )
        }
        let failed = opml.failedFeeds
        if !failed.isEmpty {
            message += "\n\n" + FailedFeed.summary(failed, heading: String(localized: "\(failed.count) shows couldn’t be added:", bundle: .module))
        }
        return message
    }
}
