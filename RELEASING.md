# Releasing dustpan

For the author. A release is built on your own Mac by `scripts/release.sh`: it runs the checks, builds the universal
app, signs it with your Developer ID certificate, notarizes it, staples the ticket and creates a **draft** GitHub
release. You review the draft and publish it yourself; publishing creates the tag `v<VERSION>`. The script never
pushes, never creates a tag and never publishes. The app is shipped as a zip, not a DMG.

## Once

0. Install Xcode 27 or newer and a local Postgres for the tests (Postgres.app, or `brew install postgresql@17`).
1. Create a `Developer ID Application` certificate in your Apple Developer account and install it in the login
   keychain.
2. Store the notarization credentials in the keychain. The command asks for the app-specific password itself:

   ```sh
   xcrun notarytool store-credentials dustpan-notary --apple-id you@example.com --team-id TEAMID1234
   ```

   If you pick another profile name, set `DUSTPAN_NOTARY_PROFILE` to it.
3. Log in to GitHub: `gh auth login`.
4. Tell the script which certificate to use (add it to your shell profile):

   ```sh
   export DUSTPAN_SIGN_IDENTITY="Developer ID Application: Example Name (TEAMID1234)"
   ```

The script takes no passwords or keys, only these two names; the secrets stay in the keychain.

### Homebrew tap and site

Do this only after a release that contains the update check is published: the site advertises Homebrew and the update
check, so they must exist first. The README advertises the tap, the site and the update check from the moment this
work is merged, so merge it right before cutting the release and then set up the tap and Pages without delay. In this
order:

5. Publish that release (see "Every release").
6. Create the public repo `Arshev/homebrew-tap` (MIT), copy `packaging/homebrew/dustpan.rb` there as
   `Casks/dustpan.rb`, then run `scripts/bump-cask.sh <path to the tap clone>` so the cask points at that release, and
   run `git -C <tap clone> add Casks/dustpan.rb` (the file is new, and the printed `commit -am` skips untracked
   files), then commit and push the tap with the commands it prints.
7. Enable Pages: Settings, Pages, Source: GitHub Actions. Then run the workflow once: `gh workflow run pages.yml`
   (or Actions, Pages, Run workflow). The Pages run triggered by the merge commit is expected to fail until Pages is
   enabled, and enabling it re-runs nothing, so this first manual run is what publishes the site. From then on a push
   to `main` that touches `site/**` publishes it (`.github/workflows/pages.yml`).

## Every release

1. Set the new version in `VERSION` (one line, `MAJOR.MINOR.PATCH`).
2. Add a `## <version>` section to `CHANGELOG.md`. Its text becomes the notes of the draft.
3. Commit, open a PR and merge it into `main`. Then `git checkout main && git pull`: the script refuses unless the
   tree is clean, the branch is `main` and `HEAD` equals `origin/main`.
4. Rehearse (ad-hoc signature, no notarization, no GitHub):

   ```sh
   scripts/release.sh --dry-run
   ```

   Only the branch, origin and CHANGELOG checks warn; a dirty tree or a bad `VERSION` still refuse. The zip is named
   `dustpan-<VERSION>-dryrun.zip`: it is a rehearsal, never upload it.

5. Release:

   ```sh
   scripts/release.sh
   ```

   It runs the tests (`DUSTPAN_REQUIRE_POSTGRES=1 swift test`, `scripts/check-localization.sh`,
   `scripts/coverage.sh`), builds, checks that the binary has both `arm64` and `x86_64`, signs, smoke-launches the
   signed app, notarizes (`--wait`), staples, checks Gatekeeper (`source=Notarized Developer ID`), writes
   `build/release/dustpan-<VERSION>.zip` with `dustpan-<VERSION>.zip.sha256` and creates the draft with both files.
6. Open the link the script prints, check the notes and the files, and publish the draft.
7. Point the Homebrew cask at the published release (for the first release, the one-time setup already did this). If this release first ships the space watch, first copy `packaging/homebrew/dustpan.rb` over the tap's `Casks/dustpan.rb` (`bump-cask.sh` only rewrites `version` and `sha256`, so the new `uninstall launchctl:` line would not reach the tap otherwise). If the screenshots changed, first re-run `scripts/site-images.sh`
   and commit the result; then `scripts/bump-cask.sh <path to the tap clone>`, and run the `git commit` and
   `git push` it prints in the tap clone.

### Manual checklist before publishing (space watch)

Run it on the signed, notarized build from the draft, before you publish:

- [ ] Before turning the warning on (fresh install, never enabled), open Settings: the toggle is off and there is no
      status row, in particular no "Not available in this build" (macOS reads a never-registered agent as
      `notFound`; the app treats that as off). Check again after turning the toggle on and off.
- [ ] Turn "Warn when disk space is low" on: the system shows a notice about a background item and the notification
      permission prompt. The toggle stays on while the permission prompt is open.
- [ ] Raise the threshold above the current free space, then turn the toggle off and on again: within a minute
      (`RunAtLoad`) a dustpan notification arrives, without sound.
- [ ] If free space is above 500 GB (the stepper's cap), the step above cannot be done with the stepper: fill the disk
      with real data in a scratch folder (for example `mkfile 100g ~/scratch/fill-1`, repeated) until free space is
      below the threshold, run the check, then delete the folder.
- [ ] The notification shows the dustpan icon, the title "Low disk space" and the body "Free: …, less than …. Open
      dustpan to see what you can free.", no sound. Repeat with the system language set to Russian: «Мало места на
      диске» and the Russian body.
- [ ] Click the notification: dustpan opens and scans.
- [ ] Click while dustpan is not running: it launches and scans. Click during a scan or a cleanup: the window only
      comes forward, no second scan. Click with the main window minimized (also with Settings open): the main window
      is restored. Dismiss the notification without clicking it: nothing starts.
- [ ] With the warning on, switch dustpan off in System Settings → Login Items, then return to dustpan: Settings
      shows the toggle on with the row "Allow dustpan in System Settings → Login Items" (macOS reports
      `requiresApproval`). Switch it back on there: the row goes away.
- [ ] With the warning on, turn dustpan's notifications off in System Settings → Notifications: Settings shows the row
      "Notifications for dustpan are off in System Settings". Turn them back on: the row goes away.
- [ ] Turn the toggle off: `launchctl print gui/$(id -u)/io.github.arshev.dustpan.space-watch` finds nothing.
- [ ] Turn it on, then delete the app and empty the Trash: no dustpan process, no notifications.
- [ ] With the toggle on, run `brew uninstall --cask dustpan` (from a local install of the new cask):
      `launchctl print gui/$(id -u)/io.github.arshev.dustpan.space-watch` finds nothing and no dustpan process runs.
      This is the only check that the cask's `uninstall launchctl:` unloads the job registered through `SMAppService`.
- [ ] Upgrade with the warning on: install the previous release, turn the toggle on, upgrade to the new build
      (replace the app), then check that `launchctl print gui/$(id -u)/io.github.arshev.dustpan.space-watch` shows
      the job and that its last exit is not a code-signing kill. A probe showed that launchd caches the program's
      signature per label, and an ad-hoc build whose binary changed under a registered label was killed with
      `OS_REASON_CODESIGNING`. Developer ID builds should keep a stable requirement, but this must be seen once.

`--skip-tests` is only for debugging the script: it still notarizes but never creates a draft.

If a draft for this version already exists (a failed or abandoned run), delete the draft in GitHub, then rerun.

## If notarization is rejected

The script stops with exit code 1, prints the submission id and no draft is created. Read Apple's log:

```sh
xcrun notarytool log <submission-id> --keychain-profile dustpan-notary
```

Fix what it names, commit, merge and run the release again.

## If something else stops it

Every refusal is one line starting with `release:`. A failed run leaves nothing published; `build/release/` is
recreated on the next run. The usual causes:

- signing identity not found: check `DUSTPAN_SIGN_IDENTITY` against `security find-identity -v -p codesigning` (the
  quoted name or the 40-hex hash both work);
- `gh is not installed`, or `gh release view failed` (not logged in, no network): install it or run `gh auth login`;
- a GitHub release or the tag `v<VERSION>` already exists: delete the draft, or bump `VERSION`;
- `notarytool returned no status`: usually the network or a missing keychain profile; rerun;
- `working tree is not clean` or `HEAD changed` during the run: something edited the repository while it ran; commit
  or revert and rerun. `stapler` is retried 3 times before it gives up.
