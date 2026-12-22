// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@testable import DeepCutKit
import XCTest

/// What a search result says it was found by: the line from its notes, the stretch of its
/// title, and whether a directory episode was found only by its show's name.
final class SearchMatchLineTests: XCTestCase {
    /// The title's stretch picks up at the first word the title's line lost,
    /// never skipping a word, repeating what the line shows, or opening on a dash.
    func testTitleStretchPicksUpWhereTheTitleWasCut() throws {
        let query = EpisodeSearchQuery.parse("storytelling")
        func stretch(_ title: String, shown: String) throws -> String {
            let stretch = try XCTUnwrap(query.titleStretch(in: title))
            return stretch.text(cutAt: Double(shown.count) / Double(title.count))
        }

        // Cut inside "Trust": the stretch starts on it, not past it.
        XCTAssertEqual(
            try stretch("Winning Your Gardeners' and Neighbors' Trust through Plant Storytelling",
                        shown: "Winning Your Gardeners' and Neighbors' Tr"),
            "…Trust through Plant Storytelling"
        )
        // Cut inside the word itself: nothing the line showed is said again.
        XCTAssertEqual(
            try stretch("How to build a seafront museum through storytelling | Cora Brindley",
                        shown: "How to build a seafront museum through stor"),
            "…storytelling | Cora Brindley"
        )
        // Cut before a dash: the stretch opens on the next word.
        XCTAssertEqual(
            try stretch("412. Walt Pimm's Hilarious Canoe Story - Quiet Comedy/Storytelling in Finnish",
                        shown: "412. Walt Pimm's Hilarious Canoe Story "),
            "…Quiet Comedy/Storytelling in Finnish"
        )
        // Cut far before the words: the stretch is round them, as before, and opens on a word.
        let far = try stretch(
            "A Very Long Conversation About Many Things That Are Not At All What You Came For | Storytelling",
            shown: "A Very Long"
        )
        XCTAssertTrue(far.hasPrefix("…"), far)
        XCTAssertTrue(far.hasSuffix("Storytelling"), far)
        XCTAssertFalse(far.hasPrefix("…|"), far)
        XCTAssertFalse(far.contains("Long Conversation"), far)
    }

    /// The line sits where the most of the words fall together, and on a
    /// whole word before a longer one it only starts.
    func testMatchLineSitsWhereTheWordsFallTogether() throws {
        let pennock = EpisodeSearchQuery.parse("john f. pennock")
        let notes = "Dora Linnell and Saint John Peck, son of career bank porter E. Conrad Peck, "
            + "talk about a midnight expedition and who really taught John F. Pennock in Durham."
        let line = try XCTUnwrap(pennock.snippet(in: notes))
        XCTAssertTrue(line.contains("John F. Pennock"), line)

        let john = EpisodeSearchQuery.parse("john")
        let other = "Winnie Johnson talks about grief, loss and the long road back to work after years away. "
            + "Later John Smith joins them to talk about hope."
        let johnLine = try XCTUnwrap(john.snippet(in: other))
        XCTAssertTrue(johnLine.contains("John Smith"), johnLine)
        XCTAssertFalse(johnLine.contains("Winnie"), johnLine)
    }

    /// A word the show's author holds is the show's, not the episode's own
    /// ("open door kqr" counted every Open Door episode whose notes end "KQR Privacy Policy").
    func testAWordOfTheShowsAuthorIsTheShows() {
        func episode(_ guid: String) -> DirectoryEpisodeResult {
            DirectoryEpisodeResult(
                feedURL: "https://example.com/fresh", guid: guid, title: "Episode \(guid)", publishedAt: nil,
                duration: nil, showID: 7, showTitle: "Open Door", showArtworkURL: nil,
                notes: "An interview. KQR Privacy Policy"
            )
        }
        let query = EpisodeSearchQuery.parse("open door kqr")
        XCTAssertFalse(episode("1").matchesOnlyShowName(query), "With no author, kqr is the episode's own")
        XCTAssertTrue(episode("1").matchesOnlyShowName(query, showAuthor: "KQR"))

        let groups = PodcastDirectory.grouped(
            shows: [PodcastSearchResult(id: 7, title: "Open Door", author: "KQR", feedURL: "https://example.com/fresh", artworkURL: nil)],
            episodes: (1 ... 8).map { episode("\($0)") },
            perShow: 3,
            query: "open door kqr"
        )
        XCTAssertEqual(groups[0].matchCount, 3, "Only the listed ones")
    }
}
