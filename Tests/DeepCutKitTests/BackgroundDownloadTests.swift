// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// The parts of background downloading that don't need the system's transfer daemon: what a task
/// carries, where its file lands, how a download that finished while the app was gone gets
/// recorded, and what the sweep does with files no record points to.
final class BackgroundDownloadTests: XCTestCase {
    // MARK: - Task metadata

    /// Events for a session that isn't ours are finished at once: holding the handler would keep
    /// the system waiting on a call that never comes.
    func testEventsForAnotherSessionAreCompletedAtOnce() {
        var completed = false
        EpisodeDownloadSession.handleBackgroundEvents(identifier: "com.example.other") {
            completed = true
        }
        XCTAssertTrue(completed)
    }

    func testTaskInfoSurvivesTheTaskDescription() {
        let info = EpisodeDownloadTaskInfo(
            episodeID: 42,
            originalAudioURL: "https://example.com/a.mp3?token=x&y=\"z\"",
            localFilename: "episode-42-ABC.mp3"
        )

        XCTAssertEqual(EpisodeDownloadTaskInfo(encoded: info.encoded), info)
        XCTAssertNil(EpisodeDownloadTaskInfo(encoded: nil))
        XCTAssertNil(EpisodeDownloadTaskInfo(encoded: "some other task"))
    }

    func testEpisodeIDComesBackOutOfADownloadFilename() {
        let name = EpisodeDownloadStorage.makeFilename(
            episodeID: 1234,
            sourceURL: URL(string: "https://example.com/a.m4a")!
        )

        XCTAssertEqual(EpisodeDownloadStorage.episodeID(fromFilename: name), 1234)
        XCTAssertNil(EpisodeDownloadStorage.episodeID(fromFilename: "notes.txt"))
        XCTAssertNil(EpisodeDownloadStorage.episodeID(fromFilename: "episode-x-ABC.mp3"))
    }

    // MARK: - Placing a finished file

    func testFinishedFileIsMovedToItsFinalName() throws {
        let info = uniqueInfo(episodeID: 9_000_001)
        let location = try temporaryFile(contents: "audio bytes")
        let destination = try XCTUnwrap(EpisodeDownloadStorage.localFileURL(filename: info.localFilename))
        addTeardownBlock { try? FileManager.default.removeItem(at: destination) }

        let result = EpisodeDownloadSession.placeFinishedFile(
            at: location,
            info: info,
            response: HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 200, httpVersion: nil, headerFields: nil)
        )

        XCTAssertEqual(try result.get(), Int64("audio bytes".utf8.count))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.path))
    }

    func testAnErrorPageIsNotKeptAsAudio() throws {
        let info = uniqueInfo(episodeID: 9_000_002)
        let location = try temporaryFile(contents: "<html>Not Found</html>")
        let destination = try XCTUnwrap(EpisodeDownloadStorage.localFileURL(filename: info.localFilename))

        let result = EpisodeDownloadSession.placeFinishedFile(
            at: location,
            info: info,
            response: HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 404, httpVersion: nil, headerFields: nil)
        )

        XCTAssertThrowsError(try result.get())
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: - Recording a download that finished while the app was gone

    func testDetachedDownloadIsRecordedForItsEpisode() async throws {
        let (repository, episodeID) = try await makeLibrary()
        let info = uniqueInfo(episodeID: episodeID)
        let file = try placeDownload(named: info.localFilename)

        let recorded = await repository.recordDetachedDownload(DetachedEpisodeDownload(info: info, byteCount: 5))

        let episode = try XCTUnwrap(recorded)
        XCTAssertTrue(episode.isDownloaded)
        XCTAssertEqual(episode.download?.localFileURL, file)
    }

    func testFailedDetachedDownloadRecordsNothing() async throws {
        let (repository, episodeID) = try await makeLibrary()

        let recorded = await repository.recordDetachedDownload(
            DetachedEpisodeDownload(info: uniqueInfo(episodeID: episodeID), byteCount: nil)
        )

        XCTAssertNil(recorded)
        let maybeEpisode = try await repository.loadEpisode(episodeID: episodeID)
        let episode = try XCTUnwrap(maybeEpisode)
        XCTAssertFalse(episode.isDownloaded)
    }

    /// The show was unfollowed while its episode downloaded: there's nothing to attach the
    /// file to, so it goes.
    func testDetachedDownloadForAGoneEpisodeIsDeleted() async throws {
        let (repository, _) = try await makeLibrary()
        let info = uniqueInfo(episodeID: 9_000_003)
        let file = try placeDownload(named: info.localFilename)

        let recorded = await repository.recordDetachedDownload(DetachedEpisodeDownload(info: info, byteCount: 5))

        XCTAssertNil(recorded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: - The sweep

    func testSweepAdoptsDeletesAndLeavesAloneAsItShould() async throws {
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database)
        let feedURL = "https://example.com/sweep.rss"
        _ = try await database.upsertFeed(feedURL: feedURL, feed: Self.feed(guids: ["one", "two"]))
        let maybeFirst = try await database.episodeID(feedURL: feedURL, episodeGUID: "one")
        let maybeSecond = try await database.episodeID(feedURL: feedURL, episodeGUID: "two")
        let first = try XCTUnwrap(maybeFirst)
        let second = try XCTUnwrap(maybeSecond)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("deepcut-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let old = Date().addingTimeInterval(-3_600)
        // The first episode's leftover is adopted; a second copy of it is then the orphan.
        try write("episode-\(first)-A.mp3", in: directory, modified: old)
        try write("episode-\(first)-B.mp3", in: directory, modified: old)
        // No such episode.
        try write("episode-999999-C.mp3", in: directory, modified: old)
        // Not ours to keep.
        try write("stray.tmp", in: directory, modified: old)
        // Just landed, its record maybe not written yet.
        try write("episode-\(second)-D.mp3", in: directory, modified: Date())
        // Recorded already.
        try write("episode-\(second)-E.mp3", in: directory, modified: old)
        // Empty: never adopted, whatever it's named.
        try write("episode-\(first)-F.mp3", in: directory, modified: old, contents: "")
        try await database.saveEpisodeDownload(
            episodeID: second,
            originalAudioURL: "https://example.com/two.mp3",
            localFilename: "episode-\(second)-E.mp3",
            downloadedAt: old,
            byteCount: 5
        )

        // The test files aren't real audio; what counts as playable is tested on its own below.
        await repository.sweepUnrecordedDownloadFiles(in: directory, isPlayableAudio: { _ in true })

        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        XCTAssertEqual(remaining, ["episode-\(first)-A.mp3", "episode-\(second)-D.mp3", "episode-\(second)-E.mp3"])
        let adopted = try await database.episodeDownloadRecord(episodeID: first)
        XCTAssertEqual(adopted?.localFilename, "episode-\(first)-A.mp3")
        XCTAssertEqual(adopted?.originalAudioURL, "https://example.com/one.mp3")
    }

    /// A file is named for an id and nothing else, and after a restore that id may be another
    /// episode's: a file far from its episode's length isn't taken as its download.
    func testSweepLeavesOutAFileThatIsNotItsEpisodesLength() async throws {
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database)
        let feedURL = "https://example.com/length.rss"
        _ = try await database.upsertFeed(feedURL: feedURL, feed: Self.feed(guids: ["one", "two"]))
        let maybeFirst = try await database.episodeID(feedURL: feedURL, episodeGUID: "one")
        let maybeSecond = try await database.episodeID(feedURL: feedURL, episodeGUID: "two")
        let first = try XCTUnwrap(maybeFirst)
        let second = try XCTUnwrap(maybeSecond)
        let loaded = try await database.loadEpisode(episodeID: first)
        let length = try XCTUnwrap(try XCTUnwrap(loaded).duration)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("deepcut-length-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let old = Date().addingTimeInterval(-3_600)
        let right = "episode-\(first)-A.mp3"
        let wrong = "episode-\(second)-B.mp3"
        try write(right, in: directory, modified: old)
        try write(wrong, in: directory, modified: old)

        await repository.sweepUnrecordedDownloadFiles(
            in: directory,
            isPlayableAudio: { _ in true },
            audioDuration: { $0.lastPathComponent == right ? length + 5 : length * 3 }
        )

        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(remaining, [right])
        let adopted = try await database.episodeDownloadRecord(episodeID: first)
        XCTAssertEqual(adopted?.localFilename, right)
        let refused = try await database.episodeDownloadRecord(episodeID: second)
        XCTAssertNil(refused)
    }

    func testStaleTemporaryFilesAreSweptAndOthersLeft() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("deepcut-tmp-\(UUID().uuidString)", isDirectory: true)
        let clips = directory.appendingPathComponent("Clips", isDirectory: true)
        try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("ClipWork-OLD"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let old = Date().addingTimeInterval(-3 * 86_400)
        try FileManager.default.setAttributes(
            [.modificationDate: old], ofItemAtPath: directory.appendingPathComponent("ClipWork-OLD").path
        )
        try write("sync-OLD.json", in: directory, modified: old)
        try write("CFNetworkDownload_OLD.tmp", in: directory, modified: old)
        try write("sync-NEW.json", in: directory, modified: Date())
        try write("someone-elses.dat", in: directory, modified: old)
        try write("old clip.mp4", in: clips, modified: old)
        try write("new clip.mp4", in: clips, modified: Date())
        // An exported backup holds private feeds' addresses: a day-old one goes too.
        let exports = directory.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        try write("Backup old.zip", in: exports, modified: old)
        try write("Backup new.zip", in: exports, modified: Date())

        PodcastRepository.sweepStaleTemporaryFiles(in: directory)

        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        XCTAssertEqual(remaining, ["Clips", "Exports", "sync-NEW.json", "someone-elses.dat"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: exports.path), ["Backup new.zip"])
        let clipsLeft = try FileManager.default.contentsOfDirectory(atPath: clips.path)
        XCTAssertEqual(clipsLeft, ["new clip.mp4"])
    }

    /// A shared clip's audio a day old goes, and a clip's work folder left by an earlier run goes
    /// whatever its age, while this run's stays.
    func testClipAudioAndAnEarlierRunsClipWorkAreSwept() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("deepcut-tmp-\(UUID().uuidString)", isDirectory: true)
        let audio = directory.appendingPathComponent("ClipAudio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let old = Date().addingTimeInterval(-3 * 86_400)
        try write("Episode (Clip 1.00–1.30).m4a", in: audio, modified: old)
        try write("Episode (Clip 2.00–2.30).m4a", in: audio, modified: Date())
        let runStarted = Date()
        for (name, modified) in [("ClipWork-EARLIER", runStarted.addingTimeInterval(-60)), ("ClipWork-NOW", runStarted.addingTimeInterval(1))] {
            let work = directory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: work.path)
        }

        PodcastRepository.sweepStaleTemporaryFiles(in: directory, runStarted: runStarted)

        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        XCTAssertEqual(remaining, ["ClipAudio", "ClipWork-NOW"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: audio.path), ["Episode (Clip 2.00–2.30).m4a"])
    }

    /// Bytes that aren't audio don't pass, so the sweep deletes them rather than adopting them.
    func testJunkFileIsNotPlayableAudio() async throws {
        let url = try temporaryFile(contents: "not audio at all")
        let renamed = url.appendingPathExtension("mp3")
        try FileManager.default.moveItem(at: url, to: renamed)
        addTeardownBlock { try? FileManager.default.removeItem(at: renamed) }

        let playable = await PodcastRepository.isPlayableAudioFile(renamed)
        XCTAssertFalse(playable)
    }

    // MARK: - Helpers

    private func uniqueInfo(episodeID: Int64) -> EpisodeDownloadTaskInfo {
        EpisodeDownloadTaskInfo(
            episodeID: episodeID,
            originalAudioURL: "https://example.com/one.mp3",
            localFilename: "episode-\(episodeID)-\(UUID().uuidString).mp3"
        )
    }

    private func temporaryFile(contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("deepcut-finished-\(UUID().uuidString)")
        try Data(contents.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// A file where the session would have put a finished download.
    private func placeDownload(named filename: String) throws -> URL {
        let url = try XCTUnwrap(EpisodeDownloadStorage.localFileURL(filename: filename))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func write(_ name: String, in directory: URL, modified: Date, contents: String = "audio") throws {
        let url = directory.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    private func makeLibrary() async throws -> (PodcastRepository, Int64) {
        let database = try PodcastDatabase(preview: ())
        let feedURL = "https://example.com/background.rss"
        _ = try await database.upsertFeed(feedURL: feedURL, feed: Self.feed(guids: ["one"]))
        let maybeID = try await database.episodeID(feedURL: feedURL, episodeGUID: "one")
        return (PodcastRepository(database: database), try XCTUnwrap(maybeID))
    }

    private static func feed(guids: [String]) -> ParsedFeed {
        ParsedFeed(
            title: "Background",
            author: nil,
            summary: nil,
            artworkURL: nil,
            episodes: guids.enumerated().map { index, guid in
                ParsedEpisode(
                    guid: guid,
                    title: "Episode \(index)",
                    description: "d",
                    audioURL: "https://example.com/\(guid).mp3",
                    publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 86_400),
                    duration: 600,
                    artworkURL: nil
                )
            }
        )
    }
}

/// A failed download says so in a download's words, not playback's ("The audio couldn’t be
/// loaded." and a paragraph about the server's name).
final class DownloadFailureWordsTests: XCTestCase {
    func testAFailedDownloadSaysWhyInADownloadsWords() {
        XCTAssertEqual(
            EpisodeDownloadManager.failureMessage(for: URLError(.cannotFindHost)),
            "Couldn’t download: Server not found"
        )
        XCTAssertEqual(
            EpisodeDownloadManager.failureMessage(for: URLError(.notConnectedToInternet)),
            "Couldn’t download: Not connected to the internet"
        )
        XCTAssertEqual(EpisodeDownloadManager.failureMessage(for: URLError(.badServerResponse)), "Couldn’t download")
        XCTAssertEqual(
            EpisodeDownloadManager.failureMessage(for: PodcastRepositoryError.episodeTooLarge),
            "Too large to download"
        )
    }
}
