# Changelog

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
