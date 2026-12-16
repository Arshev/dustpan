import Foundation
import Testing

@testable import DustpanCore

private struct FakeRunning: RunningAppsListing {
    var apps: [RunningApp] = []
    func running() async -> [RunningApp] { apps }
}

private struct FakeLastUsed: LastUsedReading {
    var dates: [String: Date] = [:]
    func lastUsed(_ app: URL) -> Date? { dates[app.lastPathComponent] }
}

/// Roots, `~/Library` and "other" roots in a temporary home. Nothing here touches the real `/Applications`.
private final class Env: @unchecked Sendable {
    let home: TempHome
    let apps: URL
    let other: URL
    let library: URL

    init() throws {
        home = try TempHome()
        apps = try home.folder("Applications")
        other = try home.folder("SystemApplications")
        library = try home.folder("Library")
    }

    func scanner(
        sizer: SizeCalculator = SizeCalculator(), roots: [URL]? = nil, library: URL? = nil, excludedIDs: Set<String> = [], excludedPaths: Set<URL> = [],
        readOnly: @escaping @Sendable (URL) -> Bool = { _ in false }, running: [RunningApp] = [],
        lastUsed: [String: Date] = [:], appData: any AppDataProbing = FakeAppDataProbe()
    ) -> AppScanner {
        AppScanner(
            roots: roots ?? [apps], otherAppRoots: [other], library: library ?? self.library,
            excludedBundleIDs: excludedIDs, excludedPaths: excludedPaths, isReadOnlyVolume: readOnly,
            running: FakeRunning(apps: running), lastUsed: FakeLastUsed(dates: lastUsed), appData: appData,
            sizer: sizer)
    }

    @discardableResult
    func leftover(_ relative: String, size: Int = 4096) throws -> URL {
        try home.make("Library/" + relative, size: size)
    }

    func quiet() -> UsageSnapshot { UsageSnapshot(paths: ["/nonexistent-dustpan-usage"]) }
}

struct AppScannerTests {
    private let id = "com.example.sample"

    @Test func findsTopLevelAppsWithSizeAndLeftovers() async throws {
        let env = try Env()
        let app = try AppFixture.makeApp(
            in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: "1", payloadBytes: 20_000)
        let cache = try env.leftover("Caches/\(id)/data", size: 8192)
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        let report = await env.scanner(lastUsed: ["Sample.app": when]).scan(usage: env.quiet())
        #expect(report.probeFailed == false)
        #expect(report.skipped.isEmpty)
        let item = try #require(report.items.first)
        #expect(report.items.count == 1)
        #expect(item.id == canonicalURL(app))
        #expect(item.root == canonicalURL(env.apps))
        #expect(item.info.bundleID == id)
        #expect(item.bundleSize >= 20_000)
        #expect(item.lastUsed == when)
        #expect(item.selectable)
        #expect(item.badges.isEmpty)
        let leftover = try #require(item.leftovers.first)
        #expect(item.leftovers.count == 1)
        #expect(leftover.id == canonicalURL(cache.deletingLastPathComponent()))
        #expect(leftover.item.group == .appLeftovers)
        #expect(leftover.item.action == .trash)
        #expect(leftover.item.title == "Caches/\(id)")
        #expect(leftover.item.allowedRoot == canonicalURL(env.library))
        #expect(leftover.item.size >= 8192)
        #expect(leftover.preselected && leftover.item.preselected && leftover.item.selectable)
        #expect(item.totalSize == item.bundleSize + leftover.item.size)
        #expect(!report.appDataPending)
    }

    /// While macOS asks about other apps' data, leftovers in a pending folder are not offered (nor opened); the
    /// rest of `~/Library` still is.
    @Test func pendingAppDataSkipsContainerLeftovers() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: "1")
        try env.leftover("Containers/\(id)/data")
        try env.leftover("Group Containers/group.\(id)/data")
        try env.leftover("Caches/\(id)/data")
        func titles(_ report: AppScanReport) -> [String] {
            (report.items.first?.leftovers ?? []).map(\.item.title).sorted()
        }

        let probe = FakeAppDataProbe(pending: ["Containers", "Group Containers"])
        let pending = await env.scanner(appData: probe).scan(usage: env.quiet())
        #expect(pending.appDataPending)
        #expect(titles(pending) == ["Caches/\(id)"])
        #expect(pending.skipped.isEmpty)
        #expect(probe.askedFolders == ["Containers", "Group Containers"])

        // Each folder by its own answer.
        let groupOnly = await env.scanner(appData: FakeAppDataProbe(pending: ["Group Containers"]))
            .scan(usage: env.quiet())
        #expect(groupOnly.appDataPending)
        #expect(titles(groupOnly) == ["Caches/\(id)", "Containers/\(id)"])

        let readable = await env.scanner().scan(usage: env.quiet())
        #expect(!readable.appDataPending)
        #expect(titles(readable) == ["Caches/\(id)", "Containers/\(id)", "Group Containers/group.\(id)"])
    }

    @Test func upperBoundBundleIsCarried() async throws {
        let env = try Env()
        try AppFixture.makeApp(
            in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: "1", payloadBytes: 20_000)
        try env.leftover("Caches/\(id)/data", size: 8192)
        let entry = BulkEntry(
            name: "f", type: fsobj_type_t(VREG.rawValue), fileID: 7, linkCount: 1, allocated: 4096,
            cloneID: nil, cloneRefcount: nil)
        let guessing = SizeCalculator(
            volumeSupportsCloning: { _ in true }, readEntries: { _ in (device: 1, entries: [entry]) })
        let item = try #require(await env.scanner(sizer: guessing).scan(usage: env.quiet()).items.first)
        #expect(item.bundleSize == 4096)
        #expect(item.bundleSizeIsUpperBound)
        #expect(item.leftovers.first?.item.sizeIsUpperBound == true)
        let exact = try #require(await env.scanner().scan(usage: env.quiet()).items.first)
        #expect(!exact.bundleSizeIsUpperBound)
        #expect(exact.leftovers.allSatisfy { !$0.item.sizeIsUpperBound })
    }

    @Test func skipsNestedFoldersSymlinksAndNonApps() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        let vendor = try env.home.folder("Applications/Vendor")
        try AppFixture.makeApp(in: vendor, fileName: "Inner", bundleID: "com.example.inner", name: "Inner", version: nil)
        let real = try AppFixture.makeApp(
            in: try env.home.folder("Elsewhere"), fileName: "Real", bundleID: "com.example.real", name: "Real",
            version: nil)
        try FileManager.default.createSymbolicLink(
            at: env.apps.appending(path: "Link.app"), withDestinationURL: real)
        try env.home.folder("Applications/Notes")
        try env.home.make("Applications/Readme.app.txt")
        let report = await env.scanner().scan(usage: env.quiet())
        #expect(report.items.map(\.info.fileName) == ["Sample"])
        #expect(report.skipped.isEmpty)
    }

    @Test func symlinkedRootGivesNothing() async throws {
        let env = try Env()
        let real = try env.home.folder("RealApps")
        try AppFixture.makeApp(in: real, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        let link = env.home.path("LinkedApps")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let report = await env.scanner(roots: [link]).scan(usage: env.quiet())
        #expect(report.items.isEmpty)
    }

    @Test func excludesDustpanItselfAndReadOnlyVolume() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        try AppFixture.makeApp(in: env.apps, fileName: "SelfByID", bundleID: "io.example.self", name: "SelfByID", version: nil)
        let byPath = try AppFixture.makeApp(
            in: env.apps, fileName: "SelfByPath", bundleID: "io.example.path", name: "SelfByPath", version: nil)
        try AppFixture.makeApp(in: env.apps, fileName: "Sealed", bundleID: "com.example.sealed", name: "Sealed", version: nil)
        let scanner = env.scanner(
            excludedIDs: ["io.example.self"], excludedPaths: [byPath],
            readOnly: { $0.lastPathComponent == "Sealed.app" })
        let report = await scanner.scan(usage: env.quiet())
        #expect(report.items.map(\.info.fileName) == ["Sample"])
        #expect(report.skipped.isEmpty)
    }

    @Test func unreadableBundleAndUnreadableRootAreSkipped() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        let broken = env.apps.appending(path: "Broken.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let missing = env.home.path("NoSuchRoot")
        let locked = try env.home.folder("Locked")
        chmod(locked.path(percentEncoded: false), 0o000)
        defer { chmod(locked.path(percentEncoded: false), 0o755) }
        let report = await env.scanner(roots: [env.apps, missing, locked]).scan(usage: env.quiet())
        #expect(report.items.map(\.info.fileName) == ["Sample"])
        #expect(Set(report.skipped.map { $0.lastPathComponent }) == ["Broken.app", "Locked"])
    }

    @Test func runningAppIsNotSelectable() async throws {
        let env = try Env()
        let byURL = try AppFixture.makeApp(in: env.apps, fileName: "ByURL", bundleID: "com.example.byurl", name: "ByURL", version: nil)
        try AppFixture.makeApp(in: env.apps, fileName: "ByID", bundleID: "com.example.byid", name: "ByID", version: nil)
        try AppFixture.makeApp(in: env.apps, fileName: "Idle", bundleID: "com.example.idle", name: "Idle", version: nil)
        try AppFixture.makeApp(in: env.apps, fileName: "Near", bundleID: "com.example.byid.pro", name: "Near", version: nil)
        let running = [
            RunningApp(bundleURL: byURL, bundleID: nil, processID: 10),
            RunningApp(bundleURL: nil, bundleID: "com.example.byid", processID: 11),
        ]
        let report = await env.scanner(running: running).scan(usage: env.quiet())
        let byName = Dictionary(uniqueKeysWithValues: report.items.map { ($0.info.fileName, $0) })
        #expect(byName["ByURL"]?.selectable == false)
        #expect(byName["ByURL"]?.badges == [.running])
        #expect(byName["ByID"]?.selectable == false)
        #expect(byName["ByID"]?.badges == [.running])
        #expect(byName["Idle"]?.selectable == true)
        #expect(byName["Near"]?.selectable == true)
    }

    @Test func bundleInUseIsNotSelectable() async throws {
        let env = try Env()
        let app = try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        let inside = canonicalURL(app)!.appending(path: "Contents/MacOS/helper").path(percentEncoded: false)
        let report = await env.scanner().scan(usage: UsageSnapshot(paths: [inside]))
        let item = try #require(report.items.first)
        #expect(item.selectable == false)
        #expect(item.badges == [.inUse])
    }

    @Test func leftoverInUseIsNotSelectable() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        try env.leftover("Caches/\(id)/data")
        try env.leftover("Logs/\(id)/log")
        let busy = canonicalURL(env.library)!.appending(path: "Caches/\(id)/data").path(percentEncoded: false)
        let report = await env.scanner().scan(usage: UsageSnapshot(paths: [busy]))
        let item = try #require(report.items.first)
        #expect(item.selectable)
        let caches = try #require(item.leftovers.first { $0.item.title == "Caches/\(id)" })
        #expect(caches.item.badges == [.inUse])
        #expect(caches.item.selectable == false)
        #expect(caches.preselected == false && caches.item.preselected == false)
        let logs = try #require(item.leftovers.first { $0.item.title == "Logs/\(id)" })
        #expect(logs.item.selectable && logs.preselected)
        #expect(item.totalSize == item.bundleSize + logs.item.size)
    }

    @Test func probeFailureSelectsNothing() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        try env.leftover("Caches/\(id)/data")
        let report = await env.scanner().scan(usage: .everythingInUse)
        #expect(report.probeFailed)
        let item = try #require(report.items.first)
        #expect(item.selectable == false)
        #expect(item.leftovers.count == 1)
        #expect(item.leftovers.allSatisfy { !$0.item.selectable && !$0.preselected && !$0.item.preselected })
        #expect(item.totalSize == item.bundleSize)
    }

    @Test func otherAppNamesComeFromAllRoots() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        try env.leftover("Caches/Sample/data")
        let before = await env.scanner().scan(usage: env.quiet())
        #expect(before.items.first?.leftovers.first?.preselected == true)
        try AppFixture.makeApp(in: env.other, fileName: "Sample", bundleID: "com.example.other", name: "Sample", version: nil)
        let after = await env.scanner().scan(usage: env.quiet())
        let leftover = try #require(after.items.first?.leftovers.first)
        #expect(leftover.preselected == false)
        #expect(leftover.badges == [.mayBelongToAnotherApp])
        #expect(after.items.count == 1)
    }

    @Test func excludedAppStillClaimsItsName() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        try AppFixture.makeApp(in: env.apps, fileName: "Twin", bundleID: "io.example.self", name: "Sample", version: nil)
        try env.leftover("Application Support/Sample/data")
        let report = await env.scanner(excludedIDs: ["io.example.self"]).scan(usage: env.quiet())
        #expect(report.items.map(\.info.fileName) == ["Sample"])
        #expect(report.items.first?.leftovers.first?.preselected == false)
    }

    @Test func unreadableOtherAppStillClaimsItsName() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Writer", version: nil)
        try FileManager.default.createDirectory(
            at: env.apps.appending(path: "Writer.app", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try env.leftover("Caches/Writer/data")
        let report = await env.scanner().scan(usage: env.quiet())
        let item = try #require(report.items.first { $0.info.fileName == "Sample" })
        let leftover = try #require(item.leftovers.first { $0.item.title == "Caches/Writer" })
        #expect(leftover.preselected == false)
        #expect(leftover.badges == [.mayBelongToAnotherApp])
    }

    @Test func symlinkedLibraryGivesNoLeftovers() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        let real = try env.home.folder("RealLibrary")
        try env.home.make("RealLibrary/Caches/\(id)/data")
        let link = env.home.path("LinkedLibrary")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let report = await env.scanner(library: link).scan(usage: env.quiet())
        #expect(report.items.count == 1)
        #expect(report.items.first?.leftovers.isEmpty == true)
    }

    @Test func leftoverSymlinkIsNotACandidate() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        let target = try env.home.folder("Precious")
        try env.home.folder("Library/Caches")
        try FileManager.default.createSymbolicLink(
            at: env.library.appending(path: "Caches/\(id)"), withDestinationURL: target)
        try env.leftover("Logs/\(id)/log")
        let report = await env.scanner().scan(usage: env.quiet())
        #expect(report.items.first?.leftovers.map(\.item.title) == ["Logs/\(id)"])
    }

    @Test func needsAdminWhenRootNotWritable() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        let path = env.apps.path(percentEncoded: false)
        let writable = await env.scanner().scan(usage: env.quiet())
        #expect(writable.items.first?.badges.contains(.needsAdmin) == false)
        chmod(path, 0o555)
        defer { chmod(path, 0o755) }
        let report = await env.scanner().scan(usage: env.quiet())
        let item = try #require(report.items.first)
        #expect(item.badges.contains(.needsAdmin))
        #expect(item.selectable)
    }

    /// A package that is not writable itself (installed by another user or by a pkg) also makes Finder ask.
    @Test func needsAdminWhenBundleNotWritable() async throws {
        let env = try Env()
        let app = try AppFixture.makeApp(in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil)
        let path = app.path(percentEncoded: false)
        chmod(path, 0o555)
        defer { chmod(path, 0o755) }
        let report = await env.scanner().scan(usage: env.quiet())
        let item = try #require(report.items.first)
        #expect(item.badges.contains(.needsAdmin))
        #expect(item.selectable)
    }

    @Test func orderedBySizeThenName() async throws {
        let env = try Env()
        try AppFixture.makeApp(in: env.apps, fileName: "Beta", bundleID: "com.example.beta", name: "Beta", version: nil, payloadBytes: 4096)
        try AppFixture.makeApp(in: env.apps, fileName: "Alpha", bundleID: "com.example.alpha", name: "Alpha", version: nil, payloadBytes: 4096)
        try AppFixture.makeApp(in: env.apps, fileName: "Big", bundleID: "com.example.big", name: "Big", version: nil, payloadBytes: 400_000)
        let report = await env.scanner().scan(usage: env.quiet())
        #expect(report.items.map(\.info.fileName) == ["Big", "Alpha", "Beta"])
    }

    @Test func totalSizeCountsBundleAndSelectableLeftovers() async throws {
        let env = try Env()
        try AppFixture.makeApp(
            in: env.apps, fileName: "Sample", bundleID: id, name: "Sample", version: nil, payloadBytes: 10_000)
        try env.leftover("Caches/\(id)/data", size: 50_000)
        try env.leftover("LaunchAgents/\(id).plist", size: 30_000)
        let report = await env.scanner().scan(usage: env.quiet())
        let item = try #require(report.items.first)
        let cache = try #require(item.leftovers.first { $0.item.title == "Caches/\(id)" })
        let agent = try #require(item.leftovers.first { $0.item.title == "LaunchAgents/\(id).plist" })
        #expect(agent.badges == [.mayBeShared])
        #expect(agent.preselected == false)
        #expect(item.totalSize == item.bundleSize + cache.item.size)
        #expect(item.totalSize < item.bundleSize + cache.item.size + agent.item.size)
    }

    @Test func manyAppsAreAllScanned() async throws {
        let env = try Env()
        for index in 0..<12 {
            try AppFixture.makeApp(
                in: env.apps, fileName: "App\(index)", bundleID: "com.example.app\(index)", name: "App\(index)",
                version: nil, payloadBytes: 4096 * (index + 1))
        }
        let report = await env.scanner().scan(usage: env.quiet())
        #expect(report.items.count == 12)
        #expect(report.items.first?.info.fileName == "App11")
    }
}
