// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum ID3ChapterParser: Sendable {
    static let maximumTagByteCount = 8 * 1024 * 1024

    static func loadChapters(
        from sourceURL: URL,
        assetDuration: TimeInterval?
    ) async -> [EpisodeChapter] {
        guard let tagData = try? await loadTagData(from: sourceURL) else {
            return []
        }

        return parseChapters(fromTagData: tagData, assetDuration: assetDuration)
    }

    static func parseChapters(
        fromTagData tagData: Data,
        assetDuration: TimeInterval?
    ) -> [EpisodeChapter] {
        guard let header = parseHeader(from: tagData) else {
            return []
        }

        let tagEnd = min(10 + header.tagSize, tagData.count)
        guard tagEnd > 10 else {
            return []
        }

        var body = Data(tagData[10..<tagEnd])
        if header.flags & 0x80 != 0 {
            body = removeUnsynchronization(from: body)
        }

        let frameStart = skipExtendedHeaderIfNeeded(
            in: body,
            majorVersion: header.majorVersion,
            headerFlags: header.flags
        )
        guard frameStart < body.count else {
            return []
        }

        var cursor = frameStart
        var chapters: [ParsedChapter] = []
        var tocChildIDs: [String] = []

        while cursor + 10 <= body.count {
            guard let frameID = frameIdentifier(in: body[cursor..<cursor + 4]) else {
                break
            }

            let frameSize = framePayloadSize(
                from: body[cursor + 4..<cursor + 8],
                majorVersion: header.majorVersion
            )
            guard frameSize > 0 else {
                break
            }

            let frameBodyStart = cursor + 10
            let frameBodyEnd = frameBodyStart + frameSize
            guard frameBodyEnd <= body.count else {
                break
            }

            let frameBody = body[frameBodyStart..<frameBodyEnd]
            switch frameID {
            case "CTOC":
                tocChildIDs = parseTableOfContentsFrame(frameBody)
            case "CHAP":
                if let parsedChapter = parseChapterFrame(
                    frameBody,
                    majorVersion: header.majorVersion
                ) {
                    chapters.append(parsedChapter)
                }
            default:
                break
            }

            cursor = frameBodyEnd
        }

        guard !chapters.isEmpty else {
            return []
        }

        let orderedChapters = orderChapters(chapters, preferredIDs: tocChildIDs)
        return orderedChapters.enumerated().map { index, chapter in
            let nextStartTime = orderedChapters.indices.contains(index + 1)
                ? orderedChapters[index + 1].startTime
                : nil
            let resolvedEndTime = chapter.explicitEnd ?? nextStartTime ?? assetDuration
            let resolvedTitle = chapter.title?.trimmingCharacters(in: .whitespacesAndNewlines)

            return EpisodeChapter(
                id: chapter.elementID,
                title: (resolvedTitle?.isEmpty == false) ? resolvedTitle! : String(localized: "Chapter \(index + 1)", bundle: .module),
                startTime: chapter.startTime,
                endTime: resolvedEndTime
            )
        }
    }

    private static func loadTagData(from sourceURL: URL) async throws -> Data {
        let headerData = try await loadPrefix(from: sourceURL, byteCount: 10)
        guard let header = parseHeader(from: headerData) else {
            return Data()
        }

        let totalTagByteCount = 10 + header.tagSize
        guard totalTagByteCount > 10, totalTagByteCount <= maximumTagByteCount else {
            return Data()
        }

        return try await loadPrefix(from: sourceURL, byteCount: totalTagByteCount)
    }

    private static func loadPrefix(from sourceURL: URL, byteCount: Int) async throws -> Data {
        guard byteCount > 0 else {
            return Data()
        }

        if sourceURL.isFileURL {
            let handle = try FileHandle(forReadingFrom: sourceURL)
            defer { try? handle.close() }
            return try handle.read(upToCount: byteCount) ?? Data()
        }

        var request = URLRequest(
            url: sourceURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 20
        )
        request.setValue("bytes=0-\(byteCount - 1)", forHTTPHeaderField: "Range")

        #if canImport(Darwin)
        let (bytes, response) = try await URLSession.shared.bytes(for: request, delegate: RedirectGuard.shared)
        if let httpResponse = response as? HTTPURLResponse,
           !(200..<300).contains(httpResponse.statusCode),
           httpResponse.statusCode != 206 {
            return Data()
        }

        var prefix = Data()
        prefix.reserveCapacity(byteCount)
        var iterator = bytes.makeAsyncIterator()
        while prefix.count < byteCount, let byte = try await iterator.next() {
            prefix.append(byte)
        }

        return prefix
        #else
        // No byte stream here: the range is asked for whole, and a server that sends the
        // whole file instead is given up on.
        guard let (data, response) = try? await CappedFetch.data(for: request, limit: byteCount),
              let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode)
        else { return Data() }
        return data
        #endif
    }

    private static func parseHeader(from data: Data) -> Header? {
        guard data.count >= 10, data.starts(with: [0x49, 0x44, 0x33]) else {
            return nil
        }

        return Header(
            majorVersion: Int(data[3]),
            flags: data[5],
            tagSize: syncSafeInt(from: data[6..<10])
        )
    }

    private static func skipExtendedHeaderIfNeeded(
        in body: Data,
        majorVersion: Int,
        headerFlags: UInt8
    ) -> Int {
        guard headerFlags & 0x40 != 0, body.count >= 4 else {
            return 0
        }

        switch majorVersion {
        case 3:
            return min(body.count, 4 + bigEndianInt(from: body[0..<4]))
        case 4:
            return min(body.count, syncSafeInt(from: body[0..<4]))
        default:
            return 0
        }
    }

    private static func frameIdentifier(in slice: Data.SubSequence) -> String? {
        guard slice.count == 4 else {
            return nil
        }

        let bytes = Array(slice)
        if bytes.allSatisfy({ $0 == 0 }) {
            return nil
        }

        let isValid = bytes.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte)
        }
        guard isValid else {
            return nil
        }

        return String(decoding: bytes, as: UTF8.self)
    }

    private static func framePayloadSize(
        from slice: Data.SubSequence,
        majorVersion: Int
    ) -> Int {
        switch majorVersion {
        case 4:
            return syncSafeInt(from: slice)
        default:
            return bigEndianInt(from: slice)
        }
    }

    private static func parseTableOfContentsFrame(_ frameBody: Data.SubSequence) -> [String] {
        let bytes = Data(frameBody)
        guard let (elementID, nextCursor) = readNullTerminatedLatin1String(in: bytes, startingAt: 0) else {
            return []
        }
        guard !elementID.isEmpty, bytes.count >= nextCursor + 2 else {
            return []
        }

        let childCount = Int(bytes[nextCursor + 1])
        var cursor = nextCursor + 2
        var childIDs: [String] = []
        childIDs.reserveCapacity(childCount)

        for _ in 0..<childCount {
            guard let (childID, next) = readNullTerminatedLatin1String(in: bytes, startingAt: cursor) else {
                break
            }
            childIDs.append(childID)
            cursor = next
        }

        return childIDs
    }

    private static func parseChapterFrame(
        _ frameBody: Data.SubSequence,
        majorVersion: Int
    ) -> ParsedChapter? {
        let bytes = Data(frameBody)
        guard let (elementID, nextCursor) = readNullTerminatedLatin1String(in: bytes, startingAt: 0),
              !elementID.isEmpty
        else {
            return nil
        }
        guard bytes.count >= nextCursor + 16 else {
            return nil
        }

        let startMilliseconds = bigEndianUInt32(from: bytes[nextCursor..<nextCursor + 4])
        let endMilliseconds = bigEndianUInt32(from: bytes[nextCursor + 4..<nextCursor + 8])
        let startTime = TimeInterval(startMilliseconds) / 1000
        let explicitEnd: TimeInterval? = endMilliseconds == UInt32.max
            ? nil
            : TimeInterval(endMilliseconds) / 1000

        var title: String?
        var cursor = nextCursor + 16
        while cursor + 10 <= bytes.count {
            guard let frameID = frameIdentifier(in: bytes[cursor..<cursor + 4]) else {
                break
            }

            let frameSize = framePayloadSize(
                from: bytes[cursor + 4..<cursor + 8],
                majorVersion: majorVersion
            )
            guard frameSize > 0 else {
                break
            }

            let valueStart = cursor + 10
            let valueEnd = valueStart + frameSize
            guard valueEnd <= bytes.count else {
                break
            }

            if frameID == "TIT2" {
                title = decodeTextFrame(bytes[valueStart..<valueEnd]) ?? title
            }

            cursor = valueEnd
        }

        return ParsedChapter(
            elementID: elementID,
            title: title,
            startTime: startTime,
            explicitEnd: explicitEnd
        )
    }

    private static func decodeTextFrame(_ frameBody: Data.SubSequence) -> String? {
        let bytes = Data(frameBody)
        guard let encoding = bytes.first else {
            return nil
        }

        let payload = Data(bytes.dropFirst())
        let decoded: String?
        switch encoding {
        case 0:
            decoded = String(data: trimNullTerminatedLatin1(payload), encoding: .isoLatin1)
        case 1:
            decoded = decodeUTF16(payload)
        case 2:
            decoded = trimDecodedString(String(data: trimUTF16Terminator(payload), encoding: .utf16BigEndian))
        case 3:
            decoded = trimDecodedString(String(data: trimNullTerminatedUTF8(payload), encoding: .utf8))
        default:
            decoded = nil
        }

        return trimDecodedString(decoded)
    }

    private static func decodeUTF16(_ data: Data) -> String? {
        let trimmed = trimUTF16Terminator(data)
        return trimDecodedString(String(data: trimmed, encoding: .utf16))
    }

    private static func trimNullTerminatedLatin1(_ data: Data) -> Data {
        if let terminatorIndex = data.firstIndex(of: 0) {
            return Data(data[..<terminatorIndex])
        }
        return data
    }

    private static func trimNullTerminatedUTF8(_ data: Data) -> Data {
        if let terminatorIndex = data.firstIndex(of: 0) {
            return Data(data[..<terminatorIndex])
        }
        return data
    }

    private static func trimUTF16Terminator(_ data: Data) -> Data {
        guard data.count >= 2 else {
            return data
        }

        var end = data.count
        while end >= 2, data[end - 2] == 0, data[end - 1] == 0 {
            end -= 2
        }

        return Data(data[..<end])
    }

    private static func trimDecodedString(_ value: String?) -> String? {
        guard let value else {
            return nil
        }

        let trimmed = value
            .replacingOccurrences(of: "\u{0}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func readNullTerminatedLatin1String(
        in data: Data,
        startingAt offset: Int
    ) -> (String, Int)? {
        guard offset < data.count else {
            return nil
        }

        guard let terminatorIndex = data[offset...].firstIndex(of: 0) else {
            return nil
        }

        let valueData = Data(data[offset..<terminatorIndex])
        let nextOffset = terminatorIndex + 1
        let string = String(data: valueData, encoding: .isoLatin1) ?? ""
        return (string, nextOffset)
    }

    private static func orderChapters(
        _ chapters: [ParsedChapter],
        preferredIDs: [String]
    ) -> [ParsedChapter] {
        guard !preferredIDs.isEmpty else {
            return chapters.sorted { $0.startTime < $1.startTime }
        }

        // A malformed file can repeat an element ID (or carry two empty ones); keep the first
        // rather than trapping on a duplicate dictionary key.
        var chaptersByID: [String: ParsedChapter] = [:]
        for chapter in chapters where chaptersByID[chapter.elementID] == nil {
            chaptersByID[chapter.elementID] = chapter
        }
        var ordered: [ParsedChapter] = []

        for identifier in preferredIDs {
            if let chapter = chaptersByID.removeValue(forKey: identifier) {
                ordered.append(chapter)
            }
        }

        ordered.append(contentsOf: chaptersByID.values.sorted { $0.startTime < $1.startTime })
        return ordered
    }

    private static func removeUnsynchronization(from data: Data) -> Data {
        guard !data.isEmpty else {
            return data
        }

        var cleaned = Data()
        cleaned.reserveCapacity(data.count)

        var index = 0
        while index < data.count {
            let byte = data[index]
            cleaned.append(byte)

            if byte == 0xFF, index + 1 < data.count, data[index + 1] == 0x00 {
                index += 2
            } else {
                index += 1
            }
        }

        return cleaned
    }

    private static func syncSafeInt(from slice: Data.SubSequence) -> Int {
        slice.reduce(0) { partialResult, byte in
            (partialResult << 7) | Int(byte & 0x7F)
        }
    }

    private static func bigEndianInt(from slice: Data.SubSequence) -> Int {
        slice.reduce(0) { partialResult, byte in
            (partialResult << 8) | Int(byte)
        }
    }

    private static func bigEndianUInt32(from slice: Data.SubSequence) -> UInt32 {
        slice.reduce(0) { partialResult, byte in
            (partialResult << 8) | UInt32(byte)
        }
    }

    private struct Header {
        let majorVersion: Int
        let flags: UInt8
        let tagSize: Int
    }

    private struct ParsedChapter {
        let elementID: String
        let title: String?
        let startTime: TimeInterval
        let explicitEnd: TimeInterval?
    }
}
