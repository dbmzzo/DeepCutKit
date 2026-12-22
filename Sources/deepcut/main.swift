// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(AVFoundation)
import AVFoundation
#endif
import DeepCutKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// A podcast library from the command line, on nothing but DeepCutKit: follow, refresh,
// list, search, mark, play, export, and keep two libraries in step through a folder or a
// WebDAV server.

let usage = """
deepcut [--library <file>] [--json] [--best] <command>

  follow <feed url>             Add a show by its feed's address (also: subscribe)
  unfollow <show> [--keep | --remove <kinds>] [--clear-progress]   (also: unsubscribe)
                                Remove a show, with what you marked of it: its
                                episodes in lists, saved, bookmarks, downloads.
                                They go to Recently Deleted for 30 days.
                                --keep keeps them all; --remove takes only
                                lists, saved, bookmarks or downloads, with
                                commas between. What stays keeps its place
                                and finish, unless --clear-progress
  deleted                       What unfollows removed, and deleted lists
                                and bookmarks, kept for 30 days
  restore <entry> [--follow]    Put one back (id:3, list:2 or bookmark:5, as
                                deleted names it); --follow follows an
                                unfollow's show again too
  shows                         List the shows
  refresh                       Check every feed for new episodes
  episodes [show] [-n 20]       Newest episodes, of one show or all
           [--since 2d]         Only those that came in since then (a date, or
                                a time ago: 30m, 12h, 2d, 1w)
  search <words> [--show <show>] [--offset <n>]
                                Search titles, notes and transcripts: three
                                episodes a show, or every match in one show,
                                500 at a time (--offset passes over the first n)
  lists                         List the lists in the library's order, under
                                their groups, with how many episodes each holds
  list <name> [-n 20]           A list's episodes, in its order
  list new <name> [--order newest|oldest|added]
                                Make a list that holds what is added to it,
                                newest first, oldest first, or as added
  list new <name> [--bookmarks] [--transcript]
                                Make a list of the library's episodes that have
                                bookmarks, or a transcript from their publisher
  list new <name> --show <show> [--season <n>] [--order …|episode]
                                Make a list of one show's episodes, or of one
                                season of it; episode is the publisher's order
  list add <list> id:<n>…       Add episodes to a list
  list remove <list> id:<n>…    Take them out of it
  list move <list> id:<n>… --before id:<m> | --after id:<m> | --first | --last
                                Move episodes added by hand within the list's
                                own order (--order added)
  list group <list> --to <group>   Put a list in a group
  list ungroup <list>           Take it out of its group
  list delete <list>            Delete a list
  groups                        The groups, each with its lists
  group new <name>              Make a group, last in the library
  group rename <group> --to <name>   Rename one
  group remove <group>          Take a group away; its lists stay, in none
  episode <words>               One episode, with its notes (several by id:
                                id:12 id:13)
  mark <episodes> finished|unplayed
                                Mark them finished, or unplayed
  save <episodes> on|off        Save episodes, or take them out of Saved
  upnext                        The episodes you put up next, in play order
  upnext add <episodes>         Play them last
  upnext next <episodes>        Play them next
  upnext remove <episodes>      Take them out
  upnext clear                  Take them all out
  bookmarks [episode] [--since 2d]
                                Every bookmark, most recently kept first, or one
                                episode's in time order
  bookmark add <episode> <time> [--note <text>]
                                Bookmark a moment (1:02:03, 12:30 or seconds)
  bookmark edit <bookmark> --note <text>  Give a bookmark a new note (its id, from bookmarks)
  bookmark remove <bookmark>…             Take bookmarks away
  listening [--since 7d]        Listening by day and by show, every device's
  chapters <words>              An episode's chapters (its feed's file or its audio)
  transcript <words>            The episode's transcript: its publisher's, or
                                one made on a device
  play <words> [--until-end]    Play it, from where it was left. Typed as it plays:
                                pause, resume, toggle, seek <seconds>,
                                skip <seconds>, speed <rate>, status, stop; each
                                is answered. It stops, keeping its place, on a
                                signal (exit 0) and when its input ends; with
                                --until-end it plays on to the end instead
  download <show> [-n 5] [--since 2d] [--to <folder>]
  download --followed | --list <list> | id:<n>…   [--dry-run]
                                Keep episodes' audio in an archive folder: a
                                show's (its newest -n, or those that came in
                                --since), every followed show's, a list's, or
                                the ones named. Each is fetched once, with its
                                notes, chapters and transcript beside it. The
                                folder is --to, else DEEPCUT_ARCHIVE, else
                                Archive beside the library. With
                                DEEPCUT_ARCHIVE set, follow and refresh also
                                keep each feed there as fetched. --dry-run
                                fetches nothing and says how much room they
                                would take, show by show
  archive <file> [--dry-run] [--to <folder>]
                                Keep what a file says: follow each show under
                                its “shows:” (feed, and if wanted name, keep:
                                all or a number of its newest, since: a day),
                                check it for new episodes, and download as
                                above. A show not in the file is left alone.
                                With “feeds_at:” in the file, writes feeds as
                                `feeds` does. min_free is checked as each
                                episode arrives too, and a fetch slower than
                                4 KB a second over a minute is given up
  feeds --at <address> [<show>] [--to <folder>]
                                Write a feed.xml into each show's folder of the
                                archive (every followed show's, or the one
                                named), listing what is kept of it with its
                                audio at <address>, where a web server serves
                                the folder; and feeds.opml, which lists them.
                                Only the paths after <address> are printed
  opml                          Print the shows as OPML
  sync <folder>                 Bring this library and a folder in step
  sync <https://…>              The same with a WebDAV folder (DEEPCUT_WEBDAV_USER,
                                _PASSWORD and, to encrypt, _PASSPHRASE in the
                                environment). Once synced with a copy there, a
                                folder without it is a failure; --new-copy starts
                                another

Wherever a show, an episode or a list is taken, id:<number> names exactly that one;
--json prints each one's id. A command that changes something (unfollow, mark,
save, upnext, bookmark, list new/add/remove/move/group/ungroup/delete, group) takes ids, several where it makes sense
(id:12 id:13), or one exact name or title; for the best match of other words, add
--best. A command that only reads takes any words and finds the best match.
`list add` and `list remove` take episodes by id only. Words after -- are taken as they
are, never as options, and never as list's own words: list -- add reads the list "add".

--json prints what a command found as JSON; what went wrong is then
{"error": {"code": "…", "message": "…"}} on standard error. Exit codes: 64 the command
was wrong, or its words named no one thing, or the passphrase was missing or wrong;
66 nothing found; 69 a server or the network failed, or turned down the sign-in;
75 try again; 1 anything else (full: Up Next or an episode's bookmarks hold all they take).

The library is a file, by default in ~/Library/Application Support/deepcut, or
DEEPCUT_LIBRARY, or --library.
"""

// MARK: - Failures

/// What went wrong, as a code a script can act on and words for a person.
struct Failure: Error, CustomStringConvertible {
    enum Code: String {
        /// The command was written wrong.
        case usage
        /// Several things answer to what was named.
        case ambiguous
        /// Nothing has exactly that name, though something like it does: `--best` takes it.
        case inexact
        case notFound = "not_found"
        case noTranscript = "no_transcript"
        /// A list of that name is there already.
        case exists
        /// A server, or the network, couldn't be reached or answered wrongly.
        case unavailable
        /// Worth trying again shortly: a timeout, a lost connection, a busy file.
        case temporary
        case signInRefused = "sign_in_refused"
        /// A WebDAV copy's passphrase is wrong, missing, or given for a plain copy.
        case passphrase
        case copyDeleted = "copy_deleted"
        /// The WebDAV server writes over a file when told not to, so it can't be synced with.
        case serverUnsuitable = "server_unsuitable"
        case invalidFeed = "invalid_feed"
        /// Up Next, or an episode's bookmarks, hold the most they take: what didn't fit is said.
        case full
        /// The library file couldn't be opened or written.
        case library
        case failed

        var exitStatus: Int32 {
            switch self {
            case .usage, .ambiguous, .inexact, .passphrase: 64
            case .notFound, .noTranscript, .copyDeleted: 66
            case .unavailable, .signInRefused, .serverUnsuitable: 69
            case .temporary: 75
            case .exists, .invalidFeed, .library, .failed, .full: 1
            }
        }
    }

    let code: Code
    let message: String
    var candidates: [CandidateJSON] = []

    init(_ code: Code, _ message: String, candidates: [CandidateJSON] = []) {
        self.code = code
        self.message = message
        self.candidates = candidates
    }

    var description: String { message }

    /// Any error, as a failure with a code.
    static func from(_ error: Error) -> Failure {
        if let failure = error as? Failure { return failure }
        // The package names a host without a bundle by the program's name: "deepcut".
        let words = ErrorAlert.message(for: error)
        let code: Code = switch error {
        case let error as URLError:
            switch error.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet, .dataNotAllowed,
                 .internationalRoamingOff, .callIsActive: .temporary
            case .cancelled: .failed
            default: .unavailable
            }
        case let error as PodcastRepositoryError:
            switch error {
            case .invalidURL: .usage
            case .feedLoadFailed, .feedServerError, .feedRedirectBlocked: .unavailable
            case .feedNotFound, .showNotFound, .episodeNotFound: .notFound
            default: .failed
            }
        case is RSSFeedParserError: .invalidFeed
        case let error as EpisodeFileDownloadError:
            switch error {
            case .http(404), .http(410): .notFound
            case .http: .unavailable
            case .tooSlow: .temporary
            case .noAudio, .tooLarge, .redirectRefused, .noRoom: .failed
            }
        case let error as EpisodeBookmarkError:
            switch error {
            case .full: .full
            case .notInLibrary: .notFound
            }
        case let error as SyncStoreError:
            switch error {
            case .copyDeleted: .copyDeleted
            case .signInRefused, .httpsNeeded: .signInRefused
            case .wrongKey: .passphrase
            case .needsUpdate: .unavailable
            case .conditionalWritesIgnored: .serverUnsuitable
            }
        case let error as WebDAVSyncError:
            switch error {
            case .addressNotSecure: .usage
            case .folderNotFound, .copyMissing, .metaFileMissing: .notFound
            case .passphraseNeeded, .copyNotEncrypted: .passphrase
            case .busy: .temporary
            case .noVersions, .unexpectedAnswer, .unreadable: .unavailable
            }
        case let error as PodcastDatabaseError:
            switch error {
            case let .sqlite(message) where message.localizedCaseInsensitiveContains("locked")
                || message.localizedCaseInsensitiveContains("busy"): .temporary
            default: .library
            }
        default: .failed
        }
        return Failure(code, words)
    }
}

func usageFailure(_ message: String) -> Failure { Failure(.usage, message) }

extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let value = self else { return nil }
        return try await transform(value)
    }
}

// MARK: - Arguments

/// The line as given: the options taken out wherever they stand (but not after `--`), the
/// rest in order.
struct Invocation {
    var library: String?
    var asJSON = false
    /// A changing command may act on the best match of words that name nothing exactly.
    var best = false
    /// `sync`: start a copy where the one synced with before is gone.
    var newCopy = false
    /// `play`: play on to the end when the input ends, rather than stopping.
    var untilEnd = false
    var clearProgress = false
    /// `unfollow`: keep everything marked of the show.
    var keep = false
    /// `list new`: the list's Has Bookmarks and Has Transcript.
    var bookmarksOnly = false
    var transcriptOnly = false
    /// `download`: every followed show.
    var followed = false
    /// `download`: say what would be fetched and how much room it takes, and fetch nothing.
    var dryRun = false
    /// `list move`: to the front or the end of the list's manual order.
    var first = false
    var last = false
    /// `restore id:<n>`: follow the show again too, where it isn't followed.
    var follow = false
    /// `-n`, `--since`, `--show`: options with a value, for the command to read.
    var values: [String: String] = [:]
    var words: [String] = []
    /// Where the words given after `--` start among `words`: from there on none is a verb.
    var literalFrom: Int?

    static let valueOptions: Set<String> = ["-n", "--since", "--show", "--offset", "--order", "--remove", "--note", "--season", "--to", "--before", "--after", "--list", "--at"]
    static let flags: Set<String> = ["--json", "--best", "--new-copy", "--until-end", "--clear-progress", "--keep", "--bookmarks", "--transcript", "--first", "--last", "--follow", "--followed", "--dry-run"]

    init(_ arguments: [String]) throws {
        var index = 0
        var given: Set<String> = []
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if Self.flags.contains(argument), !given.insert(argument).inserted {
                throw usageFailure("\(argument) is given twice.")
            }
            switch argument {
            case "--":
                literalFrom = words.count
                words += arguments[index...]
                return
            case "--json":
                asJSON = true
            case "--best":
                best = true
            case "--new-copy":
                newCopy = true
            case "--until-end":
                untilEnd = true
            case "--clear-progress":
                clearProgress = true
            case "--keep":
                keep = true
            case "--bookmarks":
                bookmarksOnly = true
            case "--transcript":
                transcriptOnly = true
            case "--followed":
                followed = true
            case "--dry-run":
                dryRun = true
            case "--first":
                first = true
            case "--last":
                last = true
            case "--follow":
                follow = true
            case "--help":
                words.insert("help", at: 0)
            case "--library":
                guard index < arguments.count else { throw usageFailure("--library needs a file.") }
                library = arguments[index]
                index += 1
            case _ where Self.valueOptions.contains(argument):
                guard index < arguments.count else {
                    throw usageFailure(argument == "-n" ? "-n needs a number of episodes, as in -n 20." : "\(argument) needs a value.")
                }
                guard values[argument] == nil else { throw usageFailure("\(argument) is given twice.") }
                values[argument] = arguments[index]
                index += 1
            case _ where argument.hasPrefix("--") && argument.count > 2:
                throw usageFailure("deepcut has no option \(argument). Words after -- are taken as they are.")
            default:
                words.append(argument)
            }
        }
    }

    /// Refuses an option the command doesn't take, rather than leaving it unread.
    func onlyOptions(_ allowed: Set<String>, for command: String) throws {
        if let stray = values.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw usageFailure("\(command) doesn’t take \(stray).")
        }
    }

    func limit(or standard: Int) throws -> Int {
        guard let text = values["-n"] else { return standard }
        guard let number = Int(text), number > 0 else { throw usageFailure("-n needs a number of episodes, as in -n 20.") }
        return number
    }

    /// `--offset`: how many to pass over, for reading on past a page.
    func offset() throws -> Int {
        guard let text = values["--offset"] else { return 0 }
        guard let number = Int(text), number >= 0 else { throw usageFailure("--offset needs a number, as in --offset 500.") }
        return number
    }
}

/// The library file: `--library`, else `DEEPCUT_LIBRARY`, else the tool's own.
func libraryFile(_ path: String?) -> URL {
    let environment = ProcessInfo.processInfo.environment["DEEPCUT_LIBRARY"].flatMap { $0.isEmpty ? nil : $0 }
    if let path = path ?? environment { return URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
    // Application Support on a Mac; elsewhere the user's data folder (~/.local/share).
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser
    return support.appending(path: "deepcut/Library.sqlite")
}

/// The archive's folder from the environment, where one is set.
func archiveFromEnvironment() -> URL? {
    ProcessInfo.processInfo.environment["DEEPCUT_ARCHIVE"].flatMap { $0.isEmpty ? nil : $0 }
        .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
}

/// Where `download` keeps files: `--to`, else `DEEPCUT_ARCHIVE`, else `Archive` beside the library.
func archiveRoot(_ path: String?, library: URL) -> URL {
    if let path { return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true) }
    return archiveFromEnvironment() ?? library.deletingLastPathComponent().appendingPathComponent("Archive", isDirectory: true)
}

/// `--since`: a date (2026-11-19, midnight here, or a full ISO 8601 time), or a time ago
/// (45s, 30m, 12h, 2d, 1w).
func since(_ text: String, now: Date = Date()) throws -> Date {
    if let unit = text.last, let amount = Double(text.dropLast()), amount >= 0 {
        let seconds: Double? = switch unit {
        case "s": 1
        case "m": 60
        case "h": 3600
        case "d": 86400
        case "w": 604_800
        default: nil
        }
        if let seconds { return now.addingTimeInterval(-amount * seconds) }
    }
    for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
        let time = ISO8601DateFormatter()
        time.formatOptions = options
        if let date = time.date(from: text) { return date }
    }
    let day = DateFormatter()
    day.locale = Locale(identifier: "en_US_POSIX")
    day.dateFormat = "yyyy-MM-dd"
    if let date = day.date(from: text) { return date }
    throw usageFailure("--since takes a date, as in 2026-11-19, or a time ago, as in 2d or 12h.")
}

/// `id:12` as the number, for a command told exactly which show, episode or list.
func exactID(_ words: String) throws -> Int64? {
    guard words.hasPrefix("id:") else { return nil }
    guard let id = Int64(words.dropFirst(3)) else { throw usageFailure("id: needs a number, as in id:12.") }
    return id
}

/// Several ids (`id:12 id:13`), when the words start with one; then every word must be one.
func exactIDs(_ words: [String]) throws -> [Int64]? {
    guard words.first?.hasPrefix("id:") == true else { return nil }
    var ids: [Int64] = []
    for word in words {
        guard word.hasPrefix("id:") else {
            throw usageFailure("Name several by id:<number> each, or one by its title, not both.")
        }
        guard let id = try exactID(word), !ids.contains(id) else { continue }
        ids.append(id)
    }
    return ids
}

// MARK: - Finding what a command is about

/// The episode a reading command is about: the one named by `id:`, or the best match.
func episode(matching words: [String], for command: String, in repository: PodcastRepository) async throws -> PodcastEpisode {
    if let ids = try exactIDs(words) {
        guard ids.count == 1 else { throw usageFailure("\(command) takes one episode.") }
        guard let episode = try await repository.loadEpisode(episodeID: ids[0]) else {
            throw Failure(.notFound, "No episode has id \(ids[0]).")
        }
        return episode
    }
    let text = words.joined(separator: " ")
    guard let episode = try await repository.searchLibrary(text: text).lazy.compactMap(\.episodes.first).first else {
        throw Failure(.notFound, "Nothing matches “\(text)”.")
    }
    return episode
}

/// The episodes a changing command is about: those named by id, or the one whose title is
/// the words, or, with `--best`, the best match for them. Words that name no one episode
/// exactly are refused with what they do match.
func episodesToChange(_ words: [String], best: Bool, in repository: PodcastRepository) async throws -> [PodcastEpisode] {
    if let ids = try exactIDs(words) {
        var episodes: [PodcastEpisode] = []
        for id in ids {
            guard let episode = try await repository.loadEpisode(episodeID: id) else { throw Failure(.notFound, "No episode has id \(id).") }
            episodes.append(episode)
        }
        return episodes
    }
    let title = words.joined(separator: " ")
    let titled = try await repository.database.episodeIDs(titled: title)
    var exact: [PodcastEpisode] = []
    for id in titled {
        if let episode = try await repository.loadEpisode(episodeID: id) { exact.append(episode) }
    }
    if exact.count == 1 { return exact }
    if exact.count > 1 {
        throw Failure(.ambiguous, "\(exact.count) episodes are titled “\(title)”. Name one by id:", candidates: exact.map(CandidateJSON.init))
    }
    if best { return [try await episode(matching: words, for: "--best", in: repository)] }
    let near = try await repository.searchLibrary(text: title).flatMap(\.episodes).prefix(5)
    guard !near.isEmpty else { throw Failure(.notFound, "Nothing matches “\(title)”.") }
    throw Failure(
        .inexact, "No episode is titled “\(title)”. Name one by id, or add --best for the best match.",
        candidates: near.map(CandidateJSON.init)
    )
}

/// A show or a list by id or name. Reading, a name or part of one that names one thing is
/// enough; changing, the name must be whole unless `--best` was given.
func pick<Item>(
    _ words: String, from items: [Item], kind: String, kinds: String,
    id: (Item) -> Int64, title: (Item) -> String, changing: Bool, best: Bool
) throws -> Item {
    guard !words.isEmpty else { throw usageFailure("Name a \(kind).") }
    if let wanted = try exactID(words) {
        guard let item = items.first(where: { id($0) == wanted }) else { throw Failure(.notFound, "No \(kind) has id \(wanted).") }
        return item
    }
    func candidates(_ items: [Item]) -> [CandidateJSON] { items.map { CandidateJSON(id: id($0), title: title($0)) } }
    let exact = items.filter { title($0).localizedCaseInsensitiveCompare(words) == .orderedSame }
    if exact.count == 1 { return exact[0] }
    if exact.count > 1 {
        throw Failure(.ambiguous, "\(exact.count) \(kinds) are named “\(words)”. Name one by id:", candidates: candidates(exact))
    }
    let containing = items.filter { title($0).localizedCaseInsensitiveContains(words) }
    guard !containing.isEmpty else { throw Failure(.notFound, "No \(kind) is named “\(words)”.") }
    if changing, !best {
        throw Failure(
            .inexact, "No \(kind) is named “\(words)”. Name it by id or its whole name, or add --best.",
            candidates: candidates(containing)
        )
    }
    guard containing.count == 1 else {
        throw Failure(
            .ambiguous, "“\(words)” matches \(containing.count) \(kinds). Name one by id:",
            candidates: candidates(containing)
        )
    }
    return containing[0]
}

func show(named words: String, in repository: PodcastRepository, changing: Bool = false, best: Bool = false) async throws -> PodcastShow {
    try pick(
        words, from: try await repository.loadShows(), kind: "show", kinds: "shows",
        id: \.id, title: \.title, changing: changing, best: best
    )
}

func list(named words: String, in repository: PodcastRepository, changing: Bool = false, best: Bool = false) async throws -> EpisodeList {
    try pick(
        words, from: try await repository.loadEpisodeLists(), kind: "list", kinds: "lists",
        id: \.id, title: \.title, changing: changing, best: best
    )
}

// MARK: - JSON

// What `--json` prints. The ids are this library file's own: the same episode has another
// in another library, so they are for talking to this tool, not for keeping elsewhere. A key
// whose value isn't known is left out, never null.

/// A show as an episode names it: the same shape wherever a show is named, with more keys
/// where a command is about the show itself (`ShowJSON`).
struct ShowRefJSON: Encodable {
    /// Left out for a show that isn't followed.
    var id: Int64?
    var title: String
    /// The feed, for a show that isn't followed and so has no id.
    var feed: String?
}

struct ShowJSON: Encodable {
    var id: Int64
    var title: String
    var author: String?
    var feed: String
    var artwork: String?
    var episodes: Int
    var unplayed: Int
    /// The newest episode's publish date.
    var lastPublished: Date?
    /// When the feed last answered a refresh.
    var lastRefreshed: Date?
    /// Since when its refreshes have failed, while they do.
    var failingSince: Date?
    /// Podcasting 2.0: where to support it, how often it says it publishes, and its own
    /// `podcast:guid`. Each left out where the feed doesn't say.
    var funding: [FeedFunding]?
    var updateFrequency: String?
    var podcastGuid: String?

    init(_ show: PodcastShow, status: ShowFeedStatus? = nil, extras: ShowFeedExtras = ShowFeedExtras(), podcastGUID: String? = nil) {
        id = show.id
        title = show.title
        author = show.author
        feed = show.feedURL
        artwork = show.artworkURL
        episodes = show.episodeCount
        unplayed = show.unplayedCount
        lastPublished = known(show.lastUpdatedAt)
        lastRefreshed = status?.lastRefreshed
        failingSince = status?.failingSince
        funding = extras.funding.isEmpty ? nil : extras.funding
        updateFrequency = extras.updateFrequency?.text
        podcastGuid = podcastGUID
    }

    static func all(_ shows: [PodcastShow], in repository: PodcastRepository) async throws -> [ShowJSON] {
        let statuses = try await repository.database.showFeedStatuses()
        var out: [ShowJSON] = []
        for show in shows {
            let extras = try await repository.database.showFeedExtras(showID: show.id)
            let guid = try await repository.database.podcastGUID(showID: show.id)
            out.append(ShowJSON(show, status: statuses[show.id], extras: extras, podcastGUID: guid))
        }
        return out
    }
}

/// A date a feed gave, or nil for the stand-in the parser puts in for an item with no date
/// (just after the earliest date there is, to keep the feed's order).
func known(_ date: Date?) -> Date? {
    guard let date, date > Date.distantPast.addingTimeInterval(366 * 86_400) else { return nil }
    return date
}

struct EpisodeJSON: Encodable {
    var id: Int64
    var show: ShowRefJSON
    var title: String
    var guid: String
    /// Left out where the feed gave the episode no date.
    var published: Date?
    /// When this library first saw it.
    var added: Date?
    var duration: Double?
    var finished: Bool
    var position: Double
    var lastPlayed: Date?
    var saved: Bool
    var downloaded: Bool
    var hasTranscript: Bool
    var audio: String
    /// The episode's web page.
    var link: String?
    var artwork: String?
    /// The feed's notes as it gives them (HTML, mostly), and as plain text: `episode` only.
    var notes: String?
    var notesText: String?
    /// The feed's season (its name where it gives one), the episode's number in it, and its
    /// kind: `full`, `trailer` or `bonus`. Each left out where the feed doesn't say.
    var season: Int?
    var seasonName: String?
    var episodeNumber: Int?
    var episodeType: String?
    /// How many bookmarks it has.
    var bookmarks: Int
    /// Podcasting 2.0, `episode` only: the people on it (its show's where it names none) and its
    /// own funding. Each left out where there are none.
    var people: [FeedPerson]?
    var funding: [FeedFunding]?

    init(
        _ episode: PodcastEpisode, details: EpisodeRecordDetails? = nil, withNotes: Bool = false, bookmarks: Int = 0,
        extras: EpisodeExtras? = nil
    ) {
        id = episode.id
        show = ShowRefJSON(
            id: episode.previewFeedURL == nil ? episode.showID : nil, title: episode.showTitle ?? "", feed: episode.previewFeedURL
        )
        title = episode.title
        guid = episode.guid
        published = known(episode.publishedAt)
        added = details?.addedAt
        duration = episode.duration
        finished = episode.state.isPlayed
        position = episode.state.positionSeconds
        lastPlayed = episode.state.lastPlayedAt
        saved = episode.isSaved
        downloaded = episode.download != nil
        hasTranscript = episode.hasTranscript
        audio = episode.audioURL
        link = details?.pageURL?.absoluteString
        artwork = episode.displayArtworkURL
        season = episode.numbering.season
        seasonName = episode.numbering.seasonName
        episodeNumber = episode.numbering.episode
        episodeType = episode.numbering.kind?.rawValue
        self.bookmarks = bookmarks
        if withNotes, !episode.episodeDescription.isEmpty {
            notes = episode.episodeDescription
            notesText = EpisodeDescriptionFormatter.plainText(episode.episodeDescription)
        }
        if let extras {
            people = extras.people.isEmpty ? nil : extras.people
            funding = extras.funding.isEmpty ? nil : extras.funding
        }
    }

    static func all(_ episodes: [PodcastEpisode], in repository: PodcastRepository, withNotes: Bool = false) async throws -> [EpisodeJSON] {
        let details = try await repository.database.episodeRecordDetails(episodeIDs: episodes.map(\.id))
        let bookmarked = Set(episodes.filter(\.hasBookmarks).map(\.id))
        var bookmarks: [Int64: Int] = [:]
        if !bookmarked.isEmpty {
            for entry in try await repository.database.bookmarkEntries(episodeIDs: bookmarked) {
                bookmarks[entry.bookmark.episodeID, default: 0] += 1
            }
        }
        var extras: [Int64: EpisodeExtras] = [:]
        if withNotes {
            for episode in episodes where episode.id > 0 {
                extras[episode.id] = try await repository.database.episodeExtras(episodeID: episode.id)
            }
        }
        return episodes.map {
            EpisodeJSON($0, details: details[$0.id], withNotes: withNotes, bookmarks: bookmarks[$0.id] ?? 0, extras: extras[$0.id])
        }
    }
}

/// One of the things words could have meant, in a refusal.
struct CandidateJSON: Encodable {
    var id: Int64
    var title: String
    var show: ShowRefJSON?

    init(id: Int64, title: String) {
        self.id = id
        self.title = title
    }

    init(_ episode: PodcastEpisode) {
        id = episode.id
        title = episode.title
        show = ShowRefJSON(id: episode.previewFeedURL == nil ? episode.showID : nil, title: episode.showTitle ?? "", feed: episode.previewFeedURL)
    }
}

struct ErrorJSON: Encodable {
    struct Body: Encodable {
        var code: String
        var message: String
        var candidates: [CandidateJSON]?
    }

    var error: Body

    init(_ failure: Failure) {
        error = Body(code: failure.code.rawValue, message: failure.message, candidates: failure.candidates.isEmpty ? nil : failure.candidates)
    }
}

struct ChapterJSON: Encodable {
    var title: String
    var start: Double
    var end: Double?
}

struct TranscriptJSON: Encodable {
    struct Line: Encodable {
        var start: Double
        var end: Double?
        var speaker: String?
        var text: String
    }

    var id: Int64
    /// Whether the times are the publisher's own, or the lines are only in order.
    var timed: Bool
    var lines: [Line]
}

struct RefreshJSON: Encodable {
    struct Failed: Encodable {
        var show: ShowRefJSON
        var reason: String
        /// The kind of failure, as a failed command's code is: `unavailable`, `temporary`,
        /// `not_found`, `invalid_feed`, `library` or `failed`.
        var code: String
    }

    var updated: Int
    var unchanged: Int
    var failed: [Failed]
    /// The ids of the episodes the refresh brought in.
    var new: [Int64]
}

/// A feed `archive`'s file names that couldn't be followed or checked.
struct FeedFailedJSON: Encodable {
    var feed: String
    /// What the file calls it, where it does.
    var name: String?
    var code: String
    var message: String
}

/// What `download` or `archive` did.
struct DownloadJSON: Encodable {
    struct Kept: Encodable {
        var episode: EpisodeJSON
        /// The audio file, from the archive's folder.
        var file: String
        var bytes: Int64
        var sha256: String
    }

    struct Failed: Encodable {
        var episode: EpisodeJSON
        var code: String
        var message: String
    }

    /// `archive` only: the feeds that couldn't be followed or checked.
    var feedsFailed: [FeedFailedJSON]?
    /// The archive's folder.
    var archive: String
    var downloaded: [Kept]
    var failed: [Failed]
    /// How many were in the archive already.
    var skipped: Int
    /// `archive` only, where a limit of its file stopped the fetching with episodes still to
    /// go: `limit` (max_per_check), `hours` or `space` (min_free), and how many wait.
    var stopped: String?
    var waiting: Int?
    /// `archive` only, where its file says where the archive is served: each show's feed.
    var feeds: [ArchiveFeedJSON]?
    var feedsIndex: String?
}

/// A show's feed in an archive.
struct ArchiveFeedJSON: Encodable {
    var show: ShowRefJSON
    var title: String
    var address: String
    var episodes: Int
    /// Whether the file differs from what was there.
    var changed: Bool

    static func all(_ written: ArchiveFeedsWritten, in repository: PodcastRepository) async throws -> [ArchiveFeedJSON] {
        let shows = Dictionary(try await repository.loadShows().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return written.feeds.map { feed in
            ArchiveFeedJSON(
                show: ShowRefJSON(id: feed.showID, title: shows[feed.showID]?.title ?? feed.title),
                title: feed.title, address: feed.servedPath, episodes: feed.episodeCount, changed: feed.isChanged
            )
        }
    }
}

/// What `feeds` wrote.
struct FeedsJSON: Encodable {
    var archive: String
    var feeds: [ArchiveFeedJSON]
    /// Where the list of every feed is served, as OPML.
    var index: String?
}

/// How many of these are in the archive already.
func alreadyKept(_ episodes: ArraySlice<PodcastEpisode>, in root: URL, repository: PodcastRepository) async throws -> Int {
    var count = 0
    for episode in episodes where try await repository.archivedEpisode(episodeID: episode.id, in: root) != nil { count += 1 }
    return count
}

/// What `download --dry-run` found.
struct DryRunJSON: Encodable {
    struct Show: Encodable {
        var show: String
        var episodes: Int
        var bytes: Int64
    }

    /// `archive` only: the feeds that couldn't be followed or checked.
    var feedsFailed: [FeedFailedJSON]?
    var archive: String
    var dryRun = true
    /// How many would be fetched, and about how many bytes they are.
    var episodes: Int
    var bytes: Int64
    /// How each one's size is known: from its feed, worked out from its length, or not at all
    /// (those count for nothing in `bytes`).
    var sizedByFeed: Int
    var sizedByLength: Int
    var unknown: Int
    /// Those in the archive already, and what they take.
    var skipped: Int
    var skippedBytes: Int64
    /// Room left where the archive is; left out where it can't be told.
    var free: Int64?
    /// Largest first.
    var shows: [Show]
}

/// A size as a reader writes it: "14.2 GB".
func sizeText(_ bytes: Int64) -> String {
    let units = ["bytes", "KB", "MB", "GB", "TB"]
    var value = Double(bytes)
    var unit = 0
    while value >= 1000, unit < units.count - 1 {
        value /= 1000
        unit += 1
    }
    return unit == 0 ? "\(bytes) bytes" : String(format: value >= 100 ? "%.0f" : "%.1f", value) + " " + units[unit]
}

/// Room left on the disk a folder is on, or will be on once made.
func freeBytes(at folder: URL) -> Int64? {
    var url = folder
    while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url = url.deletingLastPathComponent() }
    let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
    return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
}

struct SyncJSON: Encodable {
    var with: String
    var shows: Int
    /// How many of the store's files couldn't be read (damaged): what they hold is missing
    /// here until a device that has it syncs again.
    var unreadableFiles: Int = 0
}

/// What a round says when it went through: in step, or in step but for files it couldn't read
/// (said on standard error, so the line on standard output is as it always was).
func reportSynced(with place: String, shows: Int, unreadableFiles: Int, asJSON: Bool) throws {
    if asJSON {
        try printJSON(SyncJSON(with: place, shows: shows, unreadableFiles: unreadableFiles))
        return
    }
    if unreadableFiles > 0 {
        print("Synced with \(place): \(counted(shows, "show")).")
        let warning = "\(counted(unreadableFiles, "file")) on the server couldn’t be read. What they hold is missing here until another device syncs."
        FileHandle.standardError.write(Data((warning + "\n").utf8))
    } else {
        print("In step with \(place): \(counted(shows, "show")).")
    }
}

/// A list: what it holds and how. Settings at their default are left out.
struct ListJSON: Encodable {
    struct Group: Encodable {
        var id: String
        var name: String
    }

    var id: Int64
    var title: String
    var episodes: Int
    /// The group it stands in on the library's root, where it is in one.
    var group: Group?
    /// Where it stands among the root's lists and groups: one numbering with a group's `order`.
    var place: Int
    /// Holds only what is added to it by hand.
    var handMade: Bool
    /// Its order: `newestFirst`, `oldestFirst`, `asAdded` (its own order), `episodeOrder`, …
    var sort: String
    /// Its status setting (`unplayed`, `inProgress`, `neverStarted`, `played`, `listened`).
    var filter: String?
    /// The shows it is limited to, by id; left out for every show, and for a hand-made list.
    var shows: [Int64]?
    var season: Int?
    var seasonsOnly: Bool?
    var bookmarksOnly: Bool?
    var transcriptOnly: Bool?
    var downloadedOnly: Bool?
    var savedOnly: Bool?
    /// The words it finds.
    var find: String?

    init(_ list: EpisodeList, in repository: PodcastRepository, groups: [ListGroup]? = nil) async throws {
        let groups: [ListGroup] = if let groups { groups } else { try await repository.listGroups() }
        id = list.id
        title = list.title
        episodes = try await repository.countEpisodes(list.querySpec)
        group = ListGroup.resolve(list.groupID, in: groups)
            .flatMap { id in groups.first { $0.id == id } }
            .map { Group(id: $0.id, name: $0.name) }
        place = list.displayOrder
        handMade = list.isHandMade
        sort = list.sortOption.rawValue
        filter = list.filterOption == .all ? nil : list.filterOption.rawValue
        shows = list.selectedShowIDs.flatMap { $0.isEmpty ? nil : $0.sorted() }
        season = list.season
        func yes(_ value: Bool) -> Bool? { value ? true : nil }
        seasonsOnly = yes(list.seasonsOnly)
        bookmarksOnly = yes(list.bookmarksOnly)
        transcriptOnly = yes(list.transcriptOnly)
        downloadedOnly = yes(list.downloadedOnly)
        savedOnly = yes(list.savedOnly)
        find = list.searchText.isEmpty ? nil : list.searchText
    }
}

struct GroupJSON: Encodable {
    var id: String
    var name: String
    /// Where it stands among the root's lists and groups: one numbering with a list's `place`.
    var order: Int
    var lists: [ListJSON]
}

/// The root's lists and groups in their one order: a list in none, or a group with its lists
/// in their order.
enum RootItem {
    case list(EpisodeList)
    case group(ListGroup, [EpisodeList])
}

func rootItems(_ lists: [EpisodeList], groups: [ListGroup]) -> [RootItem] {
    var members: [String: [EpisodeList]] = [:]
    var items: [(order: Int, item: RootItem)] = []
    for list in lists {
        if let group = ListGroup.resolve(list.groupID, in: groups) {
            members[group, default: []].append(list)
        } else {
            items.append((list.displayOrder, .list(list)))
        }
    }
    for group in groups {
        items.append((group.order, .group(group, (members[group.id] ?? []).sorted { $0.displayOrder < $1.displayOrder })))
    }
    // Stable: a list and a group of one number keep the order they were read in.
    return items.enumerated().sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }.map(\.element.item)
}

/// A group by its id or whole name.
func group(named words: String, in repository: PodcastRepository) async throws -> ListGroup {
    guard !words.isEmpty else { throw usageFailure("Name a group, by its name or its id.") }
    let groups = try await repository.listGroups()
    if let byID = groups.first(where: { $0.id == words }) { return byID }
    let same = groups.filter { $0.name.localizedCaseInsensitiveCompare(words) == .orderedSame }
    if same.count > 1 {
        throw Failure(.ambiguous, "\(same.count) groups are named “\(words)”. Name one by its id: \(same.map(\.id).joined(separator: ", ")).")
    }
    guard let found = same.first else { throw Failure(.notFound, "No group is named “\(words)”.") }
    return found
}

/// The next place after every list and group on the root.
func lastRootPlace(in repository: PodcastRepository) async throws -> Int {
    let lists = try await repository.loadEpisodeLists().map(\.displayOrder)
    let groups = try await repository.listGroups().map(\.order)
    return ((lists + groups).max() ?? -1) + 1
}

func groupsCommand(_ invocation: Invocation, repository: PodcastRepository) async throws {
    let groups = try await repository.listGroups()
    let lists = try await repository.loadEpisodeLists()
    var found: [GroupJSON] = []
    for case let .group(group, members) in rootItems(lists, groups: groups) {
        var json: [ListJSON] = []
        for list in members { json.append(try await ListJSON(list, in: repository, groups: groups)) }
        found.append(GroupJSON(id: group.id, name: group.name, order: group.order, lists: json))
    }
    if invocation.asJSON { try printJSON(found); return }
    if found.isEmpty { print("No groups.") }
    for group in found {
        print("\(group.name)  (\(group.id))")
        for list in group.lists { print("  \(list.title)  (\(list.episodes))") }
    }
}

/// `group new <name>`, `group rename <group> --to <name>`, `group remove <group>`. Each prints
/// `{"matched": [group]}` as it now stands (as it was, for a removal).
func groupCommand(_ invocation: Invocation, _ words: [String], repository: PodcastRepository) async throws {
    var words = words
    let verb = words.isEmpty ? "" : words.removeFirst()
    let name = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    try invocation.onlyOptions(verb == "rename" ? ["--to"] : [], for: verb.isEmpty ? "group" : "group \(verb)")
    func said(_ group: ListGroup) async throws -> GroupJSON {
        let lists = try await repository.loadEpisodeLists()
        let groups = try await repository.listGroups()
        var json: [ListJSON] = []
        for case let .group(found, members) in rootItems(lists, groups: groups) where found.id == group.id {
            for list in members { json.append(try await ListJSON(list, in: repository, groups: groups)) }
        }
        return GroupJSON(id: group.id, name: group.name, order: group.order, lists: json)
    }
    func refuseTaken(_ name: String, except id: String? = nil) async throws {
        if let same = try await repository.listGroups().first(where: {
            $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
        }) {
            throw Failure(.exists, "There is a group named “\(same.name)” already.")
        }
    }
    switch verb {
    case "new":
        guard !name.isEmpty else { throw usageFailure("group new needs a name.") }
        try await refuseTaken(name)
        let made = try await repository.createListGroup(name: name, order: try await lastRootPlace(in: repository))
        if invocation.asJSON { try printJSON(MatchedJSON(matched: [try await said(made)])); return }
        print("Made the group \(made.name) (\(made.id)).")
    case "rename":
        let new = (invocation.values["--to"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !new.isEmpty else { throw usageFailure("group rename needs a group, then --to and its new name.") }
        let target = try await group(named: name, in: repository)
        try await refuseTaken(new, except: target.id)
        try await repository.renameListGroup(id: target.id, name: new)
        let now = try await repository.listGroups().first { $0.id == target.id } ?? target
        if invocation.asJSON { try printJSON(MatchedJSON(matched: [try await said(now)])); return }
        print("Renamed \(target.name) to \(now.name).")
    case "remove":
        let target = try await group(named: name, in: repository)
        let before = try await said(target)
        try await repository.removeListGroup(id: target.id)
        if invocation.asJSON { try printJSON(MatchedJSON(matched: [before])); return }
        print("Took away the group \(target.name); its lists stay, in none.")
    default:
        throw usageFailure("group takes new, rename or remove, as in group new Comedy.")
    }
}

struct SearchGroupJSON: Encodable {
    var show: ShowJSON
    /// How many of the show's episodes matched.
    var matches: Int
    /// How many of those aren't listed here: `search <words> --show id:<n>` lists them all.
    var more: Int
    var episodes: [EpisodeJSON]
}

/// What a changing command acted on, as it now stands.
/// An entry of Recently Deleted.
struct DeletedJSON: Encodable {
    struct Show: Encodable { var title: String; var feed: String }
    var kind = "show"
    var id: Int64
    var show: Show
    var deleted: Date
    var expires: Date
    var listEpisodes: Int
    var saved: Int
    var bookmarks: Int
    var downloads: Int

    init(_ entry: RecentlyDeletedShow) {
        id = entry.id
        show = Show(title: entry.showTitle, feed: entry.feedURL)
        deleted = entry.deletedAt
        expires = entry.expiresAt
        listEpisodes = entry.listEpisodes
        saved = entry.saved
        bookmarks = entry.bookmarks
        downloads = entry.downloads
    }

    static func summary(_ entry: RecentlyDeletedShow) -> String {
        let marked = [
            entry.listEpisodes > 0 ? "\(entry.listEpisodes) in lists" : nil,
            entry.saved > 0 ? counted(entry.saved, "saved episode") : nil,
            entry.bookmarks > 0 ? counted(entry.bookmarks, "bookmark") : nil,
            entry.downloads > 0 ? counted(entry.downloads, "download") : nil,
        ].compactMap { $0 }.joined(separator: ", ")
        return marked.isEmpty ? "nothing marked" : marked
    }
}

/// A deleted list in Recently Deleted: restored as `list:<id>`.
struct DeletedListJSON: Encodable {
    struct List: Encodable { var title: String }
    var kind = "list"
    var id: Int64
    var list: List
    var handAdded: Int
    var deleted: Date
    var expires: Date

    init(_ entry: RecentlyDeletedList) {
        id = entry.id
        list = List(title: entry.title)
        handAdded = entry.handAdded
        deleted = entry.deletedAt
        expires = entry.expiresAt
    }
}

/// A deleted bookmark in Recently Deleted: restored as `bookmark:<id>`.
struct DeletedBookmarkJSON: Encodable {
    struct Bookmark: Encodable { var time: Double; var note: String }
    struct Episode: Encodable { var title: String; var show: String }
    var kind = "bookmark"
    var id: Int64
    var bookmark: Bookmark
    var episode: Episode
    var deleted: Date
    var expires: Date

    init(_ entry: RecentlyDeletedBookmark) {
        id = entry.id
        bookmark = Bookmark(time: entry.time, note: entry.note)
        episode = Episode(title: entry.episodeTitle, show: entry.showTitle)
        deleted = entry.deletedAt
        expires = entry.expiresAt
    }
}

/// One entry of any kind, as `deleted` lists them: shows, then lists, then bookmarks.
enum AnyDeletedJSON: Encodable {
    case show(DeletedJSON), list(DeletedListJSON), bookmark(DeletedBookmarkJSON)

    func encode(to encoder: Encoder) throws {
        switch self {
        case .show(let entry): try entry.encode(to: encoder)
        case .list(let entry): try entry.encode(to: encoder)
        case .bookmark(let entry): try entry.encode(to: encoder)
        }
    }
}

struct RestoredListJSON: Encodable { var restored: DeletedListJSON }
struct RestoredBookmarkJSON: Encodable { var restored: DeletedBookmarkJSON }

struct RestoredJSON: Encodable {
    var restored: DeletedJSON
    /// Ids of the episodes whose downloads went, to download again.
    var toDownload: [Int64]
    /// The show, where `--follow` followed it again.
    var followed: ShowJSON? = nil
}

struct MatchedJSON<Thing: Encodable>: Encodable {
    var matched: [Thing]
}

struct UpNextChangeJSON: Encodable {
    var matched: [EpisodeJSON]
    var upNext: [EpisodeJSON]
}

struct ListChangeJSON: Encodable {
    var list: ListJSON
    var matched: [EpisodeJSON]?
}

struct OPMLJSON: Encodable {
    var opml: String
}

/// A bookmark: its own id (a word, not a number), the episode it is in, its time in seconds
/// (a moment, never a range), its note (empty for none), and when it was last written.
struct BookmarkJSON: Encodable {
    struct Episode: Encodable {
        var id: Int64
        var title: String
        var show: ShowRefJSON
    }

    var id: String
    var episode: Episode
    var time: Double
    var note: String
    var kept: Date?

    /// `bookmarks` as JSON, each with its episode as an episode names it.
    static func all(_ bookmarks: [EpisodeBookmark], in repository: PodcastRepository) async throws -> [BookmarkJSON] {
        var episodes: [Int64: PodcastEpisode] = [:]
        for id in Set(bookmarks.map(\.episodeID)) {
            episodes[id] = try await repository.loadEpisode(episodeID: id)
        }
        return bookmarks.compactMap { bookmark in
            guard let episode = episodes[bookmark.episodeID] else { return nil }
            return BookmarkJSON(
                id: bookmark.id,
                episode: Episode(id: episode.id, title: episode.title, show: CandidateJSON(episode).show ?? ShowRefJSON(title: "")),
                time: bookmark.time, note: bookmark.note, kept: bookmark.keptAt
            )
        }
    }
}

struct ListeningJSON: Encodable {
    struct Day: Encodable {
        /// `yyyy-MM-dd`, the day in the recording device's time zone on which a session started.
        var day: String
        var seconds: Int64
    }

    struct Show: Encodable {
        var show: ShowRefJSON
        var seconds: Int64
    }

    /// Oldest first.
    var days: [Day]
    /// Most first: since the history was last cleared, whatever `--since` says, as the totals
    /// keep a show's listening without its days.
    var shows: [Show]
    /// The days' seconds together.
    var seconds: Int64
}

func encoded(_ value: some Encodable, pretty: Bool = true) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

func printJSON(_ value: some Encodable) throws {
    print(try encoded(value))
}

// MARK: - Words

func line(_ episode: PodcastEpisode) -> String {
    let date = known(episode.publishedAt)?.formatted(.iso8601.year().month().day()) ?? ""
    let length = episode.duration.map { Duration.seconds($0).formatted(.units(allowed: [.hours, .minutes], width: .narrow)) } ?? ""
    // Where it stands, so a mark or a place made on another device can be seen arriving.
    let state = if episode.state.isPlayed {
        "finished"
    } else if episode.state.positionSeconds > 0 {
        "at " + timecode(episode.state.positionSeconds)
    } else {
        ""
    }
    return [date, episode.showTitle ?? "", episode.title, length, state].filter { !$0.isEmpty }.joined(separator: "  ")
}

/// "1 episode", "2 episodes": the tool's words are English only, on purpose.
func counted(_ count: Int, _ noun: String) -> String {
    "\(count) \(noun)" + (count == 1 ? "" : "s")
}

func timecode(_ seconds: Double) -> String {
    Duration.seconds(seconds.isFinite ? max(0, seconds) : 0).formatted(.time(pattern: .hourMinuteSecond))
}

// MARK: - Playing

/// A set of the engine's settings for one library, kept in the library file: in the tool's
/// own defaults they were every library's at once, and a row id saved by one library meant
/// another episode in the next. Used for the player's (its speed, the session it was last
/// in), read when a `play` starts and written back when it ends, and for the engine's own
/// (`EngineHost.defaults`: when feeds were last refreshed, recent finds), for the whole run.
final class LibraryPlayerDefaults: UserDefaults, @unchecked Sendable {
    static let playerKey = "player.defaults"
    static let engineKey = "engine.defaults"
    private let key: String
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var changed = false

    private init?(key: String) {
        self.key = key
        // A suite only in name: everything is read and written through the overrides below.
        super.init(suiteName: "deepcut.library.\(key)")
    }

    static func load(from database: PodcastDatabase, key: String = playerKey) async throws -> LibraryPlayerDefaults {
        guard let store = LibraryPlayerDefaults(key: key) else {
            throw Failure(.failed, "The settings couldn’t be read.")
        }
        if let text = try await database.hostSyncValue(forKey: key), let data = Data(base64Encoded: text),
           let read = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            store.values = read
        }
        return store
    }

    func save(to database: PodcastDatabase) async throws {
        let data = try PropertyListSerialization.data(fromPropertyList: lock.withLock { values }, format: .binary, options: 0)
        try await database.setHostSyncValue(data.base64EncodedString(), forKey: key)
    }

    /// Writes only if something was set since it was read, so a command that only reads
    /// leaves the library file alone.
    func saveIfChanged(to database: PodcastDatabase) async throws {
        guard lock.withLock({ changed }) else { return }
        try await save(to: database)
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { values[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock { values[defaultName] = value; changed = true }
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { values[defaultName] = nil; changed = true }
    }
}

#if canImport(AVFoundation)
/// The engine's own player, as the app uses it: the place is kept as it plays, the episode
/// is finished when it ends, and a listening session is recorded. It is steered by lines on
/// standard input, so a script or an editor's mode can hold it: pause, resume, toggle,
/// seek <seconds>, skip <seconds, either way>, speed <rate>, status, stop. Each line is
/// answered, then followed by where the player stands.
@MainActor
final class PlaySession {
    private let player: PlayerController
    private let repository: PodcastRepository
    private let episode: PodcastEpisode
    private let asJSON: Bool
    /// Paused because it was asked to be, which is not the episode having ended.
    private var isPausedByAsking = false
    private var isStopped = false
    /// `--until-end`: the input ending leaves it playing; only `stop`, a signal, the end or
    /// a failure ends it.
    private let untilEnd: Bool

    init(_ episode: PodcastEpisode, repository: PodcastRepository, asJSON: Bool, untilEnd: Bool = false) {
        self.untilEnd = untilEnd
        player = PlayerController(repository: repository)
        self.repository = repository
        self.episode = episode
        self.asJSON = asJSON
    }

    private struct Status: Encodable {
        var id: Int64
        var state: String
        var position: Double
        var duration: Double
        var speed: Float
    }

    /// The answer to one line of input: `ok`, or what was wrong with it.
    private struct Reply: Encodable {
        var cmd: String
        var ok: Bool?
        var error: ErrorJSON.Body?
    }

    private var state: String {
        if player.playbackFailure != nil { return "failed" }
        if isStopped { return "stopped" }
        if player.isLoading { return "loading" }
        if player.isPlaying { return "playing" }
        return isPausedByAsking ? "paused" : "ended"
    }

    /// Whether standard output is a terminal, where the time is drawn over itself.
    private let toTerminal = isatty(STDOUT_FILENO) != 0

    private func report(_ state: String? = nil, position: Double? = nil) {
        let state = state ?? self.state
        let position = position ?? player.currentTime
        if asJSON {
            // A line each, so a reader can take them as they come.
            let status = Status(
                id: episode.id, state: state, position: position, duration: player.duration, speed: player.playbackRate
            )
            if let line = try? encoded(status, pretty: false) { print(line) }
        } else if toTerminal {
            print("\r\(timecode(position)) / \(timecode(player.duration))  \(state)   ", terminator: "")
        } else {
            // To a pipe or a file, a line each, not returns drawn over one line.
            print("\(timecode(position)) / \(timecode(player.duration))  \(state)")
        }
        fflush(stdout)
    }

    private func reply(to command: String, _ failure: Failure?) {
        if asJSON {
            let reply = Reply(cmd: command, ok: failure == nil ? true : nil, error: failure.map { ErrorJSON($0).error })
            if let line = try? encoded(reply, pretty: false) { print(line) }
        } else {
            // Its own line, over the time drawn on a terminal.
            print((toTerminal ? "\r" : "") + "\(command): " + (failure?.message ?? "ok") + (toTerminal ? "      " : ""))
        }
        fflush(stdout)
    }

    /// Asked to stop from outside: as `stop`, the place is kept.
    func stop() {
        isStopped = true
    }

    /// The input is over: it stops, or with `--until-end` plays on to the end, out of a
    /// pause too, as nothing could resume it now.
    func inputEnded() {
        guard untilEnd else { return stop() }
        if isPausedByAsking, !isStopped {
            if !player.isPlaying, !player.isLoading { player.togglePlayPause() }
            isPausedByAsking = false
        }
    }

    private func perform(_ words: [String]) throws {
        let command = words[0].lowercased()
        func number(_ meaning: String) throws -> Double {
            guard words.count == 2, let number = Double(words[1]), number.isFinite else {
                throw usageFailure("\(command) needs \(meaning), as in \(command) \(command == "speed" ? "1.5" : "30").")
            }
            return number
        }
        func alone() throws {
            guard words.count == 1 else { throw usageFailure("\(command) takes nothing after it.") }
        }
        switch command {
        case "pause":
            try alone()
            if player.isPlaying || player.isLoading { player.togglePlayPause() }
            isPausedByAsking = true
        case "resume", "play":
            try alone()
            if !player.isPlaying, !player.isLoading { player.togglePlayPause() }
            isPausedByAsking = false
        case "toggle":
            try alone()
            isPausedByAsking = player.isPlaying || player.isLoading
            player.togglePlayPause()
        case "seek":
            player.seek(to: max(0, try number("a number of seconds")))
        case "skip":
            player.seek(by: try number("a number of seconds, either way"))
        case "speed":
            let rate = try number("a rate")
            guard (0.5 ... 3).contains(rate) else { throw usageFailure("speed is 0.5 to 3.") }
            player.setPlaybackRate(Float(rate))
        case "status":
            try alone()
        case "stop", "quit":
            try alone()
            isStopped = true
        default:
            throw usageFailure("play doesn’t know “\(command)”: pause, resume, toggle, seek, skip, speed, status or stop.")
        }
    }

    private func obey(_ line: String) {
        let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return }
        let command = words.joined(separator: " ")
        do {
            try perform(words)
            reply(to: command, nil)
        } catch {
            reply(to: command, Failure.from(error))
        }
        // Ended, stopped or failed is said once, last, when the player has saved where it
        // is; between a seek and the audio moving again, the next second's report follows.
        if !isOver { report() }
    }

    /// Ended (or between a seek and the audio moving again), stopped or failed: the reports
    /// once a second wait, and the last line says which.
    private var isOver: Bool {
        ["ended", "stopped", "failed"].contains(state)
    }

    func run() async throws {
        if !asJSON { print("\(episode.showTitle ?? "")  \(episode.title)") }
        player.play(episode)
        // One episode and no more: the end-of-episode timer is what stops the player taking the
        // library's Up Next (which syncs) or the next of a list at the end.
        player.setSleepTimerToEndOfEpisode()
        let commands = Task { [weak self] in
            // Ends with the input, and so does the player: nothing could reach it after.
            // With --until-end it plays on (a cron job or nohup, whose input is empty).
            for try await line in FileHandle.standardInput.bytes.lines {
                self?.obey(line)
            }
            self?.inputEnded()
        }
        defer { commands.cancel() }
        // A signal (an editor ending the process, ^C, a closed terminal) stops it as `stop`
        // does, so the place and the listening session are kept.
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.stop() }
            }
            source.resume()
            return source
        }
        defer { signals.forEach { $0.cancel() } }
        // Loading, then playing; a few seconds' grace for the stream to start. Neither
        // playing nor loading for an instant can be a seek or a change of speed passing, so it
        // has to last three seconds to be the end.
        var waited = 0.0
        var sinceReport = 1.0
        var idle = 0.0
        while !isStopped, player.playbackFailure == nil, waited < 10 || idle < 3 {
            if sinceReport >= 1 {
                // Not through the wait that tells an end from a pause between seeks.
                if !isOver, asJSON || player.isPlaying { report() }
                sinceReport = 0
            }
            try await Task.sleep(for: .milliseconds(100))
            waited += 0.1
            sinceReport += 0.1
            idle = player.isPlaying || player.isLoading || isPausedByAsking ? 0 : idle + 0.1
        }
        // The place as it stands, saved while it still plays, before the process goes.
        player.persistPlaybackProgressOnBackground()
        if player.isPlaying || player.isLoading { player.togglePlayPause() }
        await player.waitForPendingWrites()
        // The place as saved, not the time read again an instant later; an episode that played
        // to its end ended there, though a stop came while the end was being made sure of.
        let saved = try? await repository.loadEpisode(episodeID: episode.id)
        let finishedHere = player.playbackFailure == nil && saved?.state.isPlayed == true
            && (!episode.state.isPlayed || state == "ended")
        if finishedHere {
            report("ended", position: player.duration > 0 ? player.duration : (saved?.duration ?? episode.duration ?? 0))
        } else {
            report(position: saved.flatMap { $0.state.isPlayed ? nil : $0.state.positionSeconds })
        }
        if !asJSON, toTerminal { print() }
        if let failure = player.playbackFailure {
            throw Failure(failure.canRetry ? .unavailable : .failed, failure.message)
        }
    }
}
#endif

// MARK: - Lists

/// The settings of a list that an episode added by hand would fail, so it is shown anyway:
/// as the app's Add to List does, since a list named by hand is meant.
func misfits(_ episodes: [PodcastEpisode], for list: EpisodeList, in repository: PodcastRepository) async throws -> Set<Int64> {
    let ids = episodes.map(\.id)
    return Set(ids).subtracting(try await repository.admitted(by: list, episodeIDs: ids))
}

/// `list add <list> id:…`: the ids at the end are the episodes, the words before them the
/// list (or, with nothing before them, the first id is).
func listAndEpisodeIDs(_ words: [String], verb: String) throws -> (list: String, episodes: [Int64]) {
    var split = words.count
    while split > 0, words[split - 1].hasPrefix("id:") {
        split -= 1
    }
    if split == 0 { split = 1 }
    let name = words.prefix(split).joined(separator: " ")
    let ids = try exactIDs(Array(words.dropFirst(split))) ?? []
    guard !name.isEmpty, !ids.isEmpty else {
        throw usageFailure("list \(verb) needs a list, then episodes by id, as in list \(verb) Guests id:12 id:13.")
    }
    return (name, ids)
}

func listCommand(_ invocation: Invocation, _ words: [String], repository: PodcastRepository) async throws {
    let asJSON = invocation.asJSON
    var words = words
    // A word after `--` is a name, never a verb: `list -- add` reads the list named "add".
    let verbs = ["new", "add", "remove", "move", "group", "ungroup", "delete"]
    let firstIsLiteral = (invocation.literalFrom ?? .max) <= 1
    let verb = !firstIsLiteral && verbs.contains(words.first ?? "") ? words.removeFirst() : ""
    let options: [String: Set<String>] = ["new": ["--order", "--show", "--season"], "move": ["--before", "--after"], "group": ["--to"]]
    if !verb.isEmpty { try invocation.onlyOptions(options[verb] ?? [], for: "list \(verb)") }
    if verb != "new", invocation.bookmarksOnly || invocation.transcriptOnly {
        throw usageFailure("\(verb.isEmpty ? "list" : "list \(verb)") doesn’t take \(invocation.bookmarksOnly ? "--bookmarks" : "--transcript").")
    }
    if verb != "move", invocation.first || invocation.last {
        throw usageFailure("\(verb.isEmpty ? "list" : "list \(verb)") doesn’t take \(invocation.first ? "--first" : "--last").")
    }
    if invocation.best, !["add", "remove", "move", "group", "ungroup", "delete"].contains(verb) {
        throw usageFailure(verb.isEmpty ? "list doesn’t take --best." : "list \(verb) doesn’t take --best.")
    }
    switch verb {
    case "new":
        let name = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw usageFailure("list new needs a name.") }
        let orders: [String: EpisodeSortOption] = [
            "newest": .newestFirst, "oldest": .oldestFirst, "added": .asAdded, "episode": .episodeOrder,
        ]
        let order = invocation.values["--order"] ?? "newest"
        guard let sort = orders[order] else {
            throw usageFailure("--order takes newest, oldest, added or episode, not “\(order)”.")
        }
        // One show's episodes, or one season of it.
        let limitedTo = try await invocation.values["--show"].asyncMap { try await show(named: $0, in: repository) }
        var season: Int?
        if let typed = invocation.values["--season"] {
            guard limitedTo != nil else { throw usageFailure("--season needs --show: a season is one show’s.") }
            guard let number = Int(typed), number >= 0 else { throw usageFailure("--season takes a season’s number, as in --season 2.") }
            season = number
        }
        // A list named as a verb could be read only after `--`.
        if verbs.contains(where: { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            throw usageFailure("A list can’t be named “\(name)”: list takes new, add, remove and delete as its own words.")
        }
        let lists = try await repository.loadEpisodeLists()
        // Lists are named on the command line, so two of one name would leave the name naming
        // neither.
        if let same = lists.first(where: { $0.title.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            throw Failure(.exists, "There is a list named “\(same.title)” already.", candidates: [CandidateJSON(id: same.id, title: same.title)])
        }
        // As New List… from Add to List makes one: limited to no shows, so it holds only what
        // is added to it. Narrowed to episodes with bookmarks or a transcript, it is the library's.
        // Limited to a show, it is that show's.
        let narrowed = invocation.bookmarksOnly || invocation.transcriptOnly
        let shows: Set<Int64>? = limitedTo.map { [$0.id] } ?? (narrowed ? nil : [])
        let id = try await repository.saveEpisodeList(
            title: name, showID: nil, selectedShowIDs: shows, sort: sort, filter: .all,
            downloadedOnly: false, transcriptOnly: invocation.transcriptOnly, bookmarksOnly: invocation.bookmarksOnly,
            season: season, showHidden: false, searchText: "", randomSeed: nil
        )
        guard let made = try await repository.loadEpisodeLists().first(where: { $0.id == id }) else {
            throw Failure(.failed, "The list wasn’t kept.")
        }
        if asJSON { try printJSON(ListChangeJSON(list: try await ListJSON(made, in: repository))); return }
        print("Made \(made.title) (id:\(made.id)).")

    case "add", "remove":
        let (name, ids) = try listAndEpisodeIDs(words, verb: verb)
        let target = try await list(named: name, in: repository, changing: true, best: invocation.best)
        var episodes: [PodcastEpisode] = []
        for id in ids {
            guard let episode = try await repository.loadEpisode(episodeID: id) else { throw Failure(.notFound, "No episode has id \(id).") }
            episodes.append(episode)
        }
        if verb == "add" {
            if target.holdsWholeLibrary {
                throw usageFailure("“\(target.title)” holds every episode already.")
            }
            if !episodes.isEmpty {
                let shown = try await misfits(episodes, for: target, in: repository)
                try await repository.addEpisodesToList(listID: target.id, episodeIDs: episodes.map(\.id), showingAnyway: shown)
            }
        } else {
            for episode in episodes {
                try await repository.removeEpisodeFromList(listID: target.id, episodeID: episode.id)
            }
        }
        let now = try await repository.loadEpisodeLists().first(where: { $0.id == target.id }) ?? target
        if asJSON {
            try printJSON(ListChangeJSON(list: try await ListJSON(now, in: repository), matched: try await EpisodeJSON.all(episodes, in: repository)))
            return
        }
        for episode in episodes {
            print("\(verb == "add" ? "Added to" : "Taken out of") \(now.title): \(episode.title) (id:\(episode.id))")
        }

    case "move":
        let (name, ids) = try listAndEpisodeIDs(words, verb: verb)
        let target = try await list(named: name, in: repository, changing: true, best: invocation.best)
        let before = invocation.values["--before"], after = invocation.values["--after"]
        guard [before != nil, after != nil, invocation.first, invocation.last].filter({ $0 }).count == 1 else {
            throw usageFailure("list move needs one of --before id:<n>, --after id:<n>, --first or --last.")
        }
        let order = try await repository.handAddedEpisodeIDs(listID: target.id)
        if let stray = ids.first(where: { !order.contains($0) }) {
            throw Failure(.notFound, "id:\(stray) wasn’t added to \(target.title) by hand: only those have an order to move in.")
        }
        func anchor(_ text: String, _ option: String) throws -> Int64 {
            guard let id = try exactIDs([text])?.first else { throw usageFailure("\(option) takes an episode by id, as in \(option) id:12.") }
            guard order.contains(id) else { throw Failure(.notFound, "id:\(id) wasn’t added to \(target.title) by hand.") }
            guard !ids.contains(id) else { throw usageFailure("\(option) names an episode being moved.") }
            return id
        }
        let others = order.filter { !ids.contains($0) }
        let placement: ManualOrder.Placement<ListMemberRef>? =
            if let before { .before(.library(try anchor(before, "--before"))) }
            else if let after { .after(.library(try anchor(after, "--after"))) }
            else if invocation.first { others.first.map { .before(.library($0)) } }
            else { others.last.map { .after(.library($0)) } }
        if let placement {
            try await repository.moveInList(listID: target.id, moving: ids.map { .library($0) }, to: placement)
        }
        let now = try await repository.loadEpisodeLists().first(where: { $0.id == target.id }) ?? target
        var episodes: [PodcastEpisode] = []
        for id in try await repository.handAddedEpisodeIDs(listID: target.id) {
            if let episode = try await repository.loadEpisode(episodeID: id) { episodes.append(episode) }
        }
        // The list's own order as it now stands.
        if asJSON {
            try printJSON(ListChangeJSON(list: try await ListJSON(now, in: repository), matched: try await EpisodeJSON.all(episodes, in: repository)))
            return
        }
        print("\(now.title), in its own order:")
        for episode in episodes { print("  " + line(episode)) }

    case "group", "ungroup":
        let target = try await list(named: words.joined(separator: " "), in: repository, changing: true, best: invocation.best)
        var groupID: String?
        if verb == "group" {
            guard let to = invocation.values["--to"] else { throw usageFailure("list group needs --to and a group, as in list group Guests --to Comedy.") }
            groupID = try await group(named: to, in: repository).id
        }
        try await repository.setListGroup(listID: target.id, groupID: groupID)
        let now = try await repository.loadEpisodeLists().first(where: { $0.id == target.id }) ?? target
        let json = try await ListJSON(now, in: repository)
        if asJSON { try printJSON(ListChangeJSON(list: json)); return }
        print(json.group.map { "\(now.title) is in \($0.name)." } ?? "\(now.title) is in no group.")

    case "delete":
        let target = try await list(named: words.joined(separator: " "), in: repository, changing: true, best: invocation.best)
        let before = try await ListJSON(target, in: repository)
        try await repository.deleteEpisodeList(id: target.id)
        if asJSON { try printJSON(MatchedJSON(matched: [before])); return }
        print("Deleted \(target.title) (id:\(target.id)).")

    default:
        try invocation.onlyOptions(["-n"], for: "list")
        let limit = try invocation.limit(or: 20)
        let name = words.joined(separator: " ")
        guard !name.isEmpty else { throw usageFailure("list needs a list's name.") }
        let target = try await list(named: name, in: repository)
        var spec = target.querySpec
        spec.page = EpisodeQuerySpec.Page(limit: limit)
        let episodes = try await repository.loadEpisodes(spec)
        if asJSON { try printJSON(try await EpisodeJSON.all(episodes, in: repository)); return }
        print(target.title)
        for episode in episodes {
            print("  " + line(episode))
        }
    }
}

// MARK: - Bookmarks

/// A time in an episode as typed: `1:02:03`, `12:30`, or seconds (`750`, `45.5`).
func episodeTime(_ text: String, for option: String) throws -> Double {
    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
    let numbers = parts.map { Double($0) }
    guard (1 ... 3).contains(parts.count), numbers.allSatisfy({ $0 != nil && $0!.isFinite && $0! >= 0 }) else {
        throw usageFailure("\(option) takes a time in the episode, as in 1:02:03, 12:30 or 750.")
    }
    // Minutes and seconds after an hour or a minute are under 60.
    if numbers.count > 1, numbers.dropFirst().contains(where: { $0! >= 60 }) {
        throw usageFailure("\(option) takes a time in the episode, as in 1:02:03, 12:30 or 750.")
    }
    return numbers.reduce(0) { $0 * 60 + $1! }
}

/// A bookmark by its id, among every bookmark kept.
func bookmark(withID id: String, in repository: PodcastRepository) async throws -> EpisodeBookmark {
    guard let found = try await repository.database.bookmarkEntries().first(where: { $0.bookmark.id == id }) else {
        throw Failure(.notFound, "No bookmark has id \(id).")
    }
    return found.bookmark
}

func bookmarkLine(_ bookmark: EpisodeBookmark, episode: PodcastEpisode?) -> String {
    [BookmarkEntry.timecode(bookmark.time), episode?.showTitle ?? "", episode?.title ?? "", bookmark.note, "(\(bookmark.id))"]
        .filter { !$0.isEmpty }.joined(separator: "  ")
}

func printBookmarks(_ bookmarks: [EpisodeBookmark], asJSON: Bool, matched: Bool = false, in repository: PodcastRepository) async throws {
    if asJSON {
        let found = try await BookmarkJSON.all(bookmarks, in: repository)
        if matched { try printJSON(MatchedJSON(matched: found)) } else { try printJSON(found) }
        return
    }
    if bookmarks.isEmpty, !matched { print("No bookmarks.") }
    for bookmark in bookmarks {
        print(bookmarkLine(bookmark, episode: try await repository.loadEpisode(episodeID: bookmark.episodeID)))
    }
}

/// `bookmarks [episode] [--since 2d]`: every bookmark, the most recently kept first, or one episode's in
/// time order; kept since then where `--since` says.
func bookmarksCommand(_ invocation: Invocation, _ words: [String], repository: PodcastRepository) async throws {
    let start = try invocation.values["--since"].map { try since($0) }
    var entries: [BookmarkEntry]
    if words.isEmpty {
        entries = try await repository.database.bookmarkEntries()
    } else {
        let episode = try await episode(matching: words, for: "bookmarks", in: repository)
        entries = try await repository.database.bookmarkEntries(episodeIDs: [episode.id]).sorted { $0.bookmark.time < $1.bookmark.time }
    }
    if let start { entries = entries.filter { ($0.bookmark.keptAt ?? .distantPast) >= start } }
    try await printBookmarks(entries.map(\.bookmark), asJSON: invocation.asJSON, in: repository)
}

/// `bookmark add <episode> <time> [--note …]`, `bookmark edit <bookmark> --note …`,
/// `bookmark remove <bookmark>…`. Each prints `{"matched": [bookmarks]}` as they now stand (as they were,
/// for a removal).
func bookmarkCommand(_ invocation: Invocation, _ words: [String], repository: PodcastRepository) async throws {
    var words = words
    let verb = words.isEmpty ? "" : words.removeFirst()
    if invocation.best, verb != "add" {
        throw usageFailure(verb.isEmpty ? "bookmark doesn’t take --best." : "bookmark \(verb) doesn’t take --best.")
    }
    switch verb {
    case "add":
        try invocation.onlyOptions(["--note"], for: "bookmark add")
        guard words.count >= 2, let typed = words.last else {
            throw usageFailure("bookmark add needs an episode, then a time, as in bookmark add id:12 12:30.")
        }
        let time = try episodeTime(typed, for: "bookmark add")
        let episodes = try await episodesToChange(Array(words.dropLast()), best: invocation.best, in: repository)
        guard episodes.count == 1 else { throw usageFailure("bookmark add takes one episode.") }
        let saved = try await repository.saveEpisodeBookmark(
            episodeID: episodes[0].id, at: time, note: invocation.values["--note"] ?? ""
        )
        let bookmark = try await repository.episodeBookmarks(episodeID: episodes[0].id).first { $0.id == saved.bookmark.id } ?? saved.bookmark
        if invocation.asJSON { try await printBookmarks([bookmark], asJSON: true, matched: true, in: repository); return }
        print((saved.isNew ? "Bookmarked: " : "Already bookmarked: ") + bookmarkLine(bookmark, episode: episodes[0]))

    case "edit":
        try invocation.onlyOptions(["--note"], for: "bookmark edit")
        guard words.count == 1, let note = invocation.values["--note"] else {
            throw usageFailure("bookmark edit needs a bookmark’s id and a note, as in bookmark edit a1b2c3d4e5f6 --note \"…\".")
        }
        var bookmark = try await bookmark(withID: words[0], in: repository)
        bookmark.note = EpisodeBookmark.keptNote(note)
        guard try await repository.updateEpisodeBookmark(bookmark) else { throw Failure(.notFound, "No bookmark has id \(words[0]).") }
        let now = try await repository.episodeBookmarks(episodeID: bookmark.episodeID).first { $0.id == bookmark.id } ?? bookmark
        if invocation.asJSON { try await printBookmarks([now], asJSON: true, matched: true, in: repository); return }
        print("Noted: " + bookmarkLine(now, episode: try await repository.loadEpisode(episodeID: now.episodeID)))

    case "remove":
        try invocation.onlyOptions([], for: "bookmark remove")
        guard !words.isEmpty else { throw usageFailure("bookmark remove needs bookmarks, by their ids.") }
        var bookmarks: [EpisodeBookmark] = []
        for id in words where !bookmarks.contains(where: { $0.id == id }) {
            bookmarks.append(try await bookmark(withID: id, in: repository))
        }
        // Read before they go, so each is said with its episode.
        let said = invocation.asJSON ? try await BookmarkJSON.all(bookmarks, in: repository) : []
        var lines: [String] = []
        for bookmark in bookmarks {
            lines.append(bookmarkLine(bookmark, episode: try await repository.loadEpisode(episodeID: bookmark.episodeID)))
            try await repository.removeEpisodeBookmark(bookmark)
        }
        if invocation.asJSON { try printJSON(MatchedJSON(matched: said)); return }
        for line in lines { print("Removed: " + line) }

    default:
        throw usageFailure("bookmark takes add, edit or remove; bookmarks lists them.")
    }
}

// MARK: - Listening

/// `listening [--since 7d]`: seconds by day and by show, summed over every device since the
/// history was last cleared; days from the one `--since` falls on.
func listeningCommand(_ invocation: Invocation, repository: PodcastRepository) async throws {
    let totals = try await repository.listeningTotals()
    var days = totals.days.sorted { $0.key < $1.key }
    if let text = invocation.values["--since"] {
        // Compared as the days are named: this Mac's calendar day the time falls on.
        let parts = Calendar.autoupdatingCurrent.dateComponents([.year, .month, .day], from: try since(text))
        let first = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        days = days.filter { $0.key >= first }
    }
    let json = ListeningJSON(
        days: days.map { ListeningJSON.Day(day: $0.key, seconds: $0.value) },
        shows: totals.shows.map {
            ListeningJSON.Show(
                show: ShowRefJSON(id: $0.isFollowed ? $0.showID : nil, title: $0.title, feed: $0.isFollowed ? nil : $0.feedURL),
                seconds: $0.seconds
            )
        },
        seconds: days.reduce(0) { $0 + $1.value }
    )
    if invocation.asJSON { try printJSON(json); return }
    func spoken(_ seconds: Int64) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .narrow))
    }
    if json.days.isEmpty { print("No listening.") }
    for day in json.days {
        print("\(day.day)  \(spoken(day.seconds))")
    }
    if !json.days.isEmpty { print("In all  \(spoken(json.seconds))") }
    if !json.shows.isEmpty { print() }
    for show in json.shows {
        print("\(spoken(show.seconds))  \(show.show.title)")
    }
}

// MARK: - Commands

func run(_ invocation: Invocation) async throws {
    let asJSON = invocation.asJSON
    guard let first = invocation.words.first else {
        throw usageFailure("deepcut needs a command; deepcut help lists them.")
    }
    // `subscribe` and `unsubscribe` are the verbs the tool was first written with; scripts use them.
    let command = ["subscribe": "follow", "unsubscribe": "unfollow"][first] ?? first
    if ["help", "-h"].contains(command) {
        // With --json, the same text as the one thing printed.
        if asJSON { try printJSON(["usage": usage]) } else { print(usage) }
        return
    }
    let rest = Array(invocation.words.dropFirst())
    if invocation.newCopy, command != "sync" { throw usageFailure("\(command) doesn’t take --new-copy.") }
    if invocation.untilEnd, command != "play" { throw usageFailure("\(command) doesn’t take --until-end.") }
    if invocation.clearProgress, command != "unfollow" { throw usageFailure("\(command) doesn’t take --clear-progress.") }
    if invocation.keep, command != "unfollow" { throw usageFailure("\(command) doesn’t take --keep.") }
    if invocation.bookmarksOnly || invocation.transcriptOnly, command != "list" {
        throw usageFailure("\(command) doesn’t take \(invocation.bookmarksOnly ? "--bookmarks" : "--transcript").")
    }
    if invocation.followed, command != "download" { throw usageFailure("\(command) doesn’t take --followed.") }
    if invocation.dryRun, command != "download", command != "archive" { throw usageFailure("\(command) doesn’t take --dry-run.") }
    if invocation.first || invocation.last, command != "list" {
        throw usageFailure("\(command) doesn’t take \(invocation.first ? "--first" : "--last").")
    }
    if invocation.follow, command != "restore" { throw usageFailure("\(command) doesn’t take --follow.") }
    let allowed: [String: Set<String>] = [
        "download": ["-n", "--since", "--to", "--list"], "archive": ["--to"], "feeds": ["--to", "--at"],
        "episodes": ["-n", "--since"], "list": ["-n"], "search": ["--show", "--offset"], "unfollow": ["--remove"],
        "bookmarks": ["--since"], "bookmark": ["--note"], "listening": ["--since"],
    ]
    if command != "list", command != "group" { try invocation.onlyOptions(allowed[command] ?? [], for: command) }
    let known = [
        "follow", "unfollow", "shows", "refresh", "episodes", "search", "lists", "list", "mark", "save",
        "upnext", "chapters", "transcript", "episode", "play", "opml", "sync", "bookmarks", "bookmark", "listening",
        "deleted", "restore", "groups", "group", "download", "archive", "feeds",
    ]
    guard known.contains(command) else {
        throw usageFailure("deepcut doesn’t know “\(command)”; deepcut help lists the commands.")
    }
    // Only a command that changes something by a name takes the best match; elsewhere it
    // would be read and do nothing. `list` and `upnext` say for each of their verbs.
    if invocation.best, !["unfollow", "mark", "save", "upnext", "list", "bookmark"].contains(command) {
        throw usageFailure("\(command) doesn’t take --best.")
    }
    let database = try PodcastDatabase(at: libraryFile(invocation.library))
    try? await database.repairListenStatesAtLaunch()
    // With an archive named in the environment, each feed is kept there as it is fetched.
    let repository = PodcastRepository(database: database, feedFetcher: archiveFromEnvironment().map { root in
        PodcastRepository.networkFeedFetcher { url, body, feed in
            try? EpisodeArchive.keepFeed(body, title: feed.title, feedURL: url.absoluteString, in: root)
        }
    })
    await repository.settleKeptEpisodesAtLaunch()
    // The engine's settings are this library's, not every library's the tool has opened.
    let engineSettings = try await LibraryPlayerDefaults.load(from: database, key: LibraryPlayerDefaults.engineKey)
    EngineHost.defaults = engineSettings
    // A follow or a refresh indexes a show's newest 200 and leaves the rest to a pass the
    // process doesn't stay for: finished here, before anything is found by words. Nothing
    // to do takes one read. A command given only ids finds nothing by words, and doesn't
    // wait for it.
    let naming: [String] = switch command {
    case "episode", "chapters", "transcript", "play", "bookmarks": rest
    case "mark", "save": Array(rest.dropLast())
    case "bookmark": rest.first == "add" ? Array(rest.dropFirst().dropLast()) : []
    case "upnext": Array(rest.dropFirst())
    default: []
    }
    if command == "search" || naming.contains(where: { !$0.hasPrefix("id:") }) {
        try await repository.database.indexAllEpisodesForSearch()
    }

    switch command {
    case "follow":
        guard let address = rest.first, rest.count == 1 else { throw usageFailure("follow needs a feed's address.") }
        let show = try await repository.importShow(from: address)
        if asJSON { try printJSON(try await ShowJSON.all([show], in: repository)[0]); break }
        print("Following \(show.title): \(counted(show.episodeCount, "episode")).")

    case "unfollow":
        let show = try await show(named: rest.joined(separator: " "), in: repository, changing: true, best: invocation.best)
        let before = try await ShowJSON.all([show], in: repository)
        // Nobody is asked here, as in the app: everything marked goes to Recently Deleted,
        // unless --keep keeps it or --remove names only some kinds; what stays keeps its
        // progress unless asked otherwise.
        if invocation.keep, invocation.values["--remove"] != nil { throw usageFailure("Give --keep or --remove, not both.") }
        var removing: UnfollowRemoval = invocation.keep || invocation.values["--remove"] != nil ? [] : .everything
        for kind in (invocation.values["--remove"] ?? "").split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch kind {
            case "lists": removing.insert(.listEpisodes)
            case "saved": removing.insert(.saved)
            case "bookmarks": removing.insert(.bookmarks)
            case "downloads": removing.insert(.downloads)
            case "all": removing.formUnion(.everything)
            default: throw usageFailure("--remove takes lists, saved, bookmarks, downloads or all.")
            }
        }
        try await repository.deleteShow(showID: show.id, removing: removing, keepingHeldProgress: !invocation.clearProgress)
        if asJSON { try printJSON(MatchedJSON(matched: before)); break }
        print("Unfollowed \(show.title) (id:\(show.id)).")

    case "shows":
        guard rest.isEmpty else { throw usageFailure("shows takes nothing after it.") }
        let shows = try await repository.loadShows().sorted(by: { $0.title.localizedStandardCompare($1.title) == .orderedAscending })
        if asJSON { try printJSON(try await ShowJSON.all(shows, in: repository)); break }
        for show in shows {
            print("\(show.title)  (\(show.episodeCount))  \(show.feedURL)")
        }

    case "refresh":
        guard rest.isEmpty else { throw usageFailure("refresh takes nothing after it.") }
        let started = Date()
        let result = try await repository.refreshAllShows()
        let new = try await repository.database.episodeIDs(addedSince: started)
        if asJSON {
            let shows = Dictionary(try await repository.loadShows().map { ($0.feedURL, $0.id) }, uniquingKeysWith: { first, _ in first })
            try printJSON(RefreshJSON(
                updated: result.updatedCount, unchanged: result.unchangedCount,
                failed: result.failedFeeds.map {
                    RefreshJSON.Failed(
                        show: ShowRefJSON(id: shows[$0.url], title: $0.title ?? "", feed: $0.url), reason: $0.reason,
                        code: $0.cause.map { Failure.from($0).code.rawValue } ?? Failure.Code.failed.rawValue
                    )
                },
                new: new
            ))
            break
        }
        print("\(result.updatedCount) updated, \(result.unchangedCount) unchanged, \(result.failedFeeds.count) failed, \(counted(new.count, "new episode")).")
        for failure in result.failedFeeds {
            print("  \(failure.title ?? failure.url): \(failure.reason)")
        }

    case "episodes":
        let since = try invocation.values["--since"].map { try since($0) }
        // Since a time, everything that came in, unless a number is asked for.
        let limit = try invocation.limit(or: since == nil ? 20 : 10_000)
        var showID: Int64?
        if !rest.isEmpty { showID = try await show(named: rest.joined(separator: " "), in: repository).id }
        var episodes: [PodcastEpisode] = []
        if let since {
            for id in try await repository.database.episodeIDs(addedSince: since, showID: showID, limit: limit) {
                if let episode = try await repository.loadEpisode(episodeID: id) { episodes.append(episode) }
            }
        } else {
            var scope = EpisodeQuerySpec.Scope()
            if let showID { scope.showIDs = [showID] }
            episodes = try await repository.loadEpisodes(EpisodeQuerySpec(scope: scope, page: EpisodeQuerySpec.Page(limit: limit)))
        }
        if asJSON { try printJSON(try await EpisodeJSON.all(episodes, in: repository)); break }
        for episode in episodes {
            print(line(episode))
        }

    case "search":
        guard !rest.isEmpty else { throw usageFailure("search needs something to look for.") }
        let words = rest.joined(separator: " ")
        var groups: [(show: PodcastShow, matches: Int, episodes: [PodcastEpisode])] = []
        var offset = 0
        if let showWords = invocation.values["--show"] {
            // Every match in one show, best first, 500 at a time: `matches` is how many there
            // are in all, and `--offset` reads on past a page.
            offset = try invocation.offset()
            let show = try await show(named: showWords, in: repository)
            let total = try await repository.matchedEpisodeCount(text: words, showID: show.id)
            let episodes = try await repository.matchedEpisodes(text: words, showID: show.id, order: .bestMatch, offset: offset)
            if total > 0 { groups = [(show, total, episodes)] }
        } else {
            if invocation.values["--offset"] != nil { throw usageFailure("search takes --offset only with --show.") }
            groups = try await repository.searchLibrary(text: words).map { ($0.show, $0.matchCount, $0.episodes) }
        }
        if asJSON {
            let statuses = try await repository.database.showFeedStatuses()
            var found: [SearchGroupJSON] = []
            for group in groups {
                found.append(SearchGroupJSON(
                    show: ShowJSON(group.show, status: statuses[group.show.id]), matches: group.matches,
                    more: max(0, group.matches - offset - group.episodes.count),
                    episodes: try await EpisodeJSON.all(group.episodes, in: repository)
                ))
            }
            try printJSON(found)
            break
        }
        for group in groups {
            print("\(group.show.title)  (id:\(group.show.id))")
            for episode in group.episodes {
                print("  " + line(episode))
            }
            let more = group.matches - offset - group.episodes.count
            if more > 0 {
                print("  \(more) more" + (invocation.values["--show"] == nil ? "" : "; --offset \(offset + group.episodes.count) lists the next"))
            }
        }

    case "lists":
        guard rest.isEmpty else { throw usageFailure("lists takes nothing after it.") }
        // In the root's order: a group's lists under it.
        let groups = try await repository.listGroups()
        var lists: [ListJSON] = []
        var lines: [String] = []
        for item in rootItems(try await repository.loadEpisodeLists(), groups: groups) {
            switch item {
            case .list(let list):
                let json = try await ListJSON(list, in: repository, groups: groups)
                lists.append(json)
                lines.append("\(json.title)  (\(json.episodes))")
            case .group(let group, let members):
                lines.append("\(group.name)/")
                for list in members {
                    let json = try await ListJSON(list, in: repository, groups: groups)
                    lists.append(json)
                    lines.append("  \(json.title)  (\(json.episodes))")
                }
            }
        }
        if asJSON { try printJSON(lists); break }
        lines.forEach { print($0) }

    case "list":
        try await listCommand(invocation, rest, repository: repository)

    case "groups":
        guard rest.isEmpty else { throw usageFailure("groups takes nothing after it.") }
        try await groupsCommand(invocation, repository: repository)

    case "group":
        try await groupCommand(invocation, rest, repository: repository)

    case "mark", "save":
        let states = command == "mark" ? ["finished", "unplayed"] : ["on", "off"]
        guard rest.count >= 2, let last = rest.last, states.contains(last) else {
            throw usageFailure("\(command) needs episodes, then \(states[0]) or \(states[1]).")
        }
        let episodes = try await episodesToChange(Array(rest.dropLast()), best: invocation.best, in: repository)
        for episode in episodes {
            if command == "mark" {
                try await repository.setPlayed(episodeID: episode.id, isPlayed: last == "finished")
            } else {
                try await repository.setEpisodeSaved(episodeID: episode.id, isSaved: last == "on")
            }
        }
        var now: [PodcastEpisode] = []
        for episode in episodes {
            now.append(try await repository.loadEpisode(episodeID: episode.id) ?? episode)
        }
        if asJSON { try printJSON(MatchedJSON(matched: try await EpisodeJSON.all(now, in: repository))); break }
        let done = command == "mark" ? "Marked \(last)" : (last == "on" ? "Saved" : "Unsaved")
        for episode in now {
            print("\(done): \(episode.title) (id:\(episode.id))")
        }

    case "upnext":
        // The hand-picked part, which is what the reader's other devices have too.
        var words = rest
        let action = words.isEmpty ? "" : words.removeFirst()
        var matched: [PodcastEpisode] = []
        if invocation.best, !["add", "next", "remove"].contains(action) {
            throw usageFailure(action.isEmpty ? "upnext doesn’t take --best." : "upnext \(action) doesn’t take --best.")
        }
        switch action {
        case "":
            break
        case "add", "next":
            guard !words.isEmpty else { throw usageFailure("upnext \(action) needs episodes.") }
            matched = try await episodesToChange(words, best: invocation.best, in: repository)
            _ = try await repository.enqueue(matched, atFront: action == "next")
        case "remove":
            guard !words.isEmpty else { throw usageFailure("upnext remove needs episodes.") }
            matched = try await episodesToChange(words, best: invocation.best, in: repository)
            _ = try await repository.dequeue(episodeIDs: matched.map(\.id))
        case "clear":
            guard words.isEmpty else { throw usageFailure("upnext clear takes nothing after it.") }
            try await repository.clearQueue()
        default:
            throw usageFailure("upnext takes add, next, remove or clear.")
        }
        let handPicked = try await repository.playQueueState().handPicked
        if ["add", "next"].contains(action) {
            // Up Next holds 200 by hand: what didn't go in is a failure, not a quiet success.
            let there = Set(handPicked)
            let dropped = matched.filter { !there.contains($0.id) }.count
            if dropped > 0 {
                throw Failure(.full, "Up Next holds \(handPicked.count): \(dropped) of the \(matched.count) weren’t added.")
            }
        }
        var queued: [PodcastEpisode] = []
        for id in handPicked {
            if let episode = try await repository.loadEpisode(episodeID: id) { queued.append(episode) }
        }
        if asJSON {
            let upNext = try await EpisodeJSON.all(queued, in: repository)
            if action.isEmpty {
                try printJSON(upNext)
            } else {
                var now: [PodcastEpisode] = []
                for episode in matched {
                    now.append(try await repository.loadEpisode(episodeID: episode.id) ?? episode)
                }
                try printJSON(UpNextChangeJSON(matched: try await EpisodeJSON.all(now, in: repository), upNext: upNext))
            }
            break
        }
        if queued.isEmpty { print("Nothing is up next.") }
        for episode in queued {
            print(line(episode))
        }

    case "chapters":
        guard !rest.isEmpty else { throw usageFailure("chapters needs something to look for.") }
        let episode = try await episode(matching: rest, for: command, in: repository)
        // The file the feed names, or failing that what the audio itself carries, as the
        // player reads them.
        var chapters: [EpisodeChapter] = []
        if let url = try await repository.chaptersURL(for: episode) {
            chapters = await ChapterLoading.loadJSONChapters(from: url, assetDuration: episode.duration)
        }
        #if canImport(AVFoundation)
        if chapters.isEmpty, let audio = MediaURL.parse(episode.audioURL) {
            chapters = await ChapterLoading.loadChapters(
                from: AVURLAsset(url: audio), sourceURL: audio, assetDuration: episode.duration
            )
        }
        #endif
        if asJSON {
            try printJSON(chapters.map { ChapterJSON(title: $0.title, start: $0.startTime, end: $0.endTime) })
            break
        }
        if chapters.isEmpty { print("No chapters.") }
        for chapter in chapters {
            print("\(timecode(chapter.startTime))  \(chapter.title)")
        }

    case "transcript":
        guard !rest.isEmpty else { throw usageFailure("transcript needs something to look for.") }
        let episode = try await episode(matching: rest, for: command, in: repository)
        guard let transcript = try await repository.transcript(for: episode) else {
            throw Failure(.noTranscript, "This episode has no transcript.")
        }
        if asJSON {
            try printJSON(TranscriptJSON(
                id: episode.id, timed: transcript.isTimed,
                lines: transcript.cues.map { TranscriptJSON.Line(start: $0.start, end: $0.end, speaker: $0.speaker, text: $0.text) }
            ))
            break
        }
        for cue in transcript.cues {
            let time = transcript.isTimed ? timecode(cue.start) + "  " : ""
            print(time + (cue.speaker.map { $0 + ": " } ?? "") + cue.text)
        }

    case "episode":
        guard !rest.isEmpty else { throw usageFailure("episode needs something to look for.") }
        // Several by id (id:12 id:13) are read together, as an array; one is an object.
        let ids = try exactIDs(rest) ?? []
        var episodes: [PodcastEpisode] = []
        if ids.count > 1 {
            for id in ids {
                guard let episode = try await repository.loadEpisode(episodeID: id) else {
                    throw Failure(.notFound, "No episode has id \(id).")
                }
                episodes.append(episode)
            }
        } else {
            episodes = [try await episode(matching: rest, for: command, in: repository)]
        }
        // A row is read without its notes; they are asked for by themselves.
        let notes = try await repository.loadEpisodeDescriptions(episodeIDs: episodes.map(\.id))
        for index in episodes.indices {
            if let text = notes[episodes[index].id] { episodes[index].episodeDescription = text }
        }
        if asJSON {
            let found = try await EpisodeJSON.all(episodes, in: repository, withNotes: true)
            if ids.count > 1 { try printJSON(found) } else { try printJSON(found[0]) }
            break
        }
        for (index, episode) in episodes.enumerated() {
            if index > 0 { print() }
            print(line(episode))
            print("id:\(episode.id)")
            if let text = EpisodeDescriptionFormatter.plainText(episode.episodeDescription) { print("\n" + text) }
        }

    case "play":
        guard !rest.isEmpty else { throw usageFailure("play needs something to look for.") }
        let episode = try await episode(matching: rest, for: command, in: repository)
        #if canImport(AVFoundation)
        let settings = try await LibraryPlayerDefaults.load(from: repository.database)
        PlayerController.defaults = settings
        do {
            try await PlaySession(episode, repository: repository, asJSON: asJSON, untilEnd: invocation.untilEnd).run()
        } catch {
            try? await settings.save(to: repository.database)
            throw error
        }
        try await settings.save(to: repository.database)
        #else
        // The player is Apple's frameworks: there is none here.
        throw Failure(.failed, "deepcut plays on a Mac only: “\(episode.title)” can’t be played here.")
        #endif

    case "bookmarks":
        try await bookmarksCommand(invocation, rest, repository: repository)

    case "bookmark":
        try await bookmarkCommand(invocation, rest, repository: repository)

    case "deleted":
        guard rest.isEmpty else { throw usageFailure("deleted takes nothing after it.") }
        let shows = try await repository.recentlyDeletedShows()
        let lists = try await repository.recentlyDeletedLists()
        let bookmarks = try await repository.recentlyDeletedBookmarks()
        if asJSON {
            try printJSON(shows.map { AnyDeletedJSON.show(DeletedJSON($0)) }
                + lists.map { AnyDeletedJSON.list(DeletedListJSON($0)) }
                + bookmarks.map { AnyDeletedJSON.bookmark(DeletedBookmarkJSON($0)) })
            break
        }
        if shows.isEmpty, lists.isEmpty, bookmarks.isEmpty { print("Nothing in Recently Deleted.") }
        for entry in shows {
            print("id:\(entry.id)  \(entry.showTitle)  \(DeletedJSON.summary(entry))  \(counted(entry.daysLeft(), "day")) left")
        }
        for entry in lists {
            let added = entry.handAdded > 0 ? "  \(entry.handAdded) added by hand" : ""
            print("list:\(entry.id)  \(entry.title)\(added)  \(counted(entry.daysLeft(), "day")) left")
        }
        for entry in bookmarks {
            let note = entry.note.isEmpty ? "" : "  \(entry.note)"
            print("bookmark:\(entry.id)  \(BookmarkEntry.timecode(entry.time))\(note)  (\(entry.showTitle), \(entry.episodeTitle))  \(counted(entry.daysLeft(), "day")) left")
        }

    case "restore":
        // id:<n> an unfollow's entry, list:<n> a list, bookmark:<n> a bookmark, as `deleted` names them.
        guard rest.count == 1, let word = rest.first, let colon = word.firstIndex(of: ":"),
              let id = Int64(word[word.index(after: colon)...]) else {
            throw usageFailure("restore needs an entry from deleted, as id:3, list:2 or bookmark:5.")
        }
        if invocation.follow, word[..<colon] != "id" {
            throw usageFailure("--follow is for an unfollow’s entry (id:3): only a show is followed.")
        }
        switch word[..<colon] {
        case "id":
            guard let entry = try await repository.recentlyDeletedShows().first(where: { $0.id == id }) else {
                throw Failure(.notFound, "Nothing in Recently Deleted has id:\(id).")
            }
            let restore = try await repository.restoreRecentlyDeleted(id: id)
            // As the app asks: following again, where it isn't followed, brings back where the
            // reader was.
            var followed: PodcastShow?
            if invocation.follow {
                let key = FeedIdentity.key(for: entry.feedURL)
                if try await !repository.loadShows().contains(where: { FeedIdentity.key(for: $0.feedURL) == key }) {
                    do {
                        followed = try await repository.importShow(from: entry.feedURL)
                    } catch {
                        let failure = Failure.from(error)
                        throw Failure(failure.code, "Restored what was removed of \(entry.showTitle), but couldn’t follow it: \(failure.message)")
                    }
                }
            }
            if asJSON {
                try printJSON(RestoredJSON(
                    restored: DeletedJSON(entry), toDownload: restore.episodesToDownload,
                    followed: try await followed.asyncMap { try await ShowJSON.all([$0], in: repository)[0] }
                ))
                break
            }
            let heldNothing = entry.listEpisodes + entry.saved + entry.bookmarks + entry.downloads == 0
            print(heldNothing ? "Restored \(entry.showTitle)." : "Restored what was removed of \(entry.showTitle).")
            if let followed { print("Following \(followed.title) again.") }
            if !restore.episodesToDownload.isEmpty {
                print("\(counted(restore.episodesToDownload.count, "download")) to make again: the tool doesn’t download.")
            }
        case "list":
            guard let entry = try await repository.recentlyDeletedLists().first(where: { $0.id == id }) else {
                throw Failure(.notFound, "No deleted list has list:\(id).")
            }
            try await repository.restoreRecentlyDeletedList(id: id)
            if asJSON { try printJSON(RestoredListJSON(restored: DeletedListJSON(entry))); break }
            print("Restored the list \(entry.title).")
        case "bookmark":
            guard let entry = try await repository.recentlyDeletedBookmarks().first(where: { $0.id == id }) else {
                throw Failure(.notFound, "No deleted bookmark has bookmark:\(id).")
            }
            guard try await repository.restoreRecentlyDeletedBookmark(id: id) != nil else {
                throw Failure(.notFound, "The bookmark’s episode is no longer in the library.")
            }
            if asJSON { try printJSON(RestoredBookmarkJSON(restored: DeletedBookmarkJSON(entry))); break }
            print("Restored the bookmark at \(BookmarkEntry.timecode(entry.time)) in \(entry.episodeTitle).")
        default:
            throw usageFailure("restore needs an entry from deleted, as id:3, list:2 or bookmark:5.")
        }

    case "listening":
        guard rest.isEmpty else { throw usageFailure("listening takes nothing after it.") }
        try await listeningCommand(invocation, repository: repository)

    case "opml":
        guard rest.isEmpty else { throw usageFailure("opml takes nothing after it.") }
        let document = try await repository.exportShowsAsOPML()
        // The document whole, as a string: a script wanting the shows has `shows`.
        if asJSON { try printJSON(OPMLJSON(opml: document)); break }
        print(document)

    case "sync":
        guard let path = rest.first, rest.count == 1 else { throw usageFailure("sync needs a folder or a WebDAV address.") }
        if path.contains("://") {
            // A WebDAV folder. The sign-in comes from the environment, so it isn't left in
            // the shell's history; a passphrase encrypts a copy this starts.
            guard let address = URL(string: path) else { throw usageFailure("That isn’t an address.") }
            guard WebDAVAccount.signIn(in: address).user == nil else {
                throw usageFailure("Give the sign-in in DEEPCUT_WEBDAV_USER and DEEPCUT_WEBDAV_PASSWORD, not in the address.")
            }
            let environment = ProcessInfo.processInfo.environment
            let account = WebDAVAccount(
                folder: address, user: environment["DEEPCUT_WEBDAV_USER"] ?? "",
                password: environment["DEEPCUT_WEBDAV_PASSWORD"] ?? ""
            )
            // The copy last synced with at this address: a folder without it is a failure,
            // never a reason to start another.
            let database = repository.database
            let copyKey = "webdav.copy " + account.folder.absoluteString
            let remembered = try await database.hostSyncValue(forKey: copyKey)
            let connection = try await WebDAVSyncStore.connect(
                to: account, passphrase: environment["DEEPCUT_WEBDAV_PASSPHRASE"],
                startsCopy: remembered == nil || invocation.newCopy
            )
            try await database.setHostSyncValue(connection.storeID, forKey: copyKey)
            try await keepBookkeeping(for: "webdav " + connection.storeID, in: database)
            let transport = StoreSyncTransport(
                repository: repository, store: WebDAVSyncStore(account: account, connection: connection), pollEvery: nil
            )
            guard await transport.syncOnce() else {
                throw roundFailure(await transport.lastFailure, with: address.host() ?? path)
            }
            let shows = try await repository.loadShows()
            try reportSynced(with: address.host() ?? path, shows: shows.count,
                             unreadableFiles: await transport.lastUnreadableFiles, asJSON: asJSON)
            break
        }
        let folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        // A folder that can't be there (under a file, or where nothing may be made) is said so.
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw Failure(.notFound, "Couldn’t sync with \(folder.path): the folder can’t be made there. \(error.localizedDescription)")
        }
        try await keepBookkeeping(for: "folder " + folder.standardizedFileURL.path, in: repository.database)
        let transport = StoreSyncTransport(repository: repository, store: FolderSyncStore(folder: folder), pollEvery: nil)
        guard await transport.syncOnce() else { throw roundFailure(await transport.lastFailure, with: folder.path) }
        let shows = try await repository.loadShows()
        try reportSynced(with: folder.path, shows: shows.count,
                         unreadableFiles: await transport.lastUnreadableFiles, asJSON: asJSON)

    case "feeds":
        guard let at = invocation.values["--at"], let base = ArchiveConfig.servedAddress(at) else {
            throw usageFailure("feeds needs --at and the address the archive’s folder is served at, as in feeds --at http://192.168.1.20:8089/a-long-secret.")
        }
        let root = archiveRoot(invocation.values["--to"], library: libraryFile(invocation.library))
        let shows = rest.isEmpty
            ? try await repository.loadShows()
            : [try await show(named: rest.joined(separator: " "), in: repository)]
        let written = try await repository.writeArchiveFeeds(showIDs: shows.map(\.id), in: root, servedAt: base)
        if asJSON {
            try printJSON(FeedsJSON(archive: root.path, feeds: try await ArchiveFeedJSON.all(written, in: repository), index: written.indexPath))
        } else {
            // Only what follows the served address: it ends in the secret that guards the
            // archive, and what is printed here lands in logs.
            for feed in written.feeds {
                print("\(feed.title): \(counted(feed.episodeCount, "episode"))\(feed.isChanged ? "" : ", unchanged")\n  …/\(feed.servedPath)")
            }
            if written.feeds.isEmpty {
                print("Nothing of \(rest.isEmpty ? "any followed show" : shows[0].title) is kept in \(root.path).")
            } else if let index = written.indexPath {
                print("Every feed in the archive: …/\(index)")
            }
        }

    case "download", "archive":
        let root = archiveRoot(invocation.values["--to"], library: libraryFile(invocation.library))
        let limit = try invocation.values["-n"].map { _ in try invocation.limit(or: 1) }
        let since = try invocation.values["--since"].map { try since($0) }
        var episodes: [PodcastEpisode] = []
        // `archive`: the feeds its file names that couldn't be followed or checked, and the
        // limits it sets.
        var feedFailures: [FeedFailedJSON]?
        var limits = ArchiveConfig()
        // The shows `archive`'s file names, whose feeds are written where it says to.
        var archiveShowIDs: [Int64] = []
        if command == "archive" {
            guard rest.count == 1 else { throw usageFailure("archive needs its file: deepcut archive archive.yaml") }
            guard let text = try? String(contentsOfFile: rest[0], encoding: .utf8) else {
                throw Failure(.notFound, "Couldn’t read \(rest[0]).")
            }
            let config: ArchiveConfig
            do { config = try ArchiveConfig.parse(text) } catch {
                throw Failure(.usage, "\(rest[0]): \(ErrorAlert.message(for: error))")
            }
            var failures: [FeedFailedJSON] = []
            var followed = Dictionary(try await repository.loadShows().map { (FeedIdentity.key(for: $0.feedURL), $0) }, uniquingKeysWith: { first, _ in first })
            var taken: Set<Int64> = []
            for wanted in config.shows {
                let show: PodcastShow
                do {
                    if let have = followed[FeedIdentity.key(for: wanted.feed)] {
                        // One followed already is checked for new episodes; a new one was just read.
                        try await repository.refreshShows(showIDs: [have.id])
                        show = have
                    } else {
                        show = try await repository.importShow(from: wanted.feed)
                        followed[FeedIdentity.key(for: wanted.feed)] = show
                        if !asJSON { print("Following \(show.title).") }
                    }
                } catch {
                    let failure = Failure.from(error)
                    let name = wanted.name ?? wanted.feed
                    failures.append(FeedFailedJSON(feed: wanted.feed, name: wanted.name, code: failure.code.rawValue, message: failure.message))
                    if !asJSON { FileHandle.standardError.write(Data("Couldn’t check \(name): \(failure.message)\n".utf8)) }
                    // What is here of a show whose feed didn't answer is still kept.
                    guard let have = followed[FeedIdentity.key(for: wanted.feed)] else { continue }
                    show = have
                }
                // A feed written twice is one show.
                guard taken.insert(show.id).inserted else { continue }
                archiveShowIDs.append(show.id)
                var amount = 100_000
                if case .newest(let count) = wanted.keep { amount = count }
                var spec = EpisodeQuerySpec(scope: EpisodeQuerySpec.Scope(showIDs: [show.id]), page: EpisodeQuerySpec.Page(limit: amount))
                spec.settings.showHidden = true
                episodes += try await repository.loadEpisodes(spec).filter { episode in
                    wanted.since.map { episode.publishedAt >= $0 } ?? true
                }
            }
            feedFailures = failures
            limits = config
            // Newest first across every show, so with a limit on each check the latest of all
            // of them come before any one show's back catalogue.
            episodes.sort { ($0.publishedAt, $0.id) > ($1.publishedAt, $1.id) }
        } else if let ids = try exactIDs(rest) {
            guard !invocation.followed, invocation.values["--list"] == nil, limit == nil, since == nil else {
                throw usageFailure("download takes episodes by id alone, with --to if wanted.")
            }
            for id in ids {
                guard let episode = try await repository.loadEpisode(episodeID: id), id > 0 else {
                    throw Failure(.notFound, "No episode has id \(id).")
                }
                episodes.append(episode)
            }
        } else if let name = invocation.values["--list"] {
            guard rest.isEmpty, !invocation.followed, since == nil else {
                throw usageFailure("download --list takes a list’s name, with -n and --to if wanted.")
            }
            var spec = try await list(named: name, in: repository).querySpec
            spec.page = EpisodeQuerySpec.Page(limit: limit ?? 100_000)
            episodes = try await repository.loadEpisodes(spec)
        } else {
            let shows: [PodcastShow]
            if invocation.followed {
                guard rest.isEmpty else { throw usageFailure("download --followed takes no show: it is every followed show.") }
                shows = try await repository.loadShows()
            } else {
                guard !rest.isEmpty else {
                    throw usageFailure("download needs a show, --followed, --list <list>, or episodes by id.")
                }
                shows = [try await show(named: rest.joined(separator: " "), in: repository)]
            }
            for show in shows {
                if let since {
                    for id in try await repository.database.episodeIDs(addedSince: since, showID: show.id, limit: limit ?? 100_000) {
                        if let episode = try await repository.loadEpisode(episodeID: id) { episodes.append(episode) }
                    }
                } else {
                    // A hidden episode is still the show's: an archive keeps it.
                    var spec = EpisodeQuerySpec(scope: EpisodeQuerySpec.Scope(showIDs: [show.id]), page: EpisodeQuerySpec.Page(limit: limit ?? 100_000))
                    spec.settings.showHidden = true
                    episodes += try await repository.loadEpisodes(spec)
                }
            }
        }
        if invocation.dryRun {
            let estimate = try await repository.archiveEstimate(episodeIDs: episodes.map(\.id), in: root)
            // By show, largest first: what a reader weighs when choosing what to keep.
            var byShow: [String: (episodes: Int, bytes: Int64)] = [:]
            for episode in episodes {
                guard let size = estimate.sizes[episode.id] else { continue }
                byShow[episode.showTitle ?? "", default: (0, 0)].episodes += 1
                byShow[episode.showTitle ?? "", default: (0, 0)].bytes += size.bytes
            }
            let shows = byShow.sorted { ($0.value.bytes, $1.key) > ($1.value.bytes, $0.key) }
            let free = freeBytes(at: root)
            if asJSON {
                try printJSON(DryRunJSON(
                    feedsFailed: feedFailures, archive: root.path, episodes: estimate.sizes.count, bytes: estimate.bytes,
                    sizedByFeed: estimate.statedCount, sizedByLength: estimate.fromLengthCount, unknown: estimate.unknownCount,
                    skipped: estimate.keptCount, skippedBytes: estimate.keptBytes, free: free,
                    shows: shows.map { DryRunJSON.Show(show: $0.key, episodes: $0.value.episodes, bytes: $0.value.bytes) }
                ))
            } else {
                let width = min(shows.map(\.key.count).max() ?? 0, 48)
                for (title, sum) in shows {
                    let name = title.count > width ? String(title.prefix(width - 1)) + "…" : title.padding(toLength: width, withPad: " ", startingAt: 0)
                    print("  \(name)  \(counted(sum.episodes, "episode"))  \(sizeText(sum.bytes))")
                }
                var how = ["\(estimate.statedCount) sized by their feeds"]
                if estimate.fromLengthCount > 0 { how.append("\(estimate.fromLengthCount) from their length") }
                if estimate.unknownCount > 0 { how.append("\(estimate.unknownCount) of no known size, not counted") }
                print("\(counted(estimate.sizes.count, "episode")) to fetch: about \(sizeText(estimate.bytes)) (\(how.joined(separator: ", "))).")
                if estimate.keptCount > 0 {
                    print("\(estimate.keptCount) already there (\(sizeText(estimate.keptBytes))).")
                }
                if let free {
                    print("\(sizeText(free)) free in \(root.path)\(free < estimate.bytes ? ": not enough" : "").")
                }
                print("Nothing was fetched.")
            }
            try await engineSettings.saveIfChanged(to: database)
            if let feedFailures, !feedFailures.isEmpty {
                throw Failure(.failed, "\(counted(feedFailures.count, "feed")) couldn’t be checked.")
            }
            break
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var kept: [(PodcastEpisode, ArchivedEpisode)] = []
        var failed: [(PodcastEpisode, Failure)] = []
        var skipped = 0
        // Why the fetching stopped with episodes still to go, and how many.
        var stopped: String?
        var waiting = 0
        for (index, episode) in episodes.enumerated() {
            // One here already costs nothing and is counted whatever the limits say.
            if try await repository.archivedEpisode(episodeID: episode.id, in: root) != nil {
                skipped += 1
                continue
            }
            if stopped == nil {
                if let most = limits.maxPerCheck, kept.count + failed.count >= most {
                    stopped = "limit"
                } else if let hours = limits.hours, !hours.contains(Date()) {
                    stopped = "hours"
                } else if let floor = limits.minFree, let free = freeBytes(at: root),
                          free - (try await repository.archiveEstimate(episodeIDs: [episode.id], in: root).bytes) < floor {
                    stopped = "space"
                }
            }
            if stopped != nil {
                waiting = episodes.count - index - (try await alreadyKept(episodes[(index + 1)...], in: root, repository: repository))
                skipped += episodes.count - index - waiting
                break
            }
            do {
                let file = try await repository.archiveEpisode(
                    episodeID: episode.id, in: root, bytesPerSecond: limits.maxSpeed, keepingFree: limits.minFree
                )
                guard file.isNew else {
                    skipped += 1
                    continue
                }
                kept.append((episode, file))
                if !asJSON { print("Kept \(file.path)") }
            } catch EpisodeFileDownloadError.noRoom {
                // The file outgrew what its feed said: it and the rest wait for room, as an
                // episode stopped before its fetch does.
                stopped = "space"
                waiting = episodes.count - index - (try await alreadyKept(episodes[(index + 1)...], in: root, repository: repository))
                skipped += episodes.count - index - waiting
                break
            } catch {
                let failure = Failure.from(error)
                failed.append((episode, failure))
                if !asJSON {
                    FileHandle.standardError.write(Data("Couldn’t keep \(episode.showTitle ?? "") – \(episode.title): \(failure.message)\n".utf8))
                }
            }
        }
        // The archive's own feeds, of what is kept now, where the file says it is served.
        var feedsWritten: ArchiveFeedsWritten?
        if let base = limits.feedsAt {
            feedsWritten = try await repository.writeArchiveFeeds(showIDs: archiveShowIDs, in: root, servedAt: base)
        }
        if asJSON {
            let keptJSON = try await EpisodeJSON.all(kept.map(\.0), in: repository)
            let failedJSON = try await EpisodeJSON.all(failed.map(\.0), in: repository)
            try printJSON(DownloadJSON(
                feedsFailed: feedFailures,
                archive: root.path,
                downloaded: zip(keptJSON, kept).map { DownloadJSON.Kept(episode: $0, file: $1.1.path, bytes: $1.1.byteCount, sha256: $1.1.sha256) },
                failed: zip(failedJSON, failed).map { DownloadJSON.Failed(episode: $0, code: $1.1.code.rawValue, message: $1.1.message) },
                skipped: skipped,
                stopped: stopped, waiting: stopped == nil ? nil : waiting,
                feeds: try await feedsWritten.asyncMap { try await ArchiveFeedJSON.all($0, in: repository) },
                feedsIndex: feedsWritten?.indexPath
            ))
        } else {
            print("\(kept.count) kept, \(skipped) already there, \(failed.count) failed, in \(root.path).")
            switch stopped {
            case "limit": print("\(waiting) more wait for the next check: max_per_check is \(limits.maxPerCheck ?? 0).")
            case "hours": print("\(waiting) more wait: it is outside the hours set for fetching.")
            case "space": print("\(waiting) more wait: fetching the next would leave less than \(sizeText(limits.minFree ?? 0)) free in \(root.path).")
            default: break
            }
            if let feedsWritten {
                let changed = feedsWritten.feeds.filter(\.isChanged).count
                print("\(counted(feedsWritten.feeds.count, "feed")) written, \(changed) changed\(feedsWritten.indexPath.map { ": …/\($0) lists them" } ?? "").")
            }
        }
        try await engineSettings.saveIfChanged(to: database)
        if !failed.isEmpty {
            throw Failure(.failed, "\(failed.count) of the \(episodes.count) couldn’t be downloaded.")
        }
        if let feedFailures, !feedFailures.isEmpty {
            throw Failure(.failed, "\(counted(feedFailures.count, "feed")) couldn’t be checked.")
        }

    default:
        break
    }
    try await engineSettings.saveIfChanged(to: database)
}

/// What a library knows of a sync copy is of one copy: synced with another (another folder,
/// another address, a copy started again in its place), it is forgotten and the library
/// merges afresh, as the app does on turning to another destination.
func keepBookkeeping(for copy: String, in database: PodcastDatabase) async throws {
    let key = "bookkeepingFor"
    let was = try await database.hostSyncValue(forKey: key)
    if let was, was != copy {
        // As Reset Sync: the cursor forgotten, every field sent again.
        try await database.resetSyncBookkeeping()
    }
    if was != copy { try await database.setHostSyncValue(copy, forKey: key) }
}

/// A round that failed, said with its reason and its code.
func roundFailure(_ error: (any Error)?, with place: String) -> Failure {
    guard let error else { return Failure(.unavailable, "Couldn’t sync with \(place).") }
    let reason = Failure.from(error)
    return Failure(reason.code, "Couldn’t sync with \(place): \(reason.message)")
}

// A tool has no one to announce to.
SpokenOutcome.speak = { _ in }

// Feeds are fetched afresh each run: a cache on disk, shared by every library, answered a
// follow with a feed fetched hours before.
URLCache.shared = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 0, diskPath: nil)

let arguments = Array(CommandLine.arguments.dropFirst())
// Read before anything else, so a failure to read the line is said as the line asked.
let wantsJSON = (arguments.firstIndex(of: "--") .map { arguments[..<$0] } ?? arguments[...]).contains("--json")
do {
    let invocation = try Invocation(arguments)
    if invocation.words.isEmpty, !invocation.asJSON {
        // No command: the usage, as a failure to say one.
        FileHandle.standardError.write(Data((usage + "\n").utf8))
        exit(Failure.Code.usage.exitStatus)
    }
    try await run(invocation)
} catch {
    let failure = Failure.from(error)
    if wantsJSON, let line = try? encoded(ErrorJSON(failure), pretty: false) {
        // For a program reading the answers, the failure is one too.
        FileHandle.standardError.write(Data((line + "\n").utf8))
    } else {
        var words = failure.message
        for candidate in failure.candidates {
            words += "\n  id:\(candidate.id)  " + [candidate.show?.title, candidate.title].compactMap { $0 }.joined(separator: "  ")
        }
        FileHandle.standardError.write(Data((words + "\n").utf8))
    }
    exit(failure.code.exitStatus)
}
