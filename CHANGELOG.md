# Changelog

## Unreleased

- **Update check:** at launch, at most once a day after a successful check (a failed one is retried at the next launch), dustpan asks GitHub for the latest release; "Check for updates automatically"
  in Settings turns it off, "Check for Updates…" in the app menu checks on demand. A newer version shows a banner with
  Download and Hide. Only the request is sent: GitHub sees the IP address and `User-Agent: dustpan/<version>`; the other headers are fixed (`Accept`, `Accept-Language: en`) and identify nothing.
- **Low disk space warning:** off by default; turn it on in Settings and a small launchd helper checks free space on the home volume once an hour and notifies you below a threshold (default 20 GB). It deletes nothing and sends nothing.
- **Homebrew:** `brew install --cask arshev/tap/dustpan`.
- **Site:** https://arshev.github.io/dustpan/ (English and Russian).
- **Select all:** the Junk and Development cards have a checkbox in the header that selects everything the group
  checkboxes would, or clears the whole section.

## 0.1.0

The first version.

- **Junk:** app caches in `~/Library/Caches`, container caches, every folder in `~/.cache`, logs and old
  `.dmg`/`.pkg` installers in Downloads. Only what programs recreate on their own is preselected.
- **Development:** Xcode DerivedData, package manager caches, unavailable simulators, and `node_modules`, `target`,
  coverage and big logs that git ignores in idle git checkouts.
- **Apps:** removes the `.app` bundles you pick together with the files they leave in `~/Library`. Nothing is
  preselected; everything goes to the Trash.
- **Worktrees:** finds git worktrees under your project folders and shows whether each is merged, how old it is and
  whether it holds unsaved work or is in use.
- **Postgres databases:** lists the databases of your local servers, guesses which worktree each belongs to and drops
  the ones whose work is gone, after a `pg_dump` into the Trash (except test databases).
- **Honest space:** shows what a cleanup frees and then what it really freed. Clones are counted once, files moved to
  the Trash are offered for deletion only when dustpan put them there itself, and local Time Machine snapshots that
  hold space are explained, never deleted.
- English and Russian; macOS 14 or newer, Apple Silicon and Intel.
