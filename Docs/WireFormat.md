# Sync: what a store holds

**This is internal, not a contract.** It describes what the engine writes to a sync store as
of this release, for someone reading a store to debug it or to understand the model. The
format changes when the engine needs it to, with no window of compatibility: a build that
finds a store of a later format says it needs an update and writes nothing. Don't build a
client on it expecting it to hold. Read a library through the package's API, or the
`deepcut` tool's `--json`, instead.

[`SyncModel.md`](SyncModel.md) is the model: what each field means, what each operation
writes and the read rules. This document is only how those fields are written down. Where
the two and the code differ, the code is right.

## Values

Every value is JSON, written in one canonical text (`SyncValue.canonical`): object keys
sorted, no spaces, a whole number as an integer, other numbers in their shortest form. Two
values are equal when their canonical texts are, so `3` and `3.0` are the same value.

A **stamp** is `(hlc, device)`:

- `hlc` is an integer: milliseconds since 1970 × 1000, plus a counter 0…999.
- `device` is an integer from 0 to 2^31 − 1.

Stamps are ordered by `hlc`, then by `device`. A stamp written as a value (a show's `cut`, the
history's `cut`, a total's `epoch`) is the array `[hlc, device]`.

## Bodies

A record travels as a **body**:

```json
{"f":{"played":[true,1763700000123004,7],"pos":[1820,1763699999000000,3]},"r":["ep","//host/feed","guid"],"v":4}
```

- `v` is `4`, a fixed storage number, not a version of anything a reader sees. A body with
  a higher `v` is from a later build and isn't read. A body with a lower one is malformed.
- `r` is the record's key: its kind, then its parts, each a string. No part holds U+001F.
- `f` maps each field's name to `[value, hlc, device]`.

A body with some of a record's fields (a delta) has the same shape as a whole one, and
merging either is the same join: per field, the greater stamp wins. On equal stamps, the
greater canonical text wins.

A body is malformed, and not read, when:

- a stamp's `hlc` is negative;
- its `device` is outside 0…2^31 − 1;
- a known kind has the wrong number of parts.

A field stamped more than a year and a day past the reader's own time is dropped from the
body before it is used, and a store's join drops it too.

## Record keys

| Kind | Parts | |
|---|---|---|
| `show` | feed key | |
| `ep` | feed key, GUID | the episode's `<guid>` as the feed gives it |
| `list` | sync id | a list's own id, random where it was made |
| `upnext` | none | one record |
| `prefs` | none | one record |
| `history` | none | one record |
| `totals` | device, day | `device` in decimal; `day` as `yyyy-MM-dd` |
| `showtotals` | device | |

A kind this build doesn't know is kept as it is and read by nothing.

**A feed key** is `FeedIdentity.key(for:)` of the feed's address:

- `//`, then the host in lower case with any trailing dot removed;
- `:port` unless it is 80 or 443;
- the path, with doubled slashes made single, a trailing slash dropped, and percent escapes
  of letters, digits and `-._~` decoded (other escapes kept, upper-cased);
- `?query` as given.

The scheme, a default port and the fragment are left out, so `http://Example.com/feed/` and
`https://example.com:443/feed` are one key. An address with no host is its text, trimmed and
lowered.

**A record's name** in a store (`SyncRecordKey.wireName`) is:

- `v4-`, then the kind, then `-`;
- then the first 16 bytes, in lower-case hex, of SHA-256 over the record's storage key: its
  kind and parts joined by U+001F, in UTF-8.

For example, `v4-ep-` and 32 hex digits. The name hides the feed's address. The body carries
the key in the clear, inside whatever encryption the store has.

## Fields and their values

The names are those of [`SyncModel.md`](SyncModel.md)'s table. A value of the wrong shape for
a field the engine reads is no word on the fact: it is never applied, and the device's own
field isn't sent back over it.

| Record | Field | Value |
|---|---|---|
| `show` | `sub` | `true` or `false` (followed) |
| | `cut` | a stamp |
| | `speed` | a number, or `null` once taken away |
| `ep` | `played`, `saved`, `hidden` | `true` or `false` |
| | `pos` | a number of seconds |
| | `pc.<device>` | an integer, that device's completions |
| | `lp` | a stamp, when last heard (its time is the stamp's), or `null` once cleared |
| | `bookmark.<id>` | `{"t": seconds, "n": note, "e": end}` (no `n` without a note, no `e` without an end), or `null` once removed; `<id>` is 12 lower-case hex digits |
| | `snap` | `{"feed", "title", "audio", "date"}` and, where known, `"duration"`, `"art"`, `"show"`, `"showArt"`; `date` in seconds since 1970 |
| `list` | `live` | `true` or `false` |
| | `name`, `sort` and each setting | the setting's own value |
| | `mem.<element>` | `"in"`, `"shown"`, `"out"` or `"none"` |
| | `ord.<element>` | an order key, as text (below) |
| | `show.<feed key>`, `ushow.<feed key>`, `src.<sync id>` | `true`, `false` or `null` |
| | `list_group` | a group's id as text, `""` for none |
| `upnext` | `in.<element>` | `true` or `false` |
| | `ord.<element>` | an order key |
| `prefs` | one per synced preference | the preference's value |
| | `group.<id>.name`, `group.<id>.order` | a group's name as text, or `false` once removed; its place, an integer as text |
| `history` | `cut` | a stamp |
| `totals` | `t` | `{"epoch": stamp, "secs": integer}` |
| `showtotals` | `s.<feed key>` | `{"epoch": stamp, "secs": integer}` |

**An element** (an episode in a list or Up Next) is its feed key and GUID joined by U+001F.

**An order key** is a fraction 0.d₁d₂… written as its digits, each one of `0-9A-Za-z` (base
62). Keys are compared by value, digit by digit, with a key shorter than the other read as
if padded with zeros, so `"1"` and `"10"` are equal. Its last six digits are the writing
device's, so two devices placing an element between the same neighbours make different
keys. Sort by key, then by element.

**A day** in `totals` is the calendar day in the recording device's own calendar and time
zone, as they were when the listening session started. A session past midnight counts whole
on the day it started. The reader's time zone has nothing to do with it.

A followed show's episodes carry no titles in the store: `snap` is written only for an
episode kept from a show that isn't followed, or added to a list or Up Next. A reader of the
store finds titles in the feeds.

## Stores

### A folder (`FolderSyncStore`)

- `deepcut.json`: `{"format": 3}`.
- `records4/<name>.json`: one file a record, named by its name above, holding its body.

A file that can't be read hands nothing over and is written afresh by the next save.

### WebDAV (`WebDAVSyncStore`)

- `deepcut.json`, the copy's meta file:
  `{"format": 3, "id": "<UUID>", "encryption": {…}, "deleting": true}`.
  - `encryption` is there only for an encrypted copy.
  - `deleting` is written first when a copy is deleted.
- Up to 256 files of records, `r4-00` to `r4-ff`:
  - each record is in the file named by the first byte of SHA-256 over its storage key, in
    lower-case hex;
  - a file holds `{"records": [body, …]}`, the bodies sorted by storage key;
  - a file's extension is `.json` for a plain copy, `.bin` for an encrypted one.

**Encryption.** `encryption` is:

```json
{"kdf": "pbkdf2-sha256", "rounds": 600000, "salt": "<base64, 16 bytes>", "check": "<base64>"}
```

- The key is 32 bytes of PBKDF2-HMAC-SHA256 over the passphrase (Unicode NFC, UTF-8) with the
  salt and rounds. The rounds a meta file may name are 1 to 10,000,000.
- Each file of records is sealed with AES-GCM under that key, its file name (`r4-3a.bin`) as
  the authenticated data. It is stored as the combined form: a 12-byte nonce, the
  ciphertext, then the 16-byte tag.
- `check` is the word `deepcut`, sealed the same way with `deepcut.json` as the authenticated
  data, so a wrong passphrase is told at once.
- The first device decides whether a copy is encrypted. The passphrase is never stored;
  a device keeps the key.

Writes are conditional:

- `If-Match` on the file's ETag;
- `If-None-Match: *` for a new file;
- a 412 or 423 is read again and joined.

A server that ignores the conditions is refused when connecting.

### iCloud

The app's iCloud store is not in this package. It keeps one CloudKit record a sync record,
named by its name above, with the body encrypted in the record.

## What is not here

- **`StableID`**, the identifier the app gives Shortcuts, is the app's, not the
  engine's, and is never in a store.
- **Row ids** of a library file are that file's own and never travel.
- **Device-only state** never travels: sessions, downloads, transcripts, the Activity log and
  a store's cursor.
