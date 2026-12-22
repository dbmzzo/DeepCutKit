# Changelog

Each release of DeepCutKit, newest first. The version follows [Semantic
Versioning](https://semver.org): before 1.0, a minor version (0.2.0) may change the API, and
a patch (0.1.1) doesn't.

What counts as the API is what is `public` in the `DeepCutKit` library, the library file's
schema as the engine brings it up to date, and the `deepcut` tool's `--json` output and exit
codes ([`Docs/CommandLine.md`](Docs/CommandLine.md)). The sync store's format
([`Docs/WireFormat.md`](Docs/WireFormat.md)) is internal and changes when it needs to.

## 0.1.0

The first tagged release.

- **The library.** One SQLite file behind an actor (`PodcastDatabase`), and a repository
  over it (`PodcastRepository`) that follows, refreshes, searches, imports and exports.
  Every list of episodes is one `EpisodeQuerySpec`. Saved lists, with hand-added and
  hand-removed episodes, a manual order and seasons.
- **Feeds.** RSS and Atom, Podcasting 2.0 and iTunes tags: chapters (JSON and ID3),
  publishers' transcripts (VTT, SRT, JSON), seasons and episode numbers. Fetches are
  capped and ask for uncompressed replies. Linked files whose host resolves into the local
  network are refused.
- **Search.** FTS5 over titles, notes, fetched transcripts and bookmarks' notes, ranked and grouped
  by show, and Apple's and Podcast Index's directories.
- **Bookmarks.** A moment in an episode, with an optional note, synced. An episode can also
  be saved.
- **Sync.** Stamped fields with one merge, through `StoreSyncTransport` and a
  `FolderSyncStore` or `WebDAVSyncStore` (encrypted with a passphrase, or plain).
  [`Docs/SyncModel.md`](Docs/SyncModel.md) describes it.
- **The player.** `PlayerController` over `AVPlayer`, with Up Next, play-through, downloads,
  a stream cache, the sleep timer, Now Playing and recovery from stalled streams.
- **Transcripts made on the device**, with the system's speech recognizer, where it is
  available.
- **The tool.** `deepcut`, with a JSON interface and stable ids.
- **An archive.** `PodcastRepository.archiveEpisode(episodeID:in:)` fetches an episode's
  audio into a folder of readable files, with what the feed said of it, its chapters and its
  publisher's transcript beside it, once (`EpisodeArchive`, `ArchivedEpisode`,
  `EpisodeFileDownloadError`). `PodcastRepository.networkFeedFetcher(keeping:)` hands a host
  each feed as fetched. The tool has `download`, and keeps feeds as fetched while
  `DEEPCUT_ARCHIVE` is set. The library gains the table `archive_files`.
- **An archive's file.** `deepcut archive <file>` keeps the shows a small YAML file names,
  each with how much of it (`ArchiveConfig`, `ArchiveConfigError`); the image reads
  `/data/archive.yaml`. The file can cap the download speed, the episodes fetched at one
  check, the hours they are fetched in and the room left on the disk
  (`archiveEpisode(episodeID:in:bytesPerSecond:)`).
- **An archive's feeds.** `PodcastRepository.writeArchiveFeeds(showIDs:in:servedAt:)`,
  `deepcut feeds` and `feeds_at:` in an archive's file write a podcast feed into each show's
  folder, of what is kept of it, for a web server to serve: the archive can be followed.
- **A dry run.** `deepcut download … --dry-run` and `PodcastRepository.archiveEstimate(episodeIDs:in:)`
  (`ArchiveEstimate`) say how much room episodes would take before any is fetched, from the
  size each feed gives, kept in the new column `episodes.enclosure_bytes`
  (`ParsedEpisode.audioByteCount`).
- **Linux.** The library, feeds, search, lists, sync's stores and the archive build on Linux
  (Swift 6.4), and so does the tool, without `play`; the player, on-device transcripts and
  the backup's zip are Apple platforms' only. `Docker/` has an image that keeps an archive
  of the feeds listed in a file, and `Docker/check-linux.sh`, the check that it still builds
  and works. On Linux the package depends on swift-crypto; elsewhere on nothing new.
- **The tool.** `groups`, `group new|rename|remove`, `list group|ungroup`; `list move` for a
  hand-made list's own order; `list new --show <show> [--season <n>]` and `--order episode`;
  `restore id:<n> --follow`. `lists` gives each list's group, place and settings, in the
  root's order. `transcript` says "This episode has no transcript." (it reads one made on a
  device too).
- `PodcastDatabase` / `PodcastRepository.handAddedEpisodeIDs(listID:)`: a list's hand-added
  episodes in their manual order.
- **Breaking, since the untagged snapshot of 18 November 2026.** `PodcastDatabase()` with no
  file is unavailable: name the library's file with `PodcastDatabase(at:)`. A host that kept
  streamed audio in the process's cache folder passes it as
  `PodcastDatabase(at:streamCacheDirectory:)`. The sync design of that snapshot
  (`SyncModels.swift`) is gone, replaced by the fields above, and "subscribe" is "follow".
