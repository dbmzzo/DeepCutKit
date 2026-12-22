# Sync: the model

This describes how sync works in this package. The model also exists as an executable
specification with an exhaustive checker, which is not part of this package (see "Checked"
at the end). Where this note and the code differ, the code is right.

## The one idea

Every synced fact is a **field**: a value and the stamp it was written with. A record is a
named bag of fields. A replica's synced state is a map `record|field → (value, stamp)`.
There is **one merge**, for every kind of thing: per field, the greater stamp wins. Nothing
else is merged; no merge reads two fields together.

Everything else (unfollow clearing a show's episodes, a list's order, the loop rule, Up
Next hiding finished episodes, play counts and listening totals adding up) is a **read
rule**: a pure function of the merged state, the same on every device, never written back.
So receiving is a pure join with no side effects except moving the clock, and convergence
follows from the join laws. The hard part moves to two places: what an operation writes and
with what stamp ("Writes", below), and the read rules.

Why: a record that is a *view* of several tables with one stamp answers "what's newer" per
record while the facts inside change apart. Here there is nothing coarser than a field to be
newer.

## Stamps and the clock

- A stamp is `(hlc, device)`. `hlc` is an **integer**: milliseconds since 1970 × 1000 plus a
  counter 0…999. `device` is a small per-library-install id, the tie-break, so stamps are
  totally ordered and every replica picks the same winner.
- The integer travels inside the record's encrypted JSON body, so no store can cut the
  counter off (CloudKit's `Date` field may; it carries no stamp). Past is one counter tick.
- A stamp read from a store is bounded: a device id outside 0 through 2^31 − 1 makes the
  body unreadable, and a field stamped more than a year and a day past the reader's own time
  is malformed: never applied by a library, and left out of a store's join. Every field a device holds is then within a year of
  now, so a write here always passes it, travels and settles.
- A value of the wrong shape for its field (an episode's `played`, `pos`, `saved` or `hidden`, a
  show's `sub` or `cut`, a list's `live`, `mem.`, `show.`, `ushow.` or `src.`, Up Next's
  `in.`) is no word on the fact: a library never takes it, so it can't remove or bring back
  anything, and its own field isn't sent back over it.
- The ceiling stays 2^32 s; as an hlc that is 4.29 × 10^15, under 2^53, so even a JSON reader
  that parses numbers as doubles reads every stamp exactly. `sane`: below 0 is 0, past the
  ceiling is the ceiling; stamps are compared as `sane` on every device.
- The clock is a hybrid logical clock: `last` persisted with the library. A write's stamp is
  `max(now·1000, last+1, floor+1)`; the clock moves to at least the tick, and to the stamp
  only as far as `now + a day`. A fetched stamp moves the clock no further than `now + a day`.
  The bound affects the clock only, never what a merge compares, so it can't split replicas.
- `floor` is the greatest stamp among the fields the write overrides (below). This "put past"
  is what makes a device's own action beat everything it saw, whatever the clocks: one set
  years ahead, or one behind by more than a day.
- Known corner (documented, tested, not fixed): a field stamped at the ceiling (a device whose
  clock is past 2106) can't be passed; a later write takes the ceiling too and the device id
  decides.
- A device id must be new whenever a library starts without its old state (a reinstall that
  lost the library): a per-device counter written again from zero would read as going back.
  Reset Sync keeps the library and so keeps the id. So does a library that has moved to
  another device (restored from another's backup, or transferred): the host keeps a mark of
  its install outside the library file and hands it to the engine at launch; a mark that
  differs from the one the library last saw gives the library a new id, and leaves every
  field as it is (the old id's counts keep their names and still sum with the new id's).

## Records and fields

Natural keys throughout: a feed is `FeedIdentity.key`, an episode is feed key + GUID, a list
its `sync_id`. A field naming something not on this device is simply stored (its rows are
keyed by natural key, no foreign key to a local episode row) and joined when that thing
appears. There is no "can't place it" state and nothing to keep in a payload.

| Record | Fields | Merge | Notes |
|---|---|---|---|
| `show:<feed>` | `sub` bool; `cut` stamp; `speed` number or null | LWW each | Unfollow writes `sub=false` and `cut=` its own stamp. `speed` is the show's own playback speed (null once taken away); the cut doesn't reach it, so a show followed again has it. |
| `ep:<feed>.<guid>` | `played` bool; `pos` int; `hidden` bool | LWW, **read under the show's cut while it isn't followed** | One record whether or not the show is followed. |
| | `saved` bool; `bookmark.<id>` a bookmark, `{"t": seconds, "n": note, "e": end}` (no `n` without a note, no `e` without an end after `t`) or null once removed | LWW, **not cut** | What the reader marked outlives the follow: a saved episode, or one with a bookmark, stays when its show is unfollowed. A bookmark's id is made at random where it is made, so two devices each adding one keep both; an edit writes the field whole. |
| | `pc.<device>` int | LWW, single writer | Play count: each device writes only its own; the read sums them. Not cut. |
| | `snap` | LWW | What an episode of a show that isn't followed is drawn and played from (title, audio, date, length, art, show name) on a device that has no row of it. Written once, before the first thing kept of the episode: a list's add, an Up Next add, a saved mark, a bookmark, any fact of an episode whose show isn't followed where it is written, and by an unfollow for each episode it leaves kept. Never cut, never removed (below). |
| `list:<id>` | `live` bool; `name`, `sort`, every filter and display setting, one field each | LWW each | Delete writes `live=false`; every edit of the list also writes `live=true`. |
| | `mem.<ep>` disposition (`in`/`shown`/`out`); `ord.<ep>` order key | LWW each | The hand-picked membership: a set whose elements carry their own stamps. |
| | `show.<feed>` bool; `ushow.<feed>` bool | LWW each | The shows a list is limited to, and the unfollowed shows it takes (picked under Unfollowed Shows): each its own field, last edit wins. Whether the list is limited to shows at all is a setting field (`has_show_scope`), and whether it takes every unfollowed show another (`includes_unsubscribed`). |
| | `src.<list>` bool | LWW each | Sources as a set of edges; the loop rule is a read. |
| | `list_group` a group's id, `""` for none | LWW | The group the list stands in on the root, a setting field written as any is. |
| `upnext` | `in.<ep>` bool; `ord.<ep>` order key | LWW each | One record; never deleted. |
| `prefs` | one field per synced pref and setting | LWW each | |
| | `group.<id>.name` string, `false` once removed; `group.<id>.order` the group's place | LWW each | A group of lists on the root, a heading that folds in place. Made writes both under one stamp; a rename writes the name only while it is a string, so a rename here never brings back a group removed (one from another device, later, can). Ungroup writes the name `false` and nothing to the lists. |
| `history` | `cut` stamp | LWW | Clear Listening History. |
| `totals:<device>:<day>` | `t` = (epoch, seconds) | LWW, single writer | That device's listening that day, counted from the clear it had seen. The day is `yyyy-MM-dd` in the device's own calendar and time zone as they were when the session started (`Calendar.autoupdatingCurrent`); a session past midnight counts whole on its first day. |
| `showtotals:<device>` | `s.<feed>` = (epoch, seconds) | LWW, single writer | That device's listening to each show, counted as the day's is. |

## Writes

One operation = one stamp for all its writes, put past the greatest stamp among the fields it
writes **and the fields it overrides**:

| Operation | Writes | Also put past |
|---|---|---|
| Mark finished/unplayed, position, save, hide | the episode field | the show's `cut` (so an edit after an unfollow and refollow isn't masked) |
| Keep a bookmark | `bookmark.<id>` with its time and note, the id new (made at random where it is made); a second save in the same whole second, with no note or the same one, is the bookmark already there (given the note where it had none) | the show's `cut` |
| Edit a bookmark's note | `bookmark.<id>` whole, only while it reads as kept: an edit never brings back a bookmark removed meanwhile (a note committed as its row is deleted) | the show's `cut` |
| Remove a bookmark | `bookmark.<id>` = null | the show's `cut` |
| Bring a bookmark back (an Undo; a backup's bookmark not removed since the backup was made) | `bookmark.<id>` whole, whatever it reads; never refused for the episode's count | the show's `cut` |
| Unfollow | `sub=false`, `cut=stamp` | every field of the show's episodes this device has (so everything it saw is cleared, even a far-ahead stamp) |
| Unfollow, keeping held progress | the unfollow, then, under a second stamp, the place and finish of each of the show's episodes a live list holds, or that is saved or has a bookmark, as they read before (their saved marks need no writing: the cut leaves them) | the second write is put past the cut it follows |
| Unfollow: what it writes to lists | then, a stamp a list, for a live list limited to shows with this one chosen, that takes neither every unfollowed show nor this one already: `ushow.<feed>=true` and `live=true`, so what is kept of the show stays in the list. The chosen show's own field is left as it is: the show leaving is no edit of the choice, and comes back with it | the fields it writes |
| Follow | `sub=true` | `cut` |
| Follow: what it writes to lists | then, a stamp a list, for a live list that took what was kept of the show (every unfollowed show, or this one picked): `ushow.<feed>=false` where it was picked (a pick is spent; every unfollowed show stays every one); if the list is limited to shows and the reader chose the whole show, the limit and every show it holds here with this one, stamped whole, as an edit of the chosen shows is; if it is limited to shows (or drawn from other lists, or frozen) and the reader chose only the kept episodes (the default where nobody is asked), each kept episode not in it already and not taken out of it by hand, added at its end as an add is (`in`, a new `ord`); and `live=true` with any of these. What is kept is the device's own: an episode a list holds, a saved audition, a download | the fields it writes |
| Follow another device's follow or unfollow (the library's tables catching up with fields already merged) | nothing: no list field is written for it (no pick made or spent, no show chosen, no episode added), nor a held episode's `snap` (the device that unfollowed wrote its own, drawn from its feed rows, which another device's are not) | — |
| Refresh a feed | nothing about the follow: a refresh never turns `sub` back on, as another device's unfollow may be merged and not yet followed; only an explicit follow does | — |
| Play (start) | `pos`, own `pc`, `upnext.in=false` if it was in, own day and show totals | `cut`, `history.cut` |
| Listen (a session ends; the app counts listening here, not at the start) | own day and show totals | `history.cut` |
| Create / rename / any list edit | the field(s) and `live=true` | — |
| Edit a list's chosen shows | the limit (`has_show_scope`) and every show the list holds, changed or not, under one stamp, so the later edit stands whole over a limit or a choice made earlier elsewhere | — |
| Delete list | `live=false` | — |
| Add member / Up Next entry | `in`, a new `ord` | (Up Next: a finished episode is also marked unplayed in the same write) |
| Remove member / Up Next entry | `in=out` | — |
| Move | `ord` only (doesn't reassert membership: a concurrent remove stands) | — |
| Add / remove a source | `src.<list>` and `live=true` | — (the app refuses an edge that would loop locally) |
| Clear Listening History | `history.cut=stamp` | every total this device has |

## Read rules

- **Unfollow hides, it doesn't clear.** While a show isn't followed (its `sub` is false), an episode's place, finish or
  hidden mark stamped no later than the show's `cut` reads as never set. Following again
  (`sub` true) brings them back as they were: the fields still hold them, and the cut is no
  longer read. A write after the cut (here, or on a device that hadn't seen it) shows either
  way. Unfollowing with its progress kept writes the place and finish of the episodes that
  stay again past the cut, so they show while the show is unfollowed; without, nothing is
  written and they show again when it is followed. A saved mark and a bookmark aren't cut: what the reader marked stays, and the episode with it
  (below). Play counts and listening totals aren't cut (history outlives a follow). List members, Up Next entries
  and snapshots are other records and aren't touched: a list keeps its hand-added episodes
  of an unfollowed show with no extra step.
- **Kept episodes.** There is one kind of episode in the library: a row, under a show's row
  that says whether the show is followed. Unfollowing turns that off and lets go only of
  the episodes nothing holds; what a list holds by hand, what is saved, has a bookmark, is
  downloaded by hand or is up next stays as the same row. A device with no row of such an
  episode (its show was never there, or its row had gone) makes one from the episode's
  `snap` when a field names it: a list's member that is in, an Up Next entry, a saved mark, a
  bookmark, or a place or finish heard in the last 90 days. `snap` is metadata; it is never
  removed on the wire, so it has no tombstone to lose. A row is this device's: a device may
  let go of one nothing holds (an episode only started, after 90 days), and the fields are
  as they were. A member taken out of a list (`out`) has no row saying so while its show is
  unfollowed; the field keeps it for the show's return.
- **What an unfollow removes.** The reader chooses, and the choice is the act's input, not
  a read rule: after the cut, each saved mark of the show the reader removes is written off
  under one stamp put past the cut, with each of its bookmarks removed (`removeMarkedPlan`), and each list lets go of its hand-added members of the show in its own write
  (`none`, not `out`). Ordinary writes, the later stamp winning as anywhere: a device that
  follows the unfollow writes none of them, and a saved mark made elsewhere that the
  unfollowing device had not seen stays. With nothing chosen, everything marked stays.
- **Restoring what was removed** (Recently Deleted, a device's own record of a delete or an
  unfollow, never synced). A restore writes ordinary changes again (a saved mark, a bookmark,
  a list member, a list's `live`), and only where the field still holds what the delete
  wrote: a field whose stamp beats the delete's last stamp was written since, here or
  elsewhere, and is left. It never writes a place or a finish: an unfollow only hid them, and
  following again shows them. A restore is in no operation of the model; it is ordinary
  writes, held by the random and two-device tests.
- **Removal.** Always a stamped field: `live=false`, `in=out`, `cut`, `src=false`. Present iff
  the latest stamp says so. Tombstones are never garbage-collected in this design. A safe rule
  would need every device's acknowledgement, which a store of strangers' copies can't give;
  the cost is one small field per removed element.
- **Order.** Visible elements sorted by order key, ties by the element's own key. Keys are
  fractions; a new key is placed at the least length where its neighbours (cut to that
  length) are four apart: their midpoint there, or, at an end, two steps from the one
  neighbour at twice that length (so runs of adds at an end grow keys logarithmically), with the writing device's digit appended, so two devices inserting at the same place make different keys and the
  interleaving is deterministic. A move is a new key, for the moved element alone: to an end, or straight after another element (a drag between two neighbours, the key between that neighbour's and the next's); the elements round it keep theirs, so a move of a neighbour made elsewhere at the same time stands. **A new key is placed among every
  element that is in, including ones a read rule hides** (a finished Up Next entry; a list
  member its settings filter out): a hidden element keeps its key and comes back with it when
  it is marked unplayed anywhere, so a key placed among the visible elements alone could
  take its key (found by the checker). Known property: two devices inserting
  runs at the same place can interleave them; acceptable at Up Next's and a list's sizes.
- **Up Next** shows `in` elements, in order, minus finished episodes (a read rule; nothing is
  passed over or written). "Starting an episode takes it out on the other devices" is the
  play's `in=false` write. The cap of 200 hand-picked entries is a read and send cap, not a state. The part that
  follows from the list play began in stays this device's (not synced).
- **The loop rule.** Take every `src` edge that is on between live lists, newest stamp first
  (ties: from-id, then to-id), and keep each unless it closes a loop with those already kept.
  Every edge left out is the oldest of a loop. A read, never written back: nothing races, and
  when the newer edge goes the older one comes back. List Settings shows a left-out source as
  chosen but not in effect.
- **Totals.** A device's total for a day carries the epoch (the history cut it had seen when
  it wrote). The day's listening is the sum of totals whose epoch is the current cut. Seconds
  a device listened between another device's clear and its learning of it are dropped with
  the rest (a clear that loses a few seconds of concurrent listening, never one that keeps
  pre-clear listening).
- **Play count** is the sum of `pc.<device>` over devices.
- **Groups.** A list stands in its `list_group` while that group's name is a string; a group
  removed (here or elsewhere), or not yet come, leaves its lists in none. Nothing is written to
  them, so a list moved into the group on another device at the same time is in none too, and
  stands where it was.
- **Lists that are deleted** come back only through a later edit of the list, with all their
  fields (members included): a newer change beats an older removal. A starting
  list made again by Restore Default Lists under its fixed id is such an edit.
- **Starting lists** are seeded at stamp 0 on every device (the same values), so anything
  later wins and a tie between two seeds changes nothing. A deleted starting list is
  `live=false` stamped after 0.

## Wire shape

One record per synced thing, one encrypted JSON body:

```json
{"v": 4, "f": {"played": [true, 1763700000123004, 7], "pos": [1820, 1763699999000000, 3]}}
```

`[value, hlc, device]` per field. A delta is a body with some fields; merging a delta is the
same join. A store keeps the join of what it is sent (CloudKit: the newer-wins conflict
handler merges bodies field by field; WebDAV: the read-modify-write already in place merges
bodies instead of replacing them).

Record names, each field's JSON value, the folder and WebDAV layouts and the encryption are
in [`WireFormat.md`](WireFormat.md), which is internal: what a store holds as it stands, not a
contract.

## Left out of the model, and how each is tested instead

- **Store protocol and transports** (CloudKit zones, change tokens, tombstone-less deletions;
  WebDAV buckets, ETags, encryption, retries; folders). The model's network is
  record snapshots that can arrive late, twice or not at all, which is what a store must
  provide at worst. Stores are tested apart from the model, with fake servers, injected faults and a real
  server. The new
  requirement on a store, "merge bodies, don't replace them", is one test per store.
- **Deferral and apply order.** Gone by construction in the model (nothing can't be placed);
  in the library it becomes a schema property, tested by applying records in every order.
- **Change detection** (which fields are unsent). Not modelled: the model sends whole records. Tested by random multi-device runs
  checking that a write made is eventually sent.
- **Filters and queries** of lists (what a list's settings select). They are fields; the
  model treats list settings as opaque values (`name`), except the four that say which shows a
  list takes (`has_show_scope`, `show.`, `ushow.`, `includes_unsubscribed`), which an
  unfollow and a follow read and write. Whether a list is drawn from other lists or
  frozen is read by a follow and handed to the model, as is what is kept of the show (some
  of it, a download, is the device's alone and no field).
- **An episode's GUID changing** (a feed adopting another GUID for one episode): its fields
  are carried onto the new GUID's record, each with its own stamp, joined field by field with
  what that record already holds, so two devices that carry it, in either order, end alike.
  Not modelled; held by unit tests.
- **Held snapshots, hidden, prefs** are modelled as plain LWW fields and get no suite of
  their own beyond `prefs` in the clock suite: they have no read rule.

## Checked

The executable model is a standalone program with no dependency on this package. What it
holds, with every operation and every delivery order explored exhaustively to a bounded size:

- **The model**: stamps, the clock, fields, the one merge and order keys; every read rule;
  what each operation writes, its floor, and what it must show on its own device.
- **The explorer** is breadth first with worlds deduplicated by hash. A world is every
  replica's state, clock and skew, at most one stale record snapshot in flight, and the
  checker's own account of what was done. From each world: every operation on every replica,
  every record delivered between every pair, a snapshot put in flight and delivered later (so
  late, reordered and duplicated deliveries, and deliveries of one record without the others),
  and in the clock suite time moving on, a clock set back, and a restart (in-flight messages
  lost, nothing persisted lost). Skews: replica 1 on time, replica 2 three days ahead, replica
  3 three days behind. The first violation found has the shortest trace.
- **Checked at every world as it is made**: each operation's local effect, its stamp past its
  floor, the clock never going back and never led past now + a day by a fetch (nor by a
  write beyond one tick).
- **Checked at the quiescent state of every world** (everything delivered everywhere, in two
  orders): convergence of states and of every read; merge laws on the replicas' and in-flight
  states; last writer wins on every field (the replicas hold exactly the latest write of each);
  no resurrection and no lost edit, worked out from the op-level account apart from the field
  encoding (a list present iff its latest edit is after its latest delete; a member or Up Next
  entry in iff its latest add is after its latest removal; an episode field reads as its latest
  write iff that is after the show's latest unfollow, else as never set; a saved mark reads as
  its latest write whatever any unfollow did); the loop rule (the
  kept sources have no loop, and every edge left out is the oldest of a loop with kept edges);
  order and set sanity (no element twice, no two visible elements on one key); play counts and
  the day's listening equal the sum of the devices' own (listening counted from the latest
  clear).
- **Kept through an unfollow**: a fact Keep Their Progress wrote again reads as written on
  every replica at quiescence, unless a later unfollow or a later write of the field; and
  on its own device straight after, the held episodes' facts read as before while every other
  fact of the show is cleared.
- **Suites** (operations available): held (a member added and removed, mark, save,
  position, unfollow with and without keeping, follow); episodes (mark both ways,
  save, position, unfollow, follow); lists (add two members at front/back, remove,
  move, delete, create, rename); sources (a two-list and a three-list loop, an edge removed, a
  list in a loop deleted and made again); upnext (add at front/back, remove, move, play, mark
  finished); totals (play two episodes, clear history, unfollow, follow); clock (mark,
  unfollow, follow, a pref, with waits, clock set back, restarts); picks (a list
  limited to the show and one limited to it that takes every unfollowed show and holds its
  episode by hand, which the first has taken out: unfollow, follow for the kept
  episodes and for the whole show, the first list's pick made and let go, its shows chosen
  as every show and as the show, its member added and removed); bookmarks (two bookmarks kept in an
  episode, one's note edited, removed and brought back, beside an unfollow that leaves them,
  one that removes them, and a follow).
- **Picks**: each Unfollowed Shows pick reads as its latest pick at quiescence, whoever
  made it (the reader, an unfollow, a follow spending it); on its own device straight
  after, an unfollow leaves every list that was limited to the show taking what is kept of
  it, and a follow spends each pick, puts the show among a list's shows (the whole show)
  or the kept episodes in it (the kept episodes), and brings back no episode a list had taken
  out by hand.
- **Plain tests**: the merge as a join on random triples of states (equal stamps with
  different values included) and deltas; the clock monotonic and bounded over hundreds of
  thousands of random steps with clocks set back; thousands of stamps in one millisecond carry
  into the counter; `sane`, the ceiling below 2^53, JSON round trips; order keys dense and
  distinct per device.
- **Self-test**: twenty-two seeded faults, each breaking one rule, each found with a trace of
  one to five steps: no put-past; an unfollow not put past its episodes' fields; an episode
  edit not put past the show's cut; a fetch moving the clock unbounded; the loop rule keeping
  the oldest edge; order keys without the device's digit; totals counted by stamp instead of
  epoch; Up Next keys placed among the visible entries only; a move after a neighbour landing before it; the kept facts written at the
  cut's own stamp instead of past it; a play not counted in its show's total; when last
  heard not the play's own stamp; a device following another's unfollow writing the
  lists' picks itself; a follow not spending a pick; a follow adding back a kept
  episode a list had taken out; a bookmark's note edit bringing back one removed; an unfollow
  that removes what was marked leaving the bookmarks; a group's rename bringing back one removed; a removed group keeping its lists.

Up Next, totals and the clock suite with three replicas and three operations are not
explored: the space is too large.

### Violations found, and what changed

- **Up Next keys among the visible entries** (two replicas, four operations): r1 marks e2
  finished; r2 puts e2 up next; r2 learns e2 is finished (so it is hidden there); r1 puts e2 up
  next again (marking it unplayed); r2 puts e1 at the front, placed among its visible entries
  (none), and takes e2's key; at quiescence e2 is unplayed and both stand on one key. Harmless
  to convergence (ties go by element) but a later insert between them is impossible. Changed:
  keys are placed among every element that is in (see Order). The property was right.
- **A kept episode taken out of a list came back on a follow** (found in the library
  while the follow's list writes were being modelled): a list limited to a show, with one
  of its episodes taken out by hand and held by another list; unfollowed, then followed
  for only the kept episodes. The episode's row in the list had gone with the show, and the
  follow added it by hand again over the list's `out`. Changed: the follow reads the
  list's field, which keeps `out` while the show is away.
- Found while designing and confirmed by the seeded faults, before the first run: an
  unfollow must be put past its episodes' fields (else a far-ahead mark survives the
  unfollow it was seen by); an episode edit must be put past the show's cut (else it is
  masked after an unfollow and refollow by a device ahead); the loop rule as
  newest-first greedy, not "drop the older of each pair", so a three-list loop drops exactly
  one edge, the oldest; device digits in order keys; totals by epoch, not by stamp.
