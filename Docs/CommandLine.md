# The `deepcut` tool

`deepcut` is a small tool on the package alone, and the shortest example of using it.

```bash
swift run deepcut follow https://example.com/feed.xml
swift run deepcut shows
swift run deepcut episodes -n 10
swift run deepcut episodes --since 2d
swift run deepcut search "words to find"
swift run deepcut lists
swift run deepcut list "In Progress"
swift run deepcut list new "Guest Spots" --order added
swift run deepcut list new "Noted" --bookmarks
swift run deepcut list new "Season Two" --show "A Show" --season 2 --order episode
swift run deepcut list move "Guest Spots" id:31 --first
swift run deepcut group new Comedy
swift run deepcut list group "Guest Spots" --to Comedy
swift run deepcut bookmarks --since 7d
swift run deepcut bookmark add id:412 53:31 --note "The good part"
swift run deepcut listening --since 7d
swift run deepcut mark "An Episode's Whole Title" finished
swift run deepcut play "words to find"
swift run deepcut sync ~/SomeSharedFolder
DEEPCUT_WEBDAV_USER=me DEEPCUT_WEBDAV_PASSWORD=… swift run deepcut sync https://example.com/dav/DeepCut
swift run deepcut help
```

Its library is a file, by default in `~/Library/Application Support/deepcut`; set
`DEEPCUT_LIBRARY`, or pass `--library <file>`, for another. Two libraries pointed at the
same folder with `sync` end up alike. A WebDAV copy the tool starts is encrypted if
`DEEPCUT_WEBDAV_PASSPHRASE` is set. Once a library has synced with a copy at an address,
a folder there without that copy is a failure, not a new start: `sync --new-copy` starts
one. The sign-in goes in the environment, never in the address. A library synced with
another folder or copy than last time merges afresh.

## What the tool is for

It is an example of the package at work, a way to look into a library and check a sync
server from a Mac, and something to build on: with `--json` every command prints what it
found as JSON, and takes `id:<number>` wherever it takes a name or words, so a script or
an editor's mode can keep the interface and leave feeds, storage, search and sync to it.
It is not a podcast player to live in.

Say you want podcasts in Emacs. The mode asks for what to show:

```elisp
(json-parse-string
 (shell-command-to-string "deepcut --json list \"In Progress\" -n 50")
 :object-type 'alist)
```

Each episode comes back with its `id`, `title`, `show` (an object with the show's `id` and
`title`), `guid`, `published`, `added`, `duration`, `finished`, `position`, `saved`,
`downloaded`, `hasTranscript`, `bookmarks` (how many it has), `audio`, and its `link` (its web
page) and `artwork` where there are any; where its feed says, its `season`, `seasonName`,
`episodeNumber` and `episodeType` (`full`, `trailer` or `bonus`). The mode draws them in a buffer, and acts on the one under the cursor by its
id:

```bash
deepcut --json episode id:412          # the same, with its notes, as given and as plain text
deepcut --json episode id:412 id:413   # several by id: an array of the same
deepcut mark id:412 finished
deepcut mark id:412 id:413 id:414 finished
deepcut save id:412 on
deepcut upnext add id:412              # what was put up next by hand; it syncs
deepcut --json chapters id:412         # titles and where each starts
deepcut --json transcript id:412       # the publisher's lines, with times and speakers
deepcut --json bookmarks id:412             # its bookmarks, in time order
deepcut --json bookmark add id:412 53:31 --note "The good part"
deepcut --json bookmark edit a1b2c3d4e5f6 --note "Better words"
deepcut --json bookmark remove a1b2c3d4e5f6
deepcut --json listening --since 7d    # seconds by day and by show, every device's
deepcut --json search "words to find"  # shows, each with three matching episodes
deepcut --json search "words" --show id:7   # every match in one show, 500 at a time
deepcut --json search "words" --show id:7 --offset 500   # the next 500
deepcut list add "Guest Spots" id:412 id:530
deepcut sync https://example.com/dav/DeepCut
```

The same calls serve a shell script. What is still to be played, oldest first:

```bash
deepcut --json list "All Episodes" -n 500 | jq -r 'map(select(.finished | not)) | reverse | .[].title'
```

What the last refresh brought in, whenever it was published:

```bash
deepcut --json refresh | jq '.new'               # the new episodes' ids
deepcut --json episodes --since 1d | jq -r '.[] | "\(.show.title): \(.title)"'
```

`--since` takes a date (`2026-11-19`, midnight here, or a full ISO 8601 time) or a time ago
(`30m`, `12h`, `2d`, `1w`), and lists every episode that came into this library since then,
newest published first; `-n` limits it. An episode's `added` is when this library first saw
it; the episodes a library already held when the date began to be kept have their publish
date there. It is this library file's own, not synced.

## The contract

For something built on the tool's JSON:

- **Ids.** An id is this library file's own number for a show, an episode or a list.
  It stays the same across an unfollow and a follow: a show and its episodes come back
  with the ids they had, whether or not anything of them was kept meanwhile. A bookmark's id is
  a word of twelve letters and digits (`a1b2c3d4e5f6`), the same in every library the bookmark
  syncs to.
- **Reading and changing.** A command that only reads (`episodes`, `search`, `list`,
  `episode`, `chapters`, `transcript`, `play`) takes any words and finds the best match.
  `transcript` gives the publisher's transcript, or one made on a device where there is none;
  with neither it is `no_transcript`.
  `unfollow` removes what was marked of the show, as the app does: its episodes that lists
  hold by hand, saved and bookmarks (on every device), and this library's downloads. What
  went is kept in Recently Deleted for 30 days: `deleted` lists it, each entry with its
  `id`, `show {title, feed}`, `deleted`, `expires` and how many `listEpisodes`, `saved`,
  `bookmarks` and `downloads` went; `restore id:<n>` puts one back and prints
  `{"restored": entry, "toDownload": [episode ids]}` (the tool doesn't bring those downloads back; `download` keeps an archive, which is apart).
  Deleted lists and bookmarks are kept there too and listed after the unfollows; every entry has a
  `kind` (`show`, `list`, `bookmark`). A list is `{kind, id, list {title}, handAdded, deleted,
  expires}`, a bookmark `{kind, id, bookmark {time, note}, episode {title, show}, deleted, expires}`.
  `restore id:<n> --follow` also follows the show again where it isn't followed, as the app
  asks to, adding `"followed": show`; a follow that fails after the restore is said with the
  follow's code, and what was restored stays. `--follow` is only for an unfollow's entry.
  `restore list:<n>` and `restore bookmark:<n>` put one back, printing `{"restored": entry}`; a
  bookmark whose episode is gone is `not_found`.
  Entries are this library's alone, not synced. `--keep` keeps everything marked;
  `--remove lists,saved,bookmarks,downloads` (or `all`) removes only the kinds named; the two
  together are refused. What stays keeps its place and finish; with `--clear-progress` they read as never
  set (`position` 0, not `finished`) while the show isn't followed, and come back when it is
  followed again. When it was last played (`lastPlayed`) stays either way.
  A command that changes something (`unfollow`, `mark`, `save`, `upnext add`, `next`
  and `remove`, `list new`, `add`, `remove`, `move`, `group`, `ungroup` and `delete`, `group`) takes ids, or a show's, list's or
  episode's whole name or title (letter case aside); other words are refused with what they
  would match, unless `--best` asks for the best match; any other command refuses `--best`,
  as it would do nothing there. `mark`, `save` and the `upnext`
  changes take several ids; `list add` and `list remove` take episodes by id only.
  `subscribe` and `unsubscribe` still work as aliases of `follow` and `unfollow`.
- **What a change says.** With `--json` a changing command prints what it acted on, as it
  now stands: `{"matched": [...]}`, with `"upNext"` (the queue after) for `upnext`, and
  `"list"` (as `lists` gives it) for `list add`, `remove` and `move`. `list new`, `list group`
  and `list ungroup` print `{"list": {...}}`; `group new`, `rename` and `remove` print
  `{"matched": [group]}`. Reading `upnext` prints the queue as an array.
- **Lists.** `list new` makes a list limited to no shows, which holds what is added to it,
  as the app's New List… from Add to List does; it refuses a name a list has already, and
  `new`, `add`, `remove`, `move`, `group`, `ungroup` and `delete`, which are `list`'s own words. A list the app named
  so is read after `--`: `deepcut list -- add`. After `--` no word is a verb.
  `list new <name> --order newest|oldest|added` sets its order: newest first (as with no
  `--order`), oldest first, or as added, first added first, which makes a hand-filled list
  a queue (`list add` is "play last"), and `episode` is the publisher's order (season, then
  number). Any other order is refused (`usage`).
  `list new <name> --show <show>` makes a list of one show's episodes, and with
  `--season <n>` of that season of it; `--season` without `--show` is refused.
  `list move <list> id:<n>… --before id:<m> | --after id:<m> | --first | --last` moves
  episodes added by hand within the list's own order (the one `--order added` shows; moving
  changes nothing in another order) and prints the list with `matched`, its hand-added
  episodes in their new order. An episode not added by hand is `not_found`; exactly one
  place is taken.
  `list new <name> --bookmarks` makes a list of the library's episodes that have bookmarks, and
  `--transcript` of those whose feed names a transcript (both: those with both), the app's
  Has Bookmarks and Has Transcript; such a list is drawn from every followed show, not limited
  to what is added.
  `list add` shows an episode even where the list's settings would leave it out, as the
  app's Add to List does. An episode of a show that isn't followed that the reader kept
  (in a list, saved, with a bookmark, downloaded, up next, or played in the last 90
  days) is an episode like any other, with an id, and `list add`, `mark` and `save` act
  on it as on any. Once nothing keeps it, it is let go of the next time the library is
  opened, and its id names nothing after. A list that holds every episode can't be added to.
- **Groups.** A group heads lists on the app's root. `groups` prints each `{id, name, order,
  lists}` in the root's order; a group's `id` is a word (a UUID), and a group is named by it or
  by its whole name. `group new <name>` makes one, last on the root, refusing a name a group
  has (`exists`); `group rename <group> --to <name>`; `group remove <group>` takes it away, and
  its lists stand in none. `list group <list> --to <group>` puts a list in one, `list ungroup
  <list>` takes it out. Groups sync as the app's do.
- **Shape.** Keys are sorted, dates are ISO 8601 in UTC, and a key with nothing to say is
  left out, never `null` (an episode's `link`, `artwork`, `added`, `duration`,
  `lastPlayed`, the season fields, and `published` where its feed gave no date; a show's
  `author`, `artwork`, `lastPublished`, `lastRefreshed`, `failingSince`). A show named anywhere is an object with at least its `id` and `title`; a
  show that isn't followed has its `feed` in place of an id. `episode` alone gives
  `notes`, the feed's own (HTML, mostly), and `notesText`, the same as plain text, and the
  Podcasting 2.0 tags the feed puts on it: `people` (each `{name, role, group, imageURL,
  linkURL}`, its show's where the episode names none, hosts first) and `funding` (`{url,
  label}`). A show in `shows` has `funding`, `updateFrequency` (the feed's own words) and
  `podcastGuid`. Each is left
  out where the feed doesn't say. A search
  group has the show, how many of its episodes `matches`, how many of those aren't listed
  (`more`), and three `episodes`. `--show` lists one show's matches 500 at a time:
  `matches` is still how many there are in all, `more` how many come after the ones listed,
  and `--offset <n>` passes over the first n, so a script reads on with `--offset 500`,
  `--offset 1000` and so on while `more` is over 0. `refresh` says how
  many feeds were `updated`, `unchanged` and `failed`, and the ids of the `new` episodes;
  each failed feed has its `show`, its `reason` in words and a `code` as a failed command's
  (`unavailable`, `temporary`, `not_found`, `invalid_feed`, `library`, `failed`, or rarely
  `usage` for a stored address that no longer parses). `follow` prints the show, as
  `shows` does for each; `lists` an array of lists in the root's order, a group's lists after one another: each
  `{id, title, episodes, place, handMade, sort}`, with `group {id, name}` where it is in one,
  `place` its number in the root's one order with the groups' `order`, `sort` the engine's name
  for its order (`newestFirst`, `asAdded`, `episodeOrder`, …), and, where set, `filter` (its
  status), `shows` (ids it is limited to), `season`, `seasonsOnly`, `bookmarksOnly`,
  `transcriptOnly`, `downloadedOnly`, `savedOnly` and `find` (the words it finds). The list's
  own text output stands a group's name, with a slash, over its lists; `sync` `{"with", "shows"}`,
  the folder or host it brought in step and how many shows the library now has.
  `opml --json` is `{"opml": "<the document>"}`: the document as it is, for a script that
  wants to save it; the shows themselves are `shows`. Reading commands print one JSON
  document; `play` prints one per line.
- **Bookmarks.** `bookmarks` lists every bookmark, the most recently kept first, and `bookmarks <episode>` one
  episode's, in time order; `--since` keeps those kept since then. A bookmark is `{id, episode,
  time, note, kept}`, a moment, never a range: `episode` is its `id`, `title` and
  `show`, `time` is seconds into it, `note` is empty for none, `kept` is when it
  was last written. `bookmark add <episode> <time>` takes the episode as other changing commands
  do and a time as `1:02:03`, `12:30` or seconds, with `--note <text>`;
  a second bookmark in the same whole second is the first one, given the note where it had none.
  `bookmark edit <bookmark> --note <text>` sets a bookmark's note; `bookmark remove <bookmark>…` takes bookmarks away.
  Each prints `{"matched": [...]}`, the bookmarks as they now stand (as they were, for a removal).
  An episode holding 200 bookmarks takes no more (`full`). Bookmarks sync as the app's do.
- **Listening.** `listening` prints `{"days": [{"day", "seconds"}], "shows": [{"show",
  "seconds"}], "seconds"}`: the seconds listened, by the clock, on each day oldest first, by
  each show most first, and the days together, summed over every device that syncs with
  this library since its history was last cleared. A day is `yyyy-MM-dd`, the calendar day
  in the time zone the recording device had when the session started; a session that runs
  past midnight counts whole on the day it started. `--since 7d` keeps the days from the one
  that time falls on (in this Mac's time zone); the shows are always since the last clear, as
  the totals keep a show's listening without its days. A show that has no row in this
  library is left out of `shows`. A session counts when it ends and reaches other devices
  when they sync.
- **An archive.** `download` keeps episodes' audio as files in a folder, made to be read
  without this tool: `download <show> [-n 5] [--since 2d]` a show's (all of it, its newest
  few, or what came in since a time; hidden episodes too), `download --followed` every
  followed show's, `download --list <list>` a list's in its order, `download id:<n>…` the
  ones named. The folder is `--to <folder>`, else `DEEPCUT_ARCHIVE`, else `Archive` beside
  the library file. In it:

  ```
  <Show>/show.json                            title, feed, author, description, artwork, website
  <Show>/cover.<ext>
  <Show>/feed/<yyyyMMdd-HHmmss>.xml           the feed as fetched, each time it changed
  <Show>/<yyyy-MM-dd> <Title>.<ext>           the audio
  <Show>/<yyyy-MM-dd> <Title>.json            what the feed said of it, and what was fetched
  <Show>/<yyyy-MM-dd> <Title>.chapters.json   the feed's chapters file, as published
  <Show>/<yyyy-MM-dd> <Title>.transcript.<ext> the publisher's transcript, as published
  ```

  Names are the titles with what a filesystem refuses taken out; the day is the episode's
  date in UTC, `undated` where the feed gave none. A show is never named as a file the
  archive keeps at its top: one titled `feeds.opml` is `feeds.opml (Show)`. The audio's
  extension is chosen from what was fetched (its first bytes, then the address's extension
  where it is audio's, then the type the server gave, else `mp3`), always one of `mp3`,
  `m4a`, `m4b`, `aac`, `mp4`, `m4v`, `mov`, `ogg`, `oga`, `opus`, `wav` or `flac`, never the
  publisher's name for it as it stands; a cover is `jpg`, `jpeg`, `png`, `webp`, `gif` or
  `heic` (else `jpg`), a transcript `vtt`, `srt`, `json`, `html`, `htm` or `txt` (else
  `txt`). An episode's `.json` has `guid`, `title`,
  `show`, `feed`, `published`, `duration`, `notes` (the feed's HTML), `link`, `artwork`,
  `season`, `seasonName`, `episodeNumber`, `episodeType`, `people`, `enclosure` (the address
  fetched), `file`, `chapters`, `transcript`, `bytes`, `sha256` and `fetchedAt`. An episode
  is fetched once: its audio may differ each time it is served, so the first copy is the
  record, and one already in the folder is passed over. Nothing in the folder is ever
  deleted by the tool. The feed files are written by `follow` and `refresh` while
  `DEEPCUT_ARCHIVE` is set. An archived file is apart from a download: `downloaded` stays
  as it was. With `--json`, `download` prints `{"archive": folder, "downloaded": [{"episode",
  "file", "bytes", "sha256"}], "failed": [{"episode", "code", "message"}], "skipped": n}`,
  `file` from the archive's folder and `skipped` those already there. If any failed, what
  was fetched stays, the same is printed, and the exit status is 1 with an error on
  standard error. A fetch that comes slower than 4 KB a second over a minute (or, under
  `max_speed:`, half the cap, where that is lower) is given up as too slow (`temporary`),
  as is one silent for a minute: a server that sends a byte every few seconds would
  otherwise hold the rest for good. `--dry-run` fetches nothing and makes no folder: it says how much room
  the episodes would take, show by show, largest first. An episode's size is the one its
  feed gives (the enclosure's `length`, kept by `follow` and `refresh`); where the feed gives
  none, or one under 100 KB, it is worked out from the episode's length at 128 kbps; with
  neither it counts for nothing and is said. With `--json`: `{"archive", "dryRun": true,
  "episodes": n, "bytes": n, "sizedByFeed": n, "sizedByLength": n, "unknown": n, "skipped": n,
  "skippedBytes": n, "free": n, "shows": [{"show", "episodes", "bytes"}]}`, `skipped` those in
  the archive already and `free` the room left there (left out where it can't be told).
  `archive <file> [--dry-run] [--to <folder>]` keeps what a file says: under `shows:`, a
  show a `- `, each with `feed:` (or its address alone) and, if wanted, `name:` (for the
  person), `keep:` (`all`, or a number of its newest) and `since:` (a day, `2024-01-31`:
  published from then on); at the file's top, `keep:` and `since:` for the shows that don't
  say, and `interval:`, which the tool passes over (a host that runs it again and again
  reads it). It follows each show not followed, checks the others for new episodes, and
  downloads as `download` does; a show not in the file is left as it is, followed or not.
  Also at the top, each optional: `max_speed:` (a size a second, `500KB`, `5MB`),
  `max_per_check:` (a number of episodes), `hours:` (`01:00-07:00`, by the local clock; one
  that ends before it starts runs through midnight) and `min_free:` (a size, `100GB`).
  `min_free:` is checked before each episode against its feed's size, and again as it
  arrives, against what the server says is coming and what has come: one that outgrows its
  feed's word is stopped before the disk crosses the floor, its partial file removed, and
  it and the rest wait as `space`. A size or a time too big to be meant (past an exabyte,
  an interval past a year) is refused with its line.
  `archive` fetches newest first across all its shows; where a limit stops it with episodes
  still to go it says so, exits 0, and its JSON has `"stopped"` (`limit`, `hours` or
  `space`) and `"waiting"`, how many. The speed is kept within each file: the
  connection is read no faster.
  With `feeds_at:` and the address the archive's folder is served at (http or https), it
  then writes feeds as `feeds` does, for its file's shows, and its JSON has `"feeds"` and
  `"feedsIndex"`; not on a dry run. The served address ends in the secret that guards the
  archive, so it is never printed: the feeds' `"address"` and `"feedsIndex"` are the paths
  after it (`Show%20Name/feed.xml`, `feeds.opml`), and the plain output writes them after
  `…/`.
  The file is that small part of YAML, with `#` comments and quoted values; anything else
  is `usage` with its line. Its JSON is `download`'s (or the dry run's) with `feedsFailed`:
  `[{"feed", "name", "code", "message"}]`, the feeds that couldn't be followed or checked;
  what is already here of such a show is still kept, and the exit status is 1.
- **An archive's feeds.** `feeds --at <address> [<show>] [--to <folder>]` writes `feed.xml`
  into the archive folder of every followed show, or the one named, that has audio kept:
  the show titled "<Show> (Archive)" with no `podcast:guid`, and each kept episode, newest
  first, with its own GUID, its notes, numbering and people, and its audio, chapters,
  transcript and cover at `<address>/<path>`, each part of the path percent-encoded. An
  episode the publisher has taken down stays; one whose file has gone from the folder is
  left out. `feeds.opml` at the folder's top lists every `feed.xml` under it. A file is
  written only when its text changes. Its JSON is `{"archive", "feeds": [{"show", "title",
  "address", "episodes", "changed"}], "index"}`, where `address` and `index` are the paths
  under `<address>`, percent-encoded as in the feeds, never `<address>` itself, which ends
  in a secret (plain output writes them after `…/`). Nothing serves the files: a web server
  does; `Docker/Caddyfile.example` serves only the feeds, the list, covers, audio, chapters
  and transcripts, not `show.json`, the episodes' records or the feeds as fetched, which
  name the publisher's feed.
- **The sync store is internal.** What `sync` writes to a folder or a WebDAV server (its
  records, their fields and their names) is the engine's own format, not a contract: it
  changes when the engine needs it to, and a reader built on it may break with any release.
  Read the library through the tool's commands instead. [`WireFormat.md`](WireFormat.md)
  describes it as it stands, for reading, not as a promise.
- **Failures.** What went wrong is `{"error": {"code": "…", "message": "…"}}` on standard
  error, with `"candidates"` (each an `id`, `title` and for an episode its `show`) where
  words matched more than one thing or nothing exactly. The exit status says what kind:

  | Exit | Codes |
  |---|---|
  | 64 | `usage` (the command was written wrong), `ambiguous` (several things answer to it), `inexact` (nothing has that whole name; `--best` would take the best match), `passphrase` |
  | 66 | `not_found`, `no_transcript`, `copy_deleted` |
  | 69 | `unavailable` (a server or the network), `sign_in_refused`, `server_unsuitable` (a WebDAV server that writes over a file when told not to) |
  | 75 | `temporary` (a timeout, a lost connection, a busy library file: try again) |
  | 1 | `exists`, `invalid_feed`, `library`, `failed`, `full` (Up Next, or an episode's bookmarks, hold all they take) |

  `deepcut` with no command prints the usage on standard error and exits 64;
  `deepcut --json help` prints it as `{"usage": "…"}` and exits 0.
  A failed `sync` says why after the place (`Couldn’t sync with host: …`), with that
  reason's code; a copy kept by a later build is `unavailable`; a folder that can't be made
  where it is named (under a file, or where nothing may be written) is `not_found`.
  `upnext add` and `upnext next` put in what fits: Up Next holds 200 by hand, so asked for
  more, the rest isn't added and the command fails with `full`, saying how many weren't
  (`next` always puts its episodes first, and what that pushes past 200 drops out of view,
  as in the app; only the episodes it was given count). A page that isn't a feed
  (at `follow`, or a feed that has become one at `refresh`) is `invalid_feed`.
- **Options** (`--json`, `--best`, `--library`, `-n`, `--since`, `--show`, `--offset`,
  `--order`, `--remove`, `--keep`, `--note`, `--season`, `--to`, `--before`, `--after`,
  `--list`, `--new-copy`, `--until-end`, `--clear-progress`, `--bookmarks`, `--transcript`,
  `--first`, `--last`, `--follow`, `--followed`) are taken wherever they stand; words after `--` are taken as they
  are. An option a command doesn't take, one the tool doesn't have, one given twice, and
  words after a command that takes none (`shows`, `lists`, `listening`, `refresh`, `opml`)
  are refused.

## Playing

`play` is on the Mac only: on Linux it fails with code `failed`, as the player is Apple's.

`play` is the package's own player, so the place is kept, a finished episode is marked and
the listening is recorded, as in the app. It plays the one episode and ends with it: it never
goes on to the library's Up Next (which syncs) or to the next episode of a list. It is steered by lines on its standard input,
and with `--json` says where it is as a line of JSON each second:

```bash
deepcut --json play id:412
```

```text
pause · resume (or play) · toggle · seek <seconds> · skip <seconds, either way> · speed <rate> · status · stop (or quit)
```

```json
{"duration":1800,"id":412,"position":31,"speed":1,"state":"playing"}
```

Every line it is sent is answered, before the status that follows it: `{"cmd":"speed
1.5","ok":true}`, or `{"cmd":"speed 5","error":{"code":"usage","message":"speed is 0.5 to
3."}}` for a line it can't act on. Without `--json` the answer is a line, `speed 1.5: ok`.
`state` is loading, playing, paused, ended, stopped or failed. A mode starts it as a
process, writes to it, and reads its lines. It stops, keeping its place, at the end of its
input, on `stop`, and on SIGINT, SIGTERM or SIGHUP; a signal stops it as `stop` does, and
it exits 0. With `--until-end` the end of its input doesn't stop it: it plays on to the
episode's end (out of a pause asked for before the input ended, as nothing could resume
it after), and `stop` or a signal still ends it early. That is the way to start it where
its input is empty or closed at once, from cron, `nohup` or `&` with `< /dev/null`:

```bash
nohup deepcut play --until-end "words to find" < /dev/null > /dev/null 2>&1 &
kill -TERM $!     # stops it, its place kept, exit 0
```

Its last line, and only its last, is
`ended` (at the episode's end, which is then finished, even where a `stop` came while
the end was being made sure of), `stopped` (at the place kept) or `failed`; no other line
has one of those (an answer while the player stands between a seek and its audio moving
again is followed by the next second's status). The speed set is kept for the next
`play`, in the library file: each library has its own. A host using the package's player
keeps its settings in its own defaults unless it gives `PlayerController.defaults` another
store, as the tool does.
