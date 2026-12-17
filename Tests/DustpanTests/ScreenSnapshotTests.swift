import Foundation
import SwiftUI
import Testing

@testable import Dustpan
@testable import DustpanCore

/// Every screen in light and dark, English and Russian. See `Snapshot` for recording and comparison.
@MainActor @Suite struct ScreenSnapshotTests {
    private static let window = CGSize(width: 640, height: 720)

    @Test(arguments: Snapshot.Look.allCases)
    func emptyStart(_ look: Snapshot.Look) async {
        let model = AppModel(
            scanner: FakeScanner(Fixture.report([])), cleaner: FakeCleaner(), databaseScanner: FakeDatabaseScanner(),
            databaseCleaner: FakeDatabaseCleaner(), fileScanner: FakeFileScanner(), fileCleaner: FakeFileCleaner(),
            appScanner: FakeAppScanner(), appCleaner: FakeAppCleaner(), appQuitter: FakeAppQuitter(),
            openURL: { _ in }, freeSpace: { 50_000_000_000 },
            trashLocator: FakeTrashLocator.nowhere, trashPurger: FakeTrashPurger(), snapshots: FakeSnapshots(),
            environment: [:],
            home: URL(filePath: Fixture.root))
        await check("empty-start", look: look, size: Self.window) { ContentView(model: model) }
    }

    @Test(arguments: Snapshot.Look.allCases)
    func results(_ look: Snapshot.Look) async {
        let model = await Self.scanned(Fixture.report(Fixture.representative, fetchedDaysAgo: 3))
        await check("results", look: look, size: CGSize(width: 640, height: 1268)) { ContentView(model: model) }
    }

    /// Everything the scan could not do, under the list.
    @Test(arguments: Snapshot.Look.allCases)
    func resultsWithScanProblems(_ look: Snapshot.Look) async {
        let report = WorktreeScanReport(
            // A failed usage check counts everything as in use, as the scan does.
            items: [Fixture.inUse, Fixture.unknownToGit("old-clone", size: 150_000_000, inUse: true)],
            prCheck: .failed("HTTP 502"), remoteRefsFetchedAt: nil,
            usageCheckFailed: true, skipped: ["\(Fixture.root)/broken/.git", "\(Fixture.root)/locked-tree"])
        let model = await Self.scanned(report)
        await check("results-scan-problems", look: look, size: CGSize(width: 640, height: 1048)) {
            ContentView(model: model)
        }
    }

    @Test(arguments: Snapshot.Look.allCases)
    func noGit(_ look: Snapshot.Look) async {
        let report = WorktreeScanReport(prCheck: .disabled, missingTool: "git")
        let model = await Self.scanned(report)
        await check("results-no-git", look: look, size: CGSize(width: 640, height: 1008)) { ContentView(model: model) }
    }

    @Test(arguments: Snapshot.Look.allCases)
    func settings(_ look: Snapshot.Look) async {
        await checkSettings("settings", look: look)
    }

    /// The one row under the low disk space toggle, for each thing that can keep the warning from working.
    @Test(arguments: Snapshot.Look.allCases)
    func settingsSpaceWatchNeedsApproval(_ look: Snapshot.Look) async {
        await checkSettings(
            "settings-space-watch-needs-approval", look: look, enabled: true, agent: .requiresApproval)
    }

    @Test(arguments: Snapshot.Look.allCases)
    func settingsSpaceWatchNotificationsOff(_ look: Snapshot.Look) async {
        await checkSettings(
            "settings-space-watch-notifications-off", look: look, enabled: true, agent: .enabled,
            permission: .denied)
    }

    @Test(arguments: Snapshot.Look.allCases)
    func settingsSpaceWatchUnavailable(_ look: Snapshot.Look) async {
        await checkSettings("settings-space-watch-unavailable", look: look, registerFails: true)
    }

    /// Stores nothing was written to: the settings show their defaults, whatever this Mac has saved. The model's
    /// state is settled through the fakes before the render, so the view's own refresh answers the same.
    private func checkSettings(
        _ name: String, look: Snapshot.Look, enabled: Bool = false, agent status: AgentStatus = .notRegistered,
        permission: NotificationAuthorization = .allowed, registerFails: Bool = false
    ) async {
        let storeName = "dustpan-snapshot-\(UUID().uuidString)"
        let watchStoreName = "dustpan-snapshot-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: storeName)!
        let watchStore = UserDefaults(suiteName: watchStoreName)!
        defer {
            store.removePersistentDomain(forName: storeName)
            watchStore.removePersistentDomain(forName: watchStoreName)
        }
        watchStore.set(enabled, forKey: SpaceWatchKey.enabled)
        let model = SpaceWatchModel(
            agent: FakeSpaceWatchAgent(status: status, registerFails: registerFails),
            permission: FakeNotificationPermission(permission), defaults: watchStore)
        if registerFails { await model.setOn(true) } else { await model.refresh() }
        await check(name, look: look, size: CGSize(width: 420, height: 380)) {
            SettingsView(spaceWatch: model).defaultAppStorage(store)
        }
    }

    @Test(arguments: Snapshot.Look.allCases)
    func confirmationSheet(_ look: Snapshot.Look) async {
        await check("confirm-sheet", look: look, size: CGSize(width: 500, height: 400)) {
            ConfirmCleanSheet(items: [Fixture.unsaved, Fixture.containsRepos], confirm: {}, cancel: {})
        }
    }

    /// Both sections: a worktree with unsaved work, then the databases, which are deleted for good.
    @Test(arguments: Snapshot.Look.allCases)
    func confirmationSheetWithDatabases(_ look: Snapshot.Look) async {
        await check("confirm-sheet-databases", look: look, size: CGSize(width: 500, height: 510)) {
            ConfirmCleanSheet(
                items: [Fixture.unsaved], databases: [DatabaseFixture.orphanDump, DatabaseFixture.orphan],
                confirm: {}, cancel: {})
        }
    }

    /// Long worktree details push the database list below the fold: the warning above the list stays in view.
    @Test(arguments: Snapshot.Look.allCases)
    func confirmationSheetWithDatabasesBelowTheFold(_ look: Snapshot.Look) async {
        let receipts = Fixture.registered(
            Fixture.facts(
                "receipt-pdf", daysIdle: 5,
                dirty: (1...8).map { "Sources/Receipts/Page\($0).swift" },
                unpushed: [
                    CommitSummary(sha: "b2c3d4e5f6a7b8c9d0e1", subject: "Render receipts as PDF"),
                    CommitSummary(sha: "c3d4e5f6a7b8c9d0e1f2", subject: "Add a footer"),
                    CommitSummary(sha: "d4e5f6a7b8c9d0e1f2a3", subject: "Fix page breaks"),
                ]),
            size: 40_000_000)
        await check("confirm-sheet-databases-fold", look: look, size: CGSize(width: 500, height: 560)) {
            ConfirmCleanSheet(
                items: [Fixture.unsaved, receipts],
                databases: [DatabaseFixture.orphanDump, DatabaseFixture.linked, DatabaseFixture.orphan],
                confirm: {}, cancel: {})
        }
    }

    /// Every kind of row, and a second server that wants a password.
    @Test(arguments: Snapshot.Look.allCases)
    func resultsWithDatabases(_ look: Snapshot.Look) async {
        let databases = DatabaseFixture.report(
            DatabaseFixture.representative,
            servers: [DatabaseFixture.server: .ok(major: 17), DatabaseFixture.otherServer: .needsPassword])
        let model = await Self.scanned(Fixture.report([Fixture.merged, Fixture.fresh]), databases: databases)
        await check("results-databases", look: look, size: CGSize(width: 640, height: 1348)) {
            ContentView(model: model)
        }
    }

    /// The owners could not all be read (ruling R17): the card names the repository and the folder, nothing is
    /// selectable, and the last note names the project folders that were read.
    @Test(arguments: Snapshot.Look.allCases)
    func resultsWithUnverifiedDatabases(_ look: Snapshot.Look) async {
        let databases = DatabaseFixture.report(
            DatabaseFixture.unverified([DatabaseFixture.orphanDump, DatabaseFixture.linked, DatabaseFixture.orphan]),
            gaps: InventoryGaps(
                failedRepos: [URL(filePath: "\(Fixture.root)/dev/blog/.git", directoryHint: .isDirectory)],
                unreadablePaths: [URL(filePath: "\(Fixture.root)/dev/infra/data", directoryHint: .isDirectory)]))
        let model = await Self.scanned(Fixture.report([Fixture.merged]), databases: databases)
        await check("results-databases-unverified", look: look, size: CGSize(width: 640, height: 1288)) {
            ContentView(model: model)
        }
    }

    /// Both file cards: groups closed and App caches open (a system cache, a busy one; the group checkbox is on: a
    /// system cache needs its own click),
    /// Docker's disk image, and the Full Disk Access note.
    @Test(arguments: Snapshot.Look.allCases)
    func resultsJunkAndDevelopment(_ look: Snapshot.Look) async {
        let report = FileFixture.report(
            needsFullDiskAccess: true,
            docker: DockerInfo(
                path: URL(filePath: "\(FileFixture.home)/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"),
                allocatedBytes: 640_000_000))
        let model = AppModel(
            scanner: FakeScanner(Fixture.report([])), cleaner: FakeCleaner(), databaseScanner: FakeDatabaseScanner(),
            databaseCleaner: FakeDatabaseCleaner(), fileScanner: FakeFileScanner(report), fileCleaner: FakeFileCleaner(),
            appScanner: FakeAppScanner(), appCleaner: FakeAppCleaner(), appQuitter: FakeAppQuitter(),
            openURL: { _ in }, freeSpace: { 50_000_000_000 },
            trashLocator: FakeTrashLocator.nowhere, trashPurger: FakeTrashPurger(), snapshots: FakeSnapshots(),
            environment: ["DUSTPAN_ROOTS": "\(Fixture.root)/dev"],
            home: URL(filePath: Fixture.root))
        await model.scan()
        await check("results-junk-dev", look: look, size: CGSize(width: 640, height: 770)) {
            VStack(spacing: 32) {
                FileCardView(model: model, section: .junk, expandedGroups: [.appCaches])
                FileCardView(model: model, section: .developer)
            }
            .padding(32)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    /// A Junk row whose size is only an upper bound reads "up to N", and so does the Clean button.
    @Test(arguments: Snapshot.Look.allCases)
    func upperBoundRow(_ look: Snapshot.Look) async {
        let guessed = FileFixture.item(
            "\(FileFixture.home)/Library/Caches/org.example.app", group: .appCaches, size: 220_000_000,
            preselected: true, sizeIsUpperBound: true)
        let model = AppModel(
            scanner: FakeScanner(Fixture.report([])), cleaner: FakeCleaner(), databaseScanner: FakeDatabaseScanner(),
            databaseCleaner: FakeDatabaseCleaner(), fileScanner: FakeFileScanner(FileFixture.report([guessed])),
            fileCleaner: FakeFileCleaner(), appScanner: FakeAppScanner(), appCleaner: FakeAppCleaner(),
            appQuitter: FakeAppQuitter(), openURL: { _ in }, freeSpace: { 50_000_000_000 },
            trashLocator: FakeTrashLocator.nowhere, trashPurger: FakeTrashPurger(), snapshots: FakeSnapshots(),
            environment: ["DUSTPAN_ROOTS": "\(Fixture.root)/dev"], home: URL(filePath: Fixture.root))
        await model.scan()
        await check("upper-bound-row", look: look, size: CGSize(width: 640, height: 300)) {
            VStack(spacing: 0) {
                FileCardView(model: model, section: .junk, expandedGroups: [.appCaches])
                    .padding(32)
                CleanBarView(bytes: model.selectedBytes, isUpperBound: model.selectedBytesIsUpperBound, isCleaning: false, action: {})
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    /// macOS is still asking whether dustpan may read other apps' data: the header says so under the free space.
    @Test(arguments: Snapshot.Look.allCases)
    func appDataPendingHeader(_ look: Snapshot.Look) async {
        var files = FileFixture.report()
        files.appDataPending = true
        let model = AppModel(
            scanner: FakeScanner(Fixture.report([])), cleaner: FakeCleaner(), databaseScanner: FakeDatabaseScanner(),
            databaseCleaner: FakeDatabaseCleaner(), fileScanner: FakeFileScanner(files), fileCleaner: FakeFileCleaner(),
            appScanner: FakeAppScanner(), appCleaner: FakeAppCleaner(), appQuitter: FakeAppQuitter(),
            openURL: { _ in }, freeSpace: { 50_000_000_000 },
            trashLocator: FakeTrashLocator.nowhere, trashPurger: FakeTrashPurger(), snapshots: FakeSnapshots(),
            environment: ["DUSTPAN_ROOTS": "\(Fixture.root)/dev"],
            home: URL(filePath: Fixture.root))
        await model.scan()
        await check("app-data-pending-header", look: look, size: CGSize(width: 640, height: 360)) {
            HeaderView(model: model)
                .padding(32)
                .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    /// A newer release was found: the header says so under the free space, with Download and Hide.
    @Test(arguments: Snapshot.Look.allCases)
    func updateBannerHeader(_ look: Snapshot.Look) async {
        let model = AppModel(
            scanner: FakeScanner(Fixture.report([])), cleaner: FakeCleaner(), databaseScanner: FakeDatabaseScanner(),
            databaseCleaner: FakeDatabaseCleaner(), fileScanner: FakeFileScanner(FileFixture.report()), fileCleaner: FakeFileCleaner(),
            appScanner: FakeAppScanner(), appCleaner: FakeAppCleaner(), appQuitter: FakeAppQuitter(),
            openURL: { _ in }, freeSpace: { 50_000_000_000 },
            trashLocator: FakeTrashLocator.nowhere, trashPurger: FakeTrashPurger(), snapshots: FakeSnapshots(),
            environment: ["DUSTPAN_ROOTS": "\(Fixture.root)/dev"],
            home: URL(filePath: Fixture.root))
        await model.scan()
        let suiteName = "dustpan-snapshot-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suiteName)!
        defer { store.removePersistentDomain(forName: suiteName) }
        let updates = UpdateModel(
            fetcher: FakeUpdateFetcher.release("v0.2.0"), defaults: store, currentVersion: "0.1.0",
            now: { Date(timeIntervalSince1970: 1_800_000_000) }, openURL: { _ in })
        await updates.checkNow()
        #expect(updates.banner != nil)
        await check("update-banner-header", look: look, size: CGSize(width: 640, height: 360)) {
            HeaderView(model: model, updates: updates)
                .padding(32)
                .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    /// Simulators and the logs to empty are listed with their sizes and totals; both are counted above the list.
    @Test(arguments: Snapshot.Look.allCases)
    func confirmationSheetWithSimulators(_ look: Snapshot.Look) async {
        await check("confirm-sheet-simulators", look: look, size: CGSize(width: 500, height: 396)) {
            ConfirmCleanSheet(
                items: [],
                files: [FileFixture.appCache, FileFixture.simulator, FileFixture.otherSimulator, FileFixture.bigLog],
                confirm: {}, cancel: {})
        }
    }

    /// Only logs to empty (and a cache to the Trash): the logs are named, like simulators, under the count line.
    @Test(arguments: Snapshot.Look.allCases)
    func confirmationSheetWithLogsOnly(_ look: Snapshot.Look) async {
        await check("confirm-sheet-logs", look: look, size: CGSize(width: 500, height: 290)) {
            ConfirmCleanSheet(
                items: [], files: [FileFixture.appCache, FileFixture.bigLog, FileFixture.otherBigLog], confirm: {},
                cancel: {})
        }
    }

    /// Items to the Trash, a log emptied, a simulator deleted, two failures with their reasons; the item that went
    /// with a selected folder around it is not mentioned.
    @Test(arguments: Snapshot.Look.allCases)
    func cleanupFiles(_ look: Snapshot.Look) async {
        let cleaned = [FileFixture.appCache, FileFixture.uvCache, FileFixture.installer, FileFixture.bigLog, FileFixture.simulator]
        var results = FileFixture.cleanedAll(cleaned).results
        results.append(
            FileCleanupResult(
                id: FileFixture.otherSimulator.id, title: FileFixture.otherSimulator.title,
                error: .simulatorFailed("Invalid device state")))
        results.append(FileCleanupResult(id: FileFixture.models.id, title: FileFixture.models.title, error: .inUse))
        results.append(FileCleanupResult(id: FileFixture.coverage.id, title: FileFixture.coverage.title, skippedAsNested: true))
        let files = FileCleanupReport(
            results: results, freeBefore: 50_000_000_000, freeAfter: 50_336_000_000, trashedBytes: 490_000_000)
        let items = cleaned + [FileFixture.otherSimulator, FileFixture.models, FileFixture.coverage]
        await checkResult(
            "result-files", CleanupSummary(databases: nil, files: files, worktrees: nil), look: look, height: 270,
            files: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }))
    }

    /// Items in the Trash and the offer to remove dustpan's own: the button, one object not found there and a dump
    /// that stays. The offer weighs what the cache recorded in the Trash weighs; the installer is the object not
    /// found. No model: nothing here can reach the real Trash.
    @Test(arguments: Snapshot.Look.allCases)
    func resultWithPurgeButton(_ look: Snapshot.Look) async {
        var summary = Self.trashedSummary()
        summary.untrackedTrashCount = 1
        summary.dumpsInTrash = 1
        let records = Self.records(for: [FileFixture.appCache])
        await checkResult(
            "result-purge-button", summary, look: look, height: 300,
            purgeableBytes: records.reduce(0) { $0 + $1.bytes }, askToPurge: {})
    }

    /// After the removal: what left the Trash, one object no longer there, one that could not be removed (the
    /// button stays for another try, and weighs only that one). The records are the cleanup's own trashed items.
    @Test(arguments: Snapshot.Look.allCases)
    func resultAfterPurge(_ look: Snapshot.Look) async {
        let cleaned = [FileFixture.appCache, FileFixture.uvCache, FileFixture.installer]
        var summary = CleanupSummary(
            databases: nil, files: FileFixture.cleanedAll(cleaned, freeBefore: 50_000_000_000), worktrees: nil)
        let records = Self.records(for: cleaned)
        let purge = TrashPurgeReport(
            results: [
                PurgeResult(record: records[0]), PurgeResult(record: records[1], error: .gone),
                PurgeResult(record: records[2], error: .removeFailed("Operation not permitted")),
            ], freeBefore: summary.freeAfter, freeAfter: summary.freeAfter + records[0].bytes)
        summary.purge = purge
        summary.freeAfter = purge.freeAfter
        // What stays for another try, as the model keeps it: the records whose removal failed.
        let retry = purge.results.filter { if case .removeFailed = $0.error { true } else { false } }
        await checkResult(
            "result-after-purge", summary, look: look, height: 300,
            purgeableBytes: retry.reduce(0) { $0 + $1.record.bytes }, askToPurge: {})
    }

    /// Little came back though much was expected: the snapshot explanation and its command.
    @Test(arguments: Snapshot.Look.allCases)
    func resultWithSnapshotLine(_ look: Snapshot.Look) async {
        var summary = Self.trashedSummary()
        summary.expectedImmediateBytes = 2_000_000_000
        summary.snapshotsHoldSpace = true
        await checkResult("result-snapshot-line", summary, look: look, height: 300)
    }

    /// The "for good" question before dustpan's own objects leave the Trash.
    @Test(arguments: Snapshot.Look.allCases)
    func confirmationSheetPurge(_ look: Snapshot.Look) async {
        let records = Self.records(for: [FileFixture.appCache, FileFixture.uvCache, FileFixture.installer])
        await check("confirm-sheet-purge", look: look, size: CGSize(width: 420, height: 300)) {
            ConfirmPurgeSheet(records: records, confirm: {}, cancel: {})
        }
    }

    /// The records a cleanup of these file items leaves: in the fixture's Trash, with the scanned size and title.
    private static func records(for items: [FileItem]) -> [TrashRecord] {
        items.enumerated().map { index, item in
            TrashRecord(
                path: Fixture.url(".Trash/\(item.id.lastPathComponent)"), device: 1, inode: UInt64(index + 1),
                bytes: item.size, title: item.title)
        }
    }

    private static func trashedSummary() -> CleanupSummary {
        let cleaned = [FileFixture.appCache, FileFixture.installer]
        let files = FileFixture.cleanedAll(cleaned, freeBefore: 50_000_000_000)
        return CleanupSummary(databases: nil, files: files, worktrees: nil)
    }

    /// The Apps card: rows closed, Sample open and selected with a leftover of every kind, a running application
    /// with a long name, both its badges and its Quit button (the name must stay visible), one that asks for a
    /// password, and an unreadable folder. Icons are a symbol, never a real
    /// application's.
    @Test(arguments: Snapshot.Look.allCases)
    func resultsApps(_ look: Snapshot.Look) async {
        let model = AppModel(
            scanner: FakeScanner(Fixture.report([])), cleaner: FakeCleaner(), databaseScanner: FakeDatabaseScanner(),
            databaseCleaner: FakeDatabaseCleaner(), fileScanner: FakeFileScanner(), fileCleaner: FakeFileCleaner(),
            appScanner: FakeAppScanner(AppFixture.report(skipped: [Fixture.url("Applications/Broken.app")])),
            appCleaner: FakeAppCleaner(), appQuitter: FakeAppQuitter(), openURL: { _ in },
            freeSpace: { 50_000_000_000 },
            trashLocator: FakeTrashLocator.nowhere, trashPurger: FakeTrashPurger(), snapshots: FakeSnapshots(),
            environment: ["DUSTPAN_ROOTS": "\(Fixture.root)/dev"],
            home: URL(filePath: Fixture.root))
        await model.scan()
        model.toggleApp(AppFixture.sample.id)
        model.toggleLeftover(AppFixture.support.id)
        await check("results-apps", look: look, size: CGSize(width: 640, height: 560)) {
            AppsCardView(model: model, expandedApps: [AppFixture.sample.id])
                .environment(\.appIcon, { _ in Self.symbolIcon })
                .padding(32)
                .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private static var symbolIcon: NSImage {
        NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)!
    }

    /// One application removed with its leftovers (one of them failed), one Finder did not move (its files were kept),
    /// one that was launched again before the cleanup.
    @Test(arguments: Snapshot.Look.allCases)
    func cleanupApps(_ look: Snapshot.Look) async {
        let sample = AppFixture.sample, editor = AppFixture.editor, player = AppFixture.player
        let apps = AppCleanupReport(
            results: [
                AppCleanupResult(
                    id: sample.id, name: sample.info.name, trashedTo: Fixture.url(".Trash/Sample.app"),
                    leftovers: [
                        FileCleanupResult(
                            id: AppFixture.cache.id, title: AppFixture.cache.item.title,
                            outcome: FileOutcome(trashedTo: Fixture.url(".Trash/com.example.sample"))),
                        FileCleanupResult(
                            id: AppFixture.preferences.id, title: AppFixture.preferences.item.title, error: .inUse),
                    ]),
                AppCleanupResult(
                    id: editor.id, name: editor.info.name, error: .notMoved,
                    leftovers: editor.leftovers.map { FileCleanupResult(id: $0.id, title: $0.item.title) }),
                AppCleanupResult(id: player.id, name: player.info.name, error: .running),
            ], freeBefore: 50_000_000_000, freeAfter: 50_004_000_000, trashedBytes: 630_000_000)
        await checkResult(
            "result-apps", CleanupSummary(databases: nil, apps: apps, worktrees: nil), look: look, height: 330)
    }

    @Test(arguments: Snapshot.Look.allCases)
    func cleanupAllRemoved(_ look: Snapshot.Look) async {
        var vendor = RemovalOutcome(trashedTo: Fixture.url(".Trash/vendor-sync"), pruned: true, branchKept: "vendor-sync")
        vendor.nestedRepos = ["\(Fixture.root)/vendor-sync/vendor/payments-sdk"]
        let report = CleanupReport(
            results: [
                CleanupResult(
                    id: Fixture.merged.id,
                    outcome: RemovalOutcome(
                        trashedTo: Fixture.url(".Trash/checkout-redesign"), pruned: true,
                        branchDeleted: "checkout-redesign")),
                CleanupResult(id: Fixture.containsRepos.id, outcome: vendor),
            ], freeBefore: 50_000_000_000, freeAfter: 50_400_000_000, trashedBytes: 400_000_000)
        await checkResult("result-all-removed", report, look: look)
    }

    @Test(arguments: Snapshot.Look.allCases)
    func cleanupSomeFailed(_ look: Snapshot.Look) async {
        let report = CleanupReport(
            results: [
                CleanupResult(
                    id: Fixture.merged.id,
                    outcome: RemovalOutcome(trashedTo: Fixture.url(".Trash/checkout-redesign"), pruned: true)),
                CleanupResult(id: Fixture.stale.id, error: .gitFailed("fatal: 'spike-search' is locked")),
                CleanupResult(
                    id: Fixture.unknown.id,
                    outcome: RemovalOutcome(
                        trashedTo: Fixture.url(".Trash/old-clone"), keptRef: "refs/dustpan/kept/old-clone",
                        problems: ["git worktree prune: Permission denied"])),
            ], freeBefore: 50_000_000_000, freeAfter: 50_300_000_000, trashedBytes: 462_000_000)
        await checkResult("result-some-failed", report, look: look)
    }

    /// A dump in the Trash with its database dropped, one dumped but not dropped (both are said), two refused.
    @Test(arguments: Snapshot.Look.allCases)
    func cleanupWithDatabaseFailure(_ look: Snapshot.Look) async {
        let databases = DatabaseCleanupReport(
            results: [
                DatabaseCleanupResult(
                    id: DatabaseFixture.orphanDump.id, name: DatabaseFixture.orphanDump.name,
                    outcome: DatabaseRemovalOutcome(dumpTrashedTo: Fixture.url(".Trash/shop_dev_ft404.dump"), dumpBytes: 61_000_000)),
                DatabaseCleanupResult(
                    id: DatabaseFixture.linked.id, name: "shop_dev_ft212",
                    outcome: DatabaseRemovalOutcome(dumpTrashedTo: nil, dumpBytes: 9_000_000), error: .inUse),
                DatabaseCleanupResult(
                    id: DatabaseFixture.ambiguous.id, name: "shop_dev_ft500", error: .dumpToolMissing(serverMajor: 17)),
                DatabaseCleanupResult(id: DatabaseFixture.orphan.id, name: DatabaseFixture.orphan.name, error: .gone),
            ], freeBefore: 50_000_000_000, freeAfter: 50_400_000_000, dumpsTrashedBytes: 70_000_000)
        let worktrees = CleanupReport(
            results: [
                CleanupResult(
                    id: Fixture.merged.id,
                    outcome: RemovalOutcome(trashedTo: Fixture.url(".Trash/checkout-redesign"), pruned: true))
            ], freeBefore: 50_400_000_000, freeAfter: 50_420_000_000, trashedBytes: 312_000_000)
        await checkResult(
            "result-databases", CleanupSummary(databases: databases, worktrees: worktrees), look: look, height: 320)
    }

    /// Databases the cleanup refused before anything ran: what its own fresh read could not reach (ruling R17), an
    /// unknown size, a change since the confirmation, and an error without a message.
    @Test(arguments: Snapshot.Look.allCases)
    func cleanupWithRefusedDatabases(_ look: Snapshot.Look) async {
        let gaps = InventoryGaps(
            unreadablePaths: [URL(filePath: "\(Fixture.root)/dev/infra/data", directoryHint: .isDirectory)])
        let databases = DatabaseCleanupReport(
            results: [
                DatabaseCleanupResult(
                    id: DatabaseFixture.orphanDump.id, name: DatabaseFixture.orphanDump.name,
                    error: .ownersNotVerified(gaps)),
                DatabaseCleanupResult(id: DatabaseFixture.linked.id, name: "shop_dev_ft212", error: .sizeUnknown),
                DatabaseCleanupResult(
                    id: DatabaseFixture.ambiguous.id, name: DatabaseFixture.ambiguous.name,
                    error: .changedSinceConfirmation),
                DatabaseCleanupResult(id: DatabaseFixture.orphan.id, name: DatabaseFixture.orphan.name, error: .failed("")),
            ], freeBefore: 50_000_000_000, freeAfter: 50_000_000_000, dumpsTrashedBytes: 0)
        await checkResult(
            "result-databases-refused", CleanupSummary(databases: databases, worktrees: nil), look: look, height: 260)
    }

    @Test(arguments: Snapshot.Look.allCases)
    func cleanupNothingRemoved(_ look: Snapshot.Look) async {
        let report = CleanupReport(
            results: [
                CleanupResult(id: Fixture.merged.id, error: .gitFailed("fatal: not a git repository")),
                CleanupResult(id: Fixture.stale.id, error: .failed("The volume is read-only.")),
            ], freeBefore: 50_000_000_000, freeAfter: 50_000_000_000, trashedBytes: 0)
        await checkResult("result-nothing-removed", report, look: look)
    }

    private static func scanned(
        _ report: WorktreeScanReport, databases: DatabaseScanReport = DatabaseFixture.none
    ) async -> AppModel {
        let model = AppModel(
            scanner: FakeScanner(report), cleaner: FakeCleaner(), databaseScanner: FakeDatabaseScanner(databases),
            databaseCleaner: FakeDatabaseCleaner(), fileScanner: FakeFileScanner(), fileCleaner: FakeFileCleaner(),
            appScanner: FakeAppScanner(), appCleaner: FakeAppCleaner(), appQuitter: FakeAppQuitter(),
            openURL: { _ in }, freeSpace: { 50_000_000_000 },
            trashLocator: FakeTrashLocator.nowhere, trashPurger: FakeTrashPurger(), snapshots: FakeSnapshots(),
            environment: ["DUSTPAN_ROOTS": "\(Fixture.root)/dev:\(Fixture.root)/Projects"],
            home: URL(filePath: Fixture.root))
        await model.scan()
        return model
    }

    /// The failure reasons above are verbatim on purpose: `String(localized:)` follows the process language, which
    /// is always English under `swift test`, while `Text` follows the locale set here.
    private func checkResult(_ name: String, _ report: CleanupReport, look: Snapshot.Look) async {
        await checkResult(name, CleanupSummary(databases: nil, worktrees: report), look: look)
    }

    private func checkResult(
        _ name: String, _ summary: CleanupSummary, look: Snapshot.Look, height: CGFloat = 230,
        files: [URL: FileItem] = [:], purgeableBytes: Int64 = 0, askToPurge: (() -> Void)? = nil
    ) async {
        let items = Dictionary(uniqueKeysWithValues: Fixture.representative.map { ($0.id, $0) })
        // The freed amount counts up (14 steps of 55 ms, then a 0.2 s animation): wait for the final figure.
        await check("\(name)", look: look, size: CGSize(width: 640, height: height), settle: .milliseconds(1_000)) {
            CleanupResultView(summary: summary, items: items, files: files, home: URL(filePath: Fixture.root),
                purgeableBytes: purgeableBytes, askToPurge: askToPurge)
                .padding(32)
        }
    }

    /// Records or compares the English and the Russian rendering, and checks Russian really shows: a fallback to
    /// English would draw the same picture.
    private func check(
        _ name: String, look: Snapshot.Look, size: CGSize, settle: Duration = .milliseconds(150),
        sourceLocation: SourceLocation = #_sourceLocation, _ view: () -> some View
    ) async {
        let images = await Snapshot.render(
            view(), size: size, look: look, languages: Snapshot.languages, settle: settle)
        for (language, image) in zip(Snapshot.languages, images) {
            Snapshot.assertMatches(
                image, named: "\(name)-\(look.rawValue)-\(language)", size: size, sourceLocation: sourceLocation)
        }
        #expect(
            images[0].differingShare(from: images[1], tolerance: Snapshot.channelTolerance, stopAbove: 0.001) > 0.001,
            "\(name)-\(look.rawValue): the Russian rendering looks like the English one",
            sourceLocation: sourceLocation)
    }
}

@Suite struct CompiledLocalizationTests {
    /// The String Catalog is compiled into the app's resource bundle with both languages.
    @Test func russianStringsAreInTheBundle() throws {
        let path = try #require(Bundle.module.path(forResource: "ru", ofType: "lproj"))
        let ru = try #require(Bundle(path: path))
        #expect(ru.localizedString(forKey: "Scan", value: nil, table: nil) == "Сканировать")
        let format = ru.localizedString(forKey: "%lld selected", value: nil, table: nil)
        #expect(String(format: format, locale: Locale(identifier: "ru"), 3) == "Отмечено: 3")
        // Two numbers through one plural rule: both land in their places.
        let groupFormat = ru.localizedString(forKey: "%lld of %lld selected", value: nil, table: nil)
        #expect(String(format: groupFormat, locale: Locale(identifier: "ru"), 3, 5) == "Отмечено: 3 из 5")
        let en = try #require(Bundle.module.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        let enFormat = en.localizedString(forKey: "%lld of %lld selected", value: nil, table: nil)
        #expect(String(format: enFormat, locale: Locale(identifier: "en"), 1, 4) == "1 of 4 selected")
    }
}
