// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

final class ID3ChapterParserTests: XCTestCase {
    func testParserReadsForecastStyleID3Chapters() {
        let tagData = makeID3Tag(frames: [
            makeCTOCFrame(childIDs: ["chp0", "chp1"]),
            makeCHAPFrame(
                elementID: "chp0",
                startMilliseconds: 0,
                endMilliseconds: 30_000,
                title: "Intro"
            ),
            makeCHAPFrame(
                elementID: "chp1",
                startMilliseconds: 30_000,
                endMilliseconds: UInt32.max,
                title: "Main Topic"
            )
        ])

        let chapters = ID3ChapterParser.parseChapters(fromTagData: tagData, assetDuration: 75)

        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters[0].id, "chp0")
        XCTAssertEqual(chapters[0].title, "Intro")
        XCTAssertEqual(chapters[0].startTime, 0, accuracy: 0.001)
        XCTAssertEqual(chapters[0].endTime ?? -1, 30, accuracy: 0.001)

        XCTAssertEqual(chapters[1].id, "chp1")
        XCTAssertEqual(chapters[1].title, "Main Topic")
        XCTAssertEqual(chapters[1].startTime, 30, accuracy: 0.001)
        XCTAssertEqual(chapters[1].endTime ?? -1, 75, accuracy: 0.001)
    }

    func testParserDecodesUTF16ChapterTitlesWithoutAVFoundation() {
        let tagData = makeID3Tag(frames: [
            makeCHAPFrame(
                elementID: "chp0",
                startMilliseconds: 1_165_018,
                endMilliseconds: 1_984_500,
                title: "🎉"
            )
        ])

        let chapters = ID3ChapterParser.parseChapters(fromTagData: tagData, assetDuration: nil)

        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters[0].title, "🎉")
        XCTAssertEqual(chapters[0].startTime, 1_165.018, accuracy: 0.001)
        XCTAssertEqual(chapters[0].endTime ?? -1, 1_984.5, accuracy: 0.001)
    }

    func testParserKeepsTheFirstChapterWhenElementIDsRepeat() {
        let tagData = makeID3Tag(frames: [
            makeCTOCFrame(childIDs: ["dup"]),
            makeCHAPFrame(
                elementID: "dup",
                startMilliseconds: 0,
                endMilliseconds: 30_000,
                title: "First"
            ),
            makeCHAPFrame(
                elementID: "dup",
                startMilliseconds: 30_000,
                endMilliseconds: UInt32.max,
                title: "Second"
            )
        ])

        let chapters = ID3ChapterParser.parseChapters(fromTagData: tagData, assetDuration: 75)

        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters[0].id, "dup")
        XCTAssertEqual(chapters[0].title, "First")
    }

    func testParserDropsEmptyChapterIDsWithoutTrapping() {
        let tagData = makeID3Tag(frames: [
            makeCTOCFrame(childIDs: ["", "chp1"]),
            makeCHAPFrame(
                elementID: "",
                startMilliseconds: 0,
                endMilliseconds: 30_000,
                title: "Empty One"
            ),
            makeCHAPFrame(
                elementID: "",
                startMilliseconds: 30_000,
                endMilliseconds: 60_000,
                title: "Empty Two"
            ),
            makeCHAPFrame(
                elementID: "chp1",
                startMilliseconds: 60_000,
                endMilliseconds: UInt32.max,
                title: "Real"
            )
        ])

        let chapters = ID3ChapterParser.parseChapters(fromTagData: tagData, assetDuration: 75)

        XCTAssertEqual(chapters.map(\.id), ["chp1"])
        XCTAssertEqual(chapters.first?.title, "Real")
    }

    private func makeID3Tag(frames: [Data]) -> Data {
        let body = frames.reduce(into: Data()) { partialResult, frame in
            partialResult.append(frame)
        }

        var header = Data("ID3".utf8)
        header.append(0x03)
        header.append(0x00)
        header.append(0x00)
        header.append(syncSafe(UInt32(body.count)))

        return header + body
    }

    private func makeCTOCFrame(childIDs: [String]) -> Data {
        var body = Data("toc".utf8)
        body.append(0x00)
        body.append(0x03)
        body.append(UInt8(childIDs.count))
        for childID in childIDs {
            body.append(Data(childID.utf8))
            body.append(0x00)
        }

        return makeFrame(id: "CTOC", body: body)
    }

    private func makeCHAPFrame(
        elementID: String,
        startMilliseconds: UInt32,
        endMilliseconds: UInt32,
        title: String
    ) -> Data {
        var body = Data(elementID.utf8)
        body.append(0x00)
        body.append(bigEndian(startMilliseconds))
        body.append(bigEndian(endMilliseconds))
        body.append(bigEndian(UInt32.max))
        body.append(bigEndian(UInt32.max))
        body.append(makeTextFrame(id: "TIT2", text: title))

        return makeFrame(id: "CHAP", body: body)
    }

    private func makeTextFrame(id: String, text: String) -> Data {
        var body = Data([0x01, 0xFF, 0xFE])
        body.append(text.data(using: .utf16LittleEndian) ?? Data())
        return makeFrame(id: id, body: body)
    }

    private func makeFrame(id: String, body: Data) -> Data {
        var frame = Data(id.utf8)
        frame.append(bigEndian(UInt32(body.count)))
        frame.append(0x00)
        frame.append(0x00)
        frame.append(body)
        return frame
    }

    private func bigEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private func syncSafe(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 21) & 0x7F),
            UInt8((value >> 14) & 0x7F),
            UInt8((value >> 7) & 0x7F),
            UInt8(value & 0x7F)
        ])
    }
}
