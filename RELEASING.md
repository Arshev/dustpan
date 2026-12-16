# Releasing dustpan

For the author. A release is built on your own Mac by `scripts/release.sh`: it runs the checks, builds the universal
app, signs it with your Developer ID certificate, notarizes it, staples the ticket and creates a **draft** GitHub
release. You review the draft and publish it yourself; publishing creates the tag `v<VERSION>`. The script never
pushes, never creates a tag and never publishes. The app is shipped as a zip, not a DMG.

## Once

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

## Every release

1. Set the new version in `VERSION` (one line, `MAJOR.MINOR.PATCH`).
2. Add a `## <version>` section to `CHANGELOG.md`. Its text becomes the notes of the draft.
3. Commit, open a PR and merge it into `main`. Then `git checkout main && git pull`: the script refuses unless the
   tree is clean, the branch is `main` and `HEAD` equals `origin/main`.
4. Rehearse (ad-hoc signature, no notarization, no GitHub; checks only warn):

   ```sh
   scripts/release.sh --dry-run
   ```

5. Release:

   ```sh
   scripts/release.sh
   ```

   It runs the tests (`DUSTPAN_REQUIRE_POSTGRES=1 swift test`, `scripts/check-localization.sh`,
   `scripts/coverage.sh`), builds, checks that the binary has both `arm64` and `x86_64`, signs, smoke-launches the
   signed app, notarizes (`--wait`), staples, checks Gatekeeper (`source=Notarized Developer ID`), writes
   `build/release/dustpan-<VERSION>.zip` with `dustpan-<VERSION>.zip.sha256` and creates the draft with both files.
6. Open the link the script prints, check the notes and the files, and publish the draft.

`--skip-tests` is only for debugging the script: it still notarizes but never creates a draft.

## If notarization is rejected

The script stops with exit code 1, prints the submission id and no draft is created. Read Apple's log:

```sh
xcrun notarytool log <submission-id> --keychain-profile dustpan-notary
```

Fix what it names, commit, merge and run the release again.

## If something else stops it

Every refusal is one line starting with `release:`. A failed run leaves nothing published; `build/release/` is
recreated on the next run.
