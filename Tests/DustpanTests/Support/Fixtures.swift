import Foundation

@testable import DustpanCore

/// Synthetic worktrees with verdicts from the real rules. Paths are never touched: no git, no disk.
enum Fixture {
    /// A fixed "now" (2027-01-15) so ages and badges do not depend on the day the tests run.
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let root = "/tmp/dustpan-app-fixture"

    static func url(_ name: String) -> URL { URL(filePath: "\(root)/\(name)", directoryHint: .notDirectory) }

    static func facts(
        _ name: String, branch: String? = nil, daysIdle: Double = 2, upstreamMerged: Bool = false,
        dirty: [String] = [], unpushed: [CommitSummary] = [], nested: [String] = [], detached: Bool = false,
        reachable: Bool = true, prunable: Bool = false, fetchedDaysAgo: Double? = 1
    ) -> WorktreeFacts {
        WorktreeFacts(
            entry: GitWorktreeEntry(
                path: url(name), head: "0123456789abcdef0123456789abcdef01234567",
                branch: detached ? nil : (branch ?? name), isDetached: detached, isPrunable: prunable),
            commonGitDir: URL(filePath: "\(root)/shop/.git", directoryHint: .isDirectory),
            hasUpstream: upstreamMerged, upstreamMergedIntoBase: upstreamMerged, isOnBaseBranch: false,
            detachedCommitReachable: reachable && !prunable, dirtyFiles: dirty, unpushedCommits: unpushed,
            lastActivity: prunable ? .distantPast : now.addingTimeInterval(-daysIdle * 86_400),
            remoteRefsFetchedAt: fetchedDaysAgo.map { now.addingTimeInterval(-$0 * 86_400) },
            nestedRepos: nested)
    }

    static func registered(
        _ facts: WorktreeFacts, repo: String = "shop", size: Int64, pr: PRState? = nil, inUse: Bool = false,
        movedOrOffline: Bool = false
    ) -> WorktreeItem {
        WorktreeItem(
            id: facts.entry.path, repoName: repo,
            kind: .registered(facts, baseRef: "origin/main", localBaseBranch: "main"), size: size,
            pr: pr.map { MatchedPR(state: $0, headOid: facts.entry.head ?? "", coversTip: true) },
            verdict: evaluate(
                facts, pr: pr, inUse: inUse, now: now, policy: WorktreePolicy(), movedOrOffline: movedOrOffline))
    }

    static func unknownToGit(_ name: String, size: Int64, inUse: Bool = false) -> WorktreeItem {
        WorktreeItem(
            id: url(name), repoName: name, kind: .unknownToGit, size: size, pr: nil,
            verdict: evaluateUnknownToGit(inUse: inUse))
    }

    // MARK: The representative set

    /// Merged upstream, clean: preselected, no confirmation.
    static let merged = registered(facts("checkout-redesign", upstreamMerged: true), size: 312_000_000)
    /// Idle for a month, clean: preselected as stale.
    static let stale = registered(facts("spike-search", daysIdle: 31), size: 96_000_000)
    /// Recent and unmerged: selectable, not preselected, no confirmation.
    static let fresh = registered(facts("pricing-table", daysIdle: 0), size: 12_000_000)
    /// Unsaved files and unpushed commits: selectable, asks for confirmation.
    static let unsaved = registered(
        facts(
            "invoice-export", daysIdle: 3, dirty: ["Sources/Invoice.swift", "README.md"],
            unpushed: [
                CommitSummary(sha: "a1b2c3d4e5f6a7b8c9d0", subject: "Draft CSV export"),
                CommitSummary(sha: "0f9e8d7c6b5a49382716", subject: "Add totals row"),
            ]),
        size: 130_000_000)
    /// A running program uses it: no action, never selectable.
    static let inUse = registered(facts("dev-server", daysIdle: 40, upstreamMerged: true), size: 64_000_000, inUse: true)
    /// A folder git does not know: Trash only, always confirmed.
    static let unknown = unknownToGit("old-clone", size: 150_000_000)
    /// Other repositories live inside: confirmed, not preselected.
    static let containsRepos = registered(
        facts("vendor-sync", daysIdle: 20, nested: ["\(root)/vendor-sync/vendor/payments-sdk"]),
        size: 88_000_000)
    /// The directory is on a disk that is not connected: no action.
    static let movedOrOffline = registered(
        facts("archive-2025", prunable: true), size: 0, movedOrOffline: true)

    /// Sizes keep every total below 1 GB, so byte counts show no decimal separator (it follows the Mac's region).
    static let representative: [WorktreeItem] = [
        merged, stale, fresh, unsaved, inUse, unknown, containsRepos, movedOrOffline,
    ]

    static func report(_ items: [WorktreeItem], fetchedDaysAgo: Double? = 1) -> WorktreeScanReport {
        WorktreeScanReport(
            items: items, prCheck: .checked,
            remoteRefsFetchedAt: fetchedDaysAgo.map { now.addingTimeInterval(-$0 * 86_400) })
    }

    /// Every item removed cleanly to the Trash.
    static func removedAll(_ items: [WorktreeItem], freeBefore: Int64 = 10_000_000_000) -> CleanupReport {
        CleanupReport(
            results: items.map { CleanupResult(id: $0.id, outcome: RemovalOutcome(trashedTo: url(".Trash/x"), pruned: true)) },
            freeBefore: freeBefore, freeAfter: freeBefore + 1_000_000,
            trashedBytes: items.reduce(0) { $0 + $1.size })
    }
}

/// Synthetic Postgres databases with verdicts from the real rules. The servers are never contacted: the app tests
/// use fake scanners and cleaners.
enum DatabaseFixture {
    /// Socket directories that hold no socket: even a stray connection attempt would find no server there.
    static let server = PostgresServer(
        socketDirectory: URL(filePath: "\(Fixture.root)/pg-a", directoryHint: .isDirectory), port: 5432)
    static let otherServer = PostgresServer(
        socketDirectory: URL(filePath: "\(Fixture.root)/pg-b", directoryHint: .isDirectory), port: 5434)

    static func worktreeOwner(_ folder: String, repo: String = "shop") -> DatabaseOwner {
        DatabaseOwner(repoName: repo, branch: folder, worktreePath: Fixture.url(folder))
    }

    static func branchOwner(_ branch: String, repo: String = "shop") -> DatabaseOwner {
        DatabaseOwner(repoName: repo, branch: branch, worktreePath: nil)
    }

    static func database(
        _ name: String, oid: UInt32, size: Int64?, status: DatabaseLinkStatus, connections: Int = 0,
        canDrop: Bool = true, on server: PostgresServer = server, major: Int = 17
    ) -> DatabaseItem {
        let row = DatabaseRow(
            oid: oid, name: name, isTemplate: false, allowsConnections: true, size: size, connections: connections,
            canDrop: canDrop)
        return DatabaseItem(
            id: DatabaseItem.ID(server: server, oid: oid), name: name, serverMajor: major, size: size ?? 0, row: row,
            status: status, verdict: evaluateDatabase(row, status: status))
    }

    // MARK: The representative set (by name, as the scan sorts them)

    /// No "test" in the name: preselected, dumped to the Trash before the DROP.
    static let orphanDump = database("shop_dev_ft404", oid: 16_401, size: 420_000_000, status: .orphan)
    /// The project's own database: shown, never selectable.
    static let projectBase = database("shop_test", oid: 16_402, size: 18_000_000, status: .projectBase)
    /// A live worktree's database: selectable, not preselected.
    static let linked = database(
        "shop_test_ft212", oid: 16_403, size: 64_000_000, status: .linked([worktreeOwner("ft-212")]))
    /// Two readings match two owners: shown, selectable, not preselected.
    static let ambiguous = database(
        "shop_test_ft2678", oid: 16_404, size: 52_000_000,
        status: .linked([worktreeOwner("ft-267"), branchOwner("ft-2678")]))
    /// A branch without a worktree, and someone is connected: never selectable.
    static let inUse = database(
        "shop_test_ft300", oid: 16_405, size: 31_000_000, status: .linked([branchOwner("fix/ft-300")]),
        connections: 2)
    /// No live owner: preselected, no dump.
    static let orphan = database("shop_test_ft404", oid: 16_406, size: 96_000_000, status: .orphan)

    static let representative: [DatabaseItem] = [orphanDump, projectBase, linked, ambiguous, inUse, orphan]

    static func report(
        _ items: [DatabaseItem], servers: [PostgresServer: ServerState] = [server: .ok(major: 17)],
        gaps: InventoryGaps = InventoryGaps(), skippedNonUTF8: Int = 0, missingTool: String? = nil
    ) -> DatabaseScanReport {
        DatabaseScanReport(
            items: items, servers: servers, missingTool: missingTool, inventoryGaps: gaps,
            skippedNonUTF8: skippedNonUTF8)
    }

    /// As the scan reports them when the owners could not all be read (ruling R14): nothing selectable.
    static func unverified(_ items: [DatabaseItem]) -> [DatabaseItem] {
        items.map { item in
            var item = item
            item.verdict.selectable = false
            item.verdict.preselected = false
            return item
        }
    }

    /// No server found: what the app tests see unless they ask for databases.
    static let none = report([], servers: [:])

    /// Every database dropped, without dumps.
    static func droppedAll(_ items: [DatabaseItem], freeBefore: Int64 = 10_000_000_000) -> DatabaseCleanupReport {
        DatabaseCleanupReport(
            results: items.map { DatabaseCleanupResult(id: $0.id, name: $0.name, outcome: DatabaseRemovalOutcome()) },
            freeBefore: freeBefore, freeAfter: freeBefore + items.reduce(0) { $0 + $1.size }, dumpsTrashedBytes: 0)
    }
}

/// Synthetic Junk and Development items, as the file scan reports them. Paths are never touched: the app tests use
/// fake scanners and cleaners.
enum FileFixture {
    static let home = "\(Fixture.root)/home"

    static func item(
        _ path: String, group: FileGroup, title: String? = nil, size: Int64, action: FileAction = .trash,
        badges: Set<FileBadge> = [], selectable: Bool = true, preselected: Bool = false, root: String? = nil,
        sizeIsUpperBound: Bool = false
    ) -> FileItem {
        let id = URL(filePath: path, directoryHint: .notDirectory)
        return FileItem(
            id: id, group: group, title: title ?? id.lastPathComponent, size: size, action: action,
            allowedRoot: URL(filePath: root ?? id.deletingLastPathComponent().path(percentEncoded: false)),
            badges: badges, selectable: selectable, preselected: preselected, sizeIsUpperBound: sizeIsUpperBound)
    }

    // MARK: Junk

    static let appCache = item(
        "\(home)/Library/Caches/org.example.app", group: .appCaches, size: 220_000_000, preselected: true)
    /// Shown, never preselected.
    static let systemCache = item(
        "\(home)/Library/Caches/com.apple.example", group: .appCaches, size: 40_000_000, badges: [.system])
    /// A running program uses it: never selectable.
    static let busyCache = item(
        "\(home)/Library/Caches/org.example.editor", group: .appCaches, size: 80_000_000, badges: [.inUse],
        selectable: false)
    static let uvCache = item("\(home)/.cache/uv", group: .userCaches, size: 150_000_000, preselected: true)
    /// Apps need it: selectable, not preselected.
    static let models = item(
        "\(home)/.cache/huggingface", group: .userCaches, size: 610_000_000, badges: [.keepsAppsWorking])
    /// Written to three days ago: not preselected.
    static let recentLogs = item(
        "\(home)/Library/Logs/org.example.sync", group: .logs, size: 18_000_000, badges: [.recent(days: 3)])
    static let installer = item(
        "\(home)/Downloads/Example-2.1.dmg", group: .installers, size: 120_000_000, preselected: true)

    // MARK: Development

    static let derivedData = item(
        "\(home)/Library/Developer/Xcode/DerivedData/Shop-abcdef", group: .xcodeDerivedData, title: "Shop-abcdef",
        size: 310_000_000, preselected: true)
    static let archive = item(
        "\(home)/Library/Developer/Xcode/Archives/2026-11-02", group: .xcodeArchives, size: 75_000_000)
    static let simulator = simulator(
        "A1B2C3D4-0000-4000-8000-00000000A001", title: "iPhone 15 · iOS 17.5", size: 240_000_000)
    static let otherSimulator = simulator(
        "A1B2C3D4-0000-4000-8000-00000000A002", title: "iPad Air · iOS 17.2", size: 180_000_000)
    /// Inside the worktree `Fixture.merged`, which the worktree rules preselect.
    static let nodeModules = item(
        "\(Fixture.root)/checkout-redesign/node_modules", group: .projectDependencies,
        title: "shop / node_modules", size: 140_000_000, preselected: true, root: "\(Fixture.root)/checkout-redesign")
    static let coverage = item(
        "\(Fixture.root)/shop/coverage", group: .projectJunk, title: "shop / coverage", size: 22_000_000,
        preselected: true, root: "\(Fixture.root)/shop")
    /// A big log in an idle checkout: emptied, not removed.
    static let bigLog = item(
        "\(Fixture.root)/shop/log/development.log", group: .projectLogs, title: "shop / log/development.log",
        size: 96_000_000, action: .truncate, badges: [.truncates], preselected: true, root: "\(Fixture.root)/shop")

    /// Another big log, only in the confirmation sheet with logs.
    static let otherBigLog = item(
        "\(Fixture.root)/blog/log/test.log", group: .projectLogs, title: "blog / log/test.log", size: 61_000_000,
        action: .truncate, badges: [.truncates], preselected: true, root: "\(Fixture.root)/blog")

    static func simulator(_ udid: String, title: String, size: Int64) -> FileItem {
        item(
            "\(home)/Library/Developer/CoreSimulator/Devices/\(udid)/data", group: .simulators, title: title,
            size: size, action: .simctlDelete(udid: udid), badges: [.irreversible], preselected: true,
            root: "\(home)/Library/Developer/CoreSimulator/Devices")
    }

    static let junk = [appCache, systemCache, busyCache, uvCache, models, recentLogs, installer]
    static let development = [derivedData, archive, simulator, otherSimulator, nodeModules, coverage, bigLog]
    static let representative = junk + development

    static func report(
        _ items: [FileItem] = representative, needsFullDiskAccess: Bool = false, skipped: [URL] = [],
        docker: DockerInfo? = nil, missingTools: [String] = []
    ) -> FileScanReport {
        FileScanReport(
            items: items, needsFullDiskAccess: needsFullDiskAccess, skipped: skipped, docker: docker,
            missingTools: missingTools)
    }

    /// Only items that go to the Trash: the cleanup runs without a sheet.
    static let trashOnly = [appCache, systemCache, uvCache, installer, derivedData]

    /// Every item cleaned: to the Trash, emptied, or deleted with simctl, as its action says.
    static func cleanedAll(_ items: [FileItem], freeBefore: Int64 = 10_000_000_000) -> FileCleanupReport {
        FileCleanupReport(
            results: items.map { item in
                let outcome: FileOutcome =
                    switch item.action {
                    case .trash: FileOutcome(trashedTo: Fixture.url(".Trash/\(item.id.lastPathComponent)"))
                    case .truncate: FileOutcome(freedByTruncate: item.size)
                    default: FileOutcome()
                    }
                return FileCleanupResult(id: item.id, title: item.title, outcome: outcome)
            }, freeBefore: freeBefore, freeAfter: freeBefore + 2_000_000,
            trashedBytes: items.filter { $0.action == .trash }.reduce(0) { $0 + $1.size })
    }
}

/// Synthetic applications with leftovers of every kind. Paths are never touched.
enum AppFixture {
    static let library = "\(FileFixture.home)/Library"
    static let applications = "\(Fixture.root)/Applications"

    static func leftover(
        _ relative: String, size: Int64, badges: Set<LeftoverBadge> = [], preselected: Bool = false,
        inUse: Bool = false
    ) -> AppLeftover {
        AppLeftover(
            item: FileItem(
                id: URL(filePath: "\(library)/\(relative)", directoryHint: .notDirectory), group: .appLeftovers,
                title: relative, size: size, action: .trash, allowedRoot: URL(filePath: library),
                badges: inUse ? [.inUse] : [], selectable: !inUse),
            badges: badges, preselected: preselected && !inUse)
    }

    static func app(
        _ name: String, bundleID: String, version: String? = "1.0", size: Int64, leftovers: [AppLeftover] = [],
        lastUsedDaysAgo: Double? = nil, badges: Set<AppBadge> = [], selectable: Bool = true
    ) -> AppItem {
        AppItem(
            id: URL(filePath: "\(applications)/\(name).app", directoryHint: .notDirectory),
            root: URL(filePath: applications, directoryHint: .notDirectory),
            info: AppBundleInfo(bundleID: bundleID, name: name, bundleName: name, fileName: name, version: version),
            bundleSize: size, leftovers: leftovers,
            lastUsed: lastUsedDaysAgo.map { Fixture.now.addingTimeInterval(-$0 * 86_400) }, badges: badges,
            selectable: selectable)
    }

    // MARK: Sample's leftovers, one of each kind

    /// By identifier: chosen with the application. The same path is also a Junk app cache (`junkCache`).
    static let cache = leftover("Caches/com.example.sample", size: 220_000_000, preselected: true)
    static let preferences = leftover("Preferences/com.example.sample.plist", size: 8_192, preselected: true)
    /// By name, and another application has that name: shown, not chosen.
    static let support = leftover(
        "Application Support/Sample", size: 48_000_000, badges: [.mayBelongToAnotherApp])
    /// A group container: shown, not chosen.
    static let group = leftover(
        "Group Containers/group.com.example.sample", size: 12_000_000, badges: [.mayBeShared])
    /// A running program keeps it open: never selectable.
    static let savedState = leftover(
        "Saved Application State/com.example.sample.savedState", size: 2_000_000, preselected: true, inUse: true)

    static let sample = app(
        "Sample", bundleID: "com.example.sample", version: "2.4.1", size: 410_000_000,
        leftovers: [cache, preferences, support, group, savedState], lastUsedDaysAgo: 40)
    /// Running, and its helpers keep the package open (a real running application carries both badges): cannot be
    /// selected; the row offers to quit it. The long name must stay visible next to both badges and Quit.
    static let player = app(
        "Sample Media Player Studio", bundleID: "com.example.player", version: "5.0", size: 260_000_000,
        leftovers: [leftover("Caches/com.example.player", size: 30_000_000, preselected: true)],
        lastUsedDaysAgo: 0, badges: [.running, .inUse], selectable: false)
    /// The same application after it quit.
    static let playerQuit = app(
        "Sample Media Player Studio", bundleID: "com.example.player", version: "5.0", size: 260_000_000,
        leftovers: [leftover("Caches/com.example.player", size: 30_000_000, preselected: true)],
        lastUsedDaysAgo: 0)
    /// Its folder is not writable for the user: Finder will ask for a password.
    static let editor = app(
        "Sample Editor", bundleID: "com.example.editor", version: nil, size: 95_000_000,
        leftovers: [leftover("Caches/com.example.editor", size: 6_000_000, preselected: true)],
        badges: [.needsAdmin])

    static let representative = [sample, player, editor]

    /// The Junk item at the path of `cache`.
    static let junkCache = FileFixture.item(
        "\(library)/Caches/com.example.sample", group: .appCaches, size: 220_000_000, preselected: true)

    static func report(_ items: [AppItem] = representative, skipped: [URL] = [], probeFailed: Bool = false)
        -> AppScanReport
    {
        AppScanReport(items: items, skipped: skipped, probeFailed: probeFailed)
    }

    /// Every application and every given leftover moved to the Trash.
    static func removedAll(
        _ apps: [AppItem], leftovers: [URL: [AppLeftover]], freeBefore: Int64 = 20_000_000_000
    ) -> AppCleanupReport {
        let results = apps.map { app in
            AppCleanupResult(
                id: app.id, name: app.info.name, trashedTo: Fixture.url(".Trash/\(app.id.lastPathComponent)"),
                leftovers: (leftovers[app.id] ?? []).map {
                    FileCleanupResult(
                        id: $0.id, title: $0.item.title,
                        outcome: FileOutcome(trashedTo: Fixture.url(".Trash/\($0.id.lastPathComponent)")))
                })
        }
        let bytes = apps.reduce(Int64(0)) { sum, app in
            sum + app.bundleSize + (leftovers[app.id] ?? []).reduce(0) { $0 + $1.item.size }
        }
        return AppCleanupReport(
            results: results, freeBefore: freeBefore, freeAfter: freeBefore + 3_000_000, trashedBytes: bytes)
    }
}
