// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

#if os(macOS)
/// The `deepcut` tool as a program reads it: what `--json` prints, the errors' codes and the
/// exit statuses are something others build on, so they are held here. Run against the built
/// tool and a library file. A key renamed here is a breaking change.
final class CommandLineToolTests: XCTestCase {
    private var folder: URL!
    private var library: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "deepcut-tool-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        library = folder.appending(path: "Library.sqlite")
        let feed = ParsedFeed(
            title: "Alpha Show", author: "A. Host", summary: nil, artworkURL: "https://example.com/alpha.jpg",
            episodes: (0 ..< 5).map { (index: Int) -> ParsedEpisode in
                let last = index == 4
                let published = Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400))
                let transcript: ParsedTranscriptLink? = last ? ParsedTranscriptLink(url: "https://example.com/alpha-4.vtt", type: "text/vtt") : nil
                return ParsedEpisode(
                    guid: "alpha-\(index)", title: "Alpha \(index)", description: "<p>Notes <b>\(index)</b></p>",
                    audioURL: "https://example.com/alpha-\(index).mp3", publishedAt: published,
                    duration: 1800, artworkURL: nil, linkURL: last ? "https://example.com/alpha/4" : nil,
                    transcript: transcript
                )
            }
        )
        let repository = PodcastRepository(database: try PodcastDatabase(at: library), feedLoader: { _, _ in feed })
        _ = try await repository.importShow(from: "https://example.com/alpha.rss")
        await repository.checkpoint()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func tool() throws -> URL {
        let built = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "deepcut")
        guard FileManager.default.isExecutableFile(atPath: built.path) else {
            throw XCTSkip("The tool isn't built beside the tests.")
        }
        return built
    }

    private func objects(_ arguments: String...) throws -> [[String: Any]] {
        let result = try run(["--json"] + arguments)
        XCTAssertEqual(result.status, 0, String(decoding: result.error, as: UTF8.self))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: result.output) as? [[String: Any]])
    }

    private func object(_ arguments: String...) throws -> [String: Any] {
        let result = try run(["--json"] + arguments)
        XCTAssertEqual(result.status, 0, String(decoding: result.error, as: UTF8.self))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: result.output) as? [String: Any])
    }

    /// A refusal: its exit status and the error's body.
    private func refusal(_ arguments: String...) throws -> (status: Int32, error: [String: Any]) {
        try refusal(arguments)
    }

    private func refusal(_ arguments: [String]) throws -> (status: Int32, error: [String: Any]) {
        let result = try run(["--json"] + arguments)
        XCTAssertTrue(result.output.isEmpty, String(decoding: result.output, as: UTF8.self))
        let body = try XCTUnwrap(
            (JSONSerialization.jsonObject(with: result.error) as? [String: Any])?["error"] as? [String: Any],
            String(decoding: result.error, as: UTF8.self)
        )
        return (result.status, body)
    }

    /// Runs the tool. `input` is written and its end sent at once; `typed` keeps the input
    /// open while the tool runs and writes each line after its wait, in seconds from the start.
    private func run(
        _ arguments: [String], library given: Bool = true, environment: [String: String] = [:], input: String? = nil,
        typed: [(after: Double, line: String)]? = nil
    ) throws -> (output: Data, error: Data, status: Int32) {
        let process = Process()
        process.executableURL = try tool()
        process.arguments = (given ? ["--library", library.path] : []) + arguments
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        let feed = Pipe()
        process.standardInput = input == nil && typed == nil ? FileHandle.nullDevice : feed
        try process.run()
        if let input {
            feed.fileHandleForWriting.write(Data(input.utf8))
            try feed.fileHandleForWriting.close()
        }
        if let typed {
            let writer = feed.fileHandleForWriting
            DispatchQueue.global().async {
                let start = Date()
                for (after, line) in typed {
                    Thread.sleep(forTimeInterval: max(0, after - Date().timeIntervalSince(start)))
                    writer.write(Data((line + "\n").utf8))
                }
            }
        }
        let said = output.fileHandleForReading.readDataToEndOfFile()
        let failed = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if typed != nil { try? feed.fileHandleForWriting.close() }
        return (said, failed, process.terminationStatus)
    }

    private func ids(_ things: [[String: Any]]) -> [Int] {
        things.compactMap { $0["id"] as? Int }
    }

    func testShowsEpisodesAndListsAreReadAsJSON() throws {
        let shows = try objects("shows")
        XCTAssertEqual(shows.count, 1)
        XCTAssertEqual(shows[0]["title"] as? String, "Alpha Show")
        XCTAssertEqual(shows[0]["feed"] as? String, "https://example.com/alpha.rss")
        XCTAssertEqual(shows[0]["episodes"] as? Int, 5)
        XCTAssertEqual(shows[0]["artwork"] as? String, "https://example.com/alpha.jpg")
        XCTAssertNotNil(shows[0]["lastRefreshed"] as? String)
        XCTAssertNotNil(shows[0]["lastPublished"] as? String)
        // Left out, not null, where there is nothing to say.
        XCTAssertNil(shows[0]["failingSince"])
        let showID = try XCTUnwrap(shows[0]["id"] as? Int)

        let episodes = try objects("episodes")
        XCTAssertEqual(episodes.map { $0["title"] as? String }, ["Alpha 4", "Alpha 3", "Alpha 2", "Alpha 1", "Alpha 0"])
        let first = episodes[0]
        // What a front end draws a row from and acts on it by.
        for key in [
            "id", "show", "title", "guid", "published", "added", "duration", "finished", "position", "saved",
            "downloaded", "hasTranscript", "audio", "link", "artwork",
        ] {
            XCTAssertNotNil(first[key], key)
        }
        // The show is the same shape wherever one is named: an object with its id and title.
        let show = try XCTUnwrap(first["show"] as? [String: Any])
        XCTAssertEqual(show["id"] as? Int, showID)
        XCTAssertEqual(show["title"] as? String, "Alpha Show")
        XCTAssertNil(first["showID"])
        XCTAssertEqual(first["guid"] as? String, "alpha-4")
        XCTAssertEqual(first["published"] as? String, "2023-11-18T22:13:20Z")
        XCTAssertEqual(first["link"] as? String, "https://example.com/alpha/4")
        XCTAssertEqual(first["hasTranscript"] as? Bool, true)
        XCTAssertEqual(first["artwork"] as? String, "https://example.com/alpha.jpg")
        XCTAssertEqual(first["finished"] as? Bool, false)
        for absent in ["notes", "notesText", "lastPlayed"] {
            XCTAssertNil(first[absent], absent)
        }
        XCTAssertNil(episodes[1]["link"])
        XCTAssertEqual(episodes[1]["hasTranscript"] as? Bool, false)

        let lists = try objects("lists")
        let all = try XCTUnwrap(lists.first { $0["title"] as? String == "All Episodes" })
        XCTAssertEqual(all["episodes"] as? Int, 5)
        let listed = try objects("list", "id:\(try XCTUnwrap(all["id"] as? Int))", "-n", "2")
        XCTAssertEqual(listed.count, 2)
    }

    /// `episode` gives the feed's notes and the same as plain text.
    func testAnEpisodesNotesAreGivenAsPlainTextToo() throws {
        let one = try object("episode", "Alpha 1")
        XCTAssertEqual(one["notes"] as? String, "<p>Notes <b>1</b></p>")
        XCTAssertEqual(one["notesText"] as? String, "Notes 1")
        let plain = try run(["episode", "Alpha 1"])
        XCTAssertTrue(String(decoding: plain.output, as: UTF8.self).hasSuffix("\nNotes 1\n"))
    }

    /// A show's episodes past the newest 200 are found by words: the index a follow
    /// leaves to a later pass is finished before a search.
    func testEveryEpisodeOfALongShowIsFoundByWords() async throws {
        let feed = ParsedFeed(
            title: "Long Show", author: nil, summary: nil, artworkURL: nil,
            episodes: (0 ..< 205).map { (index: Int) -> ParsedEpisode in
                let title = [0, 204].contains(index) ? "Zanzibar \(index)" : "Long \(index)"
                return ParsedEpisode(
                    guid: "long-\(index)", title: title, description: "",
                    audioURL: "https://example.com/long-\(index).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_600_000_000 + index * 86_400)),
                    duration: 1800, artworkURL: nil
                )
            }
        )
        let database = try PodcastDatabase(at: library)
        _ = try await database.upsertFeed(feedURL: "https://example.com/long.rss", feed: feed)
        await database.checkpoint()

        let groups = try objects("search", "zanzibar")
        let titles = groups.flatMap { ($0["episodes"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String } }
        XCTAssertEqual(Set(titles), ["Zanzibar 0", "Zanzibar 204"])
    }

    /// A search lists three episodes a show and says how many more; `--show` lists them all.
    func testASearchWithinOneShowListsEveryMatch() throws {
        let groups = try objects("search", "alpha")
        XCTAssertEqual(groups.count, 1)
        let show = try XCTUnwrap(groups[0]["show"] as? [String: Any])
        XCTAssertEqual(show["title"] as? String, "Alpha Show")
        XCTAssertEqual(groups[0]["matches"] as? Int, 5)
        XCTAssertEqual(groups[0]["more"] as? Int, 2)
        XCTAssertEqual((groups[0]["episodes"] as? [Any])?.count, 3)

        let showID = try XCTUnwrap(show["id"] as? Int)
        let within = try objects("search", "alpha", "--show", "id:\(showID)")
        XCTAssertEqual(within.count, 1)
        XCTAssertEqual(within[0]["more"] as? Int, 0)
        XCTAssertEqual((within[0]["episodes"] as? [Any])?.count, 5)
        // By the show's name too, as a reading command takes it.
        XCTAssertEqual((try objects("search", "--show", "alpha", "alpha")[0]["episodes"] as? [Any])?.count, 5)
        XCTAssertTrue(try objects("search", "zanzibar", "--show", "id:\(showID)").isEmpty)
    }

    /// Words that name several lists are refused, with them; one list's name or part of it
    /// alone is taken.
    func testAListNamedAmbiguouslyIsRefused() throws {
        let refused = try refusal("list", "e")
        XCTAssertEqual(refused.status, 64)
        XCTAssertEqual(refused.error["code"] as? String, "ambiguous")
        XCTAssertGreaterThan((refused.error["candidates"] as? [[String: Any]])?.count ?? 0, 1)
        XCTAssertEqual(try objects("list", "all episodes").count, 5)
        XCTAssertEqual(try objects("list", "All Ep").count, 5)
    }

    /// A count or an id that isn't a number is refused as that, not taken as words to look
    /// for; so is an option the tool doesn't have.
    func testAWronglyWrittenCommandIsAUsageError() throws {
        for arguments in [["episodes", "-n", "abc"], ["episodes", "-n"], ["episode", "id:abc"], ["list", "id:x"]] {
            let refused = try run(["--json"] + arguments)
            XCTAssertEqual(refused.status, 64, arguments.joined(separator: " "))
            let body = (try? JSONSerialization.jsonObject(with: refused.error) as? [String: Any])?["error"] as? [String: Any]
            XCTAssertEqual(body?["code"] as? String, "usage")
            XCTAssertTrue((body?["message"] as? String)?.contains("needs a number") == true, "\(body ?? [:])")
        }
        XCTAssertEqual(try refusal("episodes", "--sorted").status, 64)
        XCTAssertEqual(try refusal("shows", "-n", "3").error["code"] as? String, "usage")
        XCTAssertEqual(try refusal("frobnicate").status, 64)
        // No command at all is a usage error too, with the usage on standard error.
        let bare = try run([])
        XCTAssertEqual(bare.status, 64)
        XCTAssertTrue(bare.output.isEmpty)
        XCTAssertTrue(String(decoding: bare.error, as: UTF8.self).contains("follow <feed url>"))
        XCTAssertEqual(try run(["help"]).status, 0)
    }

    /// `--json` and `--library` are taken wherever they stand, and the library from the
    /// environment; after `--` every word is a word.
    func testOptionsAreTakenAnywhereAndTheLibraryFromTheEnvironment() throws {
        let anywhere = try run(["episodes", "--json", "-n", "1"])
        XCTAssertEqual(try XCTUnwrap(JSONSerialization.jsonObject(with: anywhere.output) as? [Any]).count, 1)

        let fromEnvironment = try run(["shows", "--json"], library: false, environment: ["DEEPCUT_LIBRARY": library.path])
        XCTAssertEqual(fromEnvironment.status, 0)
        XCTAssertEqual(try XCTUnwrap(JSONSerialization.jsonObject(with: fromEnvironment.output) as? [Any]).count, 1)

        // -n 2 here is a show's name, not the option.
        let literal = try refusal("episodes", "--", "-n", "2")
        XCTAssertEqual(literal.status, 66)
        XCTAssertEqual(literal.error["message"] as? String, "No show is named “-n 2”.")
    }

    func testAnEpisodeIsActedOnByItsIDOrItsExactTitle() throws {
        let episodes = try objects("episodes")
        let id = try XCTUnwrap(episodes[3]["id"] as? Int)

        // A changing command says what it acted on, as it now stands.
        let marked = try object("mark", "id:\(id)", "finished")
        let matched = try XCTUnwrap(marked["matched"] as? [[String: Any]])
        XCTAssertEqual(ids(matched), [id])
        XCTAssertEqual(matched[0]["title"] as? String, "Alpha 1")
        XCTAssertEqual(matched[0]["finished"] as? Bool, true)
        let saved = try object("save", "id:\(id)", "on")
        XCTAssertEqual((saved["matched"] as? [[String: Any]])?.first?["saved"] as? Bool, true)

        let one = try object("episode", "id:\(id)")
        XCTAssertEqual(one["title"] as? String, "Alpha 1")
        XCTAssertEqual(one["finished"] as? Bool, true)
        XCTAssertEqual(one["saved"] as? Bool, true)

        // By its whole title, letter case aside.
        let unmarked = try object("mark", "alpha 1", "unplayed")
        XCTAssertEqual(ids(try XCTUnwrap(unmarked["matched"] as? [[String: Any]])), [id])

        // Words that are no one episode's title are refused, with what they would match.
        let refused = try refusal("mark", "Alph", "finished")
        XCTAssertEqual(refused.status, 64)
        XCTAssertEqual(refused.error["code"] as? String, "inexact")
        let candidates = try XCTUnwrap(refused.error["candidates"] as? [[String: Any]])
        XCTAssertFalse(candidates.isEmpty)
        XCTAssertEqual((candidates[0]["show"] as? [String: Any])?["title"] as? String, "Alpha Show")
        XCTAssertFalse(try objects("episodes").contains { $0["finished"] as? Bool == true })
        // With --best, the best match is taken.
        let best = try object("--best", "mark", "Alph", "finished")
        XCTAssertEqual((best["matched"] as? [[String: Any]])?.count, 1)

        // Nothing like it at all is not found.
        let nothing = try refusal("save", "Zanzibar", "on")
        XCTAssertEqual(nothing.status, 66)
        XCTAssertEqual(nothing.error["code"] as? String, "not_found")
    }

    func testSeveralEpisodesAreActedOnAtOnce() throws {
        let all = ids(try objects("episodes"))
        let marked = try object("mark", "id:\(all[0])", "id:\(all[2])", "finished")
        XCTAssertEqual(ids(try XCTUnwrap(marked["matched"] as? [[String: Any]])), [all[0], all[2]])
        let finished = try objects("episodes").filter { $0["finished"] as? Bool == true }
        XCTAssertEqual(Set(ids(finished)), [all[0], all[2]])
        // Ids and words together are refused.
        XCTAssertEqual(try refusal("save", "id:\(all[0])", "Alpha", "on").error["code"] as? String, "usage")
        // One id that names nothing refuses them all.
        XCTAssertEqual(try refusal("save", "id:\(all[1])", "id:9999", "on").status, 66)
        XCTAssertFalse(try objects("episodes").contains { $0["saved"] as? Bool == true })
    }

    func testUpNextIsReadAndChangedByID() throws {
        let episodes = try objects("episodes")
        let first = try XCTUnwrap(episodes[0]["id"] as? Int)
        let second = try XCTUnwrap(episodes[2]["id"] as? Int)
        let third = try XCTUnwrap(episodes[4]["id"] as? Int)
        XCTAssertTrue(try objects("upnext").isEmpty)
        let added = try object("upnext", "add", "id:\(first)")
        XCTAssertEqual(ids(try XCTUnwrap(added["matched"] as? [[String: Any]])), [first])
        let queued = try object("upnext", "next", "id:\(second)", "id:\(third)")
        XCTAssertEqual(ids(try XCTUnwrap(queued["matched"] as? [[String: Any]])), [second, third])
        XCTAssertEqual(ids(try XCTUnwrap(queued["upNext"] as? [[String: Any]])), [second, third, first])
        let left = try object("upnext", "remove", "id:\(second)", "id:\(third)")
        XCTAssertEqual(ids(try XCTUnwrap(left["upNext"] as? [[String: Any]])), [first])
        XCTAssertEqual(ids(try objects("upnext")), [first])
        let cleared = try object("upnext", "clear")
        XCTAssertEqual((cleared["upNext"] as? [Any])?.count, 0)
        XCTAssertEqual((cleared["matched"] as? [Any])?.count, 0)
    }

    func testAListIsMadeFilledEmptiedAndDeleted() throws {
        let made = try object("list", "new", "Guest Spots")
        let list = try XCTUnwrap(made["list"] as? [String: Any])
        XCTAssertEqual(list["title"] as? String, "Guest Spots")
        XCTAssertEqual(list["episodes"] as? Int, 0)
        let listID = try XCTUnwrap(list["id"] as? Int)
        XCTAssertTrue(try objects("list", "Guest Spots").isEmpty)

        // A second of the same name would leave the name naming neither.
        let again = try refusal("list", "new", "guest spots")
        XCTAssertEqual(again.error["code"] as? String, "exists")
        XCTAssertEqual(again.status, 1)

        let all = ids(try objects("episodes"))
        let added = try object("list", "add", "Guest Spots", "id:\(all[1])", "id:\(all[3])")
        XCTAssertEqual((added["list"] as? [String: Any])?["episodes"] as? Int, 2)
        XCTAssertEqual(ids(try XCTUnwrap(added["matched"] as? [[String: Any]])), [all[1], all[3]])
        XCTAssertEqual(Set(ids(try objects("list", "id:\(listID)"))), [all[1], all[3]])

        // Changing a list takes its whole name, or --best.
        XCTAssertEqual(try refusal("list", "add", "Guest", "id:\(all[0])").error["code"] as? String, "inexact")
        _ = try object("--best", "list", "add", "Guest", "id:\(all[0])")
        XCTAssertEqual(try objects("list", "Guest Spots").count, 3)

        let removed = try object("list", "remove", "id:\(listID)", "id:\(all[1])")
        XCTAssertEqual((removed["list"] as? [String: Any])?["episodes"] as? Int, 2)
        XCTAssertEqual(Set(ids(try objects("list", "Guest Spots"))), [all[0], all[3]])

        // A list of every episode has nothing to be added.
        XCTAssertEqual(try refusal("list", "add", "All Episodes", "id:\(all[0])").status, 64)
        XCTAssertEqual(try refusal("list", "add", "Guest Spots").error["code"] as? String, "usage")

        let deleted = try object("list", "delete", "guest spots")
        XCTAssertEqual(ids(try XCTUnwrap(deleted["matched"] as? [[String: Any]])), [listID])
        XCTAssertFalse(try objects("lists").contains { $0["title"] as? String == "Guest Spots" })
    }

    /// Unfollowing, the most a mistyped word could undo, takes the show's whole name.
    /// Scripts written when the verbs were `subscribe` and `unsubscribe` still work.
    func testTheOlderVerbsStillWork() throws {
        XCTAssertEqual(try refusal("unsubscribe", "alpha").error["code"] as? String, "inexact")
        let gone = try object("unsubscribe", "ALPHA SHOW", "--remove", "saved", "--clear-progress")
        XCTAssertEqual((gone["matched"] as? [[String: Any]])?.first?["title"] as? String, "Alpha Show")
        XCTAssertTrue(try objects("shows").isEmpty)
        XCTAssertEqual(try refusal("subscribe").error["code"] as? String, "usage")
    }

    func testAShowIsUnfollowedOnlyByItsWholeName() throws {
        let refused = try refusal("unfollow", "alpha")
        XCTAssertEqual(refused.error["code"] as? String, "inexact")
        XCTAssertEqual((refused.error["candidates"] as? [[String: Any]])?.first?["title"] as? String, "Alpha Show")
        XCTAssertEqual(try objects("shows").count, 1)
        // Only unfollow takes --clear-progress: it keeps otherwise.
        XCTAssertEqual(try refusal("shows", "--clear-progress").error["code"] as? String, "usage")
        // What it removes of what was marked is named; anything else is refused.
        XCTAssertEqual(try refusal("unfollow", "ALPHA SHOW", "--remove", "everything").error["code"] as? String, "usage")
        XCTAssertEqual(try refusal("shows", "--remove", "all").error["code"] as? String, "usage")
        let gone = try object("unfollow", "ALPHA SHOW", "--remove", "saved,lists", "--clear-progress")
        XCTAssertEqual((gone["matched"] as? [[String: Any]])?.first?["title"] as? String, "Alpha Show")
        XCTAssertTrue(try objects("shows").isEmpty)
    }

    /// Unfollowing removes what was marked into Recently Deleted, which `restore` puts back.
    func testAnUnfollowGoesToRecentlyDeletedAndIsRestored() throws {
        let id = ids(try objects("episodes"))[0]
        _ = try object("save", "id:\(id)", "on")
        XCTAssertEqual(try refusal("unfollow", "ALPHA SHOW", "--keep", "--remove", "bookmarks").error["code"] as? String, "usage")
        XCTAssertEqual(try refusal("shows", "--keep").error["code"] as? String, "usage")
        _ = try object("unfollow", "ALPHA SHOW")
        XCTAssertEqual(try refusal("episode", "id:\(id)").error["code"] as? String, "not_found", "the saved mark went, and its episode with it")

        let deleted = try objects("deleted")
        XCTAssertEqual(deleted.count, 1)
        XCTAssertEqual((deleted[0]["show"] as? [String: Any])?["title"] as? String, "Alpha Show")
        XCTAssertEqual(deleted[0]["saved"] as? Int, 1)
        let entry = try XCTUnwrap(deleted[0]["id"] as? Int)

        XCTAssertEqual(try refusal("restore", "id:\(entry + 100)").error["code"] as? String, "not_found")
        XCTAssertEqual(try refusal("restore", "Alpha").error["code"] as? String, "usage")
        let restored = try object("restore", "id:\(entry)")
        XCTAssertEqual((restored["restored"] as? [String: Any])?["id"] as? Int, entry)
        XCTAssertEqual(try object("episode", "id:\(id)")["saved"] as? Bool, true, "back, with the id it had")
        XCTAssertTrue(try objects("deleted").isEmpty)
        XCTAssertTrue(try objects("shows").isEmpty, "the show stays unfollowed")
    }

    /// A deleted list and a deleted bookmark are in Recently Deleted too, each with its kind, and
    /// `restore list:` and `restore bookmark:` put them back.
    func testDeletedListsAndBookmarksAreListedAndRestored() throws {
        let id = ids(try objects("episodes"))[0]
        _ = try object("list", "new", "Keepers")
        _ = try object("list", "add", "Keepers", "id:\(id)")
        _ = try object("list", "delete", "Keepers")
        let added = try object("bookmark", "add", "id:\(id)", "12:30", "--note", "kicker")
        let bookmarkID = try XCTUnwrap(((added["matched"] as? [[String: Any]])?.first)?["id"] as? String)
        _ = try object("bookmark", "remove", bookmarkID)

        let deleted = try objects("deleted")
        XCTAssertEqual(deleted.compactMap { $0["kind"] as? String }, ["list", "bookmark"])
        XCTAssertEqual((deleted[0]["list"] as? [String: Any])?["title"] as? String, "Keepers")
        XCTAssertEqual(deleted[0]["handAdded"] as? Int, 1)
        XCTAssertEqual((deleted[1]["bookmark"] as? [String: Any])?["note"] as? String, "kicker")
        let listEntry = try XCTUnwrap(deleted[0]["id"] as? Int)
        let bookmarkEntry = try XCTUnwrap(deleted[1]["id"] as? Int)

        XCTAssertEqual(try refusal("restore", "list:\(listEntry + 100)").error["code"] as? String, "not_found")
        XCTAssertEqual(try refusal("restore", "show:\(listEntry)").error["code"] as? String, "usage")
        _ = try object("restore", "list:\(listEntry)")
        _ = try object("restore", "bookmark:\(bookmarkEntry)")
        XCTAssertTrue(try objects("deleted").isEmpty)
        XCTAssertEqual(try objects("lists").filter { $0["title"] as? String == "Keepers" }.count, 1)
        XCTAssertEqual(try objects("bookmarks", "id:\(id)").first?["note"] as? String, "kicker")
    }

    func testUnfollowWithKeepKeepsWhatWasMarked() throws {
        let id = ids(try objects("episodes"))[0]
        _ = try object("save", "id:\(id)", "on")
        _ = try object("unfollow", "ALPHA SHOW", "--keep")
        XCTAssertEqual(try object("episode", "id:\(id)")["saved"] as? Bool, true)
        // Every unfollow is in Recently Deleted; this one removed nothing.
        let deleted = try objects("deleted")
        XCTAssertEqual(deleted.compactMap { $0["kind"] as? String }, ["show"])
        XCTAssertEqual(deleted.first.map { [$0["listEpisodes"], $0["saved"], $0["bookmarks"], $0["downloads"]].compactMap { $0 as? Int } },
                       [0, 0, 0, 0])
        XCTAssertNotNil(try object("restore", "id:\(try XCTUnwrap(deleted.first?["id"] as? Int))")["restored"])
        XCTAssertTrue(try objects("deleted").isEmpty)
    }

    /// What came in since a instant: by the date each episode was first seen here.
    func testEpisodesSinceAnInstantAreWhatCameInSince() async throws {
        XCTAssertEqual(try objects("episodes", "--since", "1h").count, 5)
        let instant = Date()
        try await Task.sleep(for: .milliseconds(20))
        let feed = ParsedFeed(
            title: "Beta Show", author: nil, summary: nil, artworkURL: nil,
            episodes: [ParsedEpisode(
                guid: "beta-0", title: "Beta 0", description: "", audioURL: "https://example.com/beta-0.mp3",
                // Published long ago: when it came in is what counts.
                publishedAt: Date(timeIntervalSince1970: 1_000_000_000)
            )]
        )
        let database = try PodcastDatabase(at: library)
        _ = try await database.upsertFeed(feedURL: "https://example.com/beta.rss", feed: feed)
        await database.checkpoint()

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let since = formatter.string(from: instant)
        let new = try objects("episodes", "--since", since)
        XCTAssertEqual(new.map { $0["title"] as? String }, ["Beta 0"])
        XCTAssertNotNil(new[0]["added"] as? String)
        XCTAssertEqual(try objects("episodes", "Alpha Show", "--since", since).count, 0)
        XCTAssertEqual(try objects("episodes", "--since", "1h", "-n", "2").count, 2)
        XCTAssertEqual(try refusal("episodes", "--since", "soon").status, 64)
    }

    func testOPMLAsJSONIsTheDocumentInAString() throws {
        let opml = try XCTUnwrap(try object("opml")["opml"] as? String)
        XCTAssertTrue(opml.contains("https://example.com/alpha.rss"))
    }

    func testAFailureIsJSONTooWithACodeAndAnExitStatus() throws {
        let result = try run(["--json", "episode", "id:9999"])
        XCTAssertEqual(result.status, 66)
        XCTAssertTrue(result.output.isEmpty)
        let failure = try XCTUnwrap(JSONSerialization.jsonObject(with: result.error) as? [String: [String: String]])
        XCTAssertEqual(failure["error"], ["code": "not_found", "message": "No episode has id 9999."])

        // Without the flag, the same in words.
        let plain = try run(["episode", "id:9999"])
        XCTAssertEqual(plain.status, 66)
        XCTAssertEqual(String(decoding: plain.error, as: UTF8.self), "No episode has id 9999.\n")
    }

    /// Every line `play` is sent is answered, a mistake with what was wrong.
    func testPlayAnswersEveryCommand() throws {
        let id = try XCTUnwrap(try objects("episodes")[0]["id"] as? Int)
        let result = try run(["--json", "play", "id:\(id)"], input: "bogus\nspeed 5\nseek\nstatus\nstop\n")
        let lines = String(decoding: result.output, as: UTF8.self).split(separator: "\n")
        let replies = lines.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .filter { $0["cmd"] != nil }
        XCTAssertEqual(replies.map { $0["cmd"] as? String }, ["bogus", "speed 5", "seek", "status", "stop"])
        XCTAssertEqual(replies.map { $0["ok"] as? Bool }, [nil, nil, nil, true, true])
        for reply in replies.prefix(3) {
            XCTAssertEqual((reply["error"] as? [String: Any])?["code"] as? String, "usage")
        }
    }

    // MARK: - Tool faults, each with a test that failed before its fix

    /// A feed served with no Cache-Control is fresh for a while by the rule of thumb, and the
    /// tool's cache on disk, shared by every library, answered a new library's follow with
    /// a copy fetched hours before, asking the server nothing.
    func testAFollowFetchesTheFeedAfreshWhateverAnotherLibraryFetchedBefore() throws {
        let title = LockedText("First Title")
        let server = try LocalHTTPServer { _, _, _, _ in
            let feed = """
            <?xml version="1.0"?><rss version="2.0"><channel><title>\(title.value)</title>
            <item><guid>cached-1</guid><title>One</title><pubDate>Mon, 13 Nov 2023 10:00:00 GMT</pubDate>
            <enclosure url="https://example.com/cached-1.mp3" type="audio/mpeg" length="1"/></item>
            </channel></rss>
            """
            return (200, ["Content-Type": "application/rss+xml", "Last-Modified": "Mon, 13 Nov 2023 10:00:00 GMT"], Data(feed.utf8))
        }
        let address = server.address + "/feed-\(UUID().uuidString).xml"
        let first = folder.appending(path: "First.sqlite").path
        let second = folder.appending(path: "Second.sqlite").path
        let one = try run(["--library", first, "--json", "follow", address], library: false)
        XCTAssertEqual(one.status, 0, String(decoding: one.error, as: UTF8.self))
        title.value = "Second Title"
        let two = try run(["--library", second, "--json", "follow", address], library: false)
        XCTAssertEqual(two.status, 0, String(decoding: two.error, as: UTF8.self))
        let show = try XCTUnwrap(JSONSerialization.jsonObject(with: two.output) as? [String: Any])
        XCTAssertEqual(show["title"] as? String, "Second Title", "answered from a cache another library left")
    }

    /// The engine's settings are each library's own: when feeds were last refreshed was kept
    /// in the tool's defaults, shared by every library the tool had opened.
    func testWhenFeedsWereLastRefreshedIsEachLibrarysOwn() async throws {
        let server = try LocalHTTPServer { _, _, _, _ in
            let feed = """
            <?xml version="1.0"?><rss version="2.0"><channel><title>Shared Feed</title>
            <item><guid>one</guid><title>One</title><pubDate>Mon, 13 Nov 2023 10:00:00 GMT</pubDate>
            <enclosure url="https://example.com/one.mp3" type="audio/mpeg" length="1"/></item>
            </channel></rss>
            """
            return (200, ["Content-Type": "application/rss+xml"], Data(feed.utf8))
        }
        let address = server.address + "/feed-\(UUID().uuidString).xml"
        let first = folder.appending(path: "First.sqlite")
        let second = folder.appending(path: "Second.sqlite")
        for file in [first, second] {
            let result = try run(["--library", file.path, "follow", address], library: false)
            XCTAssertEqual(result.status, 0, String(decoding: result.error, as: UTF8.self))
        }
        let refreshed = try run(["--library", first.path, "refresh"], library: false)
        XCTAssertEqual(refreshed.status, 0, String(decoding: refreshed.error, as: UTF8.self))

        let stored = try await PodcastDatabase(at: first).hostSyncValue(forKey: "engine.defaults")
        let text = try XCTUnwrap(stored)
        let data = try XCTUnwrap(Data(base64Encoded: text))
        let values = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertNotNil(values[PodcastRepository.lastCheckedDefaultsKey] as? Date)
        let other = try await PodcastDatabase(at: second).hostSyncValue(forKey: "engine.defaults")
        XCTAssertNil(other, "the second library was never refreshed and holds no time")
    }

    /// A show of `count` episodes, each titled "<word> <n>", put straight into the library.
    private func addShow(_ word: String, episodes count: Int) async throws {
        let feed = ParsedFeed(
            title: "\(word) Show", author: nil, summary: nil, artworkURL: nil,
            episodes: (0 ..< count).map { (index: Int) -> ParsedEpisode in
                ParsedEpisode(
                    guid: "\(word)-\(index)", title: "\(word) \(index)", description: "",
                    audioURL: "https://example.com/\(word)-\(index).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_600_000_000 + index * 86_400)),
                    duration: 1800, artworkURL: nil
                )
            }
        )
        let database = try PodcastDatabase(at: library)
        _ = try await database.upsertFeed(feedURL: "https://example.com/\(word).rss", feed: feed)
        await database.checkpoint()
    }

    /// `search --show` says how many match in all, not how many it listed, and `--offset`
    /// reads on past the 500 it lists at a time.
    func testASearchWithinOneShowCountsEveryMatchAndReadsOnPastItsCap() async throws {
        try await addShow("Wombat", episodes: 505)
        let first = try objects("search", "wombat", "--show", "Wombat Show")
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0]["matches"] as? Int, 505)
        XCTAssertEqual((first[0]["episodes"] as? [Any])?.count, 500)
        XCTAssertEqual(first[0]["more"] as? Int, 5)
        let rest = try objects("search", "wombat", "--show", "Wombat Show", "--offset", "500")
        XCTAssertEqual(rest[0]["matches"] as? Int, 505)
        XCTAssertEqual(rest[0]["more"] as? Int, 0)
        let restIDs = Set(ids(try XCTUnwrap(rest[0]["episodes"] as? [[String: Any]])))
        XCTAssertEqual(restIDs.count, 5)
        XCTAssertTrue(restIDs.isDisjoint(with: ids(try XCTUnwrap(first[0]["episodes"] as? [[String: Any]]))))
        // Only within a show, and only a number.
        XCTAssertEqual(try refusal("search", "wombat", "--offset", "5").status, 64)
        XCTAssertEqual(try refusal("search", "wombat", "--show", "Wombat Show", "--offset", "-1").status, 64)
    }

    /// A list "Keepers" holding one episode of a show that isn't followed; its (negative) id.
    private func addHeldEpisode() async throws -> Int {
        let repository = PodcastRepository(database: try PodcastDatabase(at: library))
        let listID = try await repository.saveEpisodeList(
            title: "Keepers", showID: nil, selectedShowIDs: [], sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        let outside = EphemeralPreviewEpisode.make(
            feedURL: "https://example.com/outside.xml", guid: "outside-1", title: "Outside 1", showTitle: "Outside Show",
            episodeDescription: "", audioURL: "https://example.com/outside-1.mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 600,
            episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
        _ = try await repository.addHeldEpisode(outside, toListID: listID, shown: false)
        await repository.checkpoint()
        let held = try objects("list", "Keepers")
        XCTAssertEqual(held.count, 1)
        let id = try XCTUnwrap(held.first?["id"] as? Int)
        XCTAssertGreaterThan(id, 0, "a row like any other, under a show that isn't followed")
        return id
    }

    /// `mark` and `save` act on a list's episode of a show that isn't followed, as the
    /// app's do: they failed, and the saved mark said false and wrote nothing.
    func testAHeldEpisodeIsMarkedAndSaved() async throws {
        let id = try await addHeldEpisode()
        let marked = try object("mark", "id:\(id)", "finished")
        XCTAssertEqual((marked["matched"] as? [[String: Any]])?.first?["finished"] as? Bool, true)
        let saved = try object("save", "id:\(id)", "on")
        XCTAssertEqual((saved["matched"] as? [[String: Any]])?.first?["saved"] as? Bool, true)
        let read = try object("episode", "id:\(id)")
        XCTAssertEqual(read["finished"] as? Bool, true)
        XCTAssertEqual(read["saved"] as? Bool, true)

        let unmarked = try object("mark", "id:\(id)", "unplayed")
        XCTAssertEqual((unmarked["matched"] as? [[String: Any]])?.first?["finished"] as? Bool, false)
        let off = try object("save", "id:\(id)", "off")
        XCTAssertEqual((off["matched"] as? [[String: Any]])?.first?["saved"] as? Bool, false)
        // Still the list's.
        XCTAssertEqual(ids(try objects("list", "Keepers")), [id])
    }

    /// A WAV file of silence.
    private static func silence(seconds: Double) -> Data {
        let rate = 8000
        let size = Int(seconds * Double(rate)) * 2
        var data = Data()
        func put(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func put32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) } }
        func put16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) } }
        put("RIFF"); put32(36 + size); put("WAVE")
        put("fmt "); put32(16); put16(1); put16(1); put32(rate); put32(rate * 2); put16(2); put16(16)
        put("data"); put32(size)
        data.append(Data(count: size))
        return data
    }

    /// A show of one silent episode the player can load, from a file; its id.
    private func addQuietEpisode(seconds: Double) async throws -> Int {
        let file = folder.appending(path: "quiet.wav")
        try Self.silence(seconds: seconds).write(to: file)
        let feed = ParsedFeed(
            title: "Quiet Show", author: nil, summary: nil, artworkURL: nil,
            episodes: [ParsedEpisode(
                guid: "quiet-1", title: "Quiet 1", description: "", audioURL: file.absoluteString,
                publishedAt: Date(timeIntervalSince1970: 1_000_000_000), duration: seconds, artworkURL: nil
            )]
        )
        let database = try PodcastDatabase(at: library)
        _ = try await database.upsertFeed(feedURL: "https://example.com/quiet.rss", feed: feed)
        await database.checkpoint()
        return try XCTUnwrap(try objects("episodes", "Quiet Show").first?["id"] as? Int)
    }

    /// What `play --json` printed: its replies and its statuses, apart.
    private func played(_ output: Data) -> (replies: [[String: Any]], statuses: [[String: Any]]) {
        let lines = String(decoding: output, as: UTF8.self).split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        return (lines.filter { $0["cmd"] != nil }, lines.filter { $0["state"] != nil })
    }

    /// The player's speed is each library's own: it was kept in the tool's defaults, shared
    /// by every library and every `play`.
    func testThePlayersSpeedIsEachLibrarysOwn() async throws {
        let id = try await addQuietEpisode(seconds: 30)
        let other = folder.appending(path: "Other.sqlite")
        try FileManager.default.copyItem(at: library, to: other)

        let set = try run(["--json", "play", "id:\(id)"], input: "speed 1.5\nstop\n")
        XCTAssertEqual(set.status, 0, String(decoding: set.error, as: UTF8.self))
        XCTAssertEqual(played(set.output).statuses.last?["speed"] as? Double, 1.5)

        let elsewhere = try run(["--library", other.path, "--json", "play", "id:\(id)"], library: false, input: "status\nstop\n")
        XCTAssertEqual(elsewhere.status, 0, String(decoding: elsewhere.error, as: UTF8.self))
        XCTAssertEqual(played(elsewhere.output).statuses.last?["speed"] as? Double, 1)

        let again = try run(["--json", "play", "id:\(id)"], input: "status\nstop\n")
        XCTAssertEqual(played(again.output).statuses.last?["speed"] as? Double, 1.5)
    }

    /// `play` says where it ended once, last, and truly: `ended` was printed three times as
    /// the once-a-second report ran on through the wait for the end, `stopped` twice, and a
    /// `stop` just after the end said "stopped" at 0 for a finished episode.
    func testPlaySaysWhereItEndedOnceAndTruly() async throws {
        let id = try await addQuietEpisode(seconds: 1)
        let terminal: Set<String> = ["ended", "stopped", "failed"]

        // Played to its end, the input still open.
        let ended = played(try run(["--json", "play", "id:\(id)"], typed: []).output).statuses
        XCTAssertEqual(ended.filter { terminal.contains($0["state"] as? String ?? "") }.count, 1, "\(ended)")
        XCTAssertEqual(ended.last?["state"] as? String, "ended")
        XCTAssertEqual(ended.last?["position"] as? Double ?? 0, 1, accuracy: 0.25)
        XCTAssertEqual(try object("episode", "id:\(id)")["finished"] as? Bool, true)

        // Stopped.
        let stopped = played(try run(["--json", "play", "id:\(id)"], input: "stop\n").output).statuses
        XCTAssertEqual(stopped.filter { terminal.contains($0["state"] as? String ?? "") }.count, 1, "\(stopped)")
        XCTAssertEqual(stopped.last?["state"] as? String, "stopped")

        // Stopped once it had ended, while it waited to be sure: it ended, at its end.
        _ = try object("mark", "id:\(id)", "unplayed")
        let late = played(try run(["--json", "play", "id:\(id)"], typed: [(after: 3, line: "stop")]).output).statuses
        XCTAssertEqual(late.filter { terminal.contains($0["state"] as? String ?? "") }.count, 1, "\(late)")
        XCTAssertEqual(late.last?["state"] as? String, "ended")
        XCTAssertEqual(late.last?["position"] as? Double ?? 0, 1, accuracy: 0.25)
    }

    /// `play` plays the one episode it was asked for: at its end it leaves the library's Up Next
    /// alone (the hand-picked part syncs, so playing on would empty the phone's too) and every
    /// status line is that episode's.
    func testPlayEndsWithItsEpisodeAndLeavesUpNextAlone() async throws {
        let id = try await addQuietEpisode(seconds: 1)
        let other = ParsedFeed(
            title: "Other Show", author: nil, summary: nil, artworkURL: nil,
            episodes: [ParsedEpisode(
                guid: "other-1", title: "Other 1", description: "", audioURL: folder.appending(path: "quiet.wav").absoluteString,
                publishedAt: Date(timeIntervalSince1970: 1_000_000_100), duration: 1, artworkURL: nil
            )]
        )
        let database = try PodcastDatabase(at: library)
        _ = try await database.upsertFeed(feedURL: "https://example.com/other.rss", feed: other)
        await database.checkpoint()
        let queued = try XCTUnwrap(try objects("episodes", "Other Show").first?["id"] as? Int)
        _ = try object("upnext", "add", "id:\(queued)")

        let statuses = played(try run(["--json", "play", "id:\(id)"], typed: []).output).statuses
        XCTAssertEqual(statuses.last?["state"] as? String, "ended", "\(statuses)")
        XCTAssertTrue(statuses.allSatisfy { ($0["id"] as? Int).map { $0 == id } ?? true }, "\(statuses)")
        XCTAssertEqual(ids(try objects("upnext")), [queued])
        XCTAssertEqual(try object("episode", "id:\(queued)")["finished"] as? Bool, false)
    }

    /// `list new --order`: newest first unless asked, oldest first, or as the episodes were
    /// added.
    func testAListIsMadeInTheOrderAsked() throws {
        let all = ids(try objects("episodes"))
        func filled(_ name: String, _ order: [String]) throws -> [Int] {
            let made = try run(["--json", "list", "new", name] + order)
            XCTAssertEqual(made.status, 0, String(decoding: made.error, as: UTF8.self))
            _ = try object("list", "add", name, "id:\(all[2])", "id:\(all[0])", "id:\(all[3])")
            _ = try object("list", "add", name, "id:\(all[1])")
            return ids(try objects("list", name))
        }
        XCTAssertEqual(try filled("Plain", []), [all[0], all[1], all[2], all[3]])
        XCTAssertEqual(try filled("Newest", ["--order", "newest"]), [all[0], all[1], all[2], all[3]])
        XCTAssertEqual(try filled("Oldest", ["--order", "oldest"]), [all[3], all[2], all[1], all[0]])
        XCTAssertEqual(try filled("Added", ["--order", "added"]), [all[2], all[0], all[3], all[1]])

        let unknown = try refusal("list", "new", "Odd", "--order", "random")
        XCTAssertEqual(unknown.status, 64)
        XCTAssertEqual(unknown.error["code"] as? String, "usage")
        XCTAssertFalse(try objects("lists").contains { $0["title"] as? String == "Odd" })
        XCTAssertEqual(try refusal("list", "Added", "--order", "oldest").error["code"] as? String, "usage")
        XCTAssertEqual(try refusal("episodes", "--order", "oldest").error["code"] as? String, "usage")
    }

    /// `play --until-end` plays to the end though its input ends at once, and out of a pause
    /// asked for before it ended; without it the end of input stops it.
    func testPlayUntilTheEndOutlastsItsInput() async throws {
        let id = try await addQuietEpisode(seconds: 4)
        let terminal: Set<String> = ["ended", "stopped", "failed"]

        let stopped = played(try run(["--json", "play", "id:\(id)"], input: "").output).statuses
        XCTAssertEqual(stopped.last?["state"] as? String, "stopped", "\(stopped)")
        XCTAssertEqual(try object("episode", "id:\(id)")["finished"] as? Bool, false)

        let result = try run(["--json", "play", "--until-end", "id:\(id)"], input: "pause\n")
        XCTAssertEqual(result.status, 0, String(decoding: result.error, as: UTF8.self))
        let (replies, ended) = played(result.output)
        XCTAssertEqual(replies.first?["ok"] as? Bool, true)
        XCTAssertEqual(ended.filter { terminal.contains($0["state"] as? String ?? "") }.count, 1, "\(ended)")
        XCTAssertEqual(ended.last?["state"] as? String, "ended")
        XCTAssertEqual(try object("episode", "id:\(id)")["finished"] as? Bool, true)

        XCTAssertEqual(try refusal("episodes", "--until-end").error["code"] as? String, "usage")
    }

    /// A signal stops `play` as `stop` does, its place kept, and the tool exits 0.
    func testASignalStopsPlayCleanly() async throws {
        let id = try await addQuietEpisode(seconds: 30)
        let process = Process()
        process.executableURL = try tool()
        process.arguments = ["--library", library.path, "--json", "play", "--until-end", "id:\(id)"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        // Never `waitUntilExit`, which spins a run loop and once waited for good here: the
        // process is watched with a deadline.
        try process.run()
        try await Task.sleep(for: .seconds(3))
        process.terminate()
        var waited = 0.0
        while process.isRunning, waited < 20 {
            try await Task.sleep(for: .milliseconds(100))
            waited += 0.1
        }
        guard !process.isRunning else {
            process.interrupt()
            kill(process.processIdentifier, SIGKILL)
            return XCTFail("play didn't end within 20 seconds of SIGTERM.")
        }
        let said = output.fileHandleForReading.readDataToEndOfFile()
        XCTAssertEqual(process.terminationReason, .exit)
        XCTAssertEqual(process.terminationStatus, 0)
        let statuses = played(said).statuses
        XCTAssertEqual(statuses.last?["state"] as? String, "stopped", "\(statuses)")
        XCTAssertGreaterThan(statuses.last?["position"] as? Double ?? 0, 0.5)
        XCTAssertEqual(try object("episode", "id:\(id)")["finished"] as? Bool, false)
    }

    /// A list named as one of `list`'s verbs is read after `--`, and the tool makes none
    ///.
    func testAListNamedAsAVerbIsReadAfterTheDashes() async throws {
        let repository = PodcastRepository(database: try PodcastDatabase(at: library))
        // As the app may name one.
        _ = try await repository.saveEpisodeList(
            title: "Add", showID: nil, selectedShowIDs: [], sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        await repository.checkpoint()
        XCTAssertEqual(try objects("list", "--", "add").count, 0)
        XCTAssertEqual(try objects("list", "-n", "5", "--", "Add").count, 0)
        let made = try refusal("list", "new", "delete")
        XCTAssertEqual(made.status, 64)
        XCTAssertEqual(made.error["code"] as? String, "usage")
        XCTAssertFalse(try objects("lists").contains { $0["title"] as? String == "delete" })
        // A verb before the dashes is still one.
        _ = try object("list", "new", "--", "Remove Later")
        XCTAssertTrue(try objects("lists").contains { $0["title"] as? String == "Remove Later" })
    }

    /// `episode` reads several by id together, as an array; one is still an object. It read
    /// "id:1 id:2" as one id and said "id: needs a number".
    func testSeveralEpisodesAreReadByID() throws {
        let all = ids(try objects("episodes"))
        let two = try objects("episode", "id:\(all[0])", "id:\(all[3])")
        XCTAssertEqual(ids(two), [all[0], all[3]])
        XCTAssertEqual(two[1]["notesText"] as? String, "Notes 1")
        XCTAssertEqual(try object("episode", "id:\(all[0])")["id"] as? Int, all[0])
        XCTAssertEqual(try refusal("episode", "id:\(all[0])", "id:9999").status, 66)
        // A command about one episode says so.
        let chapters = try refusal("chapters", "id:\(all[0])", "id:\(all[1])")
        XCTAssertEqual(chapters.status, 64)
        XCTAssertEqual(chapters.error["message"] as? String, "chapters takes one episode.")
    }

    /// A command given only ids doesn't wait for the search index to be finished: the first
    /// `mark id:…` after a big follow paid for it.
    func testACommandGivenOnlyIDsDoesntFinishTheSearchIndex() async throws {
        let id = try XCTUnwrap(try objects("episodes")[0]["id"] as? Int)
        try await addShow("Numbat", episodes: 250)
        _ = try object("mark", "id:\(id)", "finished")
        _ = try object("episode", "id:\(id)")
        _ = try object("upnext", "add", "id:\(id)")
        let database = try PodcastDatabase(at: library)
        let left = try await database.indexEpisodesForSearch(limit: 500)
        XCTAssertGreaterThan(left, 0, "the index was finished for a command that finds nothing by words")
    }

    /// The tool says its own name, not the package's, and a refresh's failures carry a code
    /// as a command's do. A page that isn't a feed is
    /// `invalid_feed`, as the README says, not `failed`.
    func testTheToolSaysItsOwnNameAndAFeedThatIsntOneIsInvalid() throws {
        let page = LockedText("feed")
        let server = try LocalHTTPServer { _, _, _, _ in
            if page.value == "page" {
                return (200, ["Content-Type": "text/html"], Data("<!doctype html><html><head><meta charset=utf-8><title>Example</title></head><body><p>Not a feed<br></body></html>".utf8))
            }
            let feed = """
            <?xml version="1.0"?><rss version="2.0"><channel><title>Served Show</title>
            <item><guid>served-1</guid><title>One</title><pubDate>Mon, 13 Nov 2023 10:00:00 GMT</pubDate>
            <enclosure url="https://example.com/served-1.mp3" type="audio/mpeg" length="1"/></item>
            </channel></rss>
            """
            return (200, ["Content-Type": "application/rss+xml"], Data(feed.utf8))
        }
        let address = server.address + "/feed-\(UUID().uuidString).xml"

        let opml = try XCTUnwrap(try object("opml")["opml"] as? String)
        XCTAssertFalse(opml.contains("DeepCutKit"), opml)
        XCTAssertTrue(opml.contains("deepcut Follows"), opml)

        page.value = "page"
        let refused = try refusal("follow", address)
        XCTAssertEqual(refused.error["code"] as? String, "invalid_feed")
        XCTAssertEqual(refused.status, 1)
        let words = try XCTUnwrap(refused.error["message"] as? String)
        XCTAssertFalse(words.contains("DeepCutKit"), words)

        page.value = "feed"
        _ = try object("follow", address)
        _ = try object("unfollow", "Alpha Show")
        page.value = "page"
        let refreshed = try object("refresh")
        let failed = try XCTUnwrap(refreshed["failed"] as? [[String: Any]])
        XCTAssertEqual(failed.count, 1)
        XCTAssertEqual(failed.first?["code"] as? String, "invalid_feed")
        let reason = try XCTUnwrap(failed.first?["reason"] as? String)
        XCTAssertTrue(reason.contains("deepcut"), reason)
        XCTAssertFalse(reason.contains("DeepCutKit"), reason)
    }

    /// `--best` is refused where it would do nothing, as `-n` is.
    func testBestIsRefusedWhereItDoesNothing() throws {
        for arguments in [
            ["shows"], ["episodes"], ["search", "alpha"], ["lists"], ["list", "All Episodes"], ["list", "new", "Picks"],
            ["upnext"], ["upnext", "clear"], ["episode", "Alpha 1"], ["opml"],
        ] {
            let refused = try refusal(["--best"] + arguments)
            XCTAssertEqual(refused.status, 64, arguments.joined(separator: " "))
            XCTAssertTrue((refused.error["message"] as? String)?.contains("--best") == true, "\(refused.error)")
        }
        XCTAssertFalse(try objects("lists").contains { $0["title"] as? String == "Picks" })
        // Where it does something, it is taken.
        XCTAssertEqual((try object("--best", "mark", "Alph", "finished")["matched"] as? [Any])?.count, 1)
    }

    /// `--json help` prints the usage as JSON, the one thing a reader of `--json` takes
    ///.
    func testHelpAsJSONIsTheUsageInAString() throws {
        let help = try object("help")
        XCTAssertTrue((help["usage"] as? String)?.contains("follow <feed url>") == true)
    }

    /// The help and the messages, as the copywriter proposed.
    func testTheHelpAndMessagesSayWhatTheyMean() async throws {
        let help = String(decoding: try run(["help"]).output, as: UTF8.self)
        for words in [
            "mark <episodes> finished|unplayed", "Mark them finished, or unplayed",
            "The episodes you put up next, in play order", "upnext next <episodes>        Play them next",
            "or the passphrase was missing or wrong", "or turned down the sign-in",
        ] {
            XCTAssertTrue(help.contains(words), words)
        }
        XCTAssertFalse(help.contains("(mark <episodes> unplayed: unplayed)"))

        // Each list a name could mean, said once.
        let ambiguous = String(decoding: try run(["list", "e"]).error, as: UTF8.self)
        XCTAssertTrue(ambiguous.hasPrefix("“e” matches "), ambiguous)
        XCTAssertEqual(ambiguous.components(separatedBy: "All Episodes").count - 1, 1, ambiguous)

        XCTAssertEqual(try refusal("sync").error["message"] as? String, "sync needs a folder or a WebDAV address.")

        try await addShow("Single", episodes: 1)
        let said = String(decoding: try run(["sync", folder.appending(path: "Shared").path]).output, as: UTF8.self)
        XCTAssertTrue(said.hasSuffix(": 2 shows.\n"), said)
        _ = try object("unfollow", "Alpha Show")
        let one = String(decoding: try run(["sync", folder.appending(path: "Shared").path]).output, as: UTF8.self)
        XCTAssertTrue(one.hasSuffix(": 1 show.\n"), one)
    }

    /// Syncing with a WebDAV folder: the copy is remembered, so a folder without it later is
    /// a failure that deletes nothing and starts nothing; a copy started
    /// again in its place is merged afresh; a round that fails says why (fault 5); and a
    /// sign-in written into the address is refused (fault 4).
    func testSyncingWithAWebDAVFolderRemembersItsCopyAndSaysWhyARoundFailed() throws {
        FakeWebDAVServer.reset()
        defer { FakeWebDAVServer.reset() }
        let server = try LocalHTTPServer { method, path, headers, body in
            let answer = FakeWebDAVServer.respond(method: method, path: path, headers: headers, body: body)
            return (answer.0, answer.1, answer.2)
        }
        let address = server.address + "/dav/DeepCut"
        let meta = "/dav/DeepCut/deepcut.json"
        let first = try run(["--json", "sync", address])
        XCTAssertEqual(first.status, 0, String(decoding: first.error, as: UTF8.self))
        let records = FakeWebDAVServer.with { $0.files.keys.filter { $0 != meta }.sorted() }
        XCTAssertFalse(records.isEmpty)

        // The meta file missing for now: refused, and nothing deleted or started.
        let kept = FakeWebDAVServer.with { $0.files.removeValue(forKey: meta) }
        let missing = try refusal("sync", address)
        XCTAssertEqual(missing.status, 66)
        XCTAssertEqual(FakeWebDAVServer.with { $0.files.keys.filter { $0 != meta }.sorted() }, records)
        XCTAssertNil(FakeWebDAVServer.with { $0.files[meta] })
        // A folder emptied (renamed and made again): not started again without being asked.
        let files = FakeWebDAVServer.with { state in
            defer { state.files = [:] }
            return state.files
        }
        let empty = try refusal("sync", address)
        XCTAssertEqual(empty.status, 66)
        XCTAssertTrue(FakeWebDAVServer.with { $0.files.isEmpty })
        FakeWebDAVServer.with { state in
            state.files = files
            state.files[meta] = kept
        }
        let back = try run(["--json", "sync", address])
        XCTAssertEqual(back.status, 0, String(decoding: back.error, as: UTF8.self))

        // Started again in its place, asked for: the library is sent to it afresh.
        let fresh = try run(["--json", "sync", "--new-copy", address])
        XCTAssertEqual(fresh.status, 0, String(decoding: fresh.error, as: UTF8.self))
        FakeWebDAVServer.with { state in
            state.files = state.files.filter { $0.key == meta }
            var read = try! WebDAVSyncStore.readMeta(state.files[meta]!.data)
            read.id = UUID().uuidString
            state.put(meta, try! JSONEncoder().encode(read))
        }
        let again = try run(["--json", "sync", address])
        XCTAssertEqual(again.status, 0, String(decoding: again.error, as: UTF8.self))
        XCTAssertFalse(FakeWebDAVServer.with { $0.files.keys.filter { $0 != meta }.isEmpty }, "nothing was sent to the new copy")

        // A round that failed says why.
        FakeWebDAVServer.with { $0.listsNoETags = true }
        let failed = try refusal("sync", address)
        XCTAssertEqual(failed.status, 69)
        let words = try XCTUnwrap(failed.error["message"] as? String)
        XCTAssertTrue(words.hasPrefix("Couldn’t sync with 127.0.0.1: "), words)
        XCTAssertGreaterThan(words.count, "Couldn’t sync with 127.0.0.1: ".count + 10, words)
        FakeWebDAVServer.with { $0.listsNoETags = false }

        // A copy a later build keeps: the tool says its own name.
        FakeWebDAVServer.with { state in
            var read = try! WebDAVSyncStore.readMeta(state.files[meta]!.data)
            read.format = WebDAVSyncStore.format + 1
            state.put(meta, try! JSONEncoder().encode(read))
        }
        let later = try refusal("sync", address)
        XCTAssertEqual(later.error["message"] as? String, "deepcut needs an update to sync with this copy.")

        // A sign-in in the address.
        let signed = try refusal("sync", server.address.replacingOccurrences(of: "http://", with: "http://reader:secret@") + "/dav/DeepCut")
        XCTAssertEqual(signed.status, 64)
    }
    // MARK: - Up Next's limit, season and bookmark fields, bookmarks, filters, ids and listening

    /// Follows a show made in hand into the test's library.
    private func follow(_ feed: ParsedFeed, at address: String) async throws -> Int64 {
        let repository = PodcastRepository(database: try PodcastDatabase(at: library), feedLoader: { _, _ in feed })
        let show = try await repository.importShow(from: address)
        await repository.checkpoint()
        return show.id
    }

    private func numbered(_ count: Int, show: String, numbering: (Int) -> EpisodeNumbering = { _ in .none }) -> ParsedFeed {
        ParsedFeed(
            title: show, author: nil, summary: nil, artworkURL: nil,
            episodes: (0 ..< count).map { index in
                ParsedEpisode(
                    guid: "\(show)-\(index)", title: "\(show) \(index)", description: "",
                    audioURL: "https://example.com/\(show)-\(index).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_600_000_000 + index * 3_600)),
                    duration: 600, numbering: numbering(index)
                )
            }
        )
    }

    /// Up Next holds 200 by hand. Asked for more, the tool says how many didn't go in,
    /// as a failure a script can't take for success.
    func testAFullUpNextIsAFailureSayingHowManyWereDropped() async throws {
        _ = try await follow(numbered(205, show: "Many"), at: "https://example.com/many.rss")
        let all = try objects("episodes", "Many", "-n", "205")
        XCTAssertEqual(all.count, 205)
        let named = ids(all).map { "id:\($0)" }

        let over = try refusal(["upnext", "add"] + named)
        XCTAssertEqual(over.status, 1)
        XCTAssertEqual(over.error["code"] as? String, "full")
        XCTAssertTrue((over.error["message"] as? String)?.contains("5") == true, "\(over.error)")
        XCTAssertEqual(try objects("upnext").count, 200, "what fitted went in")

        let one = try refusal("upnext", "add", "id:\(ids(try objects("episodes", "Alpha Show"))[0])")
        XCTAssertEqual(one.status, 1)
        XCTAssertEqual(one.error["code"] as? String, "full")

        // Play Next always goes in: what it pushes past 200 drops out of view, as the app does.
        _ = try object("upnext", "clear")
        let next = try refusal(["upnext", "next"] + named)
        XCTAssertEqual(next.error["code"] as? String, "full")
        XCTAssertEqual(try objects("upnext").count, 200)
    }

    /// An episode's season, number and kind, and how many bookmarks it has, are in its JSON.
    func testSeasonsAndBookmarkCountsAreInAnEpisodesJSON() async throws {
        _ = try await follow(numbered(3, show: "Serial") { index in
            switch index {
            case 0: EpisodeNumbering(season: 1, seasonName: "Beginnings", episode: 1, kind: .full)
            case 1: EpisodeNumbering(season: 1, episode: 2, kind: .bonus)
            default: .none
            }
        }, at: "https://example.com/serial.rss")
        let episodes = try objects("episodes", "Serial")
        let first = try XCTUnwrap(episodes.first { $0["title"] as? String == "Serial 0" })
        XCTAssertEqual(first["season"] as? Int, 1)
        XCTAssertEqual(first["seasonName"] as? String, "Beginnings")
        XCTAssertEqual(first["episodeNumber"] as? Int, 1)
        XCTAssertEqual(first["episodeType"] as? String, "full")
        XCTAssertEqual(first["bookmarks"] as? Int, 0)
        let bonus = try XCTUnwrap(episodes.first { $0["title"] as? String == "Serial 1" })
        XCTAssertEqual(bonus["episodeType"] as? String, "bonus")
        XCTAssertNil(bonus["seasonName"])
        let plain = try XCTUnwrap(episodes.first { $0["title"] as? String == "Serial 2" })
        for absent in ["season", "seasonName", "episodeNumber", "episodeType"] {
            XCTAssertNil(plain[absent], absent)
        }
        let id = try XCTUnwrap(first["id"] as? Int)
        _ = try object("bookmark", "add", "id:\(id)", "1:00")
        _ = try object("bookmark", "add", "id:\(id)", "90", "--note", "A second")
        XCTAssertEqual(try object("episode", "id:\(id)")["bookmarks"] as? Int, 2)
        let listed = try objects("list", "All Episodes", "-n", "50")
        XCTAssertEqual(listed.first { $0["id"] as? Int == id }?["bookmarks"] as? Int, 2)
    }

    /// A bookmark is a moment, never a range: nothing takes an end, and none is printed.
    func testABookmarkIsAMomentNeverARange() throws {
        let id = ids(try objects("episodes"))[0]
        XCTAssertEqual(try refusal("bookmark", "add", "id:\(id)", "12:30", "--end", "13:00").error["code"] as? String, "usage")
        let added = try object("bookmark", "add", "id:\(id)", "12:30")
        let bookmark = try XCTUnwrap((added["matched"] as? [[String: Any]])?.first)
        XCTAssertFalse(bookmark.keys.contains("end"))
    }

    /// The transcript is the publisher's or one made on a device, and its absence is said so.
    func testAnEpisodeWithNoTranscriptSaysSo() throws {
        let episodes = try objects("episodes")
        let without = try XCTUnwrap(episodes.first { $0["hasTranscript"] as? Bool == false }?["id"] as? Int)
        let refused = try refusal("transcript", "id:\(without)")
        XCTAssertEqual(refused.error["code"] as? String, "no_transcript")
        XCTAssertEqual(refused.error["message"] as? String, "This episode has no transcript.")
    }

    /// A list says how it is made, and where it stands; settings at their default are left out.
    func testAListSaysItsSettingsAndPlace() throws {
        let showID = try XCTUnwrap(try objects("shows").first?["id"] as? Int)
        _ = try object("list", "new", "Keepers", "--order", "added")
        _ = try object("list", "new", "Noted", "--bookmarks")
        _ = try object("list", "new", "Alpha Only", "--show", "Alpha Show")
        let lists = try objects("lists")
        let keepers = try XCTUnwrap(lists.first { $0["title"] as? String == "Keepers" })
        XCTAssertEqual(keepers["handMade"] as? Bool, true)
        XCTAssertEqual(keepers["sort"] as? String, "asAdded")
        XCTAssertNotNil(keepers["place"] as? Int)
        for absent in ["group", "shows", "filter", "season", "bookmarksOnly", "find"] {
            XCTAssertNil(keepers[absent], absent)
        }
        let noted = try XCTUnwrap(lists.first { $0["title"] as? String == "Noted" })
        XCTAssertEqual(noted["bookmarksOnly"] as? Bool, true)
        XCTAssertEqual(noted["handMade"] as? Bool, false)
        XCTAssertNil(noted["shows"], "every show")
        let alpha = try XCTUnwrap(lists.first { $0["title"] as? String == "Alpha Only" })
        XCTAssertEqual(alpha["shows"] as? [Int], [showID])
        XCTAssertEqual(alpha["episodes"] as? Int, 5)
    }

    /// Groups are made, renamed and taken away; a list goes into one and out, and `lists`
    /// stands a group's lists under it.
    func testListsAreGroupedAndUngrouped() throws {
        _ = try object("list", "new", "Keepers")
        let made = try object("group", "new", "Comedy")
        let group = try XCTUnwrap((made["matched"] as? [[String: Any]])?.first)
        let groupID = try XCTUnwrap(group["id"] as? String)
        XCTAssertEqual(group["name"] as? String, "Comedy")
        XCTAssertEqual(try refusal("group", "new", "comedy").error["code"] as? String, "exists")
        XCTAssertEqual(try refusal("list", "group", "Keepers").error["code"] as? String, "usage", "no --to")
        XCTAssertEqual(try refusal("list", "group", "Keepers", "--to", "Drama").error["code"] as? String, "not_found")

        let joined = try object("list", "group", "Keepers", "--to", "Comedy")
        XCTAssertEqual(((joined["list"] as? [String: Any])?["group"] as? [String: Any])?["id"] as? String, groupID)
        let groups = try objects("groups")
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual((groups[0]["lists"] as? [[String: Any]])?.compactMap { $0["title"] as? String }, ["Keepers"])
        let text = String(decoding: try run(["lists"]).output, as: UTF8.self)
        XCTAssertTrue(text.contains("Comedy/\n  Keepers  (0)"), text)

        _ = try object("group", "rename", groupID, "--to", "Funny")
        XCTAssertEqual(try objects("groups").first?["name"] as? String, "Funny")
        _ = try object("list", "ungroup", "Keepers")
        XCTAssertNil(try objects("lists").first { $0["title"] as? String == "Keepers" }?["group"])
        _ = try object("list", "group", "Keepers", "--to", "Funny")
        _ = try object("group", "remove", "Funny")
        XCTAssertTrue(try objects("groups").isEmpty)
        XCTAssertNil(try objects("lists").first { $0["title"] as? String == "Keepers" }?["group"], "in none once its group goes")
    }

    /// A list's episodes added by hand are moved within its own order.
    func testAHandMadeListIsReordered() throws {
        let all = ids(try objects("episodes"))
        let (a, b, c) = (all[0], all[1], all[2])
        _ = try object("list", "new", "Queue", "--order", "added")
        _ = try object("list", "add", "Queue", "id:\(a)", "id:\(b)", "id:\(c)")
        XCTAssertEqual(ids(try objects("list", "Queue")), [a, b, c])

        let moved = try object("list", "move", "Queue", "id:\(c)", "--first")
        XCTAssertEqual(ids(try XCTUnwrap(moved["matched"] as? [[String: Any]])), [c, a, b])
        XCTAssertEqual(ids(try objects("list", "Queue")), [c, a, b])
        _ = try object("list", "move", "Queue", "id:\(c)", "--after", "id:\(a)")
        XCTAssertEqual(ids(try objects("list", "Queue")), [a, c, b])
        _ = try object("list", "move", "Queue", "id:\(a)", "--last")
        XCTAssertEqual(ids(try objects("list", "Queue")), [c, b, a])
        _ = try object("list", "move", "Queue", "id:\(a)", "--before", "id:\(c)")
        XCTAssertEqual(ids(try objects("list", "Queue")), [a, c, b])

        XCTAssertEqual(try refusal("list", "move", "Queue", "id:\(all[3])", "--first").error["code"] as? String, "not_found")
        XCTAssertEqual(try refusal("list", "move", "Queue", "id:\(a)").error["code"] as? String, "usage", "nowhere to go")
        XCTAssertEqual(try refusal("list", "move", "Queue", "id:\(a)", "--first", "--last").error["code"] as? String, "usage")
        XCTAssertEqual(try refusal("list", "move", "Queue", "id:\(a)", "--before", "id:\(a)").error["code"] as? String, "usage")
        XCTAssertEqual(try refusal("list", "Queue", "--first").error["code"] as? String, "usage")
    }

    /// A list of one season of one show, in the publisher's order.
    func testAListHoldsOneSeasonOfAShow() async throws {
        _ = try await follow(numbered(6, show: "Serial") { index in
            EpisodeNumbering(season: index < 3 ? 1 : 2, episode: index % 3 + 1, kind: .full)
        }, at: "https://example.com/serial.rss")
        let made = try object("list", "new", "Season Two", "--show", "Serial", "--season", "2", "--order", "episode")
        let list = try XCTUnwrap(made["list"] as? [String: Any])
        XCTAssertEqual(list["season"] as? Int, 2)
        XCTAssertEqual(list["sort"] as? String, "episodeOrder")
        let titles = try objects("list", "Season Two").compactMap { $0["title"] as? String }
        XCTAssertEqual(titles, ["Serial 3", "Serial 4", "Serial 5"])
        XCTAssertEqual(try refusal("list", "new", "Loose", "--season", "2").error["code"] as? String, "usage", "a season is one show's")
        XCTAssertEqual(try refusal("list", "new", "Odd", "--show", "Serial", "--season", "two").error["code"] as? String, "usage")
    }

    /// `restore --follow` follows an unfollowed show again, as the app asks to.
    func testRestoreFollowsTheShowAgainWhenAsked() throws {
        let server = try LocalHTTPServer { _, _, _, _ in
            let feed = """
            <?xml version="1.0"?><rss version="2.0"><channel><title>Beta Show</title>
            <item><guid>beta-1</guid><title>Beta One</title><pubDate>Mon, 13 Nov 2023 10:00:00 GMT</pubDate>
            <enclosure url="https://example.com/beta-1.mp3" type="audio/mpeg" length="1"/></item>
            </channel></rss>
            """
            return (200, ["Content-Type": "application/rss+xml"], Data(feed.utf8))
        }
        let followed = try object("follow", server.address + "/beta.xml")
        let showID = try XCTUnwrap(followed["id"] as? Int)
        let episode = try XCTUnwrap(ids(try objects("episodes", "id:\(showID)")).first)
        _ = try object("save", "id:\(episode)", "on")
        _ = try object("unfollow", "Beta Show")
        let entry = try XCTUnwrap(try objects("deleted").first?["id"] as? Int)

        XCTAssertEqual(try refusal("restore", "list:1", "--follow").error["code"] as? String, "usage")
        XCTAssertEqual(try refusal("shows", "--follow").error["code"] as? String, "usage")
        let restored = try object("restore", "id:\(entry)", "--follow")
        XCTAssertEqual((restored["followed"] as? [String: Any])?["title"] as? String, "Beta Show")
        XCTAssertTrue(try objects("shows").contains { $0["title"] as? String == "Beta Show" })
        XCTAssertEqual(try object("episode", "id:\(episode)")["saved"] as? Bool, true)
    }

    /// Bookmarks are listed, added, given a note and removed.
    func testBookmarksAreListedAddedEditedAndRemoved() throws {
        let episodes = try objects("episodes")
        let id = try XCTUnwrap(episodes[0]["id"] as? Int)
        let other = try XCTUnwrap(episodes[1]["id"] as? Int)
        XCTAssertTrue(try objects("bookmarks").isEmpty)

        let added = try object("bookmark", "add", "id:\(id)", "1:02:03", "--note", "The good part")
        let bookmark = try XCTUnwrap((added["matched"] as? [[String: Any]])?.first)
        let bookmarkID = try XCTUnwrap(bookmark["id"] as? String)
        XCTAssertEqual(bookmark["time"] as? Double, 3723)
        XCTAssertEqual(bookmark["note"] as? String, "The good part")
        XCTAssertNotNil(bookmark["kept"] as? String)
        let episode = try XCTUnwrap(bookmark["episode"] as? [String: Any])
        XCTAssertEqual(episode["id"] as? Int, id)
        XCTAssertEqual(episode["title"] as? String, "Alpha 4")
        XCTAssertEqual((episode["show"] as? [String: Any])?["title"] as? String, "Alpha Show")
        _ = try object("bookmark", "add", "id:\(other)", "45.5")

        XCTAssertEqual(try objects("bookmarks").count, 2)
        let one = try objects("bookmarks", "id:\(id)")
        XCTAssertEqual(one.map { $0["id"] as? String }, [bookmarkID])
        XCTAssertEqual(try objects("bookmarks", "--since", "1h").count, 2)
        XCTAssertTrue(try objects("bookmarks", "--since", "2099-01-01").isEmpty)

        let edited = try object("bookmark", "edit", bookmarkID, "--note", "Better words")
        XCTAssertEqual((edited["matched"] as? [[String: Any]])?.first?["note"] as? String, "Better words")
        XCTAssertEqual(try objects("bookmarks", "id:\(id)").first?["note"] as? String, "Better words")

        let removed = try object("bookmark", "remove", bookmarkID)
        XCTAssertEqual((removed["matched"] as? [[String: Any]])?.first?["id"] as? String, bookmarkID)
        XCTAssertTrue(try objects("bookmarks", "id:\(id)").isEmpty)

        XCTAssertEqual(try refusal("bookmark", "remove", bookmarkID).status, 66)
        XCTAssertEqual(try refusal("bookmark", "add", "id:\(id)").status, 64, "no time")
        XCTAssertEqual(try refusal("bookmark", "add", "id:\(id)", "soon").status, 64)
        XCTAssertEqual(try refusal("bookmark", "edit", bookmarkID).status, 64, "no note")
    }

    /// `list new --bookmarks --transcript` makes a list of the library's episodes with both.
    func testAListIsMadeOfEpisodesWithBookmarksOrATranscript() throws {
        let episodes = try objects("episodes")
        let withTranscript = try XCTUnwrap(episodes[0]["id"] as? Int)
        let without = try XCTUnwrap(episodes[1]["id"] as? Int)
        _ = try object("bookmark", "add", "id:\(withTranscript)", "10")
        _ = try object("bookmark", "add", "id:\(without)", "10")

        _ = try object("list", "new", "Noted", "--bookmarks")
        XCTAssertEqual(Set(ids(try objects("list", "Noted"))), [withTranscript, without])
        _ = try object("list", "new", "Transcribed", "--transcript")
        XCTAssertEqual(ids(try objects("list", "Transcribed")), [withTranscript])
        _ = try object("list", "new", "Both", "--bookmarks", "--transcript")
        XCTAssertEqual(ids(try objects("list", "Both")), [withTranscript])
        XCTAssertEqual(try refusal("lists", "--bookmarks").status, 64)
    }

    /// A feed whose items have no date has no publish date to give, so none is given.
    func testADateAFeedNeverGaveIsLeftOut() async throws {
        let feed = ParsedFeed(
            title: "Undated", author: nil, summary: nil, artworkURL: nil,
            episodes: [ParsedEpisode(
                guid: "undated-1", title: "Undated 1", description: "", audioURL: "https://example.com/u.mp3",
                publishedAt: Date.distantPast.addingTimeInterval(1)
            )]
        )
        _ = try await follow(feed, at: "https://example.com/undated.rss")
        let show = try XCTUnwrap(try objects("shows").first { $0["title"] as? String == "Undated" })
        XCTAssertNil(show["lastPublished"])
        let episode = try XCTUnwrap(try objects("episodes", "Undated").first)
        XCTAssertNil(episode["published"])
    }

    /// A folder that can't be made is not found, and says why.
    func testSyncingWithAFolderThatCantBeMadeIsNotFound() throws {
        let file = folder.appending(path: "a-file")
        try Data("x".utf8).write(to: file)
        let refused = try refusal("sync", file.appending(path: "inside").path)
        XCTAssertEqual(refused.status, 66)
        XCTAssertEqual(refused.error["code"] as? String, "not_found")
        XCTAssertFalse((refused.error["message"] as? String)?.contains("Try again") ?? true, "\(refused.error)")
    }

    /// Words or an option a command doesn't take are refused, not passed over.
    func testWordsAndOptionsACommandDoesntTakeAreRefused() throws {
        XCTAssertEqual(try refusal("shows", "extra").status, 64)
        XCTAssertEqual(try refusal("lists", "extra").status, 64)
        XCTAssertEqual(try refusal("--json", "shows").status, 64, "--json twice")
        XCTAssertEqual(try refusal("listening", "extra").status, 64)
    }

    /// A show and its episodes keep their ids when it is unfollowed and followed again,
    /// whether or not anything of it was kept meanwhile.
    func testIDsOutlastAnUnfollowAndAFollow() throws {
        let server = try LocalHTTPServer { _, _, _, _ in
            let feed = """
            <?xml version="1.0"?><rss version="2.0"><channel><title>Comeback</title>
            <item><guid>back-1</guid><title>Back One</title><pubDate>Mon, 13 Nov 2023 10:00:00 GMT</pubDate>
            <enclosure url="https://example.com/back-1.mp3" type="audio/mpeg" length="1"/></item>
            <item><guid>back-2</guid><title>Back Two</title><pubDate>Tue, 14 Nov 2023 10:00:00 GMT</pubDate>
            <enclosure url="https://example.com/back-2.mp3" type="audio/mpeg" length="1"/></item>
            </channel></rss>
            """
            return (200, ["Content-Type": "application/rss+xml"], Data(feed.utf8))
        }
        let address = server.address + "/comeback.xml"
        let followed = try object("follow", address)
        let showID = try XCTUnwrap(followed["id"] as? Int)
        let before = ids(try objects("episodes", "Comeback"))
        XCTAssertEqual(before.count, 2)

        // Nothing kept: the rows go with the unfollow.
        _ = try object("unfollow", "id:\(showID)")
        XCTAssertNil(try objects("shows").first { $0["id"] as? Int == showID })
        XCTAssertEqual(try object("follow", address)["id"] as? Int, showID)
        XCTAssertEqual(ids(try objects("episodes", "Comeback")), before)

        // One kept by a saved mark: its row stays, the other goes, and both come back as they were.
        _ = try object("save", "id:\(before[0])", "on")
        _ = try object("unfollow", "id:\(showID)")
        XCTAssertEqual(try object("follow", address)["id"] as? Int, showID)
        XCTAssertEqual(ids(try objects("episodes", "Comeback")), before)
    }

    /// `download` keeps a show's, a list's or named episodes' audio in a folder, each once, and
    /// says what it kept, what failed and what was there already.
    func testAnArchiveServedSomewhereHasAFeedForEachShow() throws {
        let fixture = ArchiveFixture()
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let archive = folder.appending(path: "Kept")
        let file = folder.appending(path: "archive.yaml")
        try Data("feeds_at: http://10.0.0.5:8089/secret\nshows:\n  - feed: \(server.address)/feed.xml\n    keep: 1\n".utf8).write(to: file)

        // A dry run writes none.
        _ = try object("archive", file.path, "--dry-run", "--to", archive.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.appending(path: "feeds.opml").path))

        // The served address ends in the secret that guards the archive, and what is printed
        // lands in a container's log: only the paths after it are said, plain or as JSON.
        let kept = try object("archive", file.path, "--to", archive.path)
        let feeds = try XCTUnwrap(kept["feeds"] as? [[String: Any]])
        XCTAssertEqual(feeds.count, 1)
        XCTAssertEqual(feeds[0]["address"] as? String, "Kept%20A%20Show/feed.xml")
        XCTAssertEqual(feeds[0]["title"] as? String, "Kept: A Show? (Archive)")
        XCTAssertEqual(feeds[0]["episodes"] as? Int, 1)
        XCTAssertEqual(feeds[0]["changed"] as? Bool, true)
        XCTAssertEqual((feeds[0]["show"] as? [String: Any])?["title"] as? String, "Kept: A Show?")
        XCTAssertEqual(kept["feedsIndex"] as? String, "feeds.opml")
        for printed in [try run(["archive", file.path, "--to", archive.path]), try run(["archive", file.path, "--dry-run", "--to", archive.path]),
                        try run(["feeds", "--at", "http://10.0.0.5:8089/secret", "--to", archive.path])] {
            XCTAssertEqual(printed.status, 0)
            let said = String(decoding: printed.output + printed.error, as: UTF8.self)
            XCTAssertFalse(said.contains("secret"), said)
            XCTAssertFalse(said.contains("10.0.0.5"), said)
        }
        let plain = String(decoding: try run(["feeds", "--at", "http://10.0.0.5:8089/secret", "--to", archive.path]).output, as: UTF8.self)
        XCTAssertTrue(plain.contains("…/Kept%20A%20Show/feed.xml"), plain)
        XCTAssertTrue(plain.contains("…/feeds.opml"), plain)
        let text = try String(contentsOf: archive.appending(path: "Kept A Show/feed.xml"), encoding: .utf8)
        XCTAssertTrue(text.contains("http://10.0.0.5:8089/secret/Kept%20A%20Show/2023-11-14%20Second.m4a"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.appending(path: "feeds.opml").path))

        // By hand, at another address; the same again changes nothing.
        let moved = try object("feeds", "--at", "https://example.com/a/", "--to", archive.path)
        XCTAssertEqual(((moved["feeds"] as? [[String: Any]])?.first)?["address"] as? String, "Kept%20A%20Show/feed.xml")
        XCTAssertEqual(moved["index"] as? String, "feeds.opml")
        XCTAssertTrue(try String(contentsOf: archive.appending(path: "Kept A Show/feed.xml"), encoding: .utf8)
            .contains("https://example.com/a/Kept%20A%20Show/"))
        let same = try object("feeds", "--at", "https://example.com/a", "Kept: A Show?", "--to", archive.path)
        XCTAssertEqual(((same["feeds"] as? [[String: Any]])?.first)?["changed"] as? Bool, false)

        // Without an address, or with one that isn't, it is a usage failure.
        XCTAssertEqual(try run(["feeds", "--to", archive.path]).status, 64)
        XCTAssertEqual(try run(["feeds", "--at", "nowhere", "--to", archive.path]).status, 64)
    }

    func testArchiveKeepsWhatItsFileSays() throws {
        let fixture = ArchiveFixture()
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let archive = folder.appending(path: "Kept")
        let file = folder.appending(path: "archive.yaml")
        func write(_ shows: String) throws {
            try Data("interval: 6h\nshows:\n\(shows)".utf8).write(to: file)
        }

        // A dry run follows the show and says what it would take; nothing is fetched.
        try write("  - feed: \(server.address)/feed.xml\n    name: Kept\n    keep: 1\n")
        let dry = try object("archive", file.path, "--dry-run", "--to", archive.path)
        XCTAssertEqual(dry["episodes"] as? Int, 1)
        XCTAssertEqual((dry["feedsFailed"] as? [Any])?.count, 0)
        XCTAssertEqual(fixture.hits("/two.m4a"), 0)

        // Its newest one, then, with the cap taken away, the rest; the one kept is passed over.
        let first = try object("archive", file.path, "--to", archive.path)
        XCTAssertEqual((first["downloaded"] as? [[String: Any]])?.map { $0["file"] as? String }, ["Kept A Show/2023-11-14 Second.m4a"])
        try write("  - \(server.address)/feed.xml\n")
        let all = try object("archive", file.path, "--to", archive.path)
        XCTAssertEqual((all["downloaded"] as? [Any])?.count, 1)
        XCTAssertEqual(all["skipped"] as? Int, 1)

        // Only episodes published from a day on; a show not in the file is left alone, though
        // the library follows others.
        try write("  - feed: \(server.address)/feed.xml\n    since: 2023-11-14\n")
        let other = folder.appending(path: "Other")
        let late = try object("archive", file.path, "--to", other.path)
        XCTAssertEqual((late["downloaded"] as? [[String: Any]])?.map { $0["file"] as? String }, ["Kept A Show/2023-11-14 Second.m4a"])

        // A feed that can't be had is said, the rest kept, and the command fails.
        try write("  - feed: \(server.address)/feed.xml\n  - feed: \(server.address)/nothing.xml\n    name: Gone\n")
        let partial = try run(["--json", "archive", file.path, "--to", archive.path])
        XCTAssertEqual(partial.status, 1)
        let said = try XCTUnwrap(JSONSerialization.jsonObject(with: partial.output) as? [String: Any])
        XCTAssertEqual(said["skipped"] as? Int, 2)
        XCTAssertEqual(((said["feedsFailed"] as? [[String: Any]])?.first)?["name"] as? String, "Gone")

        // A file that can't be read says its line; none is not found.
        try Data("shows:\n  - feed: a\n    keep: lots\n".utf8).write(to: file)
        let bad = try run(["archive", file.path])
        XCTAssertEqual(bad.status, 64)
        XCTAssertTrue(String(decoding: bad.error, as: UTF8.self).contains("Line 3"))
        XCTAssertEqual(try run(["archive", folder.appending(path: "none.yaml").path]).status, 66)
    }

    func testArchiveKeepsToItsFilesLimits() throws {
        let fixture = ArchiveFixture()
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let archive = folder.appending(path: "Kept")
        let file = folder.appending(path: "archive.yaml")
        func archived(_ limits: String) throws -> [String: Any] {
            try Data("\(limits)\nshows:\n  - \(server.address)/feed.xml\n".utf8).write(to: file)
            return try object("archive", file.path, "--to", archive.path)
        }

        // Outside its hours nothing is fetched, though the show is followed and checked.
        let hour = Calendar.current.component(.hour, from: Date())
        let away = try archived("hours: \((hour + 2) % 24)-\((hour + 3) % 24)")
        XCTAssertEqual(away["stopped"] as? String, "hours")
        XCTAssertEqual(away["waiting"] as? Int, 2)
        XCTAssertEqual((away["downloaded"] as? [Any])?.count, 0)
        XCTAssertEqual(fixture.hits("/two.m4a") + fixture.hits("/one.mp3"), 0)

        // Nor where it would leave less room than asked.
        let full = try archived("min_free: 900000TB")
        XCTAssertEqual(full["stopped"] as? String, "space")
        XCTAssertEqual(full["waiting"] as? Int, 2)

        // One a check: the newest, then the other, then nothing left to wait.
        let first = try archived("max_per_check: 1\nhours: \(hour)-\((hour + 2) % 24)\nmin_free: 1MB")
        XCTAssertEqual((first["downloaded"] as? [[String: Any]])?.map { $0["file"] as? String }, ["Kept A Show/2023-11-14 Second.m4a"])
        XCTAssertEqual(first["stopped"] as? String, "limit")
        XCTAssertEqual(first["waiting"] as? Int, 1)
        let second = try archived("max_per_check: 1")
        XCTAssertEqual((second["downloaded"] as? [Any])?.count, 1)
        XCTAssertEqual(second["skipped"] as? Int, 1)
        XCTAssertNil(second["stopped"])
        let third = try archived("max_per_check: 1")
        XCTAssertEqual(third["skipped"] as? Int, 2)
        XCTAssertNil(third["stopped"])
    }

    func testDownloadKeepsEpisodesInAnArchiveOnce() throws {
        let fixture = ArchiveFixture()
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let archive = folder.appending(path: "Kept")

        // With the archive named in the environment, a follow keeps the feed as fetched.
        let follow = try run(["--json", "follow", server.address + "/feed.xml"], environment: ["DEEPCUT_ARCHIVE": archive.path])
        XCTAssertEqual(follow.status, 0, String(decoding: follow.error, as: UTF8.self))
        let feeds = try FileManager.default.contentsOfDirectory(atPath: archive.appending(path: "Kept A Show/feed").path)
        XCTAssertEqual(feeds.count, 1)

        // A dry run says what there is to fetch and fetches none of it, nor makes the folder.
        let dry = try object("download", "Kept", "--dry-run", "--to", folder.appending(path: "Nowhere").path)
        XCTAssertEqual(dry["dryRun"] as? Bool, true)
        XCTAssertEqual(dry["episodes"] as? Int, 2)
        XCTAssertEqual(dry["bytes"] as? Int, 13_696_000)
        XCTAssertEqual([dry["sizedByFeed"] as? Int, dry["sizedByLength"] as? Int, dry["unknown"] as? Int, dry["skipped"] as? Int], [1, 1, 0, 0])
        XCTAssertNotNil(dry["free"] as? Int)
        let dryShows = try XCTUnwrap(dry["shows"] as? [[String: Any]])
        XCTAssertEqual(dryShows.count, 1)
        XCTAssertEqual(dryShows[0]["episodes"] as? Int, 2)
        XCTAssertEqual(fixture.hits("/one.mp3") + fixture.hits("/two.m4a"), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "Nowhere").path))
        XCTAssertEqual(try run(["episodes", "--dry-run"]).status, 64)

        // The newest one of a show, to a folder given.
        let first = try object("download", "Kept", "-n", "1", "--to", archive.path)
        XCTAssertEqual(first["archive"] as? String, archive.path)
        XCTAssertEqual(first["skipped"] as? Int, 0)
        XCTAssertEqual((first["failed"] as? [Any])?.count, 0)
        let kept = try XCTUnwrap(first["downloaded"] as? [[String: Any]])
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept[0]["file"] as? String, "Kept A Show/2023-11-14 Second.m4a")
        XCTAssertEqual(kept[0]["bytes"] as? Int, 4096)
        XCTAssertEqual((kept[0]["sha256"] as? String)?.count, 64)
        XCTAssertEqual((kept[0]["episode"] as? [String: Any])?["guid"] as? String, "kept-2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.appending(path: "Kept A Show/2023-11-14 Second.m4a").path))

        // The whole show: the one kept is passed over, and nothing of it fetched again.
        let all = try object("download", "Kept", "--to", archive.path)
        XCTAssertEqual((all["downloaded"] as? [[String: Any]])?.map { $0["file"] as? String }, ["Kept A Show/2023-11-13 One Two Start.mp3"])
        XCTAssertEqual(all["skipped"] as? Int, 1)
        XCTAssertEqual(fixture.hits("/two.m4a"), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.appending(path: "Kept A Show/2023-11-13 One Two Start.transcript.vtt").path))

        // Every followed show, a list and ids are other ways to say which; all are here already.
        let showEpisodes = ids(try objects("episodes", "Kept"))
        _ = try object("list", "new", "Keepers")
        _ = try object("list", "add", "Keepers", "id:\(showEpisodes[0])")
        XCTAssertEqual(try object("download", "--list", "Keepers", "--to", archive.path)["skipped"] as? Int, 1)
        XCTAssertEqual(try object("download", "id:\(showEpisodes[0])", "id:\(showEpisodes[1])", "--to", archive.path)["skipped"] as? Int, 2)

        // Another folder is another archive. One that can't be fetched is said, the rest kept,
        // and the command fails.
        fixture.missing = ["/one.mp3"]
        let other = folder.appending(path: "Other")
        let partial = try run(["--json", "download", "Kept", "--to", other.path])
        XCTAssertEqual(partial.status, 1)
        let said = try XCTUnwrap(JSONSerialization.jsonObject(with: partial.output) as? [String: Any])
        XCTAssertEqual((said["downloaded"] as? [Any])?.count, 1)
        let failed = try XCTUnwrap(said["failed"] as? [[String: Any]])
        XCTAssertEqual(failed.count, 1)
        XCTAssertEqual(failed[0]["code"] as? String, "not_found")
        XCTAssertEqual((failed[0]["episode"] as? [String: Any])?["guid"] as? String, "kept-1")

        XCTAssertEqual(try refusal("download").status, 64)
        XCTAssertEqual(try refusal("download", "--followed", "Kept").status, 64)
        XCTAssertEqual(try refusal("shows", "--followed").status, 64)
    }

    /// Unfollowing with `--clear-progress`, what stays reads as unplayed while the show
    /// isn't followed; when it was last played stays. Followed again, its place comes back.
    func testClearProgressHidesThePlaceUntilTheShowIsFollowedAgain() async throws {
        let episodes = try objects("episodes")
        let id = try XCTUnwrap(episodes[0]["id"] as? Int)
        let database = try PodcastDatabase(at: library)
        try await database.saveListenState(
            EpisodeListenState(positionSeconds: 120, isPlayed: false, playCount: 0, lastPlayedAt: Date()), forEpisodeID: Int64(id)
        )
        await PodcastRepository(database: database).checkpoint()
        _ = try object("save", "id:\(id)", "on")
        let heard = try object("episode", "id:\(id)")
        XCTAssertEqual(heard["position"] as? Double, 120)
        XCTAssertNotNil(heard["lastPlayed"])

        _ = try object("unfollow", "Alpha Show", "--clear-progress")
        let kept = try object("episode", "id:\(id)")
        XCTAssertEqual(kept["position"] as? Double, 0)
        XCTAssertNotNil(kept["lastPlayed"], "when it was last played stays")
    }

    /// Listening, by day and by show, summed over the devices.
    func testListeningIsGivenByDayAndByShowOverEveryDevice() async throws {
        let database = try PodcastDatabase(at: library)
        let key = FeedIdentity.key(for: "https://example.com/alpha.rss")
        let today = PodcastDatabase.syncListeningDay(Date())
        let old = PodcastDatabase.syncListeningDay(Date().addingTimeInterval(-30 * 86_400))
        try await database.syncRecordListening(feedKey: key, seconds: 600, day: today)
        try await database.syncRecordListening(feedKey: key, seconds: 60, day: old)
        // Another device's, as sync brings it.
        let cut = try await database.syncHistoryCut()
        try await database.mergeSyncBody(SyncBody(record: .totals(device: 987_654, day: today), fields: [
            "t": SyncField(value: PodcastDatabase.syncTotalValue(epoch: cut, seconds: 300), stamp: SyncStamp(hlc: 5, device: 987_654)),
        ]), whole: false)
        await PodcastRepository(database: database).checkpoint()

        let all = try object("listening")
        let days = try XCTUnwrap(all["days"] as? [[String: Any]])
        XCTAssertEqual(days.map { $0["day"] as? String }, [old, today])
        XCTAssertEqual(days.last?["seconds"] as? Int, 900)
        XCTAssertEqual(all["seconds"] as? Int, 960)
        let shows = try XCTUnwrap(all["shows"] as? [[String: Any]])
        XCTAssertEqual(shows.count, 1)
        XCTAssertEqual((shows[0]["show"] as? [String: Any])?["title"] as? String, "Alpha Show")
        XCTAssertEqual(shows[0]["seconds"] as? Int, 660)

        let week = try object("listening", "--since", "7d")
        XCTAssertEqual((week["days"] as? [[String: Any]])?.map { $0["day"] as? String }, [today])
        XCTAssertEqual(week["seconds"] as? Int, 900)
    }

}

/// Text a server's handler reads while a test changes it.
final class LockedText: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String
    init(_ text: String) { self.text = text }
    var value: String {
        get { lock.withLock { text } }
        set { lock.withLock { text = newValue } }
    }
}
#endif
