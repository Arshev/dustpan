import Foundation
import Testing

@testable import DustpanCore

struct HomeScannerTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static func daysAgo(_ days: Double) -> Date { now.addingTimeInterval(-days * 86400) }

    func scan(_ home: TempHome, usage: UsageSnapshot = UsageSnapshot(paths: [])) -> HomeScanResult {
        HomeScanner(home: home.url, now: { Self.now }).scan(usage: usage)
    }

    func item(_ result: HomeScanResult, _ group: FileGroup, _ title: String) -> FileItem? {
        result.items.first { $0.group == group && $0.title == title }
    }

    @Test func derivedDataIsOneItemPreselected() throws {
        let home = try TempHome()
        try home.make("Library/Developer/Xcode/DerivedData/App-abc/Build/a.o")
        try home.make("Library/Developer/Xcode/DerivedData/Other-xyz/b.o")
        let result = scan(home)
        let items = result.items.filter { $0.group == .xcodeDerivedData }
        #expect(items.count == 1)
        let derived = try #require(items.first)
        #expect(derived.title == "DerivedData")
        #expect(derived.preselected && derived.selectable)
        #expect(derived.action == .trash)
        #expect(derived.size > 0)
        #expect(derived.id == home.url.appending(path: "Library/Developer/Xcode/DerivedData"))
        #expect(derived.allowedRoot == home.url.appending(path: "Library/Developer/Xcode"))
    }

    @Test func upperBoundSizeIsCarried() throws {
        let home = try TempHome()
        try home.make("Library/Developer/Xcode/DerivedData/App-abc/Build/a.o")
        let entry = BulkEntry(
            name: "a.o", type: fsobj_type_t(VREG.rawValue), fileID: 7, linkCount: 1, allocated: 8192,
            cloneID: nil, cloneRefcount: nil)
        let sizer = SizeCalculator(
            volumeSupportsCloning: { _ in true }, readEntries: { _ in (device: 1, entries: [entry]) })
        let result = HomeScanner(home: home.url, sizer: sizer, now: { Self.now }).scan(usage: UsageSnapshot(paths: []))
        let derived = try #require(item(result, .xcodeDerivedData, "DerivedData"))
        #expect(derived.size == 8192)
        #expect(derived.sizeIsUpperBound)
        // An exact size stays exact.
        let exact = try #require(item(scan(home), .xcodeDerivedData, "DerivedData"))
        #expect(!exact.sizeIsUpperBound)
    }

    @Test func archivesShownNotPreselected() throws {
        let home = try TempHome()
        try home.make("Library/Developer/Xcode/Archives/2026-01-01/App.xcarchive/x")
        let archives = try #require(item(scan(home), .xcodeArchives, "Archives"))
        #expect(!archives.preselected)
        #expect(archives.selectable)
    }

    @Test func deviceSupportChildrenNeverPreselected() throws {
        let home = try TempHome()
        try home.make("Library/Developer/Xcode/iOS DeviceSupport/17.0/x")
        let support = try #require(item(scan(home), .xcodeDeviceSupport, "17.0"))
        #expect(!support.preselected)
        #expect(support.allowedRoot == home.url.appending(path: "Library/Developer/Xcode/iOS DeviceSupport"))
    }

    @Test func libraryCachesChildrenExceptApple() throws {
        let home = try TempHome()
        try home.make("Library/Caches/com.apple.foo/a")
        try home.make("Library/Caches/org.example.app/a")
        let result = scan(home)
        let apple = try #require(item(result, .appCaches, "com.apple.foo"))
        #expect(apple.badges.contains(.system))
        #expect(!apple.preselected)
        let other = try #require(item(result, .appCaches, "org.example.app"))
        #expect(other.preselected)
        #expect(!other.badges.contains(.system))
        #expect(other.allowedRoot == home.url.appending(path: "Library/Caches"))
    }

    /// Caches macOS itself writes under names without the `com.apple.` prefix are system caches too.
    @Test func knownAppleCachesWithoutPrefixAreSystem() throws {
        let home = try TempHome()
        let apple = ["CloudKit", "GeoServices", "GameKit", "PassKit", "FamilyCircle", "TemporaryItems", "Metadata", "SiriTTS"]
        for name in apple { try home.make("Library/Caches/\(name)/a") }
        try home.make("Library/Caches/org.example.app/a")
        try home.make("Library/Caches/cloudkit-sample-tool/a")
        let result = scan(home)
        for name in apple {
            let cache = try #require(item(result, .appCaches, name))
            #expect(cache.badges == [.system] && !cache.preselected && cache.selectable, "\(name)")
        }
        #expect(try #require(item(result, .appCaches, "org.example.app")).preselected)
        #expect(try #require(item(result, .appCaches, "cloudkit-sample-tool")).preselected)
    }

    /// Browsers for test runners are not downloaded again by themselves: tests fail until a manual install.
    @Test func testRunnerBrowsersAreNotPreselected() throws {
        let home = try TempHome()
        try home.make(".cache/ms-playwright/chromium-1/a")
        try home.make(".cache/puppeteer/chrome/a")
        try home.make("Library/Caches/ms-playwright/webkit-1/a")
        try home.make(".cache/pre-commit/a")
        let result = scan(home)
        for found in [
            item(result, .userCaches, "ms-playwright"), item(result, .userCaches, "puppeteer"),
            item(result, .packageCaches, "ms-playwright"),
        ] {
            let browsers = try #require(found)
            #expect(browsers.badges == [.keepsAppsWorking] && !browsers.preselected && browsers.selectable)
        }
        #expect(try #require(item(result, .userCaches, "pre-commit")).preselected)
    }

    @Test func exactRuleClaimsPath() throws {
        let home = try TempHome()
        try home.make("Library/Caches/Homebrew/x")
        try home.make(".cache/uv/y")
        try home.make(".cache/other/z")
        let result = scan(home)
        #expect(result.items.filter { $0.title == "Homebrew" }.map(\.group) == [.packageCaches])
        #expect(result.items.filter { $0.title == "uv" }.map(\.group) == [.packageCaches])
        #expect(item(result, .userCaches, "other") != nil)
        #expect(item(result, .appCaches, "Homebrew") == nil)
        #expect(item(result, .userCaches, "uv") == nil)
    }

    @Test func exactWinsEvenWhenListedAfterTheGeneralRule() throws {
        let home = try TempHome()
        try home.make(".cache/uv/y")
        let rules = [
            HomeRule(group: .userCaches, kind: .children(".cache"), preselect: .never),
            HomeRule(group: .packageCaches, kind: .exact(".cache/uv"), preselect: .always),
        ]
        let result = HomeScanner(home: home.url, rules: rules, now: { Self.now }).scan(usage: UsageSnapshot(paths: []))
        #expect(result.items.map(\.group) == [.packageCaches])
    }

    @Test func userCachesAllowlist() throws {
        let home = try TempHome()
        try home.make(".cache/pre-commit/a")
        try home.make(".cache/unknown-tool/a")
        try home.make(".cache/huggingface/a")
        let result = scan(home)
        #expect(try #require(item(result, .userCaches, "pre-commit")).preselected)
        let unknown = try #require(item(result, .userCaches, "unknown-tool"))
        #expect(!unknown.preselected && unknown.badges.isEmpty)
        let hf = try #require(item(result, .userCaches, "huggingface"))
        #expect(hf.badges.contains(.keepsAppsWorking))
        #expect(!hf.preselected)
    }

    @Test func keepsAppsWorkingBeatsAllowlist() throws {
        let home = try TempHome()
        try home.make(".cache/both/a")
        let rule = HomeRule(
            group: .userCaches, kind: .children(".cache"), preselect: .allowlist(["both"]),
            keepsAppsWorking: ["both"])
        let result = HomeScanner(home: home.url, rules: [rule], now: { Self.now }).scan(usage: UsageSnapshot(paths: []))
        let both = try #require(item(result, .userCaches, "both"))
        #expect(both.badges.contains(.keepsAppsWorking))
        #expect(!both.preselected)
    }

    @Test func logsByNewestFile() throws {
        let home = try TempHome()
        try home.make("Library/Logs/Mixed/old.log", modified: Self.daysAgo(60))
        try home.make("Library/Logs/Mixed/new.log", modified: Self.daysAgo(2))
        try home.make("Library/Logs/Stale/a.log", modified: Self.daysAgo(40))
        try home.make("Library/Logs/Stale/b.log", modified: Self.daysAgo(30))
        let result = scan(home)
        let mixed = try #require(item(result, .logs, "Mixed"))
        #expect(mixed.badges.contains(.recent(days: 2)))
        #expect(!mixed.preselected)
        let stale = try #require(item(result, .logs, "Stale"))
        #expect(stale.preselected)
        #expect(stale.badges.isEmpty)
    }

    @Test func installersOnlyDmgPkgTopLevel() throws {
        let home = try TempHome()
        try home.make("Downloads/old.dmg", added: Self.daysAgo(20))
        try home.make("Downloads/new.pkg", added: Self.daysAgo(3))
        try home.make("Downloads/dump.sql", added: Self.daysAgo(100))
        try home.make("Downloads/sub/x.dmg", added: Self.daysAgo(100))
        // Not regular files: a folder named like an installer, and a FIFO.
        try home.make("Downloads/folder.dmg/inner.bin", added: Self.daysAgo(100))
        #expect(mkfifo(home.path("Downloads/pipe.pkg").path(percentEncoded: false), 0o600) == 0)
        let result = scan(home)
        #expect(Set(result.items.filter { $0.group == .installers }.map(\.title)) == ["old.dmg", "new.pkg"])
        let old = try #require(item(result, .installers, "old.dmg"))
        #expect(old.preselected)
        #expect(old.allowedRoot == home.url.appending(path: "Downloads"))
        let new = try #require(item(result, .installers, "new.pkg"))
        #expect(!new.preselected)
        #expect(new.badges.contains(.recent(days: 3)))
    }

    @Test func symlinkIsSkipped() throws {
        let home = try TempHome()
        let outside = try TempHome()
        try outside.make("big/file", size: 100_000)
        try home.make("Library/Caches/real/a")
        try home.symlink("Library/Caches/link", to: outside.url.appending(path: "big"))
        let result = scan(home)
        #expect(item(result, .appCaches, "link") == nil)
        #expect(item(result, .appCaches, "real") != nil)
        #expect(!result.items.contains { $0.id.path.hasPrefix(outside.url.path) })
    }

    @Test func symlinkedExactRuleIsSkipped() throws {
        let home = try TempHome()
        let outside = try TempHome()
        try outside.make("dd/file")
        try home.folder("Library/Developer/Xcode")
        try home.symlink("Library/Developer/Xcode/DerivedData", to: outside.url.appending(path: "dd"))
        #expect(scan(home).items.isEmpty)
    }

    @Test func inUseChildNotSelectable() throws {
        let home = try TempHome()
        let file = try home.make("Library/Caches/org.example.app/file")
        try home.make("Library/Caches/org.example.idle/file")
        let usage = UsageSnapshot(paths: [file.path(percentEncoded: false)])
        let result = scan(home, usage: usage)
        let busy = try #require(item(result, .appCaches, "org.example.app"))
        #expect(busy.badges.contains(.inUse))
        #expect(!busy.selectable && !busy.preselected)
        #expect(try #require(item(result, .appCaches, "org.example.idle")).preselected)
    }

    @Test func probeFailureMakesEverythingBusy() throws {
        let home = try TempHome()
        try home.make("Library/Caches/org.example.app/file")
        let result = scan(home, usage: .everythingInUse)
        let busy = try #require(item(result, .appCaches, "org.example.app"))
        #expect(busy.badges.contains(.inUse) && !busy.selectable && !busy.preselected)
    }

    @Test func containerCaches() throws {
        let home = try TempHome()
        try home.make("Library/Containers/org.example.sandboxed/Data/Library/Caches/blob")
        try home.folder("Library/Containers/org.example.empty/Data/Library/Caches")
        try home.folder("Library/Containers/org.example.nocaches/Data")
        let result = scan(home)
        let caches = result.items.filter { $0.group == .containerCaches }
        #expect(caches.map(\.title) == ["org.example.sandboxed"])
        #expect(caches.first?.allowedRoot == home.url.appending(path: "Library/Containers/org.example.sandboxed/Data/Library"))
        #expect(caches.first?.preselected == true)
        #expect(result.skipped.isEmpty)
    }

    /// While macOS asks about other apps' data, `Containers` is not opened at all: no item, no gap, no access note.
    @Test func pendingAppDataSkipsContainerCaches() throws {
        try #require(getuid() != 0)
        let home = try TempHome()
        try home.make("Library/Containers/x.y.z/Data/Library/Caches/blob", size: 64 * 1024)
        try home.make("Library/Caches/org.example.app/a")
        let scanner = HomeScanner(home: home.url, now: { Self.now })
        #expect(scanner.scan(usage: UsageSnapshot(paths: [])).items.contains { $0.group == .containerCaches })

        let pending = scanner.scan(usage: UsageSnapshot(paths: []), appDataPending: true)
        #expect(!pending.items.contains { $0.group == .containerCaches })
        #expect(pending.items.contains { $0.group == .appCaches }, "the other rules still run")
        #expect(pending.skipped.isEmpty)
        #expect(!pending.needsFullDiskAccess)

        // Not even listed: an unreadable Containers would otherwise be a gap.
        home.makeUnreadable("Library/Containers")
        let locked = scanner.scan(usage: UsageSnapshot(paths: []), appDataPending: true)
        #expect(locked.skipped.isEmpty)
        #expect(!locked.needsFullDiskAccess)
    }

    @Test func unreadableLibraryFolderAsksForAccess() throws {
        try #require(getuid() != 0)
        let home = try TempHome()
        try home.make("Library/Caches/org.example.app/a")
        home.makeUnreadable("Library/Caches")
        let result = scan(home)
        #expect(result.skipped.contains(home.url.appending(path: "Library/Caches")))
        #expect(result.needsFullDiskAccess)
        #expect(result.items.filter { $0.group == .appCaches }.isEmpty)
    }

    @Test func unreadableOutsideLibraryDoesNotAskForAccess() throws {
        try #require(getuid() != 0)
        let home = try TempHome()
        try home.make(".cache/tool/a")
        home.makeUnreadable(".cache")
        let result = scan(home)
        #expect(result.skipped.contains(home.url.appending(path: ".cache")))
        #expect(!result.needsFullDiskAccess)
    }

    @Test func symlinkedContainerFolderIsSkipped() throws {
        let home = try TempHome()
        let outside = try TempHome()
        try outside.make("c/Data/Library/Caches/blob", size: 100_000)
        try home.folder("Library/Containers")
        try home.symlink("Library/Containers/org.example.linked", to: outside.url.appending(path: "c"))
        #expect(scan(home).items.isEmpty)
    }

    @Test func symlinkedXcodeFolderIsSkipped() throws {
        let home = try TempHome()
        let outside = try TempHome()
        try outside.make("x/DerivedData/a", size: 100_000)
        try home.folder("Library/Developer")
        try home.symlink("Library/Developer/Xcode", to: outside.url.appending(path: "x"))
        #expect(scan(home).items.isEmpty)
    }

    @Test func symlinkedParentOfChildrenRuleIsSkipped() throws {
        let home = try TempHome()
        let outside = try TempHome()
        try outside.make("n/_npx/pkg/a", size: 100_000)
        try home.symlink(".npm", to: outside.url.appending(path: "n"))
        try outside.make("l/org.example.app/a", size: 100_000)
        try home.symlink("Library", to: outside.url.appending(path: "l"))
        #expect(scan(home).items.isEmpty)
    }

    @Test func unreadableChildIsReported() throws {
        try #require(getuid() != 0)
        let home = try TempHome()
        try home.make("Library/Caches/org.example.locked/a")
        try home.make("Library/Caches/org.example.fine/a")
        home.makeUnreadable("Library/Caches/org.example.locked")
        let result = scan(home)
        #expect(result.skipped == [home.url.appending(path: "Library/Caches/org.example.locked")])
        #expect(result.needsFullDiskAccess)
        #expect(item(result, .appCaches, "org.example.fine") != nil)
        #expect(item(result, .appCaches, "org.example.locked") == nil)
    }

    @Test func missingFoldersAreNotGaps() throws {
        let home = try TempHome()
        let result = scan(home)
        #expect(result.items.isEmpty)
        #expect(result.skipped.isEmpty)
        #expect(!result.needsFullDiskAccess)
    }

    @Test func emptyFolderHidden() throws {
        let home = try TempHome()
        try home.folder("Library/Developer/Xcode/DerivedData")
        try home.folder("Library/Caches/org.example.empty")
        let result = scan(home)
        #expect(result.items.isEmpty)
    }
}
