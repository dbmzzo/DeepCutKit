# Contributing

Thank you for looking. Issues and pull requests are welcome.

## Before you start

For anything larger than a fix, open an issue first and say what you want to change, so we
can agree on the shape before you write it. The package is the engine of an app; a change
that only that app's interface would need may not belong here.

## Building and testing

```bash
swift build
swift test --parallel
```

The suite runs on the Mac, with no simulator and no network: feeds and a fake WebDAV
server are served from `127.0.0.1`. README's "Build and test" says how to run the longer
random sync tests and the ones against a real WebDAV server.

A pull request needs:

- **A test for every fix**, one that fails without the fix. Where a fault can't be tested,
  say why in the pull request.
- **The suite passing** in full.
- **The licence notice** at the top of every new Swift file, as every other file has it.
- **Sync changes kept to the model.** Every synced fact is a field with one merge, and
  [`Docs/SyncModel.md`](Docs/SyncModel.md) is the authority. A change to what is synced
  changes that document in the same pull request.
- **Feed input treated as untrusted.** Bound every SQL parameter; never put text from a feed
  or a reader into SQL. Use the capped fetches.
- **Strings** the reader sees through `String(localized:bundle: .module)`, in the package's
  string catalog.
- **Comments** that say what the code does and why. Not who decided it, or when.

## Licence and sign-off

The package is under the [Mozilla Public License 2.0](LICENSE), and contributions are taken
under it. The app it was cut from is not open source, so contributions come with the
**Developer Certificate of Origin**: by signing off a commit, you certify the text below.

Sign off each commit with your real name:

```bash
git commit -s
```

which adds a line such as `Signed-off-by: Your Name <you@example.com>` to the message.
A pull request whose commits aren't signed off can't be merged.

```text
Developer Certificate of Origin
Version 1.1

Copyright (C) 2004, 2006 The Linux Foundation and its contributors.

Everyone is permitted to copy and distribute verbatim copies of this
license document, but changing it is not allowed.


Developer's Certificate of Origin 1.1

By making a contribution to this project, I certify that:

(a) The contribution was created in whole or in part by me and I
    have the right to submit it under the open source license
    indicated in the file; or

(b) The contribution is based upon previous work that, to the best
    of my knowledge, is covered under an appropriate open source
    license and I have the right under that license to submit that
    work with modifications, whether created in whole or in part
    by me, under the same open source license (unless I am
    permitted to submit under a different license), as indicated
    in the file; or

(c) The contribution was provided directly to me by some other
    person who certified (a), (b) or (c) and I have not modified
    it.

(d) I understand and agree that this project and the contribution
    are public and that a record of the contribution (including all
    personal information I submit with it, including my sign-off) is
    maintained indefinitely and may be redistributed consistent with
    this project or the open source license(s) involved.
```
