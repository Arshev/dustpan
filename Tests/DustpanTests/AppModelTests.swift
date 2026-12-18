import Foundation
import Observation
import Testing

@testable import Dustpan
@testable import DustpanCore

private let fixtureRoots = ["DUSTPAN_ROOTS": "\(Fixture.root)/a:\(Fixture.root)/b"]

@MainActor private func makeModel(
    _ scanner: FakeScanner, cleaner: FakeCleaner = FakeCleaner(), free: FakeFreeSpace = FakeFreeSpace(50_000_000_000),
    databases: FakeDatabaseScanner = FakeDatabaseScanner(), databaseCleaner: FakeDatabaseCleaner = FakeDatabaseCleaner(),
    files: FakeFileScanner = FakeFileScanner(), fileCleaner: FakeFileCleaner = FakeFileCleaner(),
    apps: FakeAppScanner = FakeAppScanner(), appCleaner: FakeAppCleaner = FakeAppCleaner(),
    appQuitter: FakeAppQuitter = FakeAppQuitter(), trash: FakeTrashLocator = .nowhere,
    purger: FakeTrashPurger = FakeTrashPurger(), snapshots: FakeSnapshots = FakeSnapshots()
) -> AppModel {
    // Ruling PF3: the Trash, its purge and the snapshots are always fakes here, never the live defaults.
    AppModel(
        scanner: scanner, cleaner: cleaner, databaseScanner: databases, databaseCleaner: databaseCleaner,
        fileScanner: files, fileCleaner: fileCleaner, appScanner: apps, appCleaner: appCleaner,
        appQuitter: appQuitter, freeSpace: { free.read() }, trashLocator: trash, trashPurger: purger,
        snapshots: snapshots, environment: fixtureRoots,
        home: URL(filePath: "\(Fixture.root)/home", directoryHint: .isDirectory))
}

/// A model with the representative set scanned: merged and stale are preselected.
@MainActor private func scannedModel(
    _ items: [WorktreeItem] = Fixture.representative, cleaner: FakeCleaner = FakeCleaner(),
    rescan: WorktreeScanReport? = nil
) async -> (AppModel, FakeScanner) {
    let scanner = FakeScanner(Fixture.report(items))
    if let rescan { await scanner.enqueue(rescan) }
    let model = makeModel(scanner, cleaner: cleaner)
    await model.scan()
    return (model, scanner)
}

/// Three minutes, not one: these tests share the main actor with the snapshot suites, and on a slow CI runner a test
/// that waits for a held fake can sit behind seconds of rendering (the whole app run takes ~45 s on a normal one).
@MainActor @Suite(.timeLimit(.minutes(3))) struct AppModelTests {
    // MARK: Start and scan

    @Test func initialStateIsIdleAndEmpty() async {
        let scanner = FakeScanner(Fixture.report([]))
        let free = FakeFreeSpace(123_000_000)
        let model = makeModel(scanner, free: free)
        #expect(model.phase == .idle)
        #expect(model.report == nil)
        #expect(model.selection.isEmpty)
        #expect(model.cleanupSummary == nil)
        #expect(model.pendingConfirmation.isEmpty && model.pendingDatabases.isEmpty)
        #expect(model.cleanedItems.isEmpty)
        #expect(model.databaseReport == nil && model.databaseSelection.isEmpty)
        #expect(model.selectedBytes == 0 && model.freeableBytes == 0 && model.foundBytes == 0)
        #expect(model.freeBytes == 123_000_000)
        #expect(free.reads == 1)
        #expect(await scanner.callCount == 0)
    }

    @Test func cleanButtonSaysUpToWhenAnySelectedIsUpperBound() async {
        let exact = FileFixture.item(
            "\(FileFixture.home)/Library/Caches/org.example.exact", group: .appCaches, size: 100_000_000,
            preselected: true)
        let guessed = FileFixture.item(
            "\(FileFixture.home)/Library/Caches/org.example.guessed", group: .appCaches, size: 200_000_000,
            preselected: true, sizeIsUpperBound: true)
        let model = makeModel(
            FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report([exact, guessed])))
        await model.scan()
        #expect(model.selectedBytes == 300_000_000)
        #expect(model.selectedBytesIsUpperBound)
        model.toggleFile(guessed.id)
        #expect(model.selectedBytes == 100_000_000)
        #expect(!model.selectedBytesIsUpperBound)
    }

    @Test func unmeasurableFreeSpaceKeepsTheLastValue() async {
        let model = makeModel(FakeScanner(Fixture.report([])), free: FakeFreeSpace(nil, 7_000, nil))
        #expect(model.freeBytes == 0)
        await model.scan()
        #expect(model.freeBytes == 7_000)
        await model.scan()
        #expect(model.freeBytes == 7_000, "a failed reading must not reset the shown value")
    }

    @Test func rootsComeFromTheEnvironmentOrTheDefaultFolders() throws {
        let model = makeModel(FakeScanner(Fixture.report([])))
        #expect(
            model.roots == [
                URL(filePath: "\(Fixture.root)/a", directoryHint: .isDirectory),
                URL(filePath: "\(Fixture.root)/b", directoryHint: .isDirectory),
            ])

        let home = FileManager.default.temporaryDirectory.appending(path: "dustpan-app-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appending(path: "dev"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let byDefault = AppModel(
            scanner: FakeScanner(Fixture.report([])), cleaner: FakeCleaner(), databaseScanner: FakeDatabaseScanner(),
            databaseCleaner: FakeDatabaseCleaner(), fileScanner: FakeFileScanner(), fileCleaner: FakeFileCleaner(),
            appScanner: FakeAppScanner(), appCleaner: FakeAppCleaner(), appQuitter: FakeAppQuitter(),
            freeSpace: { nil }, trashLocator: FakeTrashLocator.nowhere, trashPurger: FakeTrashPurger(),
            snapshots: FakeSnapshots(), environment: ["DUSTPAN_ROOTS": ""], home: home)
        #expect(byDefault.roots == RepoScanner.defaultRoots(home: home))
        #expect(byDefault.roots.count == 1)
    }

    @Test func scanShowsResultsAndPreselectsWhatTheRulesAllow() async {
        let scanner = FakeScanner(Fixture.report(Fixture.representative))
        let free = FakeFreeSpace(1_000, 2_000)
        let model = makeModel(scanner, free: free)
        await model.scan()

        #expect(model.phase == .results)
        #expect(model.report?.items == Fixture.representative)
        #expect(model.selection == [Fixture.merged.id, Fixture.stale.id])
        #expect(await scanner.calls == [model.roots])
        #expect(model.freeBytes == 2_000, "free space is measured again after the scan")
        #expect(model.selectedBytes == Fixture.merged.size + Fixture.stale.size)
        let selectable = Fixture.representative.filter { $0.verdict.action != .none }
        #expect(model.freeableBytes == selectable.reduce(0) { $0 + $1.size })
        #expect(model.foundBytes == Fixture.representative.reduce(0) { $0 + $1.size })
    }

    @Test func anItemWithoutActionIsNeverPreselected() async {
        var odd = Fixture.inUse
        odd.verdict.preselected = true
        let (model, _) = await scannedModel([odd, Fixture.merged])
        #expect(model.selection == [Fixture.merged.id])
    }

    @Test func secondScanWhileScanningIsRefused() async {
        let scanner = FakeScanner(Fixture.report(Fixture.representative))
        await scanner.holdNextScan()
        let model = makeModel(scanner)
        let first = Task { await model.scan() }
        await scanner.waitUntilHeld()
        #expect(model.phase == .scanning)

        await model.scan()
        #expect(await scanner.callCount == 1)

        await scanner.release()
        await first.value
        #expect(model.phase == .results)
    }

    // MARK: Toggle

    @Test func toggleFlipsSelectableItemsOnly() async {
        let (model, _) = await scannedModel()
        model.toggle(Fixture.fresh.id)
        #expect(model.selection.contains(Fixture.fresh.id))
        model.toggle(Fixture.merged.id)
        #expect(!model.selection.contains(Fixture.merged.id))
        model.toggle(Fixture.inUse.id)
        model.toggle(Fixture.movedOrOffline.id)
        model.toggle(Fixture.url("not-in-the-report"))
        #expect(model.selection == [Fixture.stale.id, Fixture.fresh.id])
    }

    @Test func toggleIsRefusedWhileScanning() async {
        let scanner = FakeScanner(Fixture.report(Fixture.representative))
        let model = makeModel(scanner)
        await model.scan()
        await scanner.holdNextScan()
        let rescan = Task { await model.scan() }
        await scanner.waitUntilHeld()

        let before = model.selection
        model.toggle(Fixture.fresh.id)
        model.toggle(Fixture.merged.id)
        #expect(model.selection == before)

        await scanner.release()
        await rescan.value
    }

    @Test func toggleIsRefusedWhileCleaning() async {
        let cleaner = FakeCleaner()
        let (model, _) = await scannedModel(cleaner: cleaner)
        await cleaner.holdNextClean()
        let clean = Task { await model.clean() }
        await cleaner.waitUntilHeld()
        #expect(model.phase == .cleaning)

        let before = model.selection
        model.toggle(Fixture.fresh.id)
        model.toggle(Fixture.merged.id)
        #expect(model.selection == before)

        await cleaner.release()
        await clean.value
    }

    // MARK: Clean without confirmation

    @Test func cleanWithOnlySafeItemsRunsAtOnceWithNothingConfirmed() async {
        let cleaner = FakeCleaner()
        let (model, scanner) = await scannedModel(cleaner: cleaner)
        model.toggle(Fixture.fresh.id)
        let free = model.freeBytes
        await model.clean()

        #expect(model.pendingConfirmation.isEmpty)
        let calls = await cleaner.calls
        #expect(calls.count == 1)
        // In report order, exactly the selection.
        #expect(calls.first?.items == [Fixture.merged, Fixture.stale, Fixture.fresh])
        #expect(calls.first?.confirmed == [])
        #expect(calls.first?.freeBytes == free)
        #expect(await scanner.callCount == 2, "the cleanup rescans by itself")
        #expect(model.phase == .results)
    }

    @Test func cleanWithEmptySelectionDoesNothing() async {
        let cleaner = FakeCleaner()
        let (model, scanner) = await scannedModel(cleaner: cleaner)
        model.toggle(Fixture.merged.id)
        model.toggle(Fixture.stale.id)
        #expect(model.selection.isEmpty)
        await model.clean()
        #expect(await cleaner.calls.isEmpty)
        #expect(await scanner.callCount == 1)
        #expect(model.cleanupSummary == nil)
    }

    @Test func cleanBeforeAnyScanDoesNothing() async {
        let cleaner = FakeCleaner()
        let model = makeModel(FakeScanner(Fixture.report([])), cleaner: cleaner)
        model.selection = [Fixture.merged.id]
        await model.clean()
        #expect(await cleaner.calls.isEmpty)
        #expect(model.phase == .idle)
    }

    @Test func cleanAndScanAreRefusedWhileCleaning() async {
        let cleaner = FakeCleaner()
        let (model, scanner) = await scannedModel(cleaner: cleaner)
        await cleaner.holdNextClean()
        let first = Task { await model.clean() }
        await cleaner.waitUntilHeld()

        await model.clean()
        await model.scan()
        #expect(await cleaner.calls.count == 1)
        #expect(await scanner.callCount == 1)
        #expect(model.phase == .cleaning)

        await cleaner.release()
        await first.value
        #expect(await scanner.callCount == 2)
    }

    @Test func cleanIsRefusedWhileScanning() async {
        let cleaner = FakeCleaner()
        let (model, scanner) = await scannedModel(cleaner: cleaner)
        await scanner.holdNextScan()
        let rescan = Task { await model.scan() }
        await scanner.waitUntilHeld()
        #expect(!model.selection.isEmpty)

        await model.clean()
        #expect(await cleaner.calls.isEmpty)
        #expect(model.pendingConfirmation.isEmpty)

        await scanner.release()
        await rescan.value
    }

    // MARK: Low space notification click

    @Test func clickWhenIdleScans() async {
        let scanner = FakeScanner(Fixture.report([]))
        let model = makeModel(scanner)
        await model.scanFromNotification()
        #expect(await scanner.callCount == 1)
        #expect(model.phase == .results)
    }

    @Test func clickOnResultsRescans() async {
        let (model, scanner) = await scannedModel()
        #expect(model.phase == .results)
        await model.scanFromNotification()
        #expect(await scanner.callCount == 2)
    }

    @Test func clickWhileBusyDoesNotRescan() async {
        let scanner = FakeScanner(Fixture.report([]))
        let model = makeModel(scanner)
        model.phase = .cleaning
        await model.scanFromNotification()
        #expect(await scanner.callCount == 0)
        #expect(model.phase == .cleaning)

        await scanner.holdNextScan()
        model.phase = .idle
        let running = Task { await model.scan() }
        await scanner.waitUntilHeld()
        #expect(model.phase == .scanning)
        await model.scanFromNotification()
        #expect(await scanner.callCount == 1)
        await scanner.release()
        await running.value
        #expect(await scanner.callCount == 1)
    }

    // MARK: Confirmation

    @Test func cleanWithAnUnsavedItemOpensTheSheetAndRemovesNothing() async {
        let cleaner = FakeCleaner()
        let (model, scanner) = await scannedModel(cleaner: cleaner)
        model.toggle(Fixture.unsaved.id)
        await model.clean()

        #expect(model.pendingConfirmation == [Fixture.unsaved])
        #expect(await cleaner.calls.isEmpty)
        #expect(await scanner.callCount == 1)
        #expect(model.phase == .results)
    }

    @Test func eachKindNeedingConfirmationIsListedAndOnlyThose() async {
        let (model, _) = await scannedModel()
        for item in [Fixture.unsaved, Fixture.unknown, Fixture.containsRepos, Fixture.fresh] {
            model.toggle(item.id)
        }
        await model.clean()
        #expect(model.pendingConfirmation == [Fixture.unsaved, Fixture.unknown, Fixture.containsRepos])
    }

    @Test func cancelRemovesNothingAndKeepsTheSelection() async {
        let cleaner = FakeCleaner()
        let (model, _) = await scannedModel(cleaner: cleaner)
        model.toggle(Fixture.unsaved.id)
        let selection = model.selection
        await model.clean()
        model.cancelClean()

        #expect(model.pendingConfirmation.isEmpty)
        #expect(model.selection == selection)
        #expect(await cleaner.calls.isEmpty)

        // A later confirmation has nothing to confirm.
        await model.confirmClean()
        #expect(await cleaner.calls.isEmpty)
    }

    @Test func confirmCleansTheWholeCapturedSelection() async {
        let cleaner = FakeCleaner()
        let (model, _) = await scannedModel(cleaner: cleaner)
        model.toggle(Fixture.unsaved.id)
        model.toggle(Fixture.unknown.id)
        await model.clean()
        await model.confirmClean()

        let calls = await cleaner.calls
        #expect(calls.count == 1)
        #expect(calls.first?.items == [Fixture.merged, Fixture.stale, Fixture.unsaved, Fixture.unknown])
        #expect(calls.first?.confirmed == [Fixture.unsaved.id, Fixture.unknown.id])
        #expect(model.pendingConfirmation.isEmpty)
    }

    @Test func confirmUsesWhatTheSheetShowedNotLaterChanges() async throws {
        let cleaner = FakeCleaner()
        let (model, _) = await scannedModel(cleaner: cleaner)
        model.toggle(Fixture.unsaved.id)
        await model.clean()
        let shown = model.pendingConfirmation

        // While the sheet is open the selection and the report change under it.
        model.toggle(Fixture.merged.id)
        model.toggle(Fixture.fresh.id)
        var changed = Fixture.unsaved
        guard case .registered(var changedFacts, let base, let local) = changed.kind else {
            Issue.record("the unsaved fixture must be a registered worktree")
            return
        }
        changedFacts.dirtyFiles.append("Sources/Secret.swift")
        changed.kind = .registered(changedFacts, baseRef: base, localBaseBranch: local)
        model.report = Fixture.report([Fixture.stale, changed, Fixture.fresh])
        await model.confirmClean()

        let call = try #require(await cleaner.calls.first)
        #expect(call.items == [Fixture.merged, Fixture.stale, Fixture.unsaved])
        #expect(call.confirmed == Set(shown.map(\.id)))
        // The facts handed over are exactly the ones shown: the executor builds the confirmed snapshot from them.
        let handed = try #require(call.items.first { $0.id == Fixture.unsaved.id })
        guard case .registered(let facts, _, _) = handed.kind else {
            Issue.record("expected a registered worktree")
            return
        }
        #expect(UnsavedSnapshot(facts) == UnsavedSnapshot(Fixture.unsaved.facts))
    }

    @Test func doubleConfirmCleansOnce() async {
        let cleaner = FakeCleaner()
        let (model, _) = await scannedModel(cleaner: cleaner)
        model.toggle(Fixture.unsaved.id)
        await model.clean()
        await cleaner.holdNextClean()

        let first = Task { await model.confirmClean() }
        await cleaner.waitUntilHeld()
        await model.confirmClean()
        await cleaner.release()
        await first.value
        await model.confirmClean()

        #expect(await cleaner.calls.count == 1)
    }

    @Test func confirmAfterTheCleanupFinishedDoesNothing() async {
        let cleaner = FakeCleaner()
        let (model, _) = await scannedModel(cleaner: cleaner)
        model.toggle(Fixture.unsaved.id)
        await model.clean()
        await model.confirmClean()
        #expect(model.phase == .results)
        await model.confirmClean()
        #expect(await cleaner.calls.count == 1)
    }

    @Test func confirmOutsideTheResultsIsRefusedAndClosesTheSheet() async {
        let cleaner = FakeCleaner()
        let (model, _) = await scannedModel(cleaner: cleaner)
        model.toggle(Fixture.unsaved.id)
        await model.clean()
        #expect(!model.pendingConfirmation.isEmpty)

        model.phase = .scanning
        await model.confirmClean()
        #expect(await cleaner.calls.isEmpty)
        #expect(model.pendingConfirmation.isEmpty)
    }

    @Test func scanAndCleanAreRefusedWhileTheSheetIsOpen() async {
        let cleaner = FakeCleaner()
        let (model, scanner) = await scannedModel(cleaner: cleaner)
        model.toggle(Fixture.unsaved.id)
        await model.clean()
        let pending = model.pendingConfirmation

        await model.scan()
        // Even with only safe items left selected, nothing runs past the open sheet.
        model.toggle(Fixture.unsaved.id)
        await model.clean()
        #expect(await scanner.callCount == 1)
        #expect(await cleaner.calls.isEmpty)
        #expect(model.pendingConfirmation == pending)
        #expect(model.phase == .results)
    }

    // MARK: After the cleanup

    @Test func autoRescanKeepsTheResultAndReconcilesTheSelection() async {
        // merged and unsaved go; stale and fresh fail and stay, and stale is in use by the time of the rescan.
        let failed = CleanupReport(
            results: [
                CleanupResult(id: Fixture.merged.id, outcome: RemovalOutcome(pruned: true)),
                CleanupResult(id: Fixture.stale.id, error: .inUse),
                CleanupResult(id: Fixture.fresh.id, error: .gitFailed("fatal: locked")),
                CleanupResult(id: Fixture.unsaved.id, outcome: RemovalOutcome(pruned: true)),
            ], freeBefore: 100, freeAfter: 400, trashedBytes: 0)
        let cleaner = FakeCleaner(answer: { _ in failed })
        var staleNowBusy = Fixture.stale
        staleNowBusy.verdict = evaluate(
            Fixture.stale.facts, pr: nil, inUse: true, now: Fixture.now, policy: WorktreePolicy())
        let (model, scanner) = await scannedModel(
            cleaner: cleaner, rescan: Fixture.report([staleNowBusy, Fixture.fresh, Fixture.unknown]))
        model.toggle(Fixture.fresh.id)
        model.toggle(Fixture.unsaved.id)
        await model.clean()
        await model.confirmClean()

        #expect(await scanner.callCount == 2)
        #expect(model.phase == .results)
        var expected = CleanupSummary(databases: nil, worktrees: failed)
        // Both removed trees went to the Trash without saying where: counted, not recorded.
        expected.untrackedTrashCount = 2
        #expect(model.cleanupSummary == expected)
        // Removed items are gone, the no longer selectable one is dropped, the user's own pick is kept
        // (a fresh preselection would select nothing here).
        #expect(model.selection == [Fixture.fresh.id])
        #expect(
            model.cleanedItems == [
                Fixture.merged.id: Fixture.merged, Fixture.stale.id: Fixture.stale,
                Fixture.fresh.id: Fixture.fresh, Fixture.unsaved.id: Fixture.unsaved,
            ])
        #expect(CleanupResultView.headline(of: CleanupSummary(databases: nil, worktrees: failed)) == .someFailed)

        // The next manual scan clears the result and preselects anew.
        await model.scan()
        #expect(model.cleanupSummary == nil)
        #expect(model.selection.isEmpty)
    }

    // MARK: Headline of the result

    @Test func headlineSaysAllRemovedOnlyWhenEveryItemWentCleanly() {
        func headline(_ report: CleanupReport) -> CleanupResultView.Headline {
            CleanupResultView.headline(of: CleanupSummary(databases: nil, worktrees: report))
        }
        let items = [Fixture.merged, Fixture.stale]
        #expect(headline(Fixture.removedAll(items)) == .allRemoved)

        var partly = Fixture.removedAll(items)
        partly.results[1].outcome?.problems = ["could not delete the branch"]
        #expect(headline(partly) == .someFailed, "a problem after the move is not a success")

        var oneFailed = Fixture.removedAll(items)
        oneFailed.results[0] = CleanupResult(id: Fixture.merged.id, error: .notConfirmed)
        #expect(headline(oneFailed) == .someFailed)

        let none = CleanupReport(
            results: items.map { CleanupResult(id: $0.id, error: .refused) }, freeBefore: 0, freeAfter: 0,
            trashedBytes: 0)
        #expect(headline(none) == .nothingRemoved)
    }

    @Test func headlineJudgesBothSectionsTogether() {
        let dbs = [DatabaseFixture.orphan, DatabaseFixture.orphanDump]
        let worktrees = Fixture.removedAll([Fixture.merged])
        func headline(_ databases: DatabaseCleanupReport?, _ worktrees: CleanupReport?) -> CleanupResultView.Headline {
            CleanupResultView.headline(of: CleanupSummary(databases: databases, worktrees: worktrees))
        }
        #expect(headline(DatabaseFixture.droppedAll(dbs), worktrees) == .allRemoved)
        #expect(headline(DatabaseFixture.droppedAll(dbs), nil) == .allRemoved)

        // The dump went to the Trash, the DROP failed: not a success.
        var dumpedNotDropped = DatabaseFixture.droppedAll(dbs)
        dumpedNotDropped.results[1].outcome = DatabaseRemovalOutcome(dumpTrashedTo: nil, dumpBytes: 4_000)
        dumpedNotDropped.results[1].error = .inUse
        #expect(headline(dumpedNotDropped, worktrees) == .someFailed)
        #expect(headline(dumpedNotDropped, nil) == .someFailed)

        let noDatabase = DatabaseCleanupReport(
            results: dbs.map { DatabaseCleanupResult(id: $0.id, name: $0.name, error: .gone) }, freeBefore: 0,
            freeAfter: 0, dumpsTrashedBytes: 0)
        #expect(headline(noDatabase, worktrees) == .someFailed, "the worktree went: something was removed")
        #expect(headline(noDatabase, nil) == .nothingRemoved)
        let noWorktree = CleanupReport(
            results: [CleanupResult(id: Fixture.merged.id, error: .inUse)], freeBefore: 0, freeAfter: 0,
            trashedBytes: 0)
        #expect(headline(noDatabase, noWorktree) == .nothingRemoved)
        #expect(headline(DatabaseFixture.droppedAll(dbs), noWorktree) == .someFailed)
    }

    // MARK: Databases

    @Test func scanRunsBothSectionsAndPreselectsOrphans() async {
        let scanner = FakeScanner(Fixture.report(Fixture.representative))
        let databases = FakeDatabaseScanner(DatabaseFixture.report(DatabaseFixture.representative))
        let model = makeModel(scanner, databases: databases)
        await model.scan()

        #expect(model.phase == .results)
        #expect(await scanner.calls == [model.roots])
        #expect(await databases.calls == [model.roots])
        #expect(model.databaseReport == DatabaseFixture.report(DatabaseFixture.representative))
        #expect(model.databaseSelection == [DatabaseFixture.orphanDump.id, DatabaseFixture.orphan.id])
        #expect(model.selection == [Fixture.merged.id, Fixture.stale.id], "the worktrees are preselected as before")
    }

    @Test func bothScansRunAtTheSameTime() async {
        let scanner = FakeScanner(Fixture.report(Fixture.representative))
        await scanner.holdNextScan()
        let databases = FakeDatabaseScanner(DatabaseFixture.report(DatabaseFixture.representative))
        let model = makeModel(scanner, databases: databases)
        let scan = Task { await model.scan() }
        await scanner.waitUntilHeld()
        // The worktree scan is held: the database scan must not wait for it.
        while await databases.callCount == 0 { await Task.yield() }
        #expect(model.phase == .scanning)
        await scanner.release()
        await scan.value
        #expect(model.phase == .results)
    }

    @Test func databaseSelectionAddsToTotals() async {
        let model = makeModel(
            FakeScanner(Fixture.report(Fixture.representative)),
            databases: FakeDatabaseScanner(DatabaseFixture.report(DatabaseFixture.representative)))
        await model.scan()

        let worktreeSelected = Fixture.merged.size + Fixture.stale.size
        let databasesSelected = DatabaseFixture.orphanDump.size + DatabaseFixture.orphan.size
        #expect(model.selectedBytes == worktreeSelected + databasesSelected)

        let worktreeFreeable = Fixture.representative.filter { $0.verdict.action != .none }.reduce(0) { $0 + $1.size }
        let selectable = [
            DatabaseFixture.orphanDump, DatabaseFixture.linked, DatabaseFixture.ambiguous, DatabaseFixture.orphan,
        ]
        #expect(DatabaseFixture.representative.filter(\.verdict.selectable) == selectable)
        #expect(model.freeableBytes == worktreeFreeable + selectable.reduce(0) { $0 + $1.size })

        let worktreeFound = Fixture.representative.reduce(0) { $0 + $1.size }
        let databasesFound = DatabaseFixture.representative.reduce(0) { $0 + $1.size }
        #expect(model.worktreeFoundBytes == worktreeFound)
        #expect(model.databaseFoundBytes == databasesFound)
        #expect(model.foundBytes == worktreeFound + databasesFound)

        model.toggleDatabase(DatabaseFixture.linked.id)
        #expect(model.selectedBytes == worktreeSelected + databasesSelected + DatabaseFixture.linked.size)
        model.toggleDatabase(DatabaseFixture.orphan.id)
        #expect(model.selectedBytes == worktreeSelected + DatabaseFixture.orphanDump.size + DatabaseFixture.linked.size)
    }

    @Test func cannotToggleUnselectable() async {
        let model = makeModel(
            FakeScanner(Fixture.report([])),
            databases: FakeDatabaseScanner(DatabaseFixture.report(DatabaseFixture.representative)))
        await model.scan()
        let before = model.databaseSelection
        model.toggleDatabase(DatabaseFixture.projectBase.id)
        model.toggleDatabase(DatabaseFixture.inUse.id)
        model.toggleDatabase(DatabaseItem.ID(server: DatabaseFixture.otherServer, oid: 1))
        #expect(model.databaseSelection == before)

        // Even forced into the selection, an unselectable database is neither counted nor cleaned.
        let databaseCleaner = FakeDatabaseCleaner()
        let forced = makeModel(
            FakeScanner(Fixture.report([])),
            databases: FakeDatabaseScanner(DatabaseFixture.report([DatabaseFixture.projectBase, DatabaseFixture.inUse])),
            databaseCleaner: databaseCleaner)
        await forced.scan()
        forced.databaseSelection = [DatabaseFixture.projectBase.id, DatabaseFixture.inUse.id]
        #expect(forced.selectedBytes == 0)
        await forced.clean()
        #expect(forced.pendingDatabases.isEmpty)
        #expect(await databaseCleaner.calls.isEmpty)
    }

    @Test func toggleDatabaseIsRefusedWhileScanningOrCleaning() async {
        let scanner = FakeScanner(Fixture.report([]))
        let databaseCleaner = FakeDatabaseCleaner()
        let model = makeModel(
            scanner, databases: FakeDatabaseScanner(DatabaseFixture.report(DatabaseFixture.representative)),
            databaseCleaner: databaseCleaner)
        await model.scan()
        let before = model.databaseSelection

        await scanner.holdNextScan()
        let rescan = Task { await model.scan() }
        await scanner.waitUntilHeld()
        model.toggleDatabase(DatabaseFixture.linked.id)
        model.toggleDatabase(DatabaseFixture.orphan.id)
        #expect(model.databaseSelection == before)
        await scanner.release()
        await rescan.value

        await model.clean()
        await databaseCleaner.holdNextClean()
        let clean = Task { await model.confirmClean() }
        await databaseCleaner.waitUntilHeld()
        #expect(model.phase == .cleaning)
        model.toggleDatabase(DatabaseFixture.linked.id)
        #expect(model.databaseSelection == before)
        await databaseCleaner.release()
        await clean.value
    }

    @Test func selectingDatabaseAlwaysAsksToConfirm() async {
        let cleaner = FakeCleaner()
        let databaseCleaner = FakeDatabaseCleaner()
        let model = makeModel(
            FakeScanner(Fixture.report(Fixture.representative)), cleaner: cleaner,
            databases: FakeDatabaseScanner(DatabaseFixture.report(DatabaseFixture.representative)),
            databaseCleaner: databaseCleaner)
        await model.scan()
        // Only safe worktrees besides: they alone would clean at once.
        model.toggleDatabase(DatabaseFixture.orphanDump.id)
        #expect(model.databaseSelection == [DatabaseFixture.orphan.id])
        await model.clean()

        #expect(model.pendingDatabases == [DatabaseFixture.orphan])
        #expect(model.pendingConfirmation.isEmpty, "no worktree needs confirming")
        #expect(model.isConfirming)
        #expect(await databaseCleaner.calls.isEmpty)
        #expect(await cleaner.calls.isEmpty)
        #expect(model.phase == .results)
    }

    @Test func onlyDatabasesSelectedStillAsksAndCleansOnConfirm() async {
        let cleaner = FakeCleaner()
        let databaseCleaner = FakeDatabaseCleaner()
        let model = makeModel(
            FakeScanner(Fixture.report(Fixture.representative)), cleaner: cleaner,
            databases: FakeDatabaseScanner(DatabaseFixture.report(DatabaseFixture.representative)),
            databaseCleaner: databaseCleaner)
        await model.scan()
        model.toggle(Fixture.merged.id)
        model.toggle(Fixture.stale.id)
        #expect(model.selection.isEmpty)
        await model.clean()
        #expect(model.pendingDatabases == [DatabaseFixture.orphanDump, DatabaseFixture.orphan])

        await model.confirmClean()
        #expect(await databaseCleaner.calls.map(\.items) == [[DatabaseFixture.orphanDump, DatabaseFixture.orphan]])
        #expect(await cleaner.calls.isEmpty, "no worktree was selected")
        let summary = DatabaseFixture.droppedAll([DatabaseFixture.orphanDump, DatabaseFixture.orphan])
        var expected = CleanupSummary(databases: summary, worktrees: nil)
        expected.expectedImmediateBytes = DatabaseFixture.orphanDump.size + DatabaseFixture.orphan.size
        #expect(model.cleanupSummary == expected)
        #expect(!model.isConfirming)
    }

    @Test func cancelRemovesNothing() async {
        let cleaner = FakeCleaner()
        let databaseCleaner = FakeDatabaseCleaner()
        let model = makeModel(
            FakeScanner(Fixture.report(Fixture.representative)), cleaner: cleaner,
            databases: FakeDatabaseScanner(DatabaseFixture.report(DatabaseFixture.representative)),
            databaseCleaner: databaseCleaner)
        await model.scan()
        model.toggle(Fixture.unsaved.id)
        let selection = model.selection
        let databaseSelection = model.databaseSelection
        await model.clean()
        #expect(!model.pendingDatabases.isEmpty && !model.pendingConfirmation.isEmpty)
        model.cancelClean()

        #expect(model.pendingDatabases.isEmpty && model.pendingConfirmation.isEmpty)
        #expect(!model.isConfirming)
        #expect(model.selection == selection && model.databaseSelection == databaseSelection)
        await model.confirmClean()
        #expect(await databaseCleaner.calls.isEmpty)
        #expect(await cleaner.calls.isEmpty)
        #expect(model.cleanupSummary == nil)
    }

    @Test func confirmCleansDatabasesThenWorktrees() async throws {
        let journal = CallJournal()
        let cleaner = FakeCleaner(journal: journal)
        let databaseCleaner = FakeDatabaseCleaner(journal: journal)
        let model = makeModel(
            FakeScanner(Fixture.report(Fixture.representative)), cleaner: cleaner,
            databases: FakeDatabaseScanner(DatabaseFixture.report(DatabaseFixture.representative)),
            databaseCleaner: databaseCleaner)
        await model.scan()
        model.toggle(Fixture.unsaved.id)
        model.toggleDatabase(DatabaseFixture.linked.id)
        await model.clean()
        let shown = model.pendingDatabases
        #expect(shown == [DatabaseFixture.orphanDump, DatabaseFixture.linked, DatabaseFixture.orphan])

        // While the sheet is open the selection changes: the sheet's list is what gets cleaned.
        model.toggleDatabase(DatabaseFixture.ambiguous.id)
        model.toggleDatabase(DatabaseFixture.orphan.id)
        await model.confirmClean()

        #expect(await journal.entries == ["databases", "worktrees"])
        let call = try #require(await databaseCleaner.calls.first)
        #expect(call.items == shown)
        #expect(call.roots == model.roots)
        #expect(await cleaner.calls.first?.items == [Fixture.merged, Fixture.stale, Fixture.unsaved])
        #expect(await cleaner.calls.first?.confirmed == [Fixture.unsaved.id])
        // The worktree cleaner's fallback free space is the one measured after the databases went.
        let dropped = DatabaseFixture.droppedAll(shown)
        #expect(await cleaner.calls.first?.freeBytes == dropped.freeAfter)
        #expect(model.phase == .results)
    }

    @Test func summaryMeasuresAcrossBoth() async {
        let databaseReport = DatabaseCleanupReport(
            results: [
                DatabaseCleanupResult(
                    id: DatabaseFixture.orphanDump.id, name: DatabaseFixture.orphanDump.name,
                    outcome: DatabaseRemovalOutcome(dumpTrashedTo: Fixture.url(".Trash/d.dump"), dumpBytes: 20))
            ], freeBefore: 100, freeAfter: 300, dumpsTrashedBytes: 20)
        let worktreeReport = CleanupReport(
            results: [CleanupResult(id: Fixture.merged.id, outcome: RemovalOutcome(pruned: true))], freeBefore: 300,
            freeAfter: 700, trashedBytes: 50)
        let model = makeModel(
            FakeScanner(Fixture.report([Fixture.merged])), cleaner: FakeCleaner(answer: { _ in worktreeReport }),
            databases: FakeDatabaseScanner(DatabaseFixture.report([DatabaseFixture.orphanDump])),
            databaseCleaner: FakeDatabaseCleaner(answer: { _ in databaseReport }))
        await model.scan()
        await model.clean()
        await model.confirmClean()

        let summary = model.cleanupSummary
        #expect(summary?.databases == databaseReport)
        #expect(summary?.worktrees == worktreeReport)
        #expect(summary?.freeBefore == 100, "measured before the first section")
        #expect(summary?.freeAfter == 700, "measured after the last section")
        #expect(summary?.freedBytes == 600)
        #expect(summary?.trashedBytes == 70, "worktrees and dumps")

        // One section alone: its own figures.
        let alone = CleanupSummary(databases: databaseReport, worktrees: nil)
        #expect(alone.freeBefore == 100 && alone.freeAfter == 300 && alone.trashedBytes == 20)
        let lessAfter = CleanupSummary(
            databases: nil,
            worktrees: CleanupReport(results: [], freeBefore: 900, freeAfter: 800, trashedBytes: 0))
        #expect(lessAfter.freedBytes == 0, "never a negative amount")
    }

    /// Ruling R14: the scan makes nothing selectable while the owners are unverified; nothing counts or cleans.
    @Test func unverifiedOwnersLeaveNothingToSelectOrClean() async {
        let unverified = DatabaseFixture.unverified(DatabaseFixture.representative)
        let databaseCleaner = FakeDatabaseCleaner()
        let model = makeModel(
            FakeScanner(Fixture.report([Fixture.merged])),
            databases: FakeDatabaseScanner(DatabaseFixture.report(unverified, gaps: InventoryGaps(gitMissing: true))),
            databaseCleaner: databaseCleaner)
        await model.scan()

        #expect(model.databaseSelection.isEmpty)
        for item in unverified { model.toggleDatabase(item.id) }
        #expect(model.databaseSelection.isEmpty)
        #expect(model.selectedBytes == Fixture.merged.size)
        #expect(model.freeableBytes == Fixture.merged.size, "no database counts as freeable")
        #expect(model.databaseFoundBytes == unverified.reduce(0) { $0 + $1.size }, "found still shows them")

        // The worktree alone cleans at once: no sheet, no database cleaner.
        await model.clean()
        #expect(!model.isConfirming)
        #expect(await databaseCleaner.calls.isEmpty)

        // Nothing left selected: the Clean bar has nothing to do.
        await model.scan()
        model.toggle(Fixture.merged.id)
        #expect(!model.hasSelection)
    }

    /// A section whose free space could not be read reports 0 before and 0 after; the other section's reading
    /// stands, and nothing is made up.
    @Test func summaryIgnoresAnUnmeasuredSection() {
        let unmeasuredDatabases = DatabaseCleanupReport(
            results: [], freeBefore: 0, freeAfter: 0, dumpsTrashedBytes: 20)
        let worktrees = CleanupReport(results: [], freeBefore: 300, freeAfter: 700, trashedBytes: 50)
        let mixed = CleanupSummary(databases: unmeasuredDatabases, worktrees: worktrees)
        #expect(mixed.freeBefore == 300 && mixed.freeAfter == 700 && mixed.freedBytes == 400)
        #expect(mixed.trashedBytes == 70)

        let databases = DatabaseCleanupReport(results: [], freeBefore: 100, freeAfter: 300, dumpsTrashedBytes: 0)
        let unmeasuredWorktrees = CleanupReport(results: [], freeBefore: 0, freeAfter: 0, trashedBytes: 0)
        let other = CleanupSummary(databases: databases, worktrees: unmeasuredWorktrees)
        #expect(other.freeBefore == 100 && other.freeAfter == 300 && other.freedBytes == 200)

        let neither = CleanupSummary(databases: unmeasuredDatabases, worktrees: unmeasuredWorktrees)
        #expect(neither.freedBytes == 0)
        #expect(CleanupSummary(databases: unmeasuredDatabases, worktrees: nil).freedBytes == 0)
    }

    @Test func rescanKeepsDatabaseSelection() async {
        // The linked one fails and stays; the orphans go; on the rescan the other orphan has become in use.
        let failed: @Sendable ([DatabaseItem]) -> DatabaseCleanupReport = { items in
            DatabaseCleanupReport(
                results: items.map {
                    $0.id == DatabaseFixture.linked.id
                        ? DatabaseCleanupResult(id: $0.id, name: $0.name, error: .changedSinceConfirmation)
                        : DatabaseCleanupResult(id: $0.id, name: $0.name, outcome: DatabaseRemovalOutcome())
                }, freeBefore: 100, freeAfter: 200, dumpsTrashedBytes: 0)
        }
        let ambiguousBusy = DatabaseFixture.database(
            DatabaseFixture.ambiguous.name, oid: DatabaseFixture.ambiguous.id.oid, size: 52_000_000,
            status: DatabaseFixture.ambiguous.status, connections: 1)
        let databases = FakeDatabaseScanner(
            DatabaseFixture.report(DatabaseFixture.representative),
            DatabaseFixture.report([DatabaseFixture.projectBase, DatabaseFixture.linked, ambiguousBusy]))
        let model = makeModel(
            FakeScanner(Fixture.report([])), databases: databases,
            databaseCleaner: FakeDatabaseCleaner(answer: failed))
        await model.scan()
        model.toggleDatabase(DatabaseFixture.linked.id)
        model.toggleDatabase(DatabaseFixture.ambiguous.id)
        await model.clean()
        await model.confirmClean()

        #expect(await databases.callCount == 2, "the cleanup rescans both sections")
        // Dropped ones are gone, the no longer selectable one is dropped, the user's own pick is kept.
        #expect(model.databaseSelection == [DatabaseFixture.linked.id])
        #expect(model.cleanupSummary?.databases?.results.count == 4)

        // The next manual scan preselects anew (no orphan left: nothing).
        await model.scan()
        #expect(model.databaseSelection.isEmpty)
        #expect(model.cleanupSummary == nil)
    }

    @Test func databaseNotes() {
        let home = URL(filePath: Fixture.root, directoryHint: .isDirectory)
        let roots = [Fixture.url("dev"), Fixture.url("Projects")]
        func notes(_ report: DatabaseScanReport, roots: [URL] = roots) -> [DatabaseCardView.Note] {
            DatabaseCardView.notes(for: report, roots: roots, home: home)
        }
        #expect(notes(DatabaseFixture.report([], missingTool: "psql")) == [.psqlMissing])
        #expect(notes(DatabaseFixture.none) == [])
        // Ruling R17: the note names the folders the owners were read from.
        #expect(notes(DatabaseFixture.report([DatabaseFixture.orphan])) == [.linksGuessed(roots: "~/dev, ~/Projects")])
        #expect(notes(DatabaseFixture.report([DatabaseFixture.orphan]), roots: []) == [.linksGuessed(roots: nil)])
        let busy = DatabaseFixture.report(
            [DatabaseFixture.orphan],
            servers: [
                DatabaseFixture.server: .ok(major: 17), DatabaseFixture.otherServer: .needsPassword,
                PostgresServer(socketDirectory: Fixture.url("pg-c"), port: 5440): .failed("FATAL: too many clients"),
                PostgresServer(socketDirectory: Fixture.url("pg-d"), port: 5441): .failed(""),
            ],
            gaps: InventoryGaps(
                failedRepos: [Fixture.url("dev/shop/.git")], unreadablePaths: [Fixture.url("dev/infra/data")]),
            skippedNonUTF8: 2)
        #expect(
            notes(busy) == [
                .needsPassword(server: "Postgres · 5434"),
                .serverFailed(server: "Postgres · 5440", message: "FATAL: too many clients"),
                // An empty first line says nothing: the note falls back to a sentence of its own.
                .serverFailed(server: "Postgres · 5441", message: nil),
                .linksNotChecked(.repositories("~/dev/shop")), .linksNotChecked(.folders("~/dev/infra/data")),
                .linksGuessed(roots: "~/dev, ~/Projects"), .skippedNonUTF8(2),
            ])
        // Without git nothing else was read: only that is said.
        let noGit = DatabaseFixture.report(
            [DatabaseFixture.orphan], gaps: InventoryGaps(gitMissing: true, unreadablePaths: [Fixture.url("x")]))
        #expect(notes(noGit) == [.linksNotChecked(.gitMissing), .linksGuessed(roots: "~/dev, ~/Projects")])
        // Two servers on one port (only with DUSTPAN_PG_SOCKET_DIRS): the folder tells them apart.
        let samePort = PostgresServer(socketDirectory: Fixture.url("pg-c"), port: 5434)
        #expect(
            notes(DatabaseFixture.report([], servers: [DatabaseFixture.otherServer: .needsPassword, samePort: .needsPassword]))
                == [
                    .needsPassword(server: "Postgres · 5434 (\(DatabaseFixture.otherServer.socketDirectory.path(percentEncoded: false)))"),
                    .needsPassword(server: "Postgres · 5434 (\(samePort.socketDirectory.path(percentEncoded: false)))"),
                ])
        #expect(DatabaseCardView.showsNoServers(DatabaseFixture.none))
        #expect(!DatabaseCardView.showsNoServers(DatabaseFixture.report([], missingTool: "psql")))
        #expect(!DatabaseCardView.showsNoServers(DatabaseFixture.report([])))
    }

    @Test func pathsAreShownFromHome() {
        let home = URL(filePath: "/Users/synthetic", directoryHint: .isDirectory)
        #expect(displayPath(URL(filePath: "/Users/synthetic/dev"), home: home) == "~/dev")
        #expect(displayPath(URL(filePath: "/Users/synthetic/dev/", directoryHint: .isDirectory), home: home) == "~/dev")
        #expect(displayPath(URL(filePath: "/Users/synthetic"), home: home) == "~")
        // A whole component: a neighbour of home whose name starts the same is not inside it.
        #expect(displayPath(URL(filePath: "/Users/synthetic-2/dev"), home: home) == "/Users/synthetic-2/dev")
        #expect(displayPath(URL(filePath: "/Volumes/work/src"), home: home) == "/Volumes/work/src")
        // A repository goes by its folder, not by its `.git`.
        #expect(
            LinksGap.all(InventoryGaps(failedRepos: [URL(filePath: "/Users/synthetic/dev/shop/.git")]), home: home)
                == [.repositories("~/dev/shop")])
        #expect(pathList(["a", "b", "c"]) == "a, b, c")
        #expect(pathList(["a", "b", "c", "d"]) == "a, b, c, …")
    }

    /// The card names the folders this scan read: the roots it was given, not today's.
    @Test func scannedRootsAreTheScansOwn() async {
        let model = makeModel(FakeScanner(Fixture.report([])))
        #expect(model.scannedRoots.isEmpty)
        await model.scan()
        #expect(model.scannedRoots == model.roots && !model.scannedRoots.isEmpty)
    }

    @Test func linkTextFollowsTheOwners() {
        #expect(DatabaseRowView.link(of: DatabaseFixture.linked.status) == .worktree(repo: "shop", folder: "ft-212"))
        #expect(DatabaseRowView.link(of: DatabaseFixture.inUse.status) == .branch("fix/ft-300"))
        #expect(DatabaseRowView.link(of: DatabaseFixture.ambiguous.status) == .several("ft-267, ft-2678"))
        #expect(DatabaseRowView.link(of: .orphan) == nil)
        #expect(DatabaseRowView.link(of: .projectBase) == nil)
        #expect(DatabaseRowView.link(of: .unlinked) == nil)
        // A detached worktree: the folder name; an owner with neither: the repository.
        let detached = DatabaseOwner(repoName: "shop", branch: nil, worktreePath: Fixture.url("ft-99x"))
        #expect(DatabaseRowView.link(of: .linked([detached])) == .worktree(repo: "shop", folder: "ft-99x"))
        let bare = DatabaseOwner(repoName: "shop", branch: nil, worktreePath: nil)
        #expect(DatabaseRowView.link(of: .linked([bare, detached])) == .several("shop, ft-99x"))
    }

    // MARK: What the scan could not do

    @Test func missingGitIsSurfaced() async {
        let (model, _) = await scannedModel([])
        model.report = WorktreeScanReport(missingTool: "git")
        #expect(WorktreeCardView.notes(for: model.report!, now: Fixture.now) == [.gitMissing])

        let scanner = FakeScanner(WorktreeScanReport(missingTool: "git"))
        let fresh = makeModel(scanner)
        await fresh.scan()
        #expect(fresh.phase == .results)
        #expect(fresh.report?.missingTool == "git")
        #expect(fresh.selection.isEmpty)
    }

    @Test func failedUsageCheckAndSkippedRepositoriesAreSurfaced() async throws {
        let report = WorktreeScanReport(
            items: [Fixture.inUse], prCheck: .checked, remoteRefsFetchedAt: Fixture.now,
            usageCheckFailed: true, skipped: ["\(Fixture.root)/broken/.git", "\(Fixture.root)/other/.git"])
        let model = makeModel(FakeScanner(report))
        await model.scan()
        #expect(model.selection.isEmpty)
        #expect(
            WorktreeCardView.notes(for: try #require(model.report), now: Fixture.now)
                == [.usageCheckFailed, .skipped(2)])
    }

    @Test func pullRequestCheckStatesAreSurfaced() {
        func notes(_ status: PRCheckStatus) -> [WorktreeCardView.Note] {
            WorktreeCardView.notes(for: WorktreeScanReport(prCheck: status), now: Fixture.now)
        }
        #expect(notes(.checked) == [])
        #expect(notes(.disabled) == [.prCheckOff])
        #expect(notes(.ghMissing) == [.ghMissing])
        #expect(notes(.failed("HTTP 502")) == [.prCheckFailed("HTTP 502")])
    }

    @Test func ageOfRemoteDataIsSurfaced() {
        func notes(fetchedDaysAgo: Double?, items: [WorktreeItem]) -> [WorktreeCardView.Note] {
            WorktreeCardView.notes(for: Fixture.report(items, fetchedDaysAgo: fetchedDaysAgo), now: Fixture.now)
        }
        #expect(notes(fetchedDaysAgo: 0.5, items: [Fixture.merged]) == [])
        #expect(notes(fetchedDaysAgo: 3, items: [Fixture.merged]) == [.remoteDataAge(days: 3)])
        #expect(notes(fetchedDaysAgo: nil, items: [Fixture.merged]) == [.remoteDataNeverFetched])
        // Folders unknown to git are not judged by remote data.
        #expect(notes(fetchedDaysAgo: nil, items: [Fixture.unknown]) == [])
        #expect(notes(fetchedDaysAgo: nil, items: []) == [])
    }

    // MARK: Junk and Development

    @Test func scanRunsThreeSectionsAndPreselects() async {
        let scanner = FakeScanner(Fixture.report(Fixture.representative))
        await scanner.holdNextScan()
        let databases = FakeDatabaseScanner(DatabaseFixture.report(DatabaseFixture.representative))
        let files = FakeFileScanner(FileFixture.report())
        let model = makeModel(scanner, databases: databases, files: files)
        let scan = Task { await model.scan() }
        await scanner.waitUntilHeld()
        // The worktree scan is held: the other two must not wait for it.
        while await files.callCount == 0 { await Task.yield() }
        while await databases.callCount == 0 { await Task.yield() }
        #expect(model.phase == .scanning)
        await scanner.release()
        await scan.value

        #expect(model.phase == .results)
        #expect(await files.calls == [model.roots])
        #expect(model.fileReport == FileFixture.report())
        #expect(
            model.fileSelection
                == Set(
                    [
                        FileFixture.appCache, FileFixture.uvCache, FileFixture.installer, FileFixture.derivedData,
                        FileFixture.simulator, FileFixture.otherSimulator, FileFixture.nodeModules,
                        FileFixture.coverage, FileFixture.bigLog,
                    ].map(\.id)))
        #expect(model.selection == [Fixture.merged.id, Fixture.stale.id], "the worktrees are preselected as before")
        #expect(model.databaseSelection == [DatabaseFixture.orphanDump.id, DatabaseFixture.orphan.id])
    }

    @Test func anUnselectableFileIsNeverPreselected() async {
        var odd = FileFixture.busyCache
        odd.preselected = true
        let model = makeModel(FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report([odd])))
        await model.scan()
        #expect(model.fileSelection.isEmpty)
        model.toggleFile(odd.id)
        #expect(model.fileSelection.isEmpty, "a busy item cannot be selected by hand either")
    }

    /// The group checkbox selects what a scan may preselect: never "apps need it" or "system" items, which need an
    /// individual click; "all selected" counts only the others.
    @Test func groupToggleSelectsOnlyAutoSelectable() async {
        let model = makeModel(FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report()))
        await model.scan()
        // App caches: one preselected, one system cache, one busy.
        #expect(model.selectedCount(in: .appCaches) == 1 && model.selectableCount(in: .appCaches) == 2)
        #expect(model.groupState(.appCaches) == .on, "the system cache does not count")

        model.toggleGroup(.appCaches)
        #expect(!model.fileSelection.contains(FileFixture.appCache.id))
        #expect(model.groupState(.appCaches) == .off)

        model.toggleGroup(.appCaches)
        #expect(model.fileSelection.contains(FileFixture.appCache.id))
        #expect(!model.fileSelection.contains(FileFixture.systemCache.id), "a system cache needs its own click")
        #expect(!model.fileSelection.contains(FileFixture.busyCache.id), "a busy item is never selected")
        #expect(model.groupState(.appCaches) == .on)

        // Picked by hand, then the group switched off: everything of the group goes.
        model.toggleFile(FileFixture.systemCache.id)
        #expect(model.groupState(.appCaches) == .on)
        model.toggleGroup(.appCaches)
        #expect(model.fileSelection.isDisjoint(with: [FileFixture.appCache.id, FileFixture.systemCache.id]))
        #expect(model.groupState(.appCaches) == .off)

        // "Apps need it" is left out the same way; other groups are untouched.
        model.toggleGroup(.userCaches)
        model.toggleGroup(.userCaches)
        #expect(model.fileSelection.contains(FileFixture.uvCache.id))
        #expect(!model.fileSelection.contains(FileFixture.models.id))
        #expect(model.groupState(.userCaches) == .on)
        #expect(model.fileSelection.contains(FileFixture.installer.id))

        // A group with nothing selectable stays off and cannot be toggled on.
        let busy = makeModel(
            FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report([FileFixture.busyCache])))
        await busy.scan()
        busy.toggleGroup(.appCaches)
        #expect(busy.fileSelection.isEmpty && busy.groupState(.appCaches) == .off)

        // Only system items: the checkbox selects nothing, but clears a hand-picked one.
        let system = makeModel(
            FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report([FileFixture.systemCache])))
        await system.scan()
        system.toggleGroup(.appCaches)
        #expect(system.fileSelection.isEmpty && system.groupState(.appCaches) == .off)
        system.toggleFile(FileFixture.systemCache.id)
        #expect(system.groupState(.appCaches) == .mixed)
        system.toggleGroup(.appCaches)
        #expect(system.fileSelection.isEmpty && system.groupState(.appCaches) == .off)
    }

    /// The section checkbox (Junk, Development): selects what every group checkbox of the section would, clears the
    /// whole section, and leaves the other section alone.
    @Test func sectionToggleSelectsAndClearsTheWholeSection() async {
        let model = makeModel(FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report()))
        await model.scan()
        let junkIDs = Set(model.fileGroups(in: .junk).flatMap { model.fileItems(in: $0) }.map(\.id))
        let autoJunk = model.fileGroups(in: .junk).reduce(into: Set<URL>()) {
            $0.formUnion(model.groupSelectableIDs(in: $1))
        }
        let developer = model.fileSelection.subtracting(junkIDs)
        #expect(!developer.isEmpty, "the fixture preselects development items")

        model.fileSelection.subtract(junkIDs)
        #expect(model.sectionState(.junk) == .off)

        model.toggleSection(.junk)
        #expect(model.fileSelection.intersection(junkIDs) == autoJunk, "what the group checkboxes would select")
        #expect(!model.fileSelection.contains(FileFixture.systemCache.id), "a system cache needs its own click")
        #expect(!model.fileSelection.contains(FileFixture.busyCache.id), "a busy item is never selected")
        #expect(model.sectionState(.junk) == .on)
        #expect(model.fileSelection.subtracting(junkIDs) == developer, "Development is untouched")

        // Picked by hand, then the section switched off: everything of the section goes.
        model.toggleFile(FileFixture.systemCache.id)
        #expect(model.sectionState(.junk) == .on)
        model.toggleSection(.junk)
        #expect(model.fileSelection.isDisjoint(with: junkIDs))
        #expect(model.sectionState(.junk) == .off)
        #expect(model.fileSelection == developer)

        // Some selected: mixed; a click selects the rest.
        model.toggleFile(FileFixture.appCache.id)
        #expect(model.sectionState(.junk) == .mixed)
        model.toggleSection(.junk)
        #expect(model.sectionState(.junk) == .on)

        // A section with nothing selectable stays off and cannot be toggled on.
        let busy = makeModel(
            FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report([FileFixture.busyCache])))
        await busy.scan()
        busy.toggleSection(.junk)
        #expect(busy.fileSelection.isEmpty && busy.sectionState(.junk) == .off)
    }

    @Test func fileTogglesAreRefusedWhileScanning() async {
        let files = FakeFileScanner(FileFixture.report())
        let model = makeModel(FakeScanner(Fixture.report([])), files: files)
        await model.scan()
        let before = model.fileSelection
        await files.holdNextScan()
        let rescan = Task { await model.scan() }
        await files.waitUntilHeld()
        model.toggleFile(FileFixture.appCache.id)
        model.toggleGroup(.userCaches)
        model.toggleSection(.junk)
        model.toggleSection(.developer)
        #expect(model.fileSelection == before)
        await files.release()
        await rescan.value
    }

    @Test func fileSelectionAddsToTotalsBySection() async {
        let model = makeModel(FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report()))
        await model.scan()
        let selected = FileFixture.representative.filter { model.fileSelection.contains($0.id) }
        #expect(model.selectedBytes == selected.reduce(0) { $0 + $1.size })
        let selectable = FileFixture.representative.filter(\.selectable)
        #expect(model.freeableBytes == selectable.reduce(0) { $0 + $1.size })
        #expect(model.foundBytes == FileFixture.representative.reduce(0) { $0 + $1.size })
        #expect(model.fileFoundBytes(in: .junk) == FileFixture.junk.reduce(0) { $0 + $1.size })
        #expect(model.fileFoundBytes(in: .developer) == FileFixture.development.reduce(0) { $0 + $1.size })
        #expect(model.selectedFileCount(in: .junk) == 3)
        #expect(model.fileGroups(in: .junk) == [.appCaches, .userCaches, .logs, .installers])
        #expect(
            model.fileGroups(in: .developer)
                == [.xcodeDerivedData, .xcodeArchives, .simulators, .projectDependencies, .projectJunk, .projectLogs])
        #expect(model.groupSize(.simulators) == FileFixture.simulator.size + FileFixture.otherSimulator.size)
        #expect(model.hasSelection)
    }

    /// A worktree and its `node_modules`: the folder inside goes with the tree and counts once.
    @Test func nestedAcrossSectionsCountedOnce() async {
        let model = makeModel(
            FakeScanner(Fixture.report([Fixture.merged])),
            files: FakeFileScanner(FileFixture.report([FileFixture.nodeModules, FileFixture.coverage])))
        await model.scan()
        #expect(model.selection == [Fixture.merged.id])
        #expect(model.fileSelection == [FileFixture.nodeModules.id, FileFixture.coverage.id])
        #expect(model.selectedBytes == Fixture.merged.size + FileFixture.coverage.size)
        #expect(model.freeableBytes == Fixture.merged.size + FileFixture.coverage.size)
        #expect(model.foundBytes == Fixture.merged.size + FileFixture.coverage.size)

        // Without the tree the folder inside counts on its own.
        model.toggle(Fixture.merged.id)
        #expect(model.selectedBytes == FileFixture.nodeModules.size + FileFixture.coverage.size)
        // The card still shows the folder's own size.
        #expect(model.fileFoundBytes(in: .developer) == FileFixture.nodeModules.size + FileFixture.coverage.size)
    }

    /// The Trash is reversible: no sheet.
    @Test func trashOnlySelectionCleansWithoutSheet() async {
        let fileCleaner = FakeFileCleaner()
        let free = FakeFreeSpace(50_000_000_000)
        let model = makeModel(
            FakeScanner(Fixture.report([])), free: free, files: FakeFileScanner(FileFixture.report(FileFixture.trashOnly)),
            fileCleaner: fileCleaner)
        await model.scan()
        let chosen = FileFixture.trashOnly.filter { model.fileSelection.contains($0.id) }
        #expect(!chosen.isEmpty)
        await model.clean()

        #expect(!model.isConfirming && model.pendingFiles.isEmpty)
        #expect(await fileCleaner.calls == [FakeFileCleaner.Call(items: chosen, alsoRemoved: [])])
        var expected = CleanupSummary(databases: nil, files: FileFixture.cleanedAll(chosen), worktrees: nil)
        // The fixture's Trash places are not in the (fake) Trash: counted, not recorded.
        expected.untrackedTrashCount = chosen.count
        #expect(model.cleanupSummary == expected)
        #expect(model.cleanedFiles[FileFixture.appCache.id] == FileFixture.appCache)
        #expect(model.phase == .results)
    }

    @Test func simulatorsAskToConfirm() async {
        let fileCleaner = FakeFileCleaner()
        let model = makeModel(
            FakeScanner(Fixture.report([])),
            files: FakeFileScanner(FileFixture.report([FileFixture.appCache, FileFixture.simulator])),
            fileCleaner: fileCleaner)
        await model.scan()
        await model.clean()

        #expect(model.isConfirming)
        #expect(model.pendingFiles == [FileFixture.appCache, FileFixture.simulator])
        #expect(model.pendingConfirmation.isEmpty && model.pendingDatabases.isEmpty)
        #expect(await fileCleaner.calls.isEmpty, "nothing is removed before the answer")

        // While the sheet is open the selection changes: the sheet's list is what gets cleaned.
        model.toggleFile(FileFixture.appCache.id)
        model.cancelClean()
        #expect(!model.isConfirming && model.pendingFiles.isEmpty)
        #expect(await fileCleaner.calls.isEmpty)

        model.toggleFile(FileFixture.appCache.id)
        await model.clean()
        let shown = model.pendingFiles
        model.toggleFile(FileFixture.appCache.id)
        await model.confirmClean()
        #expect(await fileCleaner.calls.map(\.items) == [shown])
        #expect(!model.isConfirming)
    }

    @Test func logsToEmptyAskToConfirm() async {
        let model = makeModel(
            FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report([FileFixture.bigLog])))
        await model.scan()
        await model.clean()
        #expect(model.isConfirming)
        #expect(model.pendingFiles == [FileFixture.bigLog])
    }

    @Test func orderDatabasesFilesWorktrees() async throws {
        let journal = CallJournal()
        let cleaner = FakeCleaner(journal: journal)
        let databaseCleaner = FakeDatabaseCleaner(journal: journal)
        let fileCleaner = FakeFileCleaner(journal: journal)
        let pruneOnly = Fixture.registered(Fixture.facts("old-review", daysIdle: 40, prunable: true), size: 0)
        #expect(pruneOnly.verdict.action == .pruneOnly)
        let model = makeModel(
            FakeScanner(Fixture.report([Fixture.merged, Fixture.unknown, pruneOnly, Fixture.fresh])), cleaner: cleaner,
            databases: FakeDatabaseScanner(DatabaseFixture.report([DatabaseFixture.orphan])),
            databaseCleaner: databaseCleaner,
            files: FakeFileScanner(FileFixture.report([FileFixture.nodeModules, FileFixture.appCache])),
            fileCleaner: fileCleaner)
        await model.scan()
        model.toggle(Fixture.unknown.id)
        #expect(model.selection == [Fixture.merged.id, Fixture.unknown.id, pruneOnly.id])
        await model.clean()
        #expect(model.isConfirming)
        await model.confirmClean()

        #expect(await journal.entries == ["databases", "files", "worktrees"])
        let call = try #require(await fileCleaner.calls.first)
        #expect(call.items == [FileFixture.nodeModules, FileFixture.appCache])
        // Trees that go to the Trash take what is inside them; a prune-only tree leaves its folder.
        #expect(call.alsoRemoved == [Fixture.merged.id, Fixture.unknown.id])
        // The worktree cleaner's fallback free space is the one measured after the files went.
        let files = FileFixture.cleanedAll(call.items)
        #expect(await cleaner.calls.first?.freeBytes == files.freeAfter)
        #expect(model.cleanupSummary?.files == files)
        #expect(model.cleanupSummary?.freeBefore == DatabaseFixture.droppedAll([DatabaseFixture.orphan]).freeBefore)
    }

    @Test func rescanKeepsFileSelection() async {
        // The app cache fails and stays; the uv cache goes; on the rescan the models folder has become busy.
        let failed: @Sendable ([FileItem]) -> FileCleanupReport = { items in
            FileCleanupReport(
                results: items.map {
                    $0.id == FileFixture.appCache.id
                        ? FileCleanupResult(id: $0.id, title: $0.title, error: .inUse)
                        : FileCleanupResult(id: $0.id, title: $0.title, outcome: FileOutcome())
                }, freeBefore: 100, freeAfter: 200, trashedBytes: 0)
        }
        var busyModels = FileFixture.models
        busyModels.selectable = false
        busyModels.badges = [.inUse]
        let files = FakeFileScanner(
            FileFixture.report([FileFixture.appCache, FileFixture.uvCache, FileFixture.models, FileFixture.systemCache]),
            FileFixture.report([FileFixture.appCache, busyModels, FileFixture.systemCache]))
        let model = makeModel(FakeScanner(Fixture.report([])), files: files, fileCleaner: FakeFileCleaner(answer: failed))
        await model.scan()
        model.toggleFile(FileFixture.models.id)
        #expect(model.fileSelection == [FileFixture.appCache.id, FileFixture.uvCache.id, FileFixture.models.id])
        await model.clean()
        #expect(!model.isConfirming)

        #expect(await files.callCount == 2, "the cleanup rescans")
        // The cleaned one is gone, the no longer selectable one is dropped, the failed one stays selected, and the
        // system cache the user left alone is not preselected.
        #expect(model.fileSelection == [FileFixture.appCache.id])
        #expect(model.cleanupSummary?.files?.results.count == 3)

        // The next manual scan preselects anew.
        await model.scan()
        #expect(model.fileSelection == [FileFixture.appCache.id])
        #expect(model.cleanupSummary == nil)
    }

    /// Found and freeable figures are cached per report: they follow a new report, and views that read them hear of it.
    @Test func cachedTotalsFollowTheReportsAndNotify() async {
        let model = makeModel(FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report()))
        await model.scan()
        #expect(model.foundBytes == FileFixture.representative.reduce(0) { $0 + $1.size })

        nonisolated(unsafe) var notified = false
        withObservationTracking {
            _ = model.foundBytes
        } onChange: {
            notified = true
        }
        model.fileReport = FileFixture.report([FileFixture.appCache])
        #expect(notified, "a view showing the total must redraw")
        #expect(model.foundBytes == FileFixture.appCache.size)
        #expect(model.freeableBytes == FileFixture.appCache.size)
        #expect(model.fileFoundBytes(in: .junk) == FileFixture.appCache.size)
        #expect(model.fileFoundBytes(in: .developer) == 0)
        #expect(model.groupSize(.appCaches) == FileFixture.appCache.size && model.groupSize(.simulators) == 0)

        model.report = Fixture.report([Fixture.merged])
        #expect(model.worktreeFoundBytes == Fixture.merged.size)
        #expect(model.foundBytes == Fixture.merged.size + FileFixture.appCache.size)
        model.databaseReport = DatabaseFixture.report([DatabaseFixture.orphan])
        #expect(model.databaseFoundBytes == DatabaseFixture.orphan.size)
    }

    @Test func summaryMeasuresAcrossThreeSections() {
        let databases = DatabaseCleanupReport(results: [], freeBefore: 100, freeAfter: 300, dumpsTrashedBytes: 20)
        let files = FileCleanupReport(results: [], freeBefore: 300, freeAfter: 500, trashedBytes: 30)
        let worktrees = CleanupReport(results: [], freeBefore: 500, freeAfter: 900, trashedBytes: 50)
        let all = CleanupSummary(databases: databases, files: files, worktrees: worktrees)
        #expect(all.freeBefore == 100 && all.freeAfter == 900 && all.trashedBytes == 100)
        let filesAlone = CleanupSummary(databases: nil, files: files, worktrees: nil)
        #expect(filesAlone.freeBefore == 300 && filesAlone.freeAfter == 500 && filesAlone.trashedBytes == 30)
        let unmeasured = FileCleanupReport(results: [], freeBefore: 0, freeAfter: 0, trashedBytes: 0)
        let middle = CleanupSummary(databases: databases, files: unmeasured, worktrees: nil)
        #expect(middle.freeBefore == 100 && middle.freeAfter == 300, "an unmeasured section gives way")
        let last = CleanupSummary(databases: nil, files: files, worktrees: CleanupReport(results: [], freeBefore: 0, freeAfter: 0, trashedBytes: 0))
        #expect(last.freeAfter == 500)
    }

    @Test func headlineCountsFilesAndIgnoresNested() {
        func summary(_ results: [FileCleanupResult]) -> CleanupSummary {
            CleanupSummary(
                databases: nil, files: FileCleanupReport(results: results, freeBefore: 1, freeAfter: 2, trashedBytes: 0),
                worktrees: nil)
        }
        let a = FileFixture.appCache, b = FileFixture.uvCache
        let done = FileCleanupResult(id: a.id, title: a.title, outcome: FileOutcome())
        let nested = FileCleanupResult(id: b.id, title: b.title, skippedAsNested: true)
        let failed = FileCleanupResult(id: b.id, title: b.title, error: .gone)
        #expect(CleanupResultView.headline(of: summary([done, nested])) == .allRemoved)
        #expect(CleanupResultView.headline(of: summary([done, failed])) == .someFailed)
        #expect(CleanupResultView.headline(of: summary([failed])) == .nothingRemoved)
    }

    @Test func fileResultCountsFollowTheActions() {
        let items = [FileFixture.appCache, FileFixture.uvCache, FileFixture.bigLog, FileFixture.simulator, FileFixture.coverage]
        var results = FileFixture.cleanedAll(items).results
        results[4] = FileCleanupResult(id: FileFixture.coverage.id, title: "", skippedAsNested: true)
        let counts = CleanupResultView.fileCounts(
            results, items: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }))
        #expect(counts == .init(trashed: 2, emptied: 1, simulators: 1))
        // Without the items, the outcome alone tells a truncation and a known Trash place.
        #expect(CleanupResultView.fileCounts(results, items: [:]) == .init(trashed: 2, emptied: 1, simulators: 0))
    }

    @Test func fileNotes() {
        typealias Note = FileCardView.Note
        let everything = FileFixture.report(
            [], needsFullDiskAccess: true, skipped: [Fixture.url("a"), Fixture.url("b")],
            missingTools: ["lsof", "git", "xcrun"])
        #expect(FileCardView.notes(for: everything, section: .junk) == [.probeFailed, .fullDiskAccess, .skipped(2)])
        #expect(FileCardView.notes(for: everything, section: .developer) == [.notFound("git"), .notFound("xcrun")])
        // The worktree card already says git is missing: Development does not say it again.
        #expect(
            FileCardView.notes(for: everything, section: .developer, gitShownElsewhere: true) == [.notFound("xcrun")])
        #expect(FileCardView.notes(for: everything, section: .junk, gitShownElsewhere: true).count == 3)
        #expect(FileCardView.notes(for: FileFixture.report(), section: .junk) == [])
        #expect(FileCardView.notes(for: FileFixture.report(), section: .developer) == [])
    }

    // MARK: Apps

    /// Either scan waiting on macOS's question about other apps' data raises the header line.
    @Test func appDataPendingIsShown() async {
        let quiet = makeModel(FakeScanner(Fixture.report([])))
        await quiet.scan()
        #expect(!quiet.appDataPending)

        var files = FileFixture.report()
        files.appDataPending = true
        let byFiles = makeModel(FakeScanner(Fixture.report([])), files: FakeFileScanner(files))
        #expect(!byFiles.appDataPending, "nothing is pending before a scan")
        await byFiles.scan()
        #expect(byFiles.appDataPending)

        var apps = AppFixture.report()
        apps.appDataPending = true
        let byApps = makeModel(FakeScanner(Fixture.report([])), apps: FakeAppScanner(apps))
        await byApps.scan()
        #expect(byApps.appDataPending)
    }

    @Test func scanRunsFourSectionsAndPreselectsNoApps() async {
        let scanner = FakeScanner(Fixture.report(Fixture.representative))
        await scanner.holdNextScan()
        let apps = FakeAppScanner(AppFixture.report())
        let files = FakeFileScanner(FileFixture.report())
        let databases = FakeDatabaseScanner(DatabaseFixture.report(DatabaseFixture.representative))
        let model = makeModel(scanner, databases: databases, files: files, apps: apps)
        let scan = Task { await model.scan() }
        await scanner.waitUntilHeld()
        // The worktree scan is held: the other three must not wait for it.
        while await apps.callCount == 0, !Task.isCancelled { await Task.yield() }
        while await files.callCount == 0 { await Task.yield() }
        while await databases.callCount == 0 { await Task.yield() }
        #expect(model.phase == .scanning)
        await scanner.release()
        await scan.value

        #expect(model.phase == .results)
        #expect(model.appReport == AppFixture.report())
        #expect(model.appSelection.isEmpty, "removing an application is always the user's own decision")
        #expect(model.appLeftoverSelection.isEmpty, "no leftover is chosen without its application")
        #expect(model.selection == [Fixture.merged.id, Fixture.stale.id], "the other sections preselect as before")
        #expect(!model.fileSelection.isEmpty)
    }

    @Test func toggleAppSelectsBundleAndPreselectedLeftovers() async {
        let model = makeModel(FakeScanner(Fixture.report([])), apps: FakeAppScanner(AppFixture.report()))
        await model.scan()
        model.toggleApp(AppFixture.sample.id)

        #expect(model.appSelection == [AppFixture.sample.id])
        // Not the name another application has, not the group container, not the busy one.
        #expect(model.appLeftoverSelection == [AppFixture.cache.id, AppFixture.preferences.id])
        #expect(
            model.selectedBytes
                == AppFixture.sample.bundleSize + AppFixture.cache.item.size + AppFixture.preferences.item.size)
        #expect(model.hasSelection)
    }

    @Test func untoggleAppClearsItsLeftovers() async {
        let model = makeModel(FakeScanner(Fixture.report([])), apps: FakeAppScanner(AppFixture.report()))
        await model.scan()
        model.toggleApp(AppFixture.sample.id)
        model.toggleApp(AppFixture.editor.id)
        model.toggleLeftover(AppFixture.support.id)
        #expect(model.appLeftoverSelection.contains(AppFixture.support.id))

        model.toggleApp(AppFixture.sample.id)
        #expect(model.appSelection == [AppFixture.editor.id])
        #expect(model.appLeftoverSelection == Set(AppFixture.editor.leftovers.map(\.id)), "the other app keeps its own")
        model.toggleApp(AppFixture.editor.id)
        #expect(model.appSelection.isEmpty && model.appLeftoverSelection.isEmpty)
        #expect(model.selectedBytes == 0 && !model.hasSelection)
    }

    /// Two applications list the same leftover (e.g. two copies): deselecting one keeps it for the other.
    @Test func untoggleAppKeepsALeftoverTheOtherSelectedAppAlsoLists() async {
        let copy = AppFixture.app(
            "Sample Copy", bundleID: "com.example.sample", size: 400_000_000, leftovers: [AppFixture.cache])
        let model = makeModel(
            FakeScanner(Fixture.report([])), apps: FakeAppScanner(AppFixture.report([AppFixture.sample, copy])))
        await model.scan()
        model.toggleApp(AppFixture.sample.id)
        model.toggleApp(copy.id)
        #expect(model.appLeftoverSelection.contains(AppFixture.cache.id))

        model.toggleApp(AppFixture.sample.id)
        #expect(model.appSelection == [copy.id])
        #expect(model.appLeftoverSelection == [AppFixture.cache.id], "the shared leftover stays with the copy")
        model.toggleApp(copy.id)
        #expect(model.appLeftoverSelection.isEmpty)
    }

    /// Selecting an application opens it, so the leftovers it selects are in sight; deselecting leaves it open.
    @Test func selectingAnAppExpandsIt() async {
        let model = makeModel(FakeScanner(Fixture.report([])), apps: FakeAppScanner(AppFixture.report()))
        await model.scan()
        let sample = AppFixture.sample.id, editor = AppFixture.editor.id
        model.toggleApp(sample)
        var expanded = AppsCardView.expanded([editor], after: sample, selection: model.appSelection)
        #expect(expanded == [editor, sample])
        model.toggleApp(sample)
        expanded = AppsCardView.expanded(expanded, after: sample, selection: model.appSelection)
        #expect(expanded == [editor, sample])
        // A running application cannot be selected: it stays closed.
        model.toggleApp(AppFixture.player.id)
        #expect(AppsCardView.expanded([], after: AppFixture.player.id, selection: model.appSelection).isEmpty)
    }

    @Test func leftoverToggleNeedsSelectedApp() async {
        let model = makeModel(FakeScanner(Fixture.report([])), apps: FakeAppScanner(AppFixture.report()))
        await model.scan()
        model.toggleLeftover(AppFixture.support.id)
        model.toggleLeftover(AppFixture.cache.id)
        #expect(model.appLeftoverSelection.isEmpty, "leftovers are not removed without their application")

        model.toggleApp(AppFixture.sample.id)
        model.toggleLeftover(AppFixture.support.id)
        model.toggleLeftover(AppFixture.group.id)
        model.toggleLeftover(AppFixture.cache.id)
        model.toggleLeftover(AppFixture.savedState.id)
        model.toggleLeftover(Fixture.url("not-in-the-report"))
        #expect(
            model.appLeftoverSelection == [AppFixture.preferences.id, AppFixture.support.id, AppFixture.group.id],
            "a busy leftover cannot be chosen; the others follow their own checkbox")
        #expect(
            model.selectedBytes
                == AppFixture.sample.bundleSize + AppFixture.preferences.item.size + AppFixture.support.item.size
                + AppFixture.group.item.size)
    }

    @Test func runningAppCannotBeSelected() async {
        let model = makeModel(FakeScanner(Fixture.report([])), apps: FakeAppScanner(AppFixture.report()))
        await model.scan()
        model.toggleApp(AppFixture.player.id)
        model.toggleLeftover(AppFixture.player.leftovers[0].id)
        model.toggleApp(Fixture.url("Other.app"))
        #expect(model.appSelection.isEmpty && model.appLeftoverSelection.isEmpty)
        #expect(!model.hasSelection)
    }

    /// Ruling 14: an installed application is not junk; only what is selected counts, in "Clean N".
    @Test func appsNotInFoundOrFreeable() async {
        let model = makeModel(FakeScanner(Fixture.report([])), apps: FakeAppScanner(AppFixture.report()))
        await model.scan()
        #expect(model.foundBytes == 0 && model.freeableBytes == 0)
        model.toggleApp(AppFixture.editor.id)
        #expect(model.foundBytes == 0 && model.freeableBytes == 0)
        let editor = AppFixture.editor
        #expect(model.selectedBytes == editor.bundleSize + editor.leftovers[0].item.size)
        #expect(model.selectedAppBytes == model.selectedBytes)
    }

    /// `~/Library/Caches/com.example.sample` is both a Junk app cache and a leftover of Sample.
    @Test func appLeftoverAndJunkCountedOnce() async {
        let model = makeModel(
            FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report([AppFixture.junkCache])),
            apps: FakeAppScanner(AppFixture.report()))
        await model.scan()
        #expect(model.fileSelection == [AppFixture.junkCache.id])
        model.toggleApp(AppFixture.sample.id)
        #expect(model.appLeftoverSelection.contains(AppFixture.cache.id))
        #expect(
            model.selectedBytes
                == AppFixture.sample.bundleSize + AppFixture.cache.item.size + AppFixture.preferences.item.size)
    }

    @Test func appsCleanWithoutSheet() async {
        let apps = FakeAppScanner(AppFixture.report())
        let appCleaner = FakeAppCleaner()
        let model = makeModel(FakeScanner(Fixture.report([])), apps: apps, appCleaner: appCleaner)
        await model.scan()
        model.toggleApp(AppFixture.sample.id)
        await model.clean()

        #expect(!model.isConfirming, "everything goes to the Trash: no sheet")
        let leftovers = [AppFixture.sample.id: [AppFixture.cache, AppFixture.preferences]]
        #expect(
            await appCleaner.calls
                == [FakeAppCleaner.Call(apps: [AppFixture.sample], leftovers: leftovers, alsoRemoved: [])])
        var expected = CleanupSummary(
            databases: nil, apps: AppFixture.removedAll([AppFixture.sample], leftovers: leftovers), worktrees: nil)
        // The package and two leftovers; the fixture's Trash places are not in the (fake) Trash.
        expected.untrackedTrashCount = 3
        #expect(model.cleanupSummary == expected)
        #expect(await apps.callCount == 2, "the cleanup rescans")
        #expect(model.phase == .results)
    }

    @Test func appsGoWithTheRestWhenTheSheetIsConfirmed() async {
        let appCleaner = FakeAppCleaner()
        let model = makeModel(
            FakeScanner(Fixture.report([])), databases: FakeDatabaseScanner(DatabaseFixture.report([DatabaseFixture.orphan])),
            apps: FakeAppScanner(AppFixture.report()), appCleaner: appCleaner)
        await model.scan()
        model.toggleApp(AppFixture.editor.id)
        await model.clean()
        #expect(model.isConfirming, "the database asks")
        // Changed while the sheet is open: what was captured is what goes.
        model.toggleApp(AppFixture.sample.id)
        model.cancelClean()
        #expect(await appCleaner.calls.isEmpty)

        await model.clean()
        model.toggleApp(AppFixture.editor.id)
        await model.confirmClean()
        #expect(await appCleaner.calls.map(\.apps) == [[AppFixture.sample, AppFixture.editor]])
    }

    @Test func orderDatabasesFilesAppsWorktrees() async throws {
        let journal = CallJournal()
        let cleaner = FakeCleaner(journal: journal)
        // The uv cache fails and stays; the log is emptied in place; the rest goes to the Trash.
        let fileAnswer: @Sendable ([FileItem]) -> FileCleanupReport = { items in
            var report = FileFixture.cleanedAll(items)
            report.results = report.results.map {
                $0.id == FileFixture.uvCache.id ? FileCleanupResult(id: $0.id, title: $0.title, error: .inUse) : $0
            }
            return report
        }
        let fileCleaner = FakeFileCleaner(answer: fileAnswer, journal: journal)
        let appCleaner = FakeAppCleaner(journal: journal)
        let model = makeModel(
            FakeScanner(Fixture.report([Fixture.merged, Fixture.unknown, Fixture.fresh])), cleaner: cleaner,
            databases: FakeDatabaseScanner(DatabaseFixture.report([DatabaseFixture.orphan])),
            databaseCleaner: FakeDatabaseCleaner(journal: journal),
            files: FakeFileScanner(
                FileFixture.report([AppFixture.junkCache, FileFixture.uvCache, FileFixture.bigLog, FileFixture.nodeModules])),
            fileCleaner: fileCleaner, apps: FakeAppScanner(AppFixture.report()), appCleaner: appCleaner)
        await model.scan()
        model.toggle(Fixture.unknown.id)
        model.toggleApp(AppFixture.sample.id)
        await model.clean()
        #expect(model.isConfirming)
        await model.confirmClean()

        #expect(await journal.entries == ["databases", "files", "apps", "worktrees"])
        let call = try #require(await appCleaner.calls.first)
        #expect(call.apps == [AppFixture.sample])
        // What went to the Trash on the file step, then the trees the worktree step moves there: not the failed
        // cache, not the log emptied in place.
        #expect(
            call.alsoRemoved
                == [AppFixture.junkCache.id, FileFixture.nodeModules.id, Fixture.merged.id, Fixture.unknown.id])
        let apps = AppFixture.removedAll(call.apps, leftovers: call.leftovers)
        #expect(await cleaner.calls.first?.freeBytes == apps.freeAfter, "the worktrees fall back on the last reading")
        #expect(model.cleanupSummary?.apps == apps)
    }

    @Test func rescanKeepsAppSelection() async {
        let apps = FakeAppScanner(
            AppFixture.report(), AppFixture.report([AppFixture.sample, AppFixture.editor]))
        let failed: @Sendable ([AppItem], [URL: [AppLeftover]]) -> AppCleanupReport = { apps, _ in
            AppCleanupReport(
                results: apps.map { AppCleanupResult(id: $0.id, name: $0.info.name, error: .inUse) }, freeBefore: 1,
                freeAfter: 1, trashedBytes: 0)
        }
        let model = makeModel(
            FakeScanner(Fixture.report([])), apps: apps, appCleaner: FakeAppCleaner(answer: failed))
        await model.scan()
        model.toggleApp(AppFixture.sample.id)
        model.toggleLeftover(AppFixture.support.id)
        await model.clean()
        #expect(model.appSelection == [AppFixture.sample.id], "the application that stayed stays selected")
        #expect(model.appLeftoverSelection == [AppFixture.cache.id, AppFixture.preferences.id, AppFixture.support.id])
        await model.scan()
        #expect(model.appSelection.isEmpty && model.appLeftoverSelection.isEmpty, "a manual scan starts over")
    }

    @Test func quitThenRescan() async {
        let apps = FakeAppScanner(
            AppFixture.report(), AppFixture.report([AppFixture.sample, AppFixture.playerQuit, AppFixture.editor]))
        let quitter = FakeAppQuitter()
        let model = makeModel(FakeScanner(Fixture.report([])), apps: apps, appQuitter: quitter)
        await model.scan()
        model.toggleApp(AppFixture.sample.id)
        await model.quitApp(AppFixture.player.id)

        #expect(await quitter.calls == [AppFixture.player])
        #expect(await apps.callCount == 2, "the applications are read again")
        #expect(model.appReport?.items[1] == AppFixture.playerQuit)
        #expect(model.phase == .results)
        #expect(model.appSelection == [AppFixture.sample.id], "the selection survives")
        model.toggleApp(AppFixture.player.id)
        #expect(model.appSelection == [AppFixture.sample.id, AppFixture.player.id])

        // Only a running application is asked to quit.
        await model.quitApp(AppFixture.sample.id)
        #expect(await quitter.calls.count == 1)
    }

    @Test func headlineCountsApps() {
        func summary(_ results: [AppCleanupResult]) -> CleanupSummary {
            CleanupSummary(
                databases: nil,
                apps: AppCleanupReport(results: results, freeBefore: 1, freeAfter: 2, trashedBytes: 0),
                worktrees: nil)
        }
        let cache = AppFixture.cache
        let removed = AppCleanupResult(
            id: AppFixture.sample.id, name: "Sample",
            leftovers: [FileCleanupResult(id: cache.id, title: cache.item.title, outcome: FileOutcome())])
        let nested = AppCleanupResult(
            id: AppFixture.sample.id, name: "Sample",
            leftovers: [FileCleanupResult(id: cache.id, title: cache.item.title, skippedAsNested: true)])
        let leftoverFailed = AppCleanupResult(
            id: AppFixture.sample.id, name: "Sample",
            leftovers: [FileCleanupResult(id: cache.id, title: cache.item.title, error: .inUse)])
        // Its files were kept: they are not failures of their own.
        let kept = AppCleanupResult(
            id: AppFixture.editor.id, name: "Sample Editor", error: .recycleFailed("cancelled"),
            leftovers: [FileCleanupResult(id: cache.id, title: cache.item.title)])
        #expect(CleanupResultView.headline(of: summary([removed])) == .allRemoved)
        #expect(CleanupResultView.headline(of: summary([nested])) == .allRemoved)
        #expect(CleanupResultView.headline(of: summary([leftoverFailed])) == .someFailed)
        #expect(CleanupResultView.headline(of: summary([removed, kept])) == .someFailed)
        #expect(CleanupResultView.headline(of: summary([kept])) == .nothingRemoved)
    }

    @Test func summaryMeasuresAcrossFourSections() {
        let files = FileCleanupReport(results: [], freeBefore: 300, freeAfter: 500, trashedBytes: 30)
        let apps = AppCleanupReport(results: [], freeBefore: 500, freeAfter: 700, trashedBytes: 40)
        let worktrees = CleanupReport(results: [], freeBefore: 0, freeAfter: 0, trashedBytes: 50)
        let all = CleanupSummary(databases: nil, files: files, apps: apps, worktrees: worktrees)
        #expect(all.freeBefore == 300 && all.freeAfter == 700 && all.trashedBytes == 120)
    }

    @Test func appNotes() {
        typealias Note = AppsCardView.Note
        #expect(AppsCardView.notes(for: AppFixture.report()) == [])
        #expect(
            AppsCardView.notes(for: AppFixture.report(skipped: [Fixture.url("a")], probeFailed: true))
                == [.probeFailed, .skipped(1)])
    }

    // MARK: dustpan's own objects in the Trash; Time Machine snapshots

    /// The tree, the file, the package and its leftover went to the Trash: four records with the scan's sizes. The
    /// emptied log and the deleted simulator leave nothing in the Trash; the dump stays unrecorded, only counted.
    @Test func cleanupRecordsTrashedItems() async throws {
        let trash = try TempTrash()
        // The temp Trash and its files must outlive every use of the model, not just the last use of `trash`.
        defer { withExtendedLifetime(trash) {} }
        let (model, _) = try await Self.cleanedEverywhere(trash)
        let summary = try #require(model.cleanupSummary)
        let app = Self.sampleWithCache
        #expect(
            Set(model.trashRecords.map { "\($0.path.lastPathComponent) \($0.bytes) \($0.title)" }) == [
                "checkout-redesign \(Fixture.merged.size) \(Fixture.merged.title)",
                "org.example.app \(FileFixture.appCache.size) \(FileFixture.appCache.title)",
                "Sample.app \(app.bundleSize) Sample",
                "com.example.sample \(AppFixture.cache.item.size) \(AppFixture.cache.item.title)",
            ])
        for record in model.trashRecords {
            #expect(normalizedPath(record.path.deletingLastPathComponent().path(percentEncoded: false)) == trash.folder)
            var info = stat()
            #expect(lstat(record.path.path(percentEncoded: false), &info) == 0)
            #expect(record.inode == UInt64(info.st_ino))
        }
        #expect(model.purgeableBytes == Fixture.merged.size + FileFixture.appCache.size + app.bundleSize + AppFixture.cache.item.size)
        #expect(summary.dumpsInTrash == 1)
        #expect(summary.untrackedTrashCount == 0)
        // The emptied log, the deleted simulator and the dropped database.
        #expect(
            summary.expectedImmediateBytes
                == FileFixture.bigLog.size + FileFixture.simulator.size + DatabaseFixture.orphanDump.size)
        #expect(summary.purge == nil)
    }

    /// The Trash did not say where it put an item, or put it somewhere that is not the Trash's top level: the item is
    /// counted, never offered for removal.
    @Test func unknownTrashPlaceIsCountedNotRecorded() async throws {
        let trash = try TempTrash()
        // The temp Trash and its files must outlive every use of the model, not just the last use of `trash`.
        defer { withExtendedLifetime(trash) {} }
        let elsewhere = try trash.outside("org.example.app")
        let files = [FileFixture.appCache, FileFixture.uvCache]
        let fileCleaner = FakeFileCleaner(answer: { items in
            FileCleanupReport(
                results: items.map {
                    FileCleanupResult(
                        id: $0.id, title: $0.title,
                        outcome: FileOutcome(trashedTo: $0.id == FileFixture.appCache.id ? elsewhere : nil))
                }, freeBefore: 1_000, freeAfter: 1_000, trashedBytes: items.reduce(0) { $0 + $1.size })
        })
        let model = makeModel(
            FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report(files)),
            fileCleaner: fileCleaner, trash: trash.locator)
        await model.scan()
        await model.clean()
        let summary = try #require(model.cleanupSummary)
        #expect(model.trashRecords.isEmpty)
        #expect(model.purgeableBytes == 0)
        #expect(summary.untrackedTrashCount == 2)
        #expect(summary.dumpsInTrash == 0 && summary.expectedImmediateBytes == 0)
    }

    @Test func purgeNeedsConfirmation() async throws {
        let trash = try TempTrash()
        // The temp Trash and its files must outlive every use of the model, not just the last use of `trash`.
        defer { withExtendedLifetime(trash) {} }
        let purger = FakeTrashPurger()
        let (model, files) = try await Self.cleanedToTrash(trash, purger: purger)
        #expect(!model.isConfirmingPurge)
        model.askToPurgeTrash()
        #expect(model.isConfirmingPurge)
        // While the window is open no scan forgets the records and no cleanup adds to them.
        let scans = await files.callCount
        await model.scan()
        await model.clean()
        #expect(await files.callCount == scans)
        #expect(model.trashRecords.count == 4)
        model.cancelPurge()
        #expect(!model.isConfirmingPurge)
        #expect(await purger.calls.isEmpty)
        #expect(model.trashRecords.count == 4)
        #expect(model.cleanupSummary?.purge == nil)
        #expect(model.phase == .results)
    }

    /// The removal is for good: without the window open it removes nothing, whoever calls it.
    @Test func purgeWithoutAskingRemovesNothing() async throws {
        let trash = try TempTrash()
        defer { withExtendedLifetime(trash) {} }
        let purger = FakeTrashPurger()
        let (model, _) = try await Self.cleanedToTrash(trash, purger: purger)
        let records = model.trashRecords
        #expect(records.count == 4)
        await model.purgeTrash()
        #expect(await purger.calls.isEmpty)
        #expect(model.trashRecords == records)
        #expect(model.cleanupSummary?.purge == nil)
        #expect(model.phase == .results)
        // Asked and cancelled: still nothing.
        model.askToPurgeTrash()
        model.cancelPurge()
        await model.purgeTrash()
        #expect(await purger.calls.isEmpty)
        #expect(model.trashRecords == records)
    }

    /// The first purge could not measure, the retry could: the joined report reads the retry's before and after,
    /// never a 0 before against a real after.
    @Test func joinedPurgeTakesTheMeasuredReading() async throws {
        let trash = try TempTrash()
        defer { withExtendedLifetime(trash) {} }
        let purger = FakeTrashPurger(answer: { records in
            let first = records.count == 4
            return TrashPurgeReport(
                results: records.map {
                    PurgeResult(
                        record: $0,
                        error: first && $0.path.lastPathComponent == "Sample.app" ? .removeFailed("busy") : nil)
                }, freeBefore: first ? 0 : 10_100_000_000, freeAfter: first ? 0 : 10_500_000_000)
        })
        let (model, _) = try await Self.cleanedToTrash(trash, purger: purger)
        model.askToPurgeTrash()
        await model.purgeTrash()
        model.askToPurgeTrash()
        await model.purgeTrash()
        let report = try #require(model.cleanupSummary?.purge)
        #expect(report.freeBefore == 10_100_000_000 && report.freeAfter == 10_500_000_000)
        #expect(report.freedBytes == 400_000_000)
    }

    /// Only what really went to the Trash as a `.trash` item is recorded, and only what really came back is expected
    /// at once: a nested file or leftover (even if a report wrongly gives it a place), a log that names a Trash
    /// place, a failed simulator, a database whose DROP failed after its dump, an application that stayed.
    @Test func ledgerSkipsWhatDidNotGoOrFailed() async throws {
        let trash = try TempTrash()
        defer { withExtendedLifetime(trash) {} }
        let nestedFile = try trash.put("nested-file")
        let logPlace = try trash.put("development.log")
        let package = try trash.put("Sample.app")
        let nestedLeftover = try trash.put("nested-leftover")
        let dump = try trash.put("shop_dev_ft404.dump")
        let other = AppFixture.app("Other", bundleID: "com.example.other", size: 70_000_000)
        let fileCleaner = FakeFileCleaner(answer: { items in
            FileCleanupReport(
                results: items.map { item in
                    switch item.id {
                    case FileFixture.appCache.id:
                        FileCleanupResult(
                            id: item.id, title: item.title, outcome: FileOutcome(trashedTo: nestedFile),
                            skippedAsNested: true)
                    case FileFixture.bigLog.id:
                        FileCleanupResult(
                            id: item.id, title: item.title,
                            outcome: FileOutcome(trashedTo: logPlace, freedByTruncate: item.size))
                    default:
                        FileCleanupResult(id: item.id, title: item.title, error: .simulatorFailed("Invalid device state"))
                    }
                }, freeBefore: 1_000, freeAfter: 1_000, trashedBytes: 0)
        })
        let appCleaner = FakeAppCleaner(answer: { apps, _ in
            AppCleanupReport(
                results: apps.map { app in
                    app.id == other.id
                        ? AppCleanupResult(id: app.id, name: app.info.name, error: .running)
                        : AppCleanupResult(
                            id: app.id, name: app.info.name, trashedTo: package,
                            leftovers: [
                                FileCleanupResult(
                                    id: AppFixture.cache.id, title: AppFixture.cache.item.title,
                                    outcome: FileOutcome(trashedTo: nestedLeftover), skippedAsNested: true)
                            ])
                }, freeBefore: 1_000, freeAfter: 1_000, trashedBytes: 0)
        })
        let databaseCleaner = FakeDatabaseCleaner(answer: { items in
            DatabaseCleanupReport(
                results: items.map {
                    $0.id == DatabaseFixture.orphanDump.id
                        ? DatabaseCleanupResult(
                            id: $0.id, name: $0.name, outcome: DatabaseRemovalOutcome(dumpTrashedTo: dump, dumpBytes: 9_000),
                            error: .failed("ERROR: database is being accessed by other users"))
                        : DatabaseCleanupResult(id: $0.id, name: $0.name, outcome: DatabaseRemovalOutcome())
                }, freeBefore: 1_000, freeAfter: 1_000, dumpsTrashedBytes: 9_000)
        })
        let model = makeModel(
            FakeScanner(Fixture.report([])),
            databases: FakeDatabaseScanner(
                DatabaseFixture.report([DatabaseFixture.orphanDump, DatabaseFixture.orphan])),
            databaseCleaner: databaseCleaner,
            files: FakeFileScanner(
                FileFixture.report([FileFixture.appCache, FileFixture.bigLog, FileFixture.simulator])),
            fileCleaner: fileCleaner, apps: FakeAppScanner(AppFixture.report([Self.sampleWithCache, other])),
            appCleaner: appCleaner, trash: trash.locator)
        await model.scan()
        model.toggleApp(Self.sampleWithCache.id)
        model.toggleApp(other.id)
        await model.clean()
        await model.confirmClean()
        let summary = try #require(model.cleanupSummary)
        #expect(model.trashRecords.map(\.path.lastPathComponent) == ["Sample.app"])
        #expect(summary.untrackedTrashCount == 1, "the log that named a Trash place")
        #expect(summary.expectedImmediateBytes == FileFixture.bigLog.size + DatabaseFixture.orphan.size)
        #expect(summary.dumpsInTrash == 1)
    }

    /// Nothing to remove, or a scan or cleanup running: no window.
    @Test func purgeIsOfferedOnlyWithRecordsAfterResults() async throws {
        let model = makeModel(FakeScanner(Fixture.report([])))
        model.askToPurgeTrash()
        #expect(!model.isConfirmingPurge)
        await model.scan()
        model.askToPurgeTrash()
        #expect(!model.isConfirmingPurge, "no records")
        let purger = FakeTrashPurger()
        let idle = makeModel(FakeScanner(Fixture.report([])), purger: purger)
        await idle.purgeTrash()
        #expect(await purger.calls.isEmpty)
        #expect(idle.phase == .idle)
    }

    /// The removal goes into the same summary: its free space after, what it removed as expected at once, the
    /// snapshots read again. Records removed or gone are dropped; one that failed to remove stays.
    @Test func purgeUpdatesSummary() async throws {
        let trash = try TempTrash()
        // The temp Trash and its files must outlive every use of the model, not just the last use of `trash`.
        defer { withExtendedLifetime(trash) {} }
        let purger = FakeTrashPurger(answer: { records in
            let byName = Dictionary(uniqueKeysWithValues: records.map { ($0.path.lastPathComponent, $0) })
            return TrashPurgeReport(
                results: [
                    PurgeResult(record: byName["checkout-redesign"]!),
                    PurgeResult(record: byName["org.example.app"]!),
                    PurgeResult(record: byName["Sample.app"]!, error: .removeFailed("Permission denied")),
                    PurgeResult(record: byName["com.example.sample"]!, error: .gone),
                ], freeBefore: 10_000_000_000, freeAfter: 10_000_000_100)
        })
        let snapshots = FakeSnapshots(["com.apple.TimeMachine.2027-01-15-101010.local"])
        let (model, _) = try await Self.cleanedToTrash(trash, purger: purger, snapshots: snapshots)
        let before = try #require(model.cleanupSummary)
        #expect(before.expectedImmediateBytes == 0)
        #expect(!before.snapshotsHoldSpace)
        #expect(await snapshots.callCount == 0, "nothing was expected at once: no need to ask tmutil")
        let records = model.trashRecords

        model.askToPurgeTrash()
        await model.purgeTrash()

        #expect(await purger.calls == [records])
        #expect(!model.isConfirmingPurge)
        let summary = try #require(model.cleanupSummary)
        let report = try #require(summary.purge)
        #expect(report.purgedBytes == Fixture.merged.size + FileFixture.appCache.size)
        #expect(summary.freeAfter == 10_000_000_100)
        #expect(summary.freeBefore == before.freeBefore)
        #expect(summary.expectedImmediateBytes == before.expectedImmediateBytes + report.purgedBytes)
        #expect(model.trashRecords.map(\.path.lastPathComponent) == ["Sample.app"])
        #expect(model.purgeableBytes == Self.sampleWithCache.bundleSize)
        #expect(summary.snapshotsHoldSpace, "half a gigabyte expected, a hundred bytes came back, a snapshot exists")
        #expect(await snapshots.callCount == 1)
        #expect(model.phase == .results)
    }

    /// The removal runs in the cleaning phase: no scan, cleanup or second removal meanwhile.
    @Test func purgeRunsInTheCleaningPhase() async throws {
        let trash = try TempTrash()
        // The temp Trash and its files must outlive every use of the model, not just the last use of `trash`.
        defer { withExtendedLifetime(trash) {} }
        let purger = FakeTrashPurger()
        let (model, _) = try await Self.cleanedToTrash(trash, purger: purger)
        let before = try #require(model.cleanupSummary)
        model.askToPurgeTrash()
        await purger.holdNextPurge()
        let running = Task { await model.purgeTrash() }
        await purger.waitUntilHeld()
        #expect(model.phase == .cleaning)
        model.askToPurgeTrash()
        #expect(!model.isConfirmingPurge)
        await model.purgeTrash()
        await purger.release()
        await running.value
        #expect(await purger.calls.count == 1)
        #expect(model.phase == .results)
        #expect(model.trashRecords.isEmpty)
        // The fake purger could not measure (0 and 0): the cleanup's own readings stay.
        let summary = try #require(model.cleanupSummary)
        #expect(summary.freeBefore == before.freeBefore && summary.freeAfter == before.freeAfter)
        #expect(summary.expectedImmediateBytes == summary.purge?.purgedBytes)
    }

    /// A record whose removal failed is offered again; the second report replaces its earlier result and keeps the
    /// first one's reading before.
    @Test func secondPurgeRetriesWhatFailed() async throws {
        let trash = try TempTrash()
        // The temp Trash and its files must outlive every use of the model, not just the last use of `trash`.
        defer { withExtendedLifetime(trash) {} }
        let purger = FakeTrashPurger(answer: { records in
            // The first purge gets all four records, the retry only the one that failed.
            let first = records.count == 4
            return TrashPurgeReport(
                results: records.map {
                    PurgeResult(
                        record: $0,
                        error: first && $0.path.lastPathComponent == "Sample.app" ? .removeFailed("busy") : nil)
                }, freeBefore: first ? 10_000_000_000 : 10_100_000_000, freeAfter: first ? 10_100_000_000 : 10_500_000_000)
        })
        let (model, _) = try await Self.cleanedToTrash(trash, purger: purger)
        model.askToPurgeTrash()
        await model.purgeTrash()
        #expect(model.trashRecords.map(\.path.lastPathComponent) == ["Sample.app"])
        model.askToPurgeTrash()
        #expect(model.isConfirmingPurge)
        await model.purgeTrash()
        #expect(model.trashRecords.isEmpty)
        let calls = await purger.calls
        #expect(calls.count == 2 && calls[1].map(\.path.lastPathComponent) == ["Sample.app"])
        let report = try #require(model.cleanupSummary?.purge)
        #expect(report.results.count == 4 && report.results.allSatisfy { $0.error == nil })
        #expect(report.freeBefore == 10_000_000_000 && report.freeAfter == 10_500_000_000)
        #expect(model.cleanupSummary?.freeAfter == 10_500_000_000)
        #expect(model.cleanupSummary?.expectedImmediateBytes == model.purgeableBytes + report.purgedBytes)
    }

    @Test func manualScanForgetsRecords() async throws {
        let trash = try TempTrash()
        // The temp Trash and its files must outlive every use of the model, not just the last use of `trash`.
        defer { withExtendedLifetime(trash) {} }
        let (model, _) = try await Self.cleanedToTrash(trash)
        #expect(!model.trashRecords.isEmpty)
        model.askToPurgeTrash()
        model.cancelPurge()
        await model.scan()
        #expect(model.trashRecords.isEmpty)
        #expect(model.purgeableBytes == 0)
    }

    /// The records of a cleanup stay through its automatic rescan; a manual scan clears them (ruling 8).
    @Test func recordsLiveUntilManualScan() async throws {
        let trash = try TempTrash()
        // The temp Trash and its files must outlive every use of the model, not just the last use of `trash`.
        defer { withExtendedLifetime(trash) {} }
        let model = try twoCleanupModel(trash)
        await model.scan()
        await model.clean()
        #expect(model.trashRecords.map(\.path.lastPathComponent) == ["org.example.app"])
        #expect(model.purgeableBytes == FileFixture.appCache.size)
        await model.scan()
        #expect(model.trashRecords.isEmpty)
    }

    /// A later cleanup replaces the records, as it replaces the summary (ruling F1): the offer, the sheet and the
    /// result line speak of the cleanup on screen, so the offer never weighs more than what that cleanup left in the
    /// Trash.
    @Test func secondCleanupReplacesRecords() async throws {
        let trash = try TempTrash()
        defer { withExtendedLifetime(trash) {} }
        let model = try twoCleanupModel(trash)
        await model.scan()
        await model.clean()
        model.toggleFile(FileFixture.installer.id)
        await model.clean()
        #expect(model.trashRecords.map(\.path.lastPathComponent) == ["Example-2.1.dmg"])
        #expect(model.purgeableBytes == FileFixture.installer.size)
        let summary = try #require(model.cleanupSummary)
        #expect(model.purgeableBytes <= summary.stillInTrashBytes)
    }

    /// The first scan offers the app cache (preselected), the rescan after it the installer: both go to `trash`.
    private func twoCleanupModel(_ trash: TempTrash) throws -> AppModel {
        let places = [
            FileFixture.appCache.id: try trash.put("org.example.app"),
            FileFixture.installer.id: try trash.put("Example-2.1.dmg"),
        ]
        let fileCleaner = FakeFileCleaner(answer: { items in
            FileCleanupReport(
                results: items.map {
                    FileCleanupResult(id: $0.id, title: $0.title, outcome: FileOutcome(trashedTo: places[$0.id]))
                }, freeBefore: 1_000, freeAfter: 1_000, trashedBytes: items.reduce(0) { $0 + $1.size })
        })
        return makeModel(
            FakeScanner(Fixture.report([])),
            files: FakeFileScanner(
                FileFixture.report([FileFixture.appCache]), FileFixture.report([FileFixture.installer])),
            fileCleaner: fileCleaner, trash: trash.locator)
    }

    /// The log was emptied, 4 MiB expected back at once, nothing came back: the snapshot line, only when snapshots
    /// exist; a Trash-only cleanup expects nothing at once and does not ask.
    @Test func snapshotLineAfterPoorFree() async throws {
        func emptiedLog(snapshots: FakeSnapshots) async throws -> CleanupSummary {
            let log = FileFixture.bigLog
            let fileCleaner = FakeFileCleaner(answer: { items in
                FileCleanupReport(
                    results: items.map {
                        FileCleanupResult(id: $0.id, title: $0.title, outcome: FileOutcome(freedByTruncate: 4_194_304))
                    }, freeBefore: 10_000_000_000, freeAfter: 10_000_000_000, trashedBytes: 0)
            })
            let model = makeModel(
                FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report([log])),
                fileCleaner: fileCleaner, snapshots: snapshots)
            await model.scan()
            await model.clean()
            await model.confirmClean()
            return try #require(model.cleanupSummary)
        }
        let withSnapshot = FakeSnapshots(["s"])
        let held = try await emptiedLog(snapshots: withSnapshot)
        #expect(held.expectedImmediateBytes == 4_194_304)
        #expect(held.snapshotsHoldSpace)
        #expect(await withSnapshot.callCount == 1)

        let noSnapshots = try await emptiedLog(snapshots: FakeSnapshots([]))
        #expect(!noSnapshots.snapshotsHoldSpace)
        let unreadable = try await emptiedLog(snapshots: FakeSnapshots(nil))
        #expect(!unreadable.snapshotsHoldSpace)

        let trashOnly = FakeSnapshots(["s"])
        let model = makeModel(
            FakeScanner(Fixture.report([])), files: FakeFileScanner(FileFixture.report([FileFixture.appCache])),
            snapshots: trashOnly)
        await model.scan()
        await model.clean()
        let summary = try #require(model.cleanupSummary)
        #expect(summary.expectedImmediateBytes == 0)
        #expect(!summary.snapshotsHoldSpace)
        #expect(await trashOnly.callCount == 0)
    }

    /// An application with one leftover, its cache, chosen with it.
    private static let sampleWithCache = AppFixture.app(
        "Sample", bundleID: "com.example.sample", size: 410_000_000, leftovers: [AppFixture.cache])

    /// Cleaners that move to `trash` exactly the paths named, at the top of it; a free space that does not move.
    private static func trashingCleaners(_ trash: TempTrash, worktree: URL, file: URL, package: URL, leftover: URL)
        -> (FakeCleaner, FakeFileCleaner, FakeAppCleaner)
    {
        let app = sampleWithCache
        let cleaner = FakeCleaner(answer: { items in
            CleanupReport(
                results: items.map { CleanupResult(id: $0.id, outcome: RemovalOutcome(trashedTo: worktree, pruned: true)) },
                freeBefore: 10_000_000_000, freeAfter: 10_000_000_000, trashedBytes: items.reduce(0) { $0 + $1.size })
        })
        let fileCleaner = FakeFileCleaner(answer: { items in
            FileCleanupReport(
                results: items.map { item in
                    let outcome: FileOutcome =
                        switch item.action {
                        case .trash: FileOutcome(trashedTo: file)
                        case .truncate: FileOutcome(freedByTruncate: item.size)
                        default: FileOutcome()
                        }
                    return FileCleanupResult(id: item.id, title: item.title, outcome: outcome)
                }, freeBefore: 10_000_000_000, freeAfter: 10_000_000_000, trashedBytes: 0)
        })
        let appCleaner = FakeAppCleaner(answer: { _, _ in
            AppCleanupReport(
                results: [
                    AppCleanupResult(
                        id: app.id, name: app.info.name, trashedTo: package,
                        leftovers: [
                            FileCleanupResult(
                                id: AppFixture.cache.id, title: AppFixture.cache.item.title,
                                outcome: FileOutcome(trashedTo: leftover))
                        ])
                ], freeBefore: 10_000_000_000, freeAfter: 10_000_000_000, trashedBytes: 0)
        })
        return (cleaner, fileCleaner, appCleaner)
    }

    /// A tree, a Junk file and an application with its leftover, all bound for the Trash: no sheet.
    private static func cleanedToTrash(
        _ trash: TempTrash, purger: FakeTrashPurger = FakeTrashPurger(), snapshots: FakeSnapshots = FakeSnapshots()
    ) async throws -> (AppModel, FakeFileScanner) {
        let (cleaner, fileCleaner, appCleaner) = trashingCleaners(
            trash, worktree: try trash.put("checkout-redesign"), file: try trash.put("org.example.app"),
            package: try trash.put("Sample.app"), leftover: try trash.put("com.example.sample"))
        let files = FakeFileScanner(FileFixture.report([FileFixture.appCache]))
        let model = makeModel(
            FakeScanner(Fixture.report([Fixture.merged])), cleaner: cleaner, files: files, fileCleaner: fileCleaner,
            apps: FakeAppScanner(AppFixture.report([sampleWithCache])), appCleaner: appCleaner, trash: trash.locator,
            purger: purger, snapshots: snapshots)
        await model.scan()
        model.toggleApp(sampleWithCache.id)
        await model.clean()
        #expect(!model.isConfirming)
        return (model, files)
    }

    /// As `cleanedToTrash`, plus an emptied log, a deleted simulator and a database dropped after its dump went to
    /// the Trash: through the sheet.
    private static func cleanedEverywhere(_ trash: TempTrash) async throws -> (AppModel, FakeFileScanner) {
        let (cleaner, fileCleaner, appCleaner) = trashingCleaners(
            trash, worktree: try trash.put("checkout-redesign"), file: try trash.put("org.example.app"),
            package: try trash.put("Sample.app"), leftover: try trash.put("com.example.sample"))
        let dump = try trash.put("shop_dev_ft404.dump")
        let databaseCleaner = FakeDatabaseCleaner(answer: { items in
            DatabaseCleanupReport(
                results: items.map {
                    DatabaseCleanupResult(
                        id: $0.id, name: $0.name, outcome: DatabaseRemovalOutcome(dumpTrashedTo: dump, dumpBytes: 9_000))
                }, freeBefore: 10_000_000_000, freeAfter: 10_000_000_000, dumpsTrashedBytes: 9_000)
        })
        let files = FakeFileScanner(
            FileFixture.report([FileFixture.appCache, FileFixture.bigLog, FileFixture.simulator]))
        let model = makeModel(
            FakeScanner(Fixture.report([Fixture.merged])), cleaner: cleaner,
            databases: FakeDatabaseScanner(DatabaseFixture.report([DatabaseFixture.orphanDump])),
            databaseCleaner: databaseCleaner, files: files, fileCleaner: fileCleaner,
            apps: FakeAppScanner(AppFixture.report([sampleWithCache])), appCleaner: appCleaner, trash: trash.locator)
        await model.scan()
        model.toggleApp(sampleWithCache.id)
        await model.clean()
        #expect(model.isConfirming)
        await model.confirmClean()
        return (model, files)
    }

    @Test func openSettingsGoesThroughTheInjectedClosure() {
        var opened: [URL] = []
        let model = AppModel(
            scanner: FakeScanner(Fixture.report([])), cleaner: FakeCleaner(), databaseScanner: FakeDatabaseScanner(),
            databaseCleaner: FakeDatabaseCleaner(), fileScanner: FakeFileScanner(), fileCleaner: FakeFileCleaner(),
            appScanner: FakeAppScanner(), appCleaner: FakeAppCleaner(), appQuitter: FakeAppQuitter(),
            openURL: { opened.append($0) }, freeSpace: { nil }, trashLocator: FakeTrashLocator.nowhere,
            trashPurger: FakeTrashPurger(), snapshots: FakeSnapshots(), environment: fixtureRoots)
        model.openFullDiskAccessSettings()
        #expect(opened == [URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!])
    }
}

extension WorktreeItem {
    /// The facts of a registered fixture item.
    fileprivate var facts: WorktreeFacts {
        guard case .registered(let facts, _, _) = kind else { fatalError("not a registered worktree") }
        return facts
    }
}

@Suite struct CleanupSummaryTrashTests {
    private func record(_ name: String, bytes: Int64) -> TrashRecord {
        TrashRecord(path: URL(filePath: "/tmp/.Trash/\(name)"), device: 1, inode: 1, bytes: bytes, title: name)
    }

    @Test func purgedBytesLeaveTheStillInTheTrashFigure() {
        var summary = CleanupSummary(
            databases: nil, files: nil, apps: nil, worktrees: nil, freeBefore: 0, freeAfter: 0, trashedBytes: 500)
        #expect(summary.stillInTrashBytes == 500)
        summary.purge = TrashPurgeReport(
            results: [
                PurgeResult(record: record("a", bytes: 200)),
                PurgeResult(record: record("b", bytes: 100), error: .removeFailed("x")),
            ], freeBefore: 0, freeAfter: 0)
        #expect(summary.stillInTrashBytes == 300)
        summary.purge = TrashPurgeReport(results: [PurgeResult(record: record("c", bytes: 900))], freeBefore: 0, freeAfter: 0)
        #expect(summary.stillInTrashBytes == 0)
    }
}
