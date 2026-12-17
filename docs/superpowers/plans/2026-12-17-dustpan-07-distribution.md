# dustpan 07 — Distribution Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let developers find dustpan, install it with Homebrew and learn about new versions: an in-app update check, a Homebrew cask template with a bump script, and a static site on GitHub Pages.

**Architecture:** The update logic (version parsing, response evaluation, link trust, timing, banner rule) is pure code in `DustpanCore/Updates`. The `Dustpan` target holds the network client behind a protocol, an `UpdateModel` that keeps its state in `UserDefaults`, and the UI: a banner in `HeaderView`, a menu item, an alert and a settings toggle. The cask and site are files plus shell scripts tested on stubs; nothing is published by the agent.

**Tech Stack:** Swift 6 / SwiftPM, SwiftUI, Swift Testing, String Catalog (en, ru), bash, Homebrew cask DSL, static HTML/CSS, GitHub Actions (Pages).

**Spec:** `docs/superpowers/specs/2026-12-17-dustpan-distribution-design.md` (this plan's design), on top of `docs/superpowers/specs/2026-12-14-dustpan-design.md` (main spec). Read both.

## Global Constraints

- macOS 14 minimum, Swift 6 language mode, no third-party dependencies (no Sparkle).
- Every UI string goes through the String Catalog with `bundle: .module` (`Text("…", bundle: .module)`), with a Russian translation; `scripts/check-localization.sh` and `LocalizationKeysTests` must pass.
- `DustpanCore` never touches the network: it may build a `URLRequest`, never send one.
- Update request: `GET https://api.github.com/repos/Arshev/dustpan/releases/latest`, `URLSession` with `.ephemeral` configuration, headers `Accept: application/vnd.github+json`, a fixed `Accept-Language: en` and `User-Agent: dustpan/<version>` (`Accept-Encoding` is added by the system and identifies nothing), timeout 10 s, no authorization. Nothing else is sent: no install id, no disk data.
- Version rule: a tag is comparable only in the exact form `vX.Y.Z` (three non-negative integers); anything else means "no newer version". Compared with `CFBundleShortVersionString` component by component. The same rule holds for the cask script.
- A release page link is trusted only when scheme is `https`, host is `github.com`, and the path starts with `/Arshev/dustpan/releases/`; otherwise the app builds `https://github.com/Arshev/dustpan/releases/tag/v<X.Y.Z>` itself.
- Automatic check: at launch, only when the toggle "Check for updates automatically" is on (default on) and more than 24 hours passed since the last successful check. Errors are silent. The manual menu item "Check for Updates…" always works.
- Banner: inside `HeaderView`, right under the top bar (the "Free: N" line), like the app-data note. Without an update the header is unchanged and every existing snapshot reference stays byte-identical, except `settings` (Task 3 re-records it on purpose).
- Tests never touch the network, the real `UserDefaults.standard` domain, real Postgres, the real Trash, home or `/Applications`.
- The agent does not push, publish, create the tap repo, enable Pages, run `gh release download` against the real repo, or touch secrets. Scripts print the commands for the author.
- Site: no JavaScript, no external requests (fonts, counters, CDNs), system font, `prefers-color-scheme` light and dark, icon colours `#1F3A93` → `#2BB3C0`, max width 960 px, synthetic data only in images.
- Coverage gate stays: Core ≥95%, total ≥85% (`scripts/coverage.sh`).
- GitHub Actions in workflows are pinned by full commit SHA with a `# vX.Y.Z` comment, as in `ci.yml`.

## Review Focus

1. **Offline at launch.** The automatic check fails: no alert, no banner change, the last-check time is not moved, the next launch tries again. (Task 2, `launchCheckOfflineIsSilent`.)
2. **Relaunch on the same day.** The automatic check found 0.2.0 an hour ago; the app is relaunched and does not check again (under 24 h). The banner must still be there. Ruling: the found version and its page are stored and restored at launch. (Task 2, `bannerSurvivesRelaunchWithinADay`.)
3. **Hostile or odd `html_url`.** `http://`, `github.com.evil.example`, `https://github.com@evil.example/…`, another repo, a port: the banner links to the self-built page. (Task 1, `untrustedPagesFallBack`.)
4. **Odd tags.** `v0.2.0-beta.1`, `0.2.0`, `v0.2`, `v1.2.3.4`, a number too big for `Int`, a release marked `prerelease` or `draft`: no banner, no error. (Task 1, `tagsOutsideTheFormatAreNotNewer`, `prereleaseIsNotNewer`.)
5. **Clock moved backwards.** The stored last check lies in the future: the automatic check counts as due instead of never running again. (Task 1, `futureLastCheckIsDue`.)

Also pinned: a double click on "Check for Updates…" sends one request (Task 2); a draft release makes `bump-cask.sh` refuse and leave the cask untouched (Task 4).

---

### Task 1: Update logic in the core

**Files:**
- Create: `Sources/DustpanCore/Updates/UpdateCheck.swift`
- Test: `Tests/DustpanCoreTests/UpdateCheckTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct ReleaseVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
      public let major: Int, minor: Int, patch: Int
      public init?(tag: String)      // exactly "vX.Y.Z"
      public init?(_ string: String) // exactly "X.Y.Z" (CFBundleShortVersionString, stored values)
      public var description: String // "X.Y.Z"
  }
  public struct LatestRelease: Equatable, Sendable {
      public let version: ReleaseVersion
      public let page: URL
      public init(version: ReleaseVersion, page: URL)
  }
  public enum UpdateCheckFailure: Error, Equatable, Sendable { case httpStatus(Int), unreadable }
  public enum UpdateCheck {
      public static let latestReleaseAPI: URL   // https://api.github.com/repos/Arshev/dustpan/releases/latest
      public static let interval: TimeInterval  // 24 * 60 * 60
      public static func request(appVersion: String) -> URLRequest
      /// nil: nothing newer (including tags outside vX.Y.Z, drafts, prereleases).
      public static func newerRelease(status: Int, body: Data, current: ReleaseVersion) throws(UpdateCheckFailure) -> LatestRelease?
      public static func isTrustedReleasePage(_ url: URL) -> Bool
      public static func releasePage(for version: ReleaseVersion) -> URL  // https://github.com/Arshev/dustpan/releases/tag/vX.Y.Z
      public static func isAutomaticCheckDue(enabled: Bool, lastSuccess: Date?, now: Date) -> Bool
      public static func shouldShowBanner(found: ReleaseVersion?, hidden: ReleaseVersion?) -> Bool
  }
  ```

- [ ] **Step 1: Write the failing tests** in `UpdateCheckTests.swift` (Swift Testing, `@testable import DustpanCore`). A helper `body(tag:url:prerelease:draft:)` builds the JSON GitHub returns (`tag_name`, `html_url`, `prerelease`, `draft`, plus an unrelated key such as `"assets": []`).

```swift
@Test func parsesTagsAndBundleVersions() {
    #expect(ReleaseVersion(tag: "v0.2.0") == ReleaseVersion("0.2.0"))
    #expect(ReleaseVersion(tag: "v10.0.1")?.description == "10.0.1")
    #expect(ReleaseVersion("0.1.0")! < ReleaseVersion("0.1.1")!)
    #expect(ReleaseVersion("0.9.9")! < ReleaseVersion("0.10.0")!)   // numeric, not lexical
    #expect(ReleaseVersion("1.0.0")! > ReleaseVersion("0.99.99")!)
}

@Test(arguments: ["v0.2.0-beta.1", "0.2.0", "v0.2", "v1.2.3.4", "V0.2.0", " v0.2.0", "v0.2.0 ",
                  "v-1.0.0", "v+1.0.0", "v99999999999999999999.0.0", "v٠.٢.٠", ""])
func tagsOutsideTheFormatAreNotNewer(_ tag: String) throws {
    #expect(ReleaseVersion(tag: tag) == nil)
    #expect(try UpdateCheck.newerRelease(status: 200, body: body(tag: tag), current: ReleaseVersion("0.1.0")!) == nil)
}

@Test func newerReleaseIsFound() throws {
    let found = try UpdateCheck.newerRelease(
        status: 200, body: body(tag: "v0.2.0", url: "https://github.com/Arshev/dustpan/releases/tag/v0.2.0"),
        current: ReleaseVersion("0.1.0")!)
    #expect(found == LatestRelease(version: ReleaseVersion("0.2.0")!,
                                   page: URL(string: "https://github.com/Arshev/dustpan/releases/tag/v0.2.0")!))
}

@Test func sameOrOlderIsNotNewer() throws {
    let current = ReleaseVersion("0.2.0")!
    #expect(try UpdateCheck.newerRelease(status: 200, body: body(tag: "v0.2.0"), current: current) == nil)
    #expect(try UpdateCheck.newerRelease(status: 200, body: body(tag: "v0.1.9"), current: current) == nil)
}

@Test func prereleaseIsNotNewer() throws {
    let current = ReleaseVersion("0.1.0")!
    #expect(try UpdateCheck.newerRelease(status: 200, body: body(tag: "v0.2.0", prerelease: true), current: current) == nil)
    #expect(try UpdateCheck.newerRelease(status: 200, body: body(tag: "v0.2.0", draft: true), current: current) == nil)
}

@Test(arguments: ["http://github.com/Arshev/dustpan/releases/tag/v0.2.0",
                  "https://github.com.evil.example/Arshev/dustpan/releases/tag/v0.2.0",
                  "https://github.com@evil.example/Arshev/dustpan/releases/tag/v0.2.0",
                  "https://user@github.com/Arshev/dustpan/releases/tag/v0.2.0",
                  "https://github.com:8443/Arshev/dustpan/releases/tag/v0.2.0",
                  "https://github.com/Someone/dustpan/releases/tag/v0.2.0",
                  "https://github.com/Arshev/dustpan/releases",
                  "https://github.com/Arshev/dustpan/../evil/releases/x",
                  "javascript:alert(1)", "not a url"])
func untrustedPagesFallBack(_ link: String) throws {
    let found = try UpdateCheck.newerRelease(status: 200, body: body(tag: "v0.2.0", url: link), current: ReleaseVersion("0.1.0")!)
    #expect(found?.page == URL(string: "https://github.com/Arshev/dustpan/releases/tag/v0.2.0")!)
}

@Test func missingPageFallsBack() throws {
    let found = try UpdateCheck.newerRelease(
        status: 200, body: Data(#"{"tag_name": "v0.2.0"}"#.utf8), current: ReleaseVersion("0.1.0")!)
    #expect(found?.page == URL(string: "https://github.com/Arshev/dustpan/releases/tag/v0.2.0")!)
}

@Test func failures() {
    let current = ReleaseVersion("0.1.0")!
    #expect(throws: UpdateCheckFailure.httpStatus(403)) { try UpdateCheck.newerRelease(status: 403, body: body(tag: "v0.2.0"), current: current) }
    #expect(throws: UpdateCheckFailure.unreadable) { try UpdateCheck.newerRelease(status: 200, body: Data("<html>".utf8), current: current) }
    #expect(throws: UpdateCheckFailure.unreadable) { try UpdateCheck.newerRelease(status: 200, body: Data(#"{"tag_name": 2}"#.utf8), current: current) }
    #expect(throws: UpdateCheckFailure.unreadable) { try UpdateCheck.newerRelease(status: 200, body: Data("[]".utf8), current: current) }
}

@Test func requestCarriesOnlyWhatTheSpecAllows() {
    let request = UpdateCheck.request(appVersion: "0.1.0")
    #expect(request.url == URL(string: "https://api.github.com/repos/Arshev/dustpan/releases/latest")!)
    #expect(request.httpMethod == "GET")
    #expect(request.timeoutInterval == 10)
    #expect(request.allHTTPHeaderFields == ["Accept": "application/vnd.github+json", "Accept-Language": "en", "User-Agent": "dustpan/0.1.0"])
    #expect(request.httpShouldHandleCookies == false)
}

@Test func automaticCheckTiming() {
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    #expect(UpdateCheck.isAutomaticCheckDue(enabled: true, lastSuccess: nil, now: now))
    #expect(!UpdateCheck.isAutomaticCheckDue(enabled: false, lastSuccess: nil, now: now))
    #expect(!UpdateCheck.isAutomaticCheckDue(enabled: true, lastSuccess: now.addingTimeInterval(-23 * 3600), now: now))
    #expect(!UpdateCheck.isAutomaticCheckDue(enabled: true, lastSuccess: now.addingTimeInterval(-24 * 3600), now: now)) // "more than" 24 h
    #expect(UpdateCheck.isAutomaticCheckDue(enabled: true, lastSuccess: now.addingTimeInterval(-24 * 3600 - 1), now: now))
}

@Test func futureLastCheckIsDue() {
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    #expect(UpdateCheck.isAutomaticCheckDue(enabled: true, lastSuccess: now.addingTimeInterval(3600), now: now))
}

@Test func bannerRule() {
    let v2 = ReleaseVersion("0.2.0")!, v3 = ReleaseVersion("0.3.0")!
    #expect(!UpdateCheck.shouldShowBanner(found: nil, hidden: nil))
    #expect(UpdateCheck.shouldShowBanner(found: v2, hidden: nil))
    #expect(!UpdateCheck.shouldShowBanner(found: v2, hidden: v2))
    #expect(UpdateCheck.shouldShowBanner(found: v3, hidden: v2))
    #expect(!UpdateCheck.shouldShowBanner(found: v2, hidden: v3))
}
```

- [ ] **Step 2: Run them to verify they fail**

Run: `swift test --filter UpdateCheckTests`
Expected: build failure, `ReleaseVersion` / `UpdateCheck` not found.

- [ ] **Step 3: Implement `Sources/DustpanCore/Updates/UpdateCheck.swift`**

Parsing: match the whole string against ASCII digits only (`^v[0-9]+\.[0-9]+\.[0-9]+$` for tags, same without `v` for versions); each part through `Int(_:)`, nil on overflow. Leading zeros are accepted (`v01.2.3` = 1.2.3). Decode the body with `JSONSerialization` into `[String: Any]`; not a dictionary or `tag_name` not a `String` → `.unreadable`; `prerelease == true` or `draft == true` → nil. Trusted page: `URLComponents`, require `scheme == "https"`, `host == "github.com"` (case-insensitive), `user == nil`, `password == nil`, `port == nil`, the path has no `..` segment and starts with `/Arshev/dustpan/releases/`. `isAutomaticCheckDue`: enabled, and `lastSuccess` is nil, or `now - lastSuccess > interval`, or `lastSuccess > now`. `request`: `.reloadIgnoringLocalCacheData`, `httpShouldHandleCookies = false`, exactly the two headers.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `swift test --filter UpdateCheckTests`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/DustpanCore/Updates Tests/DustpanCoreTests/UpdateCheckTests.swift
git commit -m "feat(core): update check logic: versions, response, trusted page, timing"
```

---

### Task 2: Update model and network client in the app

**Files:**
- Create: `Sources/Dustpan/UpdateModel.swift` (`UpdateFetching`, `LiveUpdateFetcher`, `UpdateModel`)
- Modify: `Sources/Dustpan/AppModel.swift` (add keys to `SettingsKey`)
- Modify: `Tests/DustpanTests/Support/Fakes.swift` (add `FakeUpdateFetcher`)
- Test: `Tests/DustpanTests/UpdateModelTests.swift`

**Interfaces:**
- Consumes: Task 1's `ReleaseVersion`, `LatestRelease`, `UpdateCheck`, `UpdateCheckFailure`.
- Produces:
  ```swift
  extension SettingsKey {   // add inside the enum
      static let checkForUpdates = "checkForUpdates"         // Bool, default true
      static let lastUpdateCheck = "lastUpdateCheck"         // Date of the last successful check
      static let hiddenUpdateVersion = "hiddenUpdateVersion" // "X.Y.Z"
      static let foundUpdateVersion = "foundUpdateVersion"   // "X.Y.Z", the newer release last found
      static let foundUpdatePage = "foundUpdatePage"         // its page, absolute URL string
  }
  protocol UpdateFetching: Sendable {
      /// The HTTP status (0 when the response is not HTTP) and the body.
      func fetch(_ request: URLRequest) async throws -> (status: Int, body: Data)
  }
  struct LiveUpdateFetcher: UpdateFetching   // URLSession(configuration: .ephemeral)
  @MainActor @Observable final class UpdateModel {
      enum FailureReason: Equatable { case network(String), httpStatus(Int), unreadable, unknownVersion }
      enum Notice: Equatable { case upToDate(version: String), failed(FailureReason) }
      /// The banner's release; nil hides the banner.
      private(set) var banner: LatestRelease?
      /// The manual check's answer, shown as an alert; the view sets it back to nil.
      var notice: Notice?
      private(set) var isChecking: Bool
      init(fetcher: any UpdateFetching = LiveUpdateFetcher(), defaults: UserDefaults = .standard,
           currentVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
           now: @escaping @Sendable () -> Date = { Date() },
           openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) })
      func checkAtLaunch() async
      func checkNow() async
      func hide()
      func download()
  }
  ```

Behaviour (the tests pin it):
- `init` restores the banner from `foundUpdateVersion`/`foundUpdatePage` when that version is newer than the current one and `shouldShowBanner` allows it against `hiddenUpdateVersion`; a stored page that fails `isTrustedReleasePage` becomes `releasePage(for:)`. No network in `init`.
- `checkAtLaunch`: returns at once when the current version does not parse (a `swift run` build has none), when `isAutomaticCheckDue` is false (toggle read from `defaults`, default `true` when unset), or while a check runs. On failure: nothing changes. On success: see "success" below.
- `checkNow`: ignored while `isChecking` (one request for a double click). Current version does not parse → `notice = .failed(.unknownVersion)`, no request. Thrown error → `.failed(.network(error.localizedDescription))`; `UpdateCheckFailure.httpStatus(n)` → `.failed(.httpStatus(n))`; `.unreadable` → `.failed(.unreadable)`. Success with a newer release → remove `hiddenUpdateVersion` first, then "success"; `notice` stays nil (the banner is the answer). Success without one → "success" and `notice = .upToDate(version: <current>)`.
- "success" (both checks): set `lastUpdateCheck = now()`. Newer release: store `foundUpdateVersion` and `foundUpdatePage`, set `banner` if `shouldShowBanner(found:hidden:)`. No newer release: remove both found keys, `banner = nil`.
- `hide`: store the banner's version in `hiddenUpdateVersion`, `banner = nil`.
- `download`: `openURL(banner.page)`.

- [ ] **Step 1: Add `FakeUpdateFetcher` to `Tests/DustpanTests/Support/Fakes.swift`**

An `actor`-backed or lock-protected fake conforming to `UpdateFetching`: built from `.answer(status: Int, body: Data)` or `.failure(any Error)`, counts calls (`calls: Int`) and records the last request; an optional `gate` (an `AsyncStream` or a `CheckedContinuation` the test releases) lets a test hold a fetch open. A static helper `FakeUpdateFetcher.release(_ tag: String)` answers 200 with the JSON body used in Task 1's tests.

- [ ] **Step 2: Write the failing tests** in `UpdateModelTests.swift`. Each test uses a fresh `UserDefaults(suiteName: "dustpan-update-test-\(UUID().uuidString)")!` and removes the suite at the end; `now` is fixed at `Date(timeIntervalSinceReferenceDate: 800_000_000)`.

```swift
@Test func launchCheckFindsNewerVersion() async   // fetcher v0.2.0, current "0.1.0":
    // banner?.version == 0.2.0, notice == nil, lastUpdateCheck == now, foundUpdateVersion == "0.2.0", fetcher.calls == 1
@Test func launchCheckRespectsToggleAndInterval() async
    // toggle false → calls == 0; lastUpdateCheck = now - 1 h → calls == 0; lastUpdateCheck = now - 25 h → calls == 1
@Test func launchCheckOfflineIsSilent() async
    // fetcher .failure(URLError(.notConnectedToInternet)): notice == nil, banner == nil, lastUpdateCheck unchanged (nil)
@Test func launchCheckHttpErrorIsSilent() async   // status 403: same as offline
@Test func launchCheckSkipsBuildWithoutVersion() async   // currentVersion nil and "dev": calls == 0, notice == nil
@Test func bannerSurvivesRelaunchWithinADay() async
    // model A finds 0.2.0; model B on the same defaults, now + 1 h, checkAtLaunch(): calls on B's fetcher == 0, B.banner?.version == 0.2.0
@Test func restoredBannerDisappearsAfterUpdating() async
    // defaults hold found "0.2.0"; a model with currentVersion "0.2.0" → banner == nil
@Test func restoredUntrustedPageFallsBack() async
    // found page "https://evil.example/x" → banner?.page == https://github.com/Arshev/dustpan/releases/tag/v0.2.0
@Test func hideKeepsTheVersionHiddenUntilANewerOne() async
    // find 0.2.0, hide(): banner == nil, hiddenUpdateVersion == "0.2.0"; next launch check (now + 25 h) finds 0.2.0 → banner == nil;
    // a later one finds 0.3.0 → banner?.version == 0.3.0
@Test func manualCheckIgnoresAndClearsHidden() async
    // hidden "0.2.0", checkNow() finds 0.2.0: banner?.version == 0.2.0, hiddenUpdateVersion == nil, notice == nil
@Test func manualCheckUpToDate() async
    // fetcher v0.1.0, current "0.1.0": notice == .upToDate(version: "0.1.0"), lastUpdateCheck == now, found keys removed
@Test func manualCheckWorksWithToggleOff() async   // toggle false: calls == 1
@Test func manualCheckFailures() async
    // URLError → .failed(.network(_)); 500 → .failed(.httpStatus(500)); "<html>" → .failed(.unreadable);
    // currentVersion nil → .failed(.unknownVersion) with calls == 0; lastUpdateCheck unchanged in all four
@Test func doubleClickSendsOneRequest() async
    // gated fetcher; start checkNow() twice concurrently, release the gate: calls == 1, isChecking == false after
@Test func downloadOpensTheBannerPage() async     // openURL receives banner.page
@Test func requestIsTheCoreRequest() async        // fetcher.lastRequest == UpdateCheck.request(appVersion: "0.1.0")
```

- [ ] **Step 3: Run them to verify they fail**

Run: `swift test --filter UpdateModelTests`
Expected: build failure, `UpdateModel` not found.

- [ ] **Step 4: Implement `Sources/Dustpan/UpdateModel.swift` and the `SettingsKey` additions**

`LiveUpdateFetcher.fetch`: one `URLSession(configuration: .ephemeral)` per fetcher, `data(for:)`, status from `HTTPURLResponse` or 0.

- [ ] **Step 5: Run the tests to verify they pass**

Run: `swift test --filter UpdateModelTests`
Expected: all pass.

- [ ] **Step 6: Commit**

```bash
git add Sources/Dustpan/UpdateModel.swift Sources/Dustpan/AppModel.swift Tests/DustpanTests/Support/Fakes.swift Tests/DustpanTests/UpdateModelTests.swift
git commit -m "feat(app): update model: launch and manual checks, hide, stored banner"
```

---

### Task 3: Banner, menu item, alert and settings toggle

**Files:**
- Modify: `Sources/Dustpan/Views/HeaderView.swift` (banner under the top bar)
- Modify: `Sources/Dustpan/DustpanApp.swift` (own an `UpdateModel`, launch check, menu item, alert, settings toggle)
- Modify: `Sources/Dustpan/Resources/Localizable.xcstrings`
- Modify: `Tests/DustpanTests/ScreenSnapshotTests.swift`; record `update-banner-header-*` and re-record `settings-*` in `Tests/DustpanTests/__Snapshots__/`

**Interfaces:**
- Consumes: Task 2's `UpdateModel` (`banner`, `notice`, `isChecking`, `checkAtLaunch()`, `checkNow()`, `hide()`, `download()`), `SettingsKey.checkForUpdates`.
- Produces: `HeaderView(model: AppModel, updates: UpdateModel? = nil)`, `ContentView(model: AppModel, updates: UpdateModel? = nil)`. The `nil` default keeps every existing call site and snapshot unchanged and keeps the live model out of tests.

Copy (English key → Russian), exact:

| Where | English | Russian |
|---|---|---|
| banner text | `dustpan \(version) is out` | `Вышел dustpan %@` |
| banner button | `Download` | `Скачать` |
| banner button | `Hide` | `Скрыть` |
| banner `.help` | `brew upgrade --cask dustpan` (verbatim, not localized) | — |
| menu | `Check for Updates…` | `Проверить обновления…` |
| alert title | `You're up to date` | `У вас последняя версия` |
| alert message | `dustpan \(version) is the latest version.` | `dustpan %@ — последняя версия.` |
| alert title | `Couldn't check for updates` | `Не удалось проверить обновления` |
| reason | `GitHub answered with HTTP \(status).` | `GitHub ответил HTTP %lld.` |
| reason | `GitHub's answer could not be read.` | `Не удалось разобрать ответ GitHub.` |
| reason | `This build has no version number.` | `У этой сборки нет номера версии.` |
| reason | network: `error.localizedDescription` shown verbatim | — |
| settings toggle | `Check for updates automatically` | `Проверять обновления автоматически` |
| settings caption | `At launch, at most once a day, dustpan asks GitHub for the latest version. Nothing else is sent.` | `При запуске, не чаще раза в сутки, dustpan спрашивает у GitHub последнюю версию. Больше ничего не отправляется.` |

Layout:
- Banner: inside the existing `VStack(alignment: .trailing, spacing: 8)` right after `topBar` and before `appDataPendingNote`. A `Label` with `arrow.down.circle` (accessibility-hidden), the text, then `Download` (`.buttonStyle(.link)`) and `Hide` (`.buttonStyle(.borderless)`), `.font(.callout)`, the whole row `.help("brew upgrade --cask dustpan")`.
- Menu: `.commands { CommandGroup(after: .appInfo) { Button(...) { Task { await updates.checkNow() } }.disabled(updates.isChecking) } }` on the `Window` scene.
- Launch check: `.task { await updates.checkAtLaunch() }` on the `ContentView` inside `DustpanApp`'s `Window`. Not inside `ContentView`, so snapshot tests never start it. It runs in its own task and does not wait for, or hold up, the scan.
- Alert: `.alert` on the same `ContentView` in `DustpanApp`, presented while `updates.notice != nil`; dismissing sets it back to nil. `.upToDate` shows the version message; `.failed` shows the reason.
- Settings: `SettingsView` gets `@AppStorage(SettingsKey.checkForUpdates) private var checkForUpdates = true`. The toggle goes under the pull-request toggle, with the caption as `.font(.caption)`, `.foregroundStyle(.secondary)` text inside the toggle's label.

- [ ] **Step 1: Write the snapshot test** `updateBannerHeader(_ look:)` in `ScreenSnapshotTests.swift`, modelled on `appDataPendingHeader`: the same `AppModel` fakes, after `await model.scan()`; `UpdateModel(fetcher: FakeUpdateFetcher.release("v0.2.0"), defaults: <fresh suite>, currentVersion: "0.1.0", now: { fixed }, openURL: { _ in })`, then `await updates.checkNow()` and `#expect(updates.banner != nil)`. Render `HeaderView(model: model, updates: updates).padding(32).frame(maxHeight: .infinity, alignment: .top)` at 640×360 as `"update-banner-header"`.

- [ ] **Step 2: Run it to verify it fails**

Run: `swift test --filter ScreenSnapshotTests/updateBannerHeader`
Expected: build failure, `HeaderView` has no `updates` parameter.

- [ ] **Step 3: Implement the banner, the scene changes, the settings toggle and the catalog entries** (en and ru, exactly as in the table)

- [ ] **Step 4: Record the new and the changed references**

Run: `DUSTPAN_RECORD_SNAPSHOTS=1 swift test --filter "ScreenSnapshotTests/(updateBannerHeader|settings)"`
Then set the `settings` test's height to fit the new toggle and caption without clipping (open the PNGs and look). Re-record. Then run without recording: `swift test --filter ScreenSnapshotTests`.
Expected: all pass; `git status --short Tests/DustpanTests/__Snapshots__` lists only `update-banner-header-*` (new) and `settings-*` (modified). Any other changed reference is a defect: the header without an update must not change.

- [ ] **Step 5: Run the checks**

Run: `swift test --filter "LocalizationKeysTests|CompiledLocalizationTests" && scripts/check-localization.sh`
Expected: pass.

- [ ] **Step 6: Run the app once by hand** (no network check needed): `swift build && scripts/bundle-app.sh && scripts/smoke-launch.sh`
Expected: smoke launch passes. The launch check may go out to `api.github.com` from the bundled app; that is the feature, not a test.

- [ ] **Step 7: Commit**

```bash
git add Sources/Dustpan Tests/DustpanTests
git commit -m "feat(app): update banner in the header, Check for Updates menu item, settings toggle"
```

---

### Task 4: Homebrew cask template and bump script

**Files:**
- Create: `packaging/homebrew/dustpan.rb`
- Create: `scripts/bump-cask.sh`
- Create: `scripts/test-bump-cask.sh`
- Modify: `.github/workflows/ci.yml` (a step "Test cask bump script" after "Test release script")

**Interfaces:**
- Consumes: `scripts/lib/bundle.sh` (`read_version`), `scripts/test-support/stub.sh` (stubs log calls to `$STUB_LOG`, answer from `$STUB_DIR`).
- Produces: `scripts/bump-cask.sh <tap clone path>`, used by `RELEASING.md` (Task 6).

Template, exact values:

```ruby
cask "dustpan" do
  version "0.1.0"
  sha256 "95babbc6542f1051274964104a57a775cf46190ccc6447f18e53cb50475bd69f"

  url "https://github.com/Arshev/dustpan/releases/download/v#{version}/dustpan-#{version}.zip"
  name "dustpan"
  desc "Disk cleaner for developers: stale worktrees, orphan databases, build caches"
  homepage "https://arshev.github.io/dustpan/"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"

  app "dustpan.app"

  zap trash: [
    "~/Library/Caches/io.github.arshev.dustpan",
    "~/Library/Preferences/io.github.arshev.dustpan.plist",
    "~/Library/Saved Application State/io.github.arshev.dustpan.savedState",
  ]
end
```

`bump-cask.sh <tap>` behaviour, in order; every failure exits non-zero with one line on stderr and leaves the cask untouched:
1. Usage error without exactly one argument; `<tap>/Casks/dustpan.rb` must exist.
2. `version=$(read_version VERSION)`, `tag="v$version"`.
3. `gh release view "$tag" --repo Arshev/dustpan --json isDraft,isPrerelease --jq '"\(.isDraft) \(.isPrerelease)"'` must print `false false`; a draft → "release v<ver> is still a draft: publish it first"; a prerelease → "release v<ver> is a prerelease: the cask follows published releases only".
4. `gh release download "$tag" --repo Arshev/dustpan --pattern "dustpan-$version.zip.sha256" --dir <mktemp dir>`; the file's first field must be 64 lowercase hex characters.
5. The cask must contain exactly one `^  version "…"$` and one `^  sha256 "…"$` line; rewrite both through a temporary file and `mv`. If both already hold the new values, print "Casks/dustpan.rb is already at <ver>" and exit 0.
6. If `brew` is on `PATH`: `brew style "<tap>/Casks/dustpan.rb"`. Then, only if `$(brew --repository)/Library/Taps/arshev/homebrew-tap` resolves (`realpath`) to the same directory as `<tap>`, `brew audit --cask --strict arshev/tap/dustpan`; otherwise print a warning that the audit was skipped because the tap is not tapped from this clone, with the command to run. Either failure exits non-zero (the cask stays rewritten; the message says so).
7. Print, for the author: `git -C <tap> commit -am "dustpan <ver>"` and `git -C <tap> push`. The script never runs `git`.

- [ ] **Step 1: Write `scripts/test-bump-cask.sh`** in the style of `scripts/test-release.sh`: each case copies `bump-cask.sh` and `lib/bundle.sh` into a temp repo with `VERSION` `0.2.0`, a fake tap holding a copy of `packaging/homebrew/dustpan.rb`, and stubs for `gh`, `brew` and `git` first on `PATH` (the `git` stub only logs, so any `git` call shows up in the call log). Each case runs with `PATH="<stub dir>:/usr/bin:/bin"` so the real Homebrew in `/opt/homebrew/bin` is never found. The `gh release download` stub writes `<64 hex>  dustpan-0.2.0.zip` into the `--dir` it receives (a `.real` stub script that parses `--dir`). Cases:
   - `published`: exit 0; the cask has `version "0.2.0"` and the new sha; the rest of the file is byte-identical to the template apart from those two lines (`diff` shows exactly two changed lines); output contains `git -C` and `push`; the call log has no `git`.
   - `draft`: `gh release view` prints `true false` → exit 1, message mentions "draft", cask byte-identical to the template, no `gh release download` in the log.
   - `prerelease`: `false true` → exit 1, cask unchanged.
   - `bad-sha`: the downloaded file holds `nothex` → exit 1, cask unchanged.
   - `no-cask`: tap without `Casks/dustpan.rb` → exit 1.
   - `already-current`: run twice; the second run exits 0 with "already at 0.2.0".
   - `no-brew`: no `brew` stub → exit 0, nothing about audit errors.
   - `style-fails`: `brew style` stub exits 1 → exit 1, message says the cask was rewritten.
   - `untapped`: `brew --repository` points to a dir without the tap → audit skipped with the warning, exit 0, no `brew audit` in the log.
   - `template-values`: `packaging/homebrew/dustpan.rb` has `version "0.1.0"` and `sha256 "95babbc6542f1051274964104a57a775cf46190ccc6447f18e53cb50475bd69f"`.

- [ ] **Step 2: Run it to verify it fails**

Run: `scripts/test-bump-cask.sh`
Expected: FAIL, `bump-cask.sh` / the template missing.

- [ ] **Step 3: Create `packaging/homebrew/dustpan.rb` and `scripts/bump-cask.sh`** (bash, `set -euo pipefail`, sources `scripts/lib/bundle.sh`).

- [ ] **Step 4: Run it to verify it passes**

Run: `scripts/test-bump-cask.sh && shellcheck scripts/bump-cask.sh scripts/test-bump-cask.sh` (skip shellcheck if not installed, and say so in the report)
Expected: all cases pass.

- [ ] **Step 5: Check the template with Homebrew** if `brew` is installed: `brew style packaging/homebrew/dustpan.rb`
Expected: no offenses. If `brew style` wants to install its gems and has no network, record that in the report instead.

- [ ] **Step 6: Add the CI step** after "Test release script":

```yaml
      # The cask bump on stubs: no gh login, no network, no brew.
      - name: Test cask bump script
        run: scripts/test-bump-cask.sh
```

- [ ] **Step 7: Commit**

```bash
git add packaging scripts/bump-cask.sh scripts/test-bump-cask.sh .github/workflows/ci.yml
git commit -m "feat: Homebrew cask template and bump-cask script"
```

---

### Task 5: The site and its Pages workflow

**Files:**
- Create: `site/index.html`, `site/ru/index.html`, `site/style.css`, `site/images/*`
- Create: `scripts/site-images.sh`, `scripts/check-site.sh`
- Create: `.github/workflows/pages.yml`
- Modify: `.github/workflows/ci.yml` (a step "Check site" after "Check localization")

**Interfaces:**
- Consumes: snapshot references in `Tests/DustpanTests/__Snapshots__/` (synthetic data), `Sources/Dustpan/Resources/AppIcon.icns`.
- Produces: `site/` as the Pages artifact.

`scripts/site-images.sh` (run by the author or the agent after re-recording snapshots; its output is committed): copies `results-{light,dark}-{en,ru}.png` and `confirm-sheet-{light,dark}-{en,ru}.png` into `site/images/` under the same names, and writes `site/images/icon.png` at 256 px from `AppIcon.icns` with `sips -s format png -Z 256`. Fails if any source is missing.

`scripts/check-site.sh` fails, naming the file and line, when:
- any `site/**/*.html` or `.css` contains `<script`, `@import`, `url(http`, ` on[a-z]+=` (inline handlers), or a `src=`/`href=` to `http:`;
- any `src=` or `<link href=` points to an absolute `https:` URL (images, styles, fonts must be local; plain `<a href="https://…">` links are allowed);
- any relative `src`/`href` target does not exist under `site/`;
- the two pages do not have the same list of `id="…"` values in the same order;
- either page lacks `<html lang="en">` / `<html lang="ru">`, a `<meta name="viewport"`, or a link to the other language.

Page content, both languages, in this order, with these `id`s (texts are the builder's, from README and the main spec, promising nothing beyond the rules):
1. `hero` — icon, "dustpan", the tagline: "Free the disk space your dev tools quietly ate: stale git worktrees, orphan test databases, build caches. Your files never leave your Mac." (ru: the same meaning). Buttons: "Download for macOS" → `https://github.com/Arshev/dustpan/releases/latest`; the command `brew install --cask arshev/tap/dustpan` in a `<code>` block.
2. `screenshot` — `results` image in a `<picture>` with a `(prefers-color-scheme: dark)` source; the page's language picks `-en` or `-ru`.
3. `finds` — Worktrees (merged or not, PR status, unsaved work, idle); Postgres databases (orphans, dump before drop); developer caches (DerivedData, simulators, package caches, artifacts in idle projects); then Junk and Apps.
4. `never` — what dustpan never touches, from the main spec's rules: unpushed commits without confirmation, anything in use by a process, symlinks out, system files, databases without a dump.
5. `honest` — the Trash, Time Machine snapshots, APFS clones.
6. `install` — download and drag to Applications; Homebrew; macOS 14+, Apple Silicon or Intel; Full Disk Access; checking the SHA-256.
7. `privacy` — what goes to the network: PR status through `gh` (can be turned off) and the update check (once a day, can be turned off; only the request itself). Nothing else.
8. `footer` — source on GitHub, MIT, author, language switch.

`style.css`: system font stack starting with `-apple-system`, `max-width: 960px`, light and dark through `prefers-color-scheme`, accent gradient `#1F3A93` → `#2BB3C0`, images `max-width: 100%; height: auto`, readable on a 375 px wide phone.

`pages.yml`:
- `on: push` to `main` with `paths: ['site/**', '.github/workflows/pages.yml']`, plus `workflow_dispatch`.
- `permissions: contents: read, pages: write, id-token: write`; `concurrency: group: pages, cancel-in-progress: false`.
- One job on `ubuntu-latest` with `environment: { name: github-pages, url: ${{ steps.deployment.outputs.page_url }} }`: checkout (the same pinned SHA as `ci.yml`), `actions/configure-pages`, `actions/upload-pages-artifact` with `path: site`, `actions/deploy-pages` with `id: deployment`.
- Pin each action to the commit of its latest release. Look up each SHA read-only, e.g. `gh api repos/actions/deploy-pages/releases/latest --jq .tag_name` then `gh api repos/actions/deploy-pages/commits/<tag> --jq .sha`, and write it as `@<sha> # <tag>`.

- [ ] **Step 1: Write `scripts/check-site.sh`** and a fixture self-test inside it (`check-site.sh --self-test`): writes a temp `site` with one violation per rule and expects each to fail, then a clean pair that passes.

- [ ] **Step 2: Run it to verify it fails**

Run: `scripts/check-site.sh --self-test && scripts/check-site.sh`
Expected: self-test passes; the real check fails because `site/` does not exist.

- [ ] **Step 3: Write `scripts/site-images.sh` and run it**

Run: `scripts/site-images.sh && ls site/images`
Expected: the eight PNGs and `icon.png`.

- [ ] **Step 4: Write the two pages and `style.css`**

- [ ] **Step 5: Run the check and look at the pages**

Run: `scripts/check-site.sh`
Expected: pass. Then open `site/index.html` and `site/ru/index.html` in the built-in browser at desktop width, at 375 px, and in light and dark (`resize_window` with `colorScheme`), and take screenshots for the report. Nothing should overflow horizontally.

- [ ] **Step 6: Write `pages.yml`, add the CI step**

```yaml
      - name: Check site
        run: scripts/check-site.sh --self-test && scripts/check-site.sh
```

Validate the YAML: `ruby -ryaml -e 'YAML.load_file(ARGV[0])' .github/workflows/pages.yml` (or `python3 -c 'import yaml,sys; yaml.safe_load(open(sys.argv[1]))'`, whichever exists).

- [ ] **Step 7: Commit**

```bash
git add site scripts/site-images.sh scripts/check-site.sh .github/workflows/pages.yml .github/workflows/ci.yml
git commit -m "feat: developer site for GitHub Pages"
```

---

### Task 6: Docs: main spec, README, release steps, changelog

**Files:**
- Modify: `docs/superpowers/specs/2026-12-14-dustpan-design.md` (anti-goal on the network, line 57; "What is left to the builder", line 261)
- Modify: `README.md`, `RELEASING.md`, `CHANGELOG.md`

- [ ] **Step 1: Main spec.** Line 57: the network calls are now exactly two: `gh` for PR status (as before), and the update check, one `GET` to `api.github.com` at most once a day at launch with a toggle, plus the menu item; nothing but the request itself is sent; link to `2026-12-17-dustpan-distribution-design.md`. Line 261: replace the Sparkle/Homebrew line with a link to the distribution design and "Sparkle — later, if users ask for it".

- [ ] **Step 2: README.**
   - A link to the site under the title.
   - "Install": Homebrew first (`brew install --cask arshev/tap/dustpan`, `brew upgrade --cask dustpan`), then the existing download steps.
   - A new "Updates and privacy" section: what the update check sends (only the request: GitHub sees the IP address and `User-Agent: dustpan/<version>`), when (once a day at launch, toggle in Settings; "Check for Updates…" in the app menu), and that `gh` for PR status is the only other network use. Fix the sentence that says Postgres uses "nothing over the network" only if it now reads as wrong; it stays true.
   - "Development": `scripts/test-bump-cask.sh`, `scripts/check-site.sh`, `scripts/site-images.sh`.

- [ ] **Step 3: RELEASING.md.**
   - One-time setup, done by the author: create the public repo `Arshev/homebrew-tap` (MIT), copy `packaging/homebrew/dustpan.rb` to `Casks/dustpan.rb` there, push; enable Pages (Settings → Pages → Source: GitHub Actions).
   - After each published release: `scripts/bump-cask.sh <path to the tap clone>`, then the printed `git commit` and `git push`. Before that, re-run `scripts/site-images.sh` if the snapshots changed.

- [ ] **Step 4: CHANGELOG.md.** Add `## Unreleased` above `## 0.1.0`: the update check (daily at launch, toggle, menu item, banner with Download and Hide), the Homebrew cask, the site.

- [ ] **Step 5: Full verification**

Run, in order:
```bash
DUSTPAN_REQUIRE_POSTGRES=1 swift test --enable-code-coverage
scripts/coverage.sh
scripts/check-localization.sh
scripts/check-site.sh --self-test && scripts/check-site.sh
scripts/test-bump-cask.sh
scripts/test-release.sh
scripts/bundle-app.sh && scripts/test-bundle-version.sh && scripts/smoke-launch.sh
```
Expected: all pass; coverage at or above Core 95% and total 85%. The known flaky tests (`DatabaseRemoverTests` "database in use", `strangeNamesRoundTrip`) may need one re-run; note it if so.

- [ ] **Step 6: Commit**

```bash
git add docs/superpowers/specs/2026-12-14-dustpan-design.md README.md RELEASING.md CHANGELOG.md
git commit -m "docs: update check, Homebrew and the site in the spec, README and release steps"
```
