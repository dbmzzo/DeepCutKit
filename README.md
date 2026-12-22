# DeepCutKit

A local-first podcast engine in Swift, for Apple platforms and, without its player, Linux: a SQLite library of shows and
episodes, feeds with chapters and transcripts, full-text search, saved lists, a player, and
a sync that needs no server of its own. It is the engine behind DeepCut, a podcast player
for iPhone; the app's interface is not part of this package and is not open source.

- **Local-first.** Everything is in one SQLite file you name. Nothing leaves the device
  unless you fetch a feed or turn sync on.
- **Lists are queries.** Every list of episodes is one value, `EpisodeQuerySpec`, with
  hand-added and hand-removed episodes on top when it is saved.
- **Search that ranks.** FTS5 over titles, notes, fetched transcripts and bookmarks' notes,
  grouped by show.
- **Sync without a server.** One merge rule over stamped fields, through a folder, a
  WebDAV server (encrypted or plain) or a store you write; described in
  [`Docs/SyncModel.md`](Docs/SyncModel.md).
- **An archive you can read without it.** `deepcut download` keeps episodes as plain files:
  the audio under its date and title, the feed's notes and details as JSON, chapters, the
  publisher's transcript, the cover, and the feed itself each time it changes.
- **A tool to script.** `deepcut`, a command-line tool on the package alone, with a JSON
  interface for scripts and editors ([`Docs/CommandLine.md`](Docs/CommandLine.md)).

| | |
|---|---|
| Status | 0.1.0. Before 1.0 the API changes between minor versions; see [`CHANGELOG.md`](CHANGELOG.md). |
| Platforms | iOS 27 and macOS 27 or later. Linux (Swift 6.4, SQLite 3.45 or later) for the library, feeds, search, lists and the archive: see [On Linux](#on-linux). |
| Language | Swift 6, strict concurrency. On Apple platforms it depends on nothing but Apple's frameworks and the system's SQLite; on Linux, also on [swift-crypto](https://github.com/apple/swift-crypto). |
| Licence | [Mozilla Public License 2.0](LICENSE). |

## Adding it

```swift
.package(url: "https://github.com/dbmzzo/DeepCutKit", from: "0.1.0")
```

and `"DeepCutKit"` in your target's dependencies.

## Quickstart

Open a library at a file, follow a show, read and search its episodes, mark one finished,
play another.

```swift
import DeepCutKit
import Foundation

@MainActor
func tryTheEngine(libraryFile: URL) async throws {
    // A library is one SQLite file, made if it isn't there. Always name it.
    let database = try PodcastDatabase(at: libraryFile)
    let repository = PodcastRepository(database: database)

    let show = try await repository.importShow(from: "https://example.com/feed.xml")

    // Every list of episodes is one value: here, this show's twenty newest.
    var spec = EpisodeQuerySpec(page: .init(limit: 20))
    spec.scope.showIDs = [show.id]
    let episodes = try await repository.loadEpisodes(spec)

    // Where an episode stands is its `state`: its place, and whether it is finished.
    for episode in episodes {
        print(episode.title, episode.state.isPlayed ? "finished" : "\(Int(episode.state.positionSeconds)) s in")
    }

    // The library searched, a show at a time, each with its best matches.
    for group in try await repository.searchLibrary(text: "interview") {
        print(group.show.title, group.matchCount)
    }

    // Marked finished, as the reader would; the change is stamped for sync.
    if let oldest = episodes.last {
        try await repository.setPlayed(episodeID: oldest.id, isPlayed: true)
    }

    let player = PlayerController(repository: repository)
    if let newest = episodes.first {
        player.play(newest)
    }
}
```

`isPlayed` means finished: an episode in progress has a position and isn't played.

## Wiring it into an app

`PodcastDatabase` and `PodcastRepository` are actors: call them with `await` from anywhere.
The repository is what to call (follow, refresh, search, lists, downloads, backups);
the database underneath is reached through it, and nothing hands out the SQLite handle.
`PlayerController` is `@MainActor` and observable.

What a host wires, once, at launch:

- **The app's name.** `EngineHost` reads the host's bundle identifier and name, for the log,
  the background download session, Now Playing and a directory's User-Agent, and for the
  messages that say the app's name. A tool with no bundle gets its program's name.
- **Settings.** The engine's own settings (when feeds were last refreshed, the stream cache's
  and automatic downloads' cellular choices, recent finds, the search directory and Apple store
  choice, the preferences that sync and travel in a backup, whether sync is on) are kept in
  `EngineHost.defaults`, which is `UserDefaults.standard` unless you set another store before
  using the engine. The player keeps its speeds and last session in `PlayerController.defaults`,
  also `.standard` unless set, before the first player is made. The tool gives each library
  its own of both. Each is one static for the process: a host with several libraries in one
  process sets them before using each, or runs the libraries in separate processes.
- **What the engine says.** `PlayerNotice.show` receives the player's and Up Next's notices,
  with an Undo where there is one; `SpokenOutcome.speak` is how an outcome is announced
  (VoiceOver by default; set it to do nothing in a tool).
- **The player's lifetime.** `await player.restoreLastSession()` puts back the episode that
  was playing; `player.persistPlaybackProgressOnBackground()` when the app leaves the screen.
  `PlayQueue.shared.attach(repository:player:)` for Up Next, and
  `EpisodeDownloadManager.shared.attach(repository:)` for downloads, which finishes any that
  completed while the app wasn't running.
- **Sync**, if wanted: give `LibrarySync.shared` a way to make a transport, then turn it on.
  It stays off, and makes nothing, until you do.

```swift
LibrarySync.shared.makeTransport = { repository, report in
    StoreSyncTransport(repository: repository, store: FolderSyncStore(folder: folder), report: report)
}
LibrarySync.shared.attach(repository: repository)
await LibrarySync.shared.setOn(true)   // sends changes shortly after they are made, checks each minute
```

A WebDAV copy is `WebDAVSyncStore(account:connection:)` after
`WebDAVSyncStore.connect(to:passphrase:startsCopy:)`. For one round, as the tool does, call
`syncOnce()` on a `StoreSyncTransport` yourself. To sync somewhere of your own, write a
`SyncStore` (`changes(since:)`, handing over each changed record's whole body; `merge(_:)`,
joining each body sent into the store's copy and answering with the copies;
`deleteEverything()`; optionally `group(of:)` to keep records together). A store keeps the
join of what it is sent and never deletes a record: a removal is a field.
`FolderSyncStore.swift` is the whole of one.

What stays the host's: the interface; strings (the package's own are in its string catalog,
looked up in its bundle); the iCloud or other transport; where the audio session and remote
commands matter beyond what `PlayerController` sets up; and a policy for when to refresh
(`refreshAllShows()`) and to fetch automatic downloads.

## What is in it

- **The library.** A SQLite store behind an actor (`PodcastDatabase`), and a repository
  over it (`PodcastRepository`) that follows, refreshes, imports and exports. Every list
  of episodes is one value, `EpisodeQuerySpec`: shows, status, dates, length, words, order
  and page.
- **Feeds.** RSS and Atom, with chapters (Podcasting 2.0 JSON and ID3) and publishers'
  transcripts (VTT, SRT, JSON). Feed input is treated as untrusted: fetches are capped,
  redirects are checked, and SQL is always bound.
- **Search.** Full-text search over titles, notes and fetched transcripts, ranked, with
  results grouped by show.
- **Lists.** Saved queries with hand-added and hand-removed episodes on top, including
  episodes of shows that aren't followed.
- **Sync.** Every synced fact (finished, position, save, follow, a list's settings
  and members, Up Next, preferences, listening) is a stamped field in the library's
  `sync_fields` table, and there is one merge: for each field the greater stamp wins (a
  hybrid logical clock, then the device's id). The library's own tables are projections of
  the fields, written only through the database's operations; in debug builds a trigger
  aborts any other write to a projected column. The engine does not know where records go:
  it talks to a `SyncTransport`. `StoreSyncTransport` syncs through any `SyncStore`, which
  keeps for each record the join of every body it is sent and never deletes one (a removal
  is a field). `FolderSyncStore` is one, a folder of JSON files, and `WebDAVSyncStore`
  another, a folder on a WebDAV server, encrypted with a passphrase or plain. The app's
  iCloud transport is not here. A build older than a store's format says it needs an update
  and writes nothing. Nothing syncs until the host turns it on. [`Docs/SyncModel.md`](Docs/SyncModel.md)
  describes the model: the stamps and the clock, each record's fields, what every operation
  writes, and the read rules.
- **The player.** `PlayerController` over `AVPlayer`: positions, Up Next, play-through,
  downloads, a stream cache, the sleep timer, Now Playing, and recovery from failed and
  stalled streams. On iOS it manages the audio session; on the Mac it plays without one.
- **Backups.** A library archive and OPML, in and out.

## Build and test

```bash
swift build
swift test --parallel
```

The tests run on the Mac, no simulator, and the whole suite takes about a minute in parallel (about two and a half without): most
are against in-memory or temporary databases, a few play generated audio, run the built
`deepcut` tool, or serve feeds and a fake WebDAV server from `127.0.0.1`. Four are skipped
unless asked for: three against a real WebDAV server (`DEEPCUT_WEBDAV_TEST_URL`,
`_USER` and `_PASSWORD`; `DEEPCUT_WEBDAV_TEST_EPISODES` sizes the large one), and the
shrinker for a failing random sync run (`DEEPCUT_SYNC_SHRINK_SEED`). The random runs take
their seeds, steps and extra actions from `DEEPCUT_SYNC_FUZZ_*` and `DEEPCUT_FAULT_*`
variables, documented at the top of `SyncRandomConvergenceTests.swift` and
`WebDAVSyncFaultTests.swift`; with none set a few short seeds run. Nothing in the suite
contacts a real host.

## A self-hosted archive

[`Docker/`](Docker) builds the tool into an image that keeps an archive by itself: it
follows the feeds you list, checks them every few hours, and keeps each episode once, as
plain files a folder a show (the layout is in [`Docs/CommandLine.md`](Docs/CommandLine.md),
under "An archive").

```sh
cd Docker
mkdir -p data archive
cp archive.example.yaml data/archive.yaml      # then write your shows in
DEEPCUT_UID=$(id -u) DEEPCUT_GID=$(id -g) docker compose up -d --build
```

`data/archive.yaml` says what is kept, and is read again at every check:

```yaml
interval: 6h          # how often feeds are checked
keep: all             # for every show that doesn't say: all, or its newest so many
shows:
  - feed: https://example.com/a-show/feed.xml
    name: A Show      # only for you
  - feed: https://example.com/a-daily-show/feed.xml
    keep: 50          # its newest 50
  - feed: https://example.com/an-old-show/feed.xml
    since: 2024-01-01 # published from this day on
```

Four more settings at the file's top limit what it does, each optional: `max_speed: 5MB`
(the most to download in a second), `max_per_check: 50` (the most episodes fetched at one
check; the newest of every show come first, and the rest wait), `hours: 01:00-07:00` (fetch
only in these hours, by the container's `TZ`; feeds are checked at any hour) and
`min_free: 100GB` (fetch nothing that would leave less room on the disk).

A show taken out of the file is no longer kept; what is on disk stays, as nothing in the
archive is ever deleted. The file is a small part of YAML (keys with plain or quoted values,
one list of shows, `#` comments); anything else is refused with its line.

### Following your archive

The archive can be served back as podcast feeds, a show each, so any podcast app can follow
it and play an episode its publisher has since taken down. Serve the archive's folder with
a web server (`Docker/compose.yaml` has one, commented out, and `Docker/Caddyfile.example`
its settings) and say where in the file:

```yaml
feeds_at: http://192.168.1.20:8089/a-long-secret
```

Each check then writes `feed.xml` into every show's folder, listing what is kept of it with
its audio, chapters, transcript and cover at that address, and `feeds.opml` at the top,
which lists the feeds for an app to import at once. A feed is written again only when it
changes. `deepcut feeds --at <address>` does the same by hand.

An archive's feed is a show of its own, titled "A Show (Archive)", beside the publisher's:
follow both, and the publisher's still brings new episodes first. The secret at the
address's end is all that guards the files, as with a private feed, so publish the server's
port only where your own devices reach it. DeepCut the app refuses a cover, chapters or a
transcript from a public-looking name that leads into a private network, so on a home
network or a VPN write the machine's address as numbers.

To see what the file's shows would take before starting:

```sh
docker compose run --rm -e DEEPCUT_DRY_RUN=1 deepcut
```

It lists each show with its episodes and their size, largest first, then the sum and the
room left. The sizes are the feeds' own, so it is an estimate.

| | |
|---|---|
| `/data` | The library file (`deepcut.sqlite`) and `archive.yaml`. |
| `/archive` | The episodes. |
| `DEEPCUT_INTERVAL` | Time between checks where the file gives none: `30m`, `6h` (the default), `1d`; `once` checks once and ends. |
| `DEEPCUT_CONFIG` | The file, if not `/data/archive.yaml`. |

The library is an ordinary one, so the rest of the tool works on it:
`docker compose run --rm deepcut search "some words"`, `… episodes --json`, `… list new`.
An episode's audio is fetched once and its SHA-256 written beside it: publishers splice
advertisements in as a file is served, so two fetches of one episode differ.

## On Linux

`swift build --product deepcut` builds the tool, given `libsqlite3-dev` and `pkg-config`
(Ubuntu 24.04's SQLite, 3.45, is new enough; the search index needs 3.45). What is Apple's
alone is left out of the build with `#if canImport`, and the rest is the same code:

- **Not there:** the player (`play` says so and fails), downloads through the background
  session and the copy saved while streaming, transcripts made on the device, chapters read
  from an audio file's own tags by AVFoundation (a feed's chapters file and ID3 chapters are
  read), and a library backup's zip file (OPML is unaffected).
- **Different:** there is no string catalog, so the engine's words are its source's English
  and a count is not given its singular ("1 episodes"). The log is silent unless
  `DEEPCUT_LOG` is set, and then goes to standard error.
- **Not checked:** sync. Folder and WebDAV sync compile, but WebDAV's sign-in and redirect
  handling have not been run there. The package's tests are run on the Mac only;
  [`Docker/check-linux.sh`](Docker/check-linux.sh) is the Linux check: it builds the image
  and follows, searches, lists and archives a small feed in it.

## The command-line tool

`deepcut` is the package's own example: `swift run deepcut help`. Its commands, its JSON
and its exit codes are in [`Docs/CommandLine.md`](Docs/CommandLine.md).

## Words the code uses

The code uses a few words of its own for what a reader sees:

- the queue is Up Next (`PlayQueue`);
- `isPlayed` is finished;
- "preview", "audition", "held" and "outside" all mean an episode of a show that
  isn't followed. Once anything is kept of one (`keepEpisode`), it is a row like any other;
  `isPreview` is true only until then;
- a "list" is a saved query (`EpisodeList`; "lens" in an older schema);
- the library's messages are `NotificationCenter` messages named `DeepCut…`, after the
  package.

Names already on a server or in a library file keep a "4" (`V4Show`, `r4-xx`, `sync_v4_*`,
`records4/`) that is no version of anything: they are fixed storage names.

## What to expect

- The package was cut out of an app. Its public surface is what that app and the tool use,
  with the SQLite handle, the SQL helpers and sync's internals kept internal.
- It is 0.x: the API may change between minor versions, and `CHANGELOG.md` says how.
- A library file is opened as it is and its schema brought up to date. It adopts no older
  library of another layout.
- The engine's settings, Up Next and the sync switch are one per process
  (`EngineHost.defaults`, `PlayQueue.shared`, `LibrarySync.shared`).
- The sync store's format ([`Docs/WireFormat.md`](Docs/WireFormat.md)) is internal: read a
  library through the package, not through its store.

## Documents

- [`Docs/SyncModel.md`](Docs/SyncModel.md): the sync model, its records, fields, writes and
  read rules.
- [`Docs/WireFormat.md`](Docs/WireFormat.md): what a store holds, as it stands; internal.
- [`Docs/CommandLine.md`](Docs/CommandLine.md): the `deepcut` tool and its JSON contract.
- [`CONTRIBUTING.md`](CONTRIBUTING.md), [`SECURITY.md`](SECURITY.md),
  [`CHANGELOG.md`](CHANGELOG.md).

## Licence

[Mozilla Public License 2.0](LICENSE). You may use the package in any app, open or
closed. If you change these files and distribute the result, your changes to these files
are to be made available under the same licence. Your own code is yours.
