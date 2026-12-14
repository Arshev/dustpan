import Foundation
import Testing

@testable import Dustpan
@testable import DustpanCore

private let fixtureRoots = ["DUSTPAN_ROOTS": "\(Fixture.root)/a:\(Fixture.root)/b"]

@MainActor private func makeModel(
    _ scanner: FakeScanner, cleaner: FakeCleaner = FakeCleaner(), free: FakeFreeSpace = FakeFreeSpace(50_000_000_000)
) -> AppModel {
    AppModel(
        scanner: scanner, cleaner: cleaner, freeSpace: { free.read() }, environment: fixtureRoots,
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

@MainActor @Suite struct AppModelTests {
    // MARK: Start and scan

    @Test func initialStateIsIdleAndEmpty() async {
        let scanner = FakeScanner(Fixture.report([]))
        let free = FakeFreeSpace(123_000_000)
        let model = makeModel(scanner, free: free)
        #expect(model.phase == .idle)
        #expect(model.report == nil)
        #expect(model.selection.isEmpty)
        #expect(model.cleanupReport == nil)
        #expect(model.pendingConfirmation.isEmpty)
        #expect(model.cleanedItems.isEmpty)
        #expect(model.selectedBytes == 0 && model.freeableBytes == 0 && model.foundBytes == 0)
        #expect(model.freeBytes == 123_000_000)
        #expect(free.reads == 1)
        #expect(await scanner.callCount == 0)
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
            scanner: FakeScanner(Fixture.report([])), cleaner: FakeCleaner(), freeSpace: { nil },
            environment: ["DUSTPAN_ROOTS": ""], home: home)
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
        await waitUntil("the scan is held") { await scanner.isHeld }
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
        await waitUntil("the rescan is held") { await scanner.isHeld }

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
        await waitUntil("the cleanup is held") { await cleaner.isHeld }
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
        #expect(model.cleanupReport == nil)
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
        await waitUntil("the cleanup is held") { await cleaner.isHeld }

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
        await waitUntil("the rescan is held") { await scanner.isHeld }
        #expect(!model.selection.isEmpty)

        await model.clean()
        #expect(await cleaner.calls.isEmpty)
        #expect(model.pendingConfirmation.isEmpty)

        await scanner.release()
        await rescan.value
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
        if case .registered(var facts, let base, let local) = changed.kind {
            facts.dirtyFiles.append("Sources/Secret.swift")
            changed.kind = .registered(facts, baseRef: base, localBaseBranch: local)
        }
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
        await waitUntil("the cleanup is held") { await cleaner.isHeld }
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
        #expect(model.cleanupReport == failed)
        // Removed items are gone, the no longer selectable one is dropped, the user's own pick is kept
        // (a fresh preselection would select nothing here).
        #expect(model.selection == [Fixture.fresh.id])
        #expect(
            model.cleanedItems == [
                Fixture.merged.id: Fixture.merged, Fixture.stale.id: Fixture.stale,
                Fixture.fresh.id: Fixture.fresh, Fixture.unsaved.id: Fixture.unsaved,
            ])
        #expect(CleanupResultView.headline(of: failed) == .someFailed)

        // The next manual scan clears the result and preselects anew.
        await model.scan()
        #expect(model.cleanupReport == nil)
        #expect(model.selection.isEmpty)
    }

    // MARK: Headline of the result

    @Test func headlineSaysAllRemovedOnlyWhenEveryItemWentCleanly() {
        let items = [Fixture.merged, Fixture.stale]
        #expect(CleanupResultView.headline(of: Fixture.removedAll(items)) == .allRemoved)

        var partly = Fixture.removedAll(items)
        partly.results[1].outcome?.problems = ["could not delete the branch"]
        #expect(CleanupResultView.headline(of: partly) == .someFailed, "a problem after the move is not a success")

        var oneFailed = Fixture.removedAll(items)
        oneFailed.results[0] = CleanupResult(id: Fixture.merged.id, error: .notConfirmed)
        #expect(CleanupResultView.headline(of: oneFailed) == .someFailed)

        let none = CleanupReport(
            results: items.map { CleanupResult(id: $0.id, error: .refused) }, freeBefore: 0, freeAfter: 0,
            trashedBytes: 0)
        #expect(CleanupResultView.headline(of: none) == .nothingRemoved)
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
}

extension WorktreeItem {
    /// The facts of a registered fixture item.
    fileprivate var facts: WorktreeFacts {
        guard case .registered(let facts, _, _) = kind else { fatalError("not a registered worktree") }
        return facts
    }
}
