# dustpan

[![CI](https://github.com/Arshev/dustpan/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Arshev/dustpan/actions/workflows/ci.yml)
[![coverage](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/Arshev/dustpan/badges/coverage.json)](https://github.com/Arshev/dustpan/actions/workflows/ci.yml)

A small, no-nonsense disk cleanup tool for macOS.

Site: <https://arshev.github.io/dustpan/>

Scans the usual places where junk piles up — caches, logs, old installers in
Downloads, build artifacts left by developer tools — shows you exactly what it
found, and removes only what you select. Nothing is uploaded anywhere.

What it covers:

- **Junk:** app caches in `~/Library/Caches` (Apple's own are shown but not preselected), container caches, every folder
  in `~/.cache` (only the known recoverable ones are preselected; browsers of test runners such as `ms-playwright`
  and `puppeteer` never are), logs and `.dmg`/`.pkg` installers in Downloads (younger than 14 days are listed but not
  preselected; other files there are never shown).
- **Development:** Xcode DerivedData, package manager caches, unavailable simulators (preselected only when their
  runtime is installed nowhere), and `node_modules`, `target`, coverage and big logs that git ignores in idle git
  checkouts. Xcode Archives and DeviceSupport are shown but never preselected; `Docker.raw` is only shown, with a hint
  to run `docker system prune`.
- **Apps**, **Worktrees** and **Postgres databases**, described below.

Files go to the Trash; only what programs recreate on their own is preselected, and a group's checkbox never selects
what apps need or what macOS owns: those take their own click. Big project logs are emptied in place and simulators
are deleted with `xcrun simctl`; both ask first, by name. Anything a running program uses is left alone, and nothing
in a checkout is touched while a program works in it.

**Apps.** Lists the `.app` bundles directly inside `/Applications` and `~/Applications` and removes the ones you pick,
together with the files they leave in `~/Library` (Application Support, Caches, Preferences, Containers, Saved
Application State and the like), found by the app's bundle identifier and its name. Nothing is preselected: removing an
app is always your decision. Everything goes to the Trash, so it can be put back.

- **Not touched:** apps in subfolders of `/Applications` (their suite has its own uninstaller), dustpan itself, anything
  on the read-only system volume (`/System/Applications`, so `Safari` too), and leftovers outside `~/Library`
  (`~/.config`, `~/.vscode` and the like). Folders that other apps may share (group containers, login agents) or that
  another installed app may own are shown but not preselected.
- **Running apps** cannot be selected; the row has a Quit button that asks the app politely to quit (never a force
  quit) and rescans.
- If the app or its folder is not writable by you, the row says it will ask for a password and Finder asks for it. If
  you cancel, the app and its leftovers stay as they were.
- Apps are not counted in "found" or "can free up", only in "Clean N" for what you selected.

**Full Disk Access.** dustpan asks for it (a note with a button that opens the setting) when it cannot read a folder under `~/Library`:
macOS hides the caches inside app containers from programs that lack it. Without it, dustpan still works with what it can see and shows how many folders it skipped.

It also lists the databases of your local Postgres servers (found by their unix sockets in `/tmp`, nothing over the
network), guesses which worktree or branch each one belongs to from its name, and drops the ones whose work is gone.
A database whose name has no `test` part (`test`, `tests`, `testing` or `test2`, split at anything but ASCII letters and
digits; `latest` does not count) is dumped with `pg_dump` into the Trash first, and only after the dump reached the Trash
is it dropped. A database with such a `test` part is dropped without a dump; no other database is.
Only repositories under your project folders (`~/dev`, `~/Developer`, `~/Projects`, `~/code`, `~/src`) are read; the
card names the ones it used.

## Honest numbers

dustpan shows what a cleanup will free, and then what it really freed: the free space is measured before and after.

- **Clones.** A cloned APFS file shares its blocks with the original, so removing one of the pair frees little. dustpan
  tells clones apart by their clone ID and counts a group of clones once when the whole group is inside what it
  measures; a file whose clone lies outside counts as 0. Where it cannot tell, the figure reads "up to N GB". Partial
  clones (shared blocks after an edit) are not recognized, so their size can be overstated.
- **The Trash.** Moving to the Trash frees nothing until it is emptied. After a cleanup, dustpan offers to delete
  from the Trash **only what it moved there itself** in that session, behind a "for good" question; the rest of your
  Trash is never read or touched. Database dumps stay in the Trash: they are the way back to a dropped database.
- **Snapshots.** If little came back though much was expected and local Time Machine snapshots exist, dustpan says the
  space returns when macOS deletes the snapshot, and shows `tmutil deletelocalsnapshots /` to run yourself. dustpan
  never deletes snapshots.

## Install

Requires macOS 14 or newer, on Apple Silicon or Intel.

With Homebrew:

```sh
brew install --cask arshev/tap/dustpan
brew upgrade --cask dustpan   # later, to update
```

Or by hand:

1. Download `dustpan-<version>.zip` and `dustpan-<version>.zip.sha256` from
   [Releases](https://github.com/Arshev/dustpan/releases).
2. Check the download: `shasum -a 256 -c dustpan-<version>.zip.sha256` in the folder with both files should print `OK`.
3. Unzip it (Finder does it on a double click) and drag `dustpan.app` to Applications. The app is signed with the
   author's Developer ID and notarized by Apple; macOS asks once whether to open an app downloaded from the Internet.

Safari's "Open safe files after downloading" unzips the archive and removes the zip, so there is nothing left to
check: turn that setting off, or check the checksum before opening.

On the first scan dustpan may ask for Full Disk Access: macOS hides the caches inside app containers from programs
that lack it. Grant it in System Settings, Privacy & Security, Full Disk Access (the note in dustpan has a button that
opens it). Without it dustpan still works with what it can see and says how many folders it skipped.

## Updates and privacy

At launch, at most once a day after a successful check, dustpan asks GitHub for the latest release (one `GET` to
`api.github.com`); a failed check is retried at the next launch. If a newer version is
out, a banner under "Free: N" says so, with Download and Hide. Only the request itself is sent: GitHub sees your IP
address and `User-Agent: dustpan/<version>`; the other headers are fixed (`Accept`, `Accept-Language: en`) and identify
nothing; no install ID, nothing about your disk. Turn it off with "Check for updates
automatically" in Settings (on by default); "Check for Updates…" in the app menu checks on demand. dustpan never
downloads or installs an update by itself.

The low disk space warning is off by default. When you turn it on in Settings, a small helper checks free space once an
hour; it deletes nothing and sends nothing over the network.

The only other network use is `gh` for the status of a worktree's pull request, during a scan you started, with the
switch "Check pull requests with gh" in Settings. Nothing is uploaded anywhere.

## Development

Requires Xcode 27 or newer: older toolchains build the app without its translations.

```sh
swift build                                  # build
swift test                                   # run the tests
scripts/coverage.sh --run-tests              # tests with coverage, gate and build/coverage/coverage.json
scripts/bundle-app.sh                        # universal build/dustpan.app
scripts/smoke-launch.sh                      # launch the bundled app, check it stays alive, stop it
scripts/check-localization.sh                # every UI string must use bundle: .module
scripts/test-bump-cask.sh                    # tests of the Homebrew cask updater
scripts/check-site.sh                        # checks the static site in site/ (--self-test: the checker itself)
scripts/site-images.sh                       # copies the site's screenshots from the snapshot references
DUSTPAN_RECORD_SNAPSHOTS=1 swift test        # re-record the snapshot references (review the diff)
```

The tests need Postgres (Postgres.app or `brew install postgresql@17`): they start a throwaway cluster in a temporary
folder and never touch your own servers. Without Postgres the cluster tests are skipped;
`DUSTPAN_REQUIRE_POSTGRES=1` turns any such skip into a failure. For debugging, `DUSTPAN_PG_SOCKET_DIRS` (folders
separated by `:`) replaces `/tmp` as the place where server sockets are looked for.

Snapshot tests compare pixels only on the macOS major and Xcode major the references were recorded with
(macOS 26, Xcode 27). On any other system, and always in CI (`CI=true`), they log a warning and still check the
basic invariants (size, not blank). `DUSTPAN_REQUIRE_SNAPSHOTS=1` turns any such skip into a failure, for local
release checks.

CI builds, tests, enforces the coverage thresholds and publishes the coverage badge from the `badges` branch;
no external service is involved.

## License

[MIT](LICENSE)
