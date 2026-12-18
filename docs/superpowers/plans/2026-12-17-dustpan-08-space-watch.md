# dustpan 08 — Low Disk Space Warning Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An opt-in launchd agent, registered with `SMAppService`, that once an hour checks free space on the home volume and, below a threshold, posts a notification from dustpan; a click opens dustpan and starts a scan.

**Architecture:** The rule ("notify or not") and the one-shot check that reads settings, measures free space, decides and records state are pure code in `DustpanCore/SpaceWatch`, tested with fakes. A new executable target `SpaceWatch` is a thin `main` that wires the live notifier (`UNUserNotificationCenter`) and is bundled as `Contents/MacOS/dustpan-space-watch` next to the agent plist in `Contents/Library/LaunchAgents/`. The app target gets a `SpaceWatchModel` behind two service protocols (agent registration, notification permission), a settings group with an honest status row, and an app delegate that turns a notification click into a scan.

**Tech Stack:** Swift 6 / SwiftPM, SwiftUI, ServiceManagement (`SMAppService`), UserNotifications, Swift Testing, String Catalog (en, ru), bash, Homebrew cask DSL.

**Spec:** `docs/superpowers/specs/2026-12-17-dustpan-space-watch-design.md` (this plan's design), on top of `docs/superpowers/specs/2026-12-14-dustpan-design.md` (main spec). Read both.

## Global Constraints

- macOS 14 minimum, Swift 6 language mode, no third-party dependencies.
- The agent and its helper never delete, move or modify anything on disk except their own `UserDefaults` keys; never touch the network; never walk the disk, run `lsof`, `ps`, `git` or `gh`; never start SwiftUI or the app.
- Off by default. Nothing is registered with the system until the user turns the toggle on; turning it off unregisters.
- Agent: label `io.github.arshev.dustpan.space-watch`, plist `Contents/Library/LaunchAgents/io.github.arshev.dustpan.space-watch.plist`, `BundleProgram` `Contents/MacOS/dustpan-space-watch`, `StartInterval` 3600, `RunAtLoad` true, `ProcessType` `Background`, `LowPriorityIO` true, `Nice` 10, no `KeepAlive`.
- Free space = `FreeSpace.available(at: home)` (the same `statfs`/`f_bavail` the header's "Free: N" uses). 1 GB = 10⁹ bytes. Sizes are formatted with `ByteCountFormatter`, `.file` style, like the rest of the app.
- Threshold: default **20 GB**, range **5…500 GB**, step 5. Reminder interval while still low: **3 hours** (10 800 s).
- `UserDefaults` keys (the app's domain `io.github.arshev.dustpan`): `spaceWatchEnabled` (Bool, default false), `spaceWatchThresholdGB` (Int, default 20), `spaceWatchLastNotified` (Date), `spaceWatchWasLow` (Bool).
- Exact copy (en / ru), all through String Catalogs with `bundle: .module`:
  - Toggle: "Warn when disk space is low" / «Предупреждать, когда мало места».
  - Stepper: "Below \(n) GB" / «Меньше \(n) ГБ».
  - Caption: "Once an hour, a small helper checks free space on your home volume and notifies you. It deletes nothing and sends nothing." / «Раз в час маленький помощник проверяет свободное место на томе с домашней папкой и присылает уведомление. Он ничего не удаляет и ничего не отправляет.»
  - Status rows: "Allow dustpan in System Settings → Login Items" / «Разрешите dustpan в Системных настройках → Объекты входа»; "Notifications for dustpan are off in System Settings" / «Уведомления dustpan выключены в Системных настройках»; "Not available in this build" / «Недоступно в этой сборке». Button on the first two: "Open System Settings" / «Открыть Системные настройки».
  - Notification title: "Low disk space" / «Мало места на диске». Body: "Free: \(free), less than \(threshold). Open dustpan to see what you can free." / «Свободно \(free) — меньше \(threshold). Откройте dustpan, чтобы увидеть, что можно освободить.» No sound. One notification identifier, `space-watch.low`, so a new one replaces the old.
- Tests never register a real agent, never post or authorize real notifications, never touch the real `UserDefaults.standard` domain, real Postgres, the real Trash, home or `/Applications`.
- The agent does not push, publish, edit the tap, or touch certificates, the keychain, notary profiles or tokens. `release.sh` only with `--dry-run`. Ad-hoc signing (`codesign --sign -`) uses no keychain and is allowed for local checks.
- Anything that shows a system prompt or registers something on this Mac (the Task 3 probe) runs only after the user agrees in chat, and is undone afterwards.
- Coverage gate stays: Core ≥95%, total ≥85% (`scripts/coverage.sh`).
- Existing snapshot references stay byte-identical except `settings-*` (re-recorded on purpose in Task 4).

## Review Focus

1. **Odd stored threshold.** `spaceWatchThresholdGB` is missing, 0, negative, 10 000, or a string (the user ran `defaults write`): the helper and the settings use the clamped value (missing or wrong type → 20, out of range → nearest bound), never notify on every run and never crash. (Task 1, `thresholdIsClampedAndDefaulted`.)
2. **Clock moved backwards.** `spaceWatchLastNotified` lies in the future: a still-low disk notifies instead of never again. (Task 1, `futureLastNotifiedIsDue`.)
3. **Permission denied.** Posting fails because notifications are off: nothing is recorded as notified, the next run tries again, the helper exits 0. (Task 1, `failedPostRecordsNothing`.)
4. **Turned off behind dustpan's back.** The user switches the background item off in System Settings (status `notRegistered`) while `spaceWatchEnabled` is true: settings show the toggle off and the flag is cleared, so a stale run exits at once; dustpan does not register again by itself. (Task 4, `systemSideOffWins`; Task 1, `disabledExitsBeforeMeasuring`.)
5. **Click while busy.** A notification click arrives during a scan or a cleanup: no second scan starts, the window just comes forward; during idle or results a scan starts. (Task 5, `clickWhileBusyDoesNotRescan`.)

Also pinned: free space exactly at the threshold is not low (Task 1); the threshold rising above current free space notifies on the next run (Task 1).

---

### Task 1: The rule and the one-shot check (DustpanCore)

**Files:**
- Create: `Sources/DustpanCore/SpaceWatch/SpaceWatch.swift`
- Test: `Tests/DustpanCoreTests/SpaceWatchTests.swift`

**Interfaces:**
- Produces:
  - `public enum SpaceWatchKey { static let enabled = "spaceWatchEnabled", thresholdGB = "spaceWatchThresholdGB", lastNotified = "spaceWatchLastNotified", wasLow = "spaceWatchWasLow" }` (all `public static let … : String`).
  - `public enum SpaceWatchThreshold { public static let defaultGB = 20; public static let range = 5...500; public static let step = 5; public static func clampedGB(_ stored: Any?) -> Int; public static func bytes(gb: Int) -> Int64 }` — `bytes` is `gb * 1_000_000_000`.
  - `public struct SpaceWatchState: Equatable, Sendable { public var wasLow: Bool; public var lastNotified: Date? }`.
  - `public enum SpaceWatchRule { public static let reminderInterval: TimeInterval = 10_800; public static func decide(free: Int64, threshold: Int64, state: SpaceWatchState, now: Date) -> (notify: Bool, state: SpaceWatchState) }`.
  - `public protocol SpaceWatchNotifying: Sendable { func post(free: Int64, threshold: Int64) async throws }`.
  - `public enum SpaceWatchOutcome: Equatable, Sendable { case disabled, unreadable, enough, quiet, notified, postFailed }`.
  - `public enum SpaceWatch { public static func run(defaults: UserDefaults, freeSpace: @Sendable () throws -> Int64, notifier: any SpaceWatchNotifying, now: Date) async -> SpaceWatchOutcome }`.

- [ ] **Step 1: Write the failing tests** in `SpaceWatchTests.swift` (Swift Testing; `UserDefaults(suiteName: "dustpan-tests-\(UUID())")!` per test, removed afterwards; a `FakeNotifier` actor recording posts and optionally throwing). `GB = 1_000_000_000`, `t0 = Date(timeIntervalSince1970: 1_800_000_000)`.

```swift
@Test func lowAfterEnoughNotifies() {
    let r = SpaceWatchRule.decide(free: 14 * GB, threshold: 20 * GB, state: .init(wasLow: false, lastNotified: nil), now: t0)
    #expect(r.notify && r.state == .init(wasLow: true, lastNotified: t0))
}
@Test func exactlyAtThresholdIsEnough() {
    let r = SpaceWatchRule.decide(free: 20 * GB, threshold: 20 * GB, state: .init(wasLow: true, lastNotified: t0), now: t0)
    #expect(!r.notify && r.state == .init(wasLow: false, lastNotified: t0))
}
@Test func stillLowWithinThreeHoursIsQuiet()   // wasLow, lastNotified t0, now t0 + 10_799 → notify false, state unchanged
@Test func stillLowAfterThreeHoursReminds()    // now t0 + 10_800 → notify true, lastNotified = now
@Test func futureLastNotifiedIsDue()           // lastNotified t0 + 86_400, now t0, still low → notify true
@Test func recoveryRearms()                    // low → enough (wasLow false) → low again 1 min later → notify true
@Test func thresholdIsClampedAndDefaulted() {
    #expect(SpaceWatchThreshold.clampedGB(nil) == 20)
    #expect(SpaceWatchThreshold.clampedGB("50") == 20)
    #expect(SpaceWatchThreshold.clampedGB(0) == 5)
    #expect(SpaceWatchThreshold.clampedGB(-3) == 5)
    #expect(SpaceWatchThreshold.clampedGB(10_000) == 500)
    #expect(SpaceWatchThreshold.clampedGB(35) == 35)
}
@Test func disabledExitsBeforeMeasuring()      // enabled missing or false → .disabled; freeSpace closure never called (it records a call); no post
@Test func unreadableFreeSpaceIsSilent()       // freeSpace throws → .unreadable; no post; stored state untouched
@Test func runNotifiesAndRecords()             // enabled, threshold 20, free 14 GB → .notified; one post (14 GB, 20 GB); wasLow true, lastNotified t0 stored
@Test func failedPostRecordsNothing()          // notifier throws → .postFailed; lastNotified and wasLow keep their previous stored values
@Test func runUsesClampedThreshold()           // stored threshold 0 → threshold 5 GB used: free 6 GB → .enough, no post
@Test func raisedThresholdNotifiesNextRun()    // stored state wasLow false; threshold changed 20 → 50; free 30 GB → .notified
```

- [ ] **Step 2: Run them to verify they fail**

Run: `swift test --filter SpaceWatchTests`
Expected: FAIL, `SpaceWatchRule` and friends not defined.

- [ ] **Step 3: Implement `SpaceWatch.swift`**

`decide`: free ≥ threshold → `(false, wasLow: false, lastNotified unchanged)`; free < threshold and not `wasLow` → notify; free < threshold and `wasLow` → notify when `lastNotified` is nil, in the future, or `now - lastNotified ≥ reminderInterval`. On notify the new state is `wasLow: true, lastNotified: now`; on a quiet low run `wasLow: true`, `lastNotified` unchanged.
`run`: read `enabled` (`defaults.bool`), return `.disabled` first; measure; read state and clamped threshold; decide; when notify, `try await notifier.post`, and only on success write `wasLow` and `lastNotified`; on a non-notify result write `wasLow` (so recovery re-arms). `clampedGB` accepts only `Int` (and `NSNumber` that is not a Bool), anything else → default.

- [ ] **Step 4: Run them to verify they pass**

Run: `swift test --filter SpaceWatchTests`
Expected: PASS, 13 tests.

- [ ] **Step 5: Commit**

```bash
git add Sources/DustpanCore/SpaceWatch Tests/DustpanCoreTests/SpaceWatchTests.swift
git commit -m "feat(core): space watch rule and one-shot check"
```

### Task 2: The helper executable and the bundle

**Files:**
- Modify: `Package.swift` (new `.executableTarget(name: "SpaceWatch", dependencies: ["DustpanCore"], resources: [.process("Resources")])`)
- Create: `Sources/SpaceWatch/main.swift`, `Sources/SpaceWatch/LiveNotifier.swift`, `Sources/SpaceWatch/Resources/Localizable.xcstrings`
- Create: `packaging/launchd/io.github.arshev.dustpan.space-watch.plist`
- Modify: `scripts/bundle-app.sh`, `scripts/smoke-launch.sh`, `scripts/check-localization.sh`, `Tests/DustpanTests/LocalizationKeysTests.swift`
- Create: `scripts/test-bundle-layout.sh`; Modify: `.github/workflows/ci.yml` (run it after `bundle-app.sh`)

**Interfaces:**
- Consumes: `SpaceWatch.run`, `SpaceWatchNotifying` (Task 1).
- Produces: `build/dustpan.app/Contents/MacOS/dustpan-space-watch`, `build/dustpan.app/Contents/Resources/dustpan_SpaceWatch.bundle`, `build/dustpan.app/Contents/Library/LaunchAgents/io.github.arshev.dustpan.space-watch.plist`.

- [ ] **Step 1: Write the failing layout check** `scripts/test-bundle-layout.sh`: given `build/dustpan.app`, it fails unless the three paths above exist, `dustpan-space-watch` is executable and universal (`lipo -archs` has `arm64` and `x86_64`), and `plutil -extract` on the plist gives exactly the Global Constraints values (`Label`, `BundleProgram`, `StartInterval` 3600, `RunAtLoad` true, `ProcessType` Background, `LowPriorityIO` true, `Nice` 10) and no `KeepAlive` key. It prints `ok`/`FAIL` lines like `test-bundle-version.sh`.

- [ ] **Step 2: Run it to verify it fails**

Run: `scripts/bundle-app.sh && scripts/test-bundle-layout.sh`
Expected: FAIL lines for the helper, its resource bundle and the plist.

- [ ] **Step 3: Implement**
  - `LiveNotifier: SpaceWatchNotifying` posts a `UNNotificationRequest` with identifier `space-watch.low`, title and body from the copy above (`String(localized:bundle: .module)`), sizes via `ByteCountFormatter` `.file`, `sound = nil`. It does not request authorization (the app does that when the toggle is turned on).
  - `main.swift`: `await SpaceWatch.run(defaults: .standard, freeSpace: { try FreeSpace.available(at: .homeDirectory) }, notifier: LiveNotifier(), now: Date())`, then `exit(0)` for every outcome.
  - The plist file with exactly the Global Constraints keys.
  - `bundle-app.sh` copies `$bin_dir/SpaceWatch` to `Contents/MacOS/dustpan-space-watch`, `$bin_dir/dustpan_SpaceWatch.bundle` to `Contents/Resources/`, and the plist to `Contents/Library/LaunchAgents/`.
  - `check-localization.sh` and `LocalizationKeysTests` cover `Sources/SpaceWatch` against its own catalog, the same way they cover `Sources/Dustpan`.
  - `smoke-launch.sh` also runs `Contents/MacOS/dustpan-space-watch -spaceWatchEnabled '<false/>'` (argument domain, as with `-checkForUpdates`) and requires exit 0 within 5 s; with the flag off it posts nothing.

- [ ] **Step 4: Run checks to verify they pass**

Run: `swift test && scripts/check-localization.sh && scripts/bundle-app.sh && scripts/test-bundle-layout.sh && scripts/smoke-launch.sh`
Expected: all pass; `test-bundle-layout.sh` prints only `ok` lines.

- [ ] **Step 5: Commit**

```bash
git add Package.swift Sources/SpaceWatch packaging/launchd scripts .github/workflows/ci.yml Tests/DustpanTests/LocalizationKeysTests.swift
git commit -m "feat: space watch helper and launch agent in the app bundle"
```

### Task 3: Probe the bet on a real bundle (controller, with the user)

Not a subagent task. Ask the user first, in one message: this shows a notification permission prompt from dustpan and registers a background item on this Mac, both undone at the end. Run only after a yes.

**Files:** none committed. The probe lives in the scratchpad.

- [ ] **Step 1:** Write `probe.swift` in the scratchpad: `print(Bundle.main.bundleIdentifier ?? "nil")`; then by argument: `notify` requests authorization and posts a test notification (identifier `space-watch.probe`, title "dustpan probe"); `register` / `status` / `unregister` call `SMAppService.agent(plistName: "io.github.arshev.dustpan.space-watch.plist")` and print `status`.
- [ ] **Step 2:** `scripts/bundle-app.sh`; compile the probe with `swiftc` into `build/dustpan.app/Contents/MacOS/probe`; `codesign --force --sign - build/dustpan.app/Contents/MacOS/dustpan-space-watch build/dustpan.app/Contents/MacOS/probe` then `codesign --force --sign - build/dustpan.app`.
- [ ] **Step 3:** Run `probe` (no argument). Pass: prints `io.github.arshev.dustpan`.
- [ ] **Step 4:** Run `probe notify`. The user confirms: the prompt and the notification name dustpan and show its icon; clicking the notification launches dustpan.
- [ ] **Step 5:** Run `probe register`, then `probe status` (expect `enabled` or `requiresApproval`), check `launchctl print gui/$(id -u)/io.github.arshev.dustpan.space-watch` shows the job, then `probe unregister` and `probe status` (expect `notRegistered`). Remove the probe from the bundle; tell the user how to reset the notification permission (System Settings → Notifications → dustpan) if they want it gone.
- [ ] **Step 6: Branch.** All pass → record `Ruling: bare helper works` in the ledger and go on. Any fail with ad-hoc signing → ask the user to repeat Steps 3–5 on a Developer ID–signed copy (the user signs it; the agent never touches the identity). Still failing → stop and amend Tasks 2, 4, 6 for the design's fallback (a nested `LSUIElement` helper app `io.github.arshev.dustpan.space-watch`), then show the amendment to the user before continuing.

### Task 4: Settings: toggle, threshold and status row

**Files:**
- Create: `Sources/Dustpan/SpaceWatchModel.swift`
- Modify: `Sources/Dustpan/DustpanApp.swift` (`SettingsView`), `Sources/Dustpan/AppModel.swift` (`SettingsKey` gains `spaceWatchEnabled`, `spaceWatchThresholdGB` aliases of `SpaceWatchKey`), `Sources/Dustpan/Resources/Localizable.xcstrings`
- Test: `Tests/DustpanTests/SpaceWatchModelTests.swift`, `Tests/DustpanTests/Support/Fakes.swift`, `Tests/DustpanTests/ScreenSnapshotTests.swift`, `Tests/DustpanTests/__Snapshots__/` (re-record `settings-*`, add `settings-space-watch-*`)

**Interfaces:**
- Consumes: `SpaceWatchKey`, `SpaceWatchThreshold` (Task 1).
- Produces:
  - `enum AgentStatus: Sendable { case notRegistered, enabled, requiresApproval, notFound }`
  - `protocol SpaceWatchAgent: Sendable { func status() -> AgentStatus; func register() throws; func unregister() async throws; func openLoginItems() }` — live: `LiveSpaceWatchAgent` over `SMAppService.agent(plistName: "io.github.arshev.dustpan.space-watch.plist")`.
  - `enum NotificationAuthorization: Sendable { case notDetermined, denied, allowed }`
  - `protocol NotificationPermission: Sendable { func status() async -> NotificationAuthorization; func request() async -> Bool; func openSettings() }` — live: `LiveNotificationPermission` over `UNUserNotificationCenter`; `openSettings` opens `x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=io.github.arshev.dustpan`.
  - `@MainActor @Observable final class SpaceWatchModel { enum Problem: Equatable { case needsApproval, notificationsOff, unavailable }; private(set) var isOn: Bool; private(set) var problem: Problem?; var thresholdGB: Int { get set }; init(agent:permission:defaults:); func setOn(_ on: Bool) async; func refresh() async }`
  - `SettingsView(spaceWatch: SpaceWatchModel)`.

- [ ] **Step 1: Write the failing model tests** (fakes `FakeSpaceWatchAgent`, `FakeNotificationPermission` in `Fakes.swift`, recording calls; test defaults suite per test):

```swift
@Test func offByDefault()              // fresh defaults → isOn false, problem nil, no agent calls
@Test func turningOnRegistersThenAsks() // setOn(true): register called once, then request(); enabled flag true; isOn true
@Test func registerFailureIsUnavailable() // register throws → isOn false, flag false, problem .unavailable, request() not called
@Test func requiresApprovalShowsRow()  // after setOn(true) status .requiresApproval → isOn true, problem .needsApproval
@Test func deniedShowsRow()            // status .enabled, permission .denied → problem .notificationsOff
@Test func turningOffUnregisters()     // setOn(false): unregister called, flag false, problem nil
@Test func systemSideOffWins()         // flag true, status .notRegistered, refresh() → isOn false, flag false, register NOT called
@Test func thresholdIsClampedOnReadAndWrite() // stored 0 → thresholdGB 5; set 1000 → stored 500; set 37 → stored 35 (step 5, nearest down)
```

- [ ] **Step 2: Run them to verify they fail**

Run: `swift test --filter SpaceWatchModelTests`
Expected: FAIL, `SpaceWatchModel` not defined.

- [ ] **Step 3: Implement `SpaceWatchModel` and the live services.** `refresh()` reads the agent status and the permission: `isOn` = flag && status ∈ {enabled, requiresApproval}; status notRegistered/notFound with the flag on clears the flag; `problem` = `.needsApproval` for requiresApproval, else `.notificationsOff` when on and permission is denied. `setOn(true)` sets the flag, calls `register()`, on throw clears the flag and sets `.unavailable`; otherwise calls `request()` when permission is notDetermined, then `refresh()`.

- [ ] **Step 4: Add the settings group** in `SettingsView`, under the updates toggle: the toggle with the caption (same layout as the updates toggle), a `Stepper(value:in:step:)` "Below \(n) GB" over `SpaceWatchThreshold.range` step 5, disabled while off, and the status row (secondary text, with "Open System Settings" calling `openLoginItems()` or `openSettings()`). `.task { await model.refresh() }` and a refresh on `NSApplication.didBecomeActiveNotification`. `DustpanApp`'s `Settings` scene passes a live model. Add the strings (en, ru) from Global Constraints.

- [ ] **Step 5: Snapshots.** Re-record `settings-*` (new height fits the group). Add `settings-space-watch-{needs-approval,notifications-off,unavailable}-*` with fakes, light/dark × en/ru. Look at one light-ru and one dark-en PNG yourself before committing.

Run: `DUSTPAN_RECORD_SNAPSHOTS=1 swift test --filter ScreenSnapshotTests`, then `swift test`
Expected: second run PASS; `git status` shows only the `settings*` references changed or added.

- [ ] **Step 6: Commit**

```bash
git add Sources/Dustpan Tests/DustpanTests
git commit -m "feat(app): low disk space warning settings with an honest status row"
```

### Task 5: Notification click starts a scan

**Files:**
- Create: `Sources/Dustpan/AppDelegate.swift`
- Modify: `Sources/Dustpan/DustpanApp.swift`, `Sources/Dustpan/AppModel.swift`
- Test: `Tests/DustpanTests/AppModelTests.swift`

**Interfaces:**
- Consumes: `AppModel.scan()`, `AppModel.phase`.
- Produces: `AppModel.scanFromNotification() async` — starts `scan()` when `phase` is `.idle` or `.results`, does nothing during `.scanning` or `.cleaning`; `final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate` with `var onSpaceWatchClick: (@MainActor () -> Void)?`.

- [ ] **Step 1: Write the failing tests** in `AppModelTests.swift`:

```swift
@Test func clickWhenIdleScans()          // phase .idle → scanFromNotification() → the fake scanner was called once
@Test func clickOnResultsRescans()       // phase .results → scanner called once more
@Test func clickWhileBusyDoesNotRescan() // phase .scanning and .cleaning → scanner not called
```

- [ ] **Step 2: Run them to verify they fail**

Run: `swift test --filter AppModelTests`
Expected: FAIL, `scanFromNotification` not defined.

- [ ] **Step 3: Implement.** `AppDelegate` sets itself as `UNUserNotificationCenter.current().delegate` in `applicationWillFinishLaunching` (so a click that launches the app is delivered); `didReceive` with identifier `space-watch.low` brings the main window forward and calls `onSpaceWatchClick`, queuing it until the window's `.task` installs the handler; `willPresent` returns `[.banner, .list]`. `DustpanApp` uses `@NSApplicationDelegateAdaptor` and installs `onSpaceWatchClick = { Task { await model.scanFromNotification() } }` in the window's `.task`. Tests do not instantiate `AppDelegate`'s notification wiring.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/Dustpan Tests/DustpanTests/AppModelTests.swift
git commit -m "feat(app): a click on the low space notification opens dustpan and scans"
```

### Task 6: Signing, cask and release steps

**Files:**
- Modify: `scripts/release.sh`, `scripts/test-release.sh`, `packaging/homebrew/dustpan.rb`, `scripts/test-bump-cask.sh` (only if its fixtures copy the template), `RELEASING.md`

- [ ] **Step 1: Write the failing expectations** in `test-release.sh`: the logged sequence has `codesign --force --options runtime --timestamp --sign <id> build/dustpan.app/Contents/MacOS/dustpan-space-watch` before `codesign --force --options runtime --timestamp --sign <id> build/dustpan.app`, for both the real identity and the dry-run `-` cases; no `--deep` anywhere (`expect_not_logged "--deep"`).

- [ ] **Step 2: Run to verify it fails**

Run: `scripts/test-release.sh`
Expected: FAIL on the helper signing line.

- [ ] **Step 3: Implement.** `sign()` signs the helper first, then the app, then verifies the app with `--strict`. Cask template: add `uninstall launchctl: "io.github.arshev.dustpan.space-watch"` (before `zap`); `brew style` on the template passes. `RELEASING.md`: in "Every release", step "if this release first ships the space watch, copy `packaging/homebrew/dustpan.rb` over the tap's `Casks/dustpan.rb` before running `bump-cask.sh`" (bump-cask only rewrites version and sha256), and the manual checklist below.

Manual checklist (in `RELEASING.md`, for the user on the signed build before publishing): turn the toggle on → system notice about the background item, permission prompt; lower the threshold above current free space → within a minute of re-enabling (RunAtLoad) a dustpan notification arrives, no sound; click it → dustpan opens and scans; turn the toggle off → `launchctl print gui/$(id -u)/io.github.arshev.dustpan.space-watch` finds nothing; turn it on, then delete the app and empty the Trash → no dustpan process, no notifications.

- [ ] **Step 4: Run to verify it passes**

Run: `scripts/test-release.sh && scripts/test-bump-cask.sh && brew style packaging/homebrew/dustpan.rb`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add scripts packaging/homebrew/dustpan.rb RELEASING.md
git commit -m "build: sign the space watch helper, unload it on brew uninstall, release steps"
```

### Task 7: Docs and site

**Files:**
- Modify: `docs/superpowers/specs/2026-12-14-dustpan-design.md`, `README.md`, `site/index.html`, `site/ru/index.html`, `CHANGELOG.md`

- [ ] **Step 1:** Main spec: the non-goals line about background daemons becomes "Автоочистка по расписанию, постоянно работающие фоновые процессы, иконка в строке меню. Предупреждение о нехватке места — включаемый агент launchd, см. `2026-12-17-dustpan-space-watch-design.md`."; "Что остаётся строителю" gets a line linking the design. The network anti-goal is unchanged.
- [ ] **Step 2:** README "Updates and privacy" and the site's privacy section (en and ru, same ids): one sentence — the low space warning is off by default; when on, a helper checks free space hourly, deletes nothing and sends nothing. `CHANGELOG.md` `## Unreleased`: one line.
- [ ] **Step 3: Verify**

Run: `scripts/check-site.sh --self-test && scripts/check-site.sh && scripts/check-localization.sh`
Expected: pass.

- [ ] **Step 4: Commit**

```bash
git add docs/superpowers/specs/2026-12-14-dustpan-design.md README.md site CHANGELOG.md
git commit -m "docs: low disk space warning in the spec, README, site and changelog"
```

### Final check

Run: `DUSTPAN_REQUIRE_POSTGRES=1 swift test && scripts/coverage.sh && scripts/check-localization.sh && scripts/bundle-app.sh && scripts/test-bundle-layout.sh && scripts/smoke-launch.sh && scripts/test-release.sh && scripts/test-bump-cask.sh`
Expected: all pass (known flaky: DatabaseRemoverTests "database in use", strangeNamesRoundTrip).
