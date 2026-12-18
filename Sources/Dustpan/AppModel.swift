import AppKit
import DustpanCore
import Foundation
import Observation
import SwiftUI

/// `@AppStorage` keys shared by the settings scene and the scan.
enum SettingsKey {
    static let staleAfterDays = "staleAfterDays"
    static let checkPullRequests = "checkPullRequests"
    static let checkForUpdates = "checkForUpdates"  // Bool, default true
    static let lastUpdateCheck = "lastUpdateCheck"  // Date of the last successful check
    static let hiddenUpdateVersion = "hiddenUpdateVersion"  // "X.Y.Z"
    static let foundUpdateVersion = "foundUpdateVersion"  // "X.Y.Z", the newer release last found
    static let foundUpdatePage = "foundUpdatePage"  // its page, absolute URL string
}

@MainActor @Observable final class AppModel {
    enum Phase: Equatable { case idle, scanning, results, cleaning }

    var phase: Phase = .idle
    var report: WorktreeScanReport? { didSet { refreshTotals() } }
    var selection: Set<URL> = []
    var databaseReport: DatabaseScanReport? { didSet { refreshTotals() } }
    var databaseSelection: Set<DatabaseItem.ID> = []
    /// The Junk and Development sections.
    var fileReport: FileScanReport? { didSet { refreshTotals() } }
    var fileSelection: Set<URL> = []
    /// The Apps section.
    var appReport: AppScanReport?
    /// Selected application packages.
    var appSelection: Set<URL> = []
    /// Selected leftovers; they count only while their application is selected.
    var appLeftoverSelection: Set<URL> = []
    var freeBytes: Int64 = 0
    /// The last cleanup; stays visible through the automatic rescan until the next manual scan.
    var cleanupSummary: CleanupSummary?
    /// Selected worktrees that need the user's confirmation.
    var pendingConfirmation: [WorktreeItem] = []
    /// Selected databases, as the sheet shows them: a `DROP` cannot be undone, so every one is confirmed.
    var pendingDatabases: [DatabaseItem] = []
    /// The whole file selection as it was when the sheet opened: exactly this is cleaned on confirmation. The sheet
    /// lists the simulators among them (deleted for good) and counts the logs to empty.
    var pendingFiles: [FileItem] = []
    /// The whole worktree selection as it was when the sheet opened: exactly this is cleaned on confirmation.
    private var pendingChosen: [WorktreeItem] = []
    /// The applications and their leftovers selected when the sheet opened: they go with the rest, unasked.
    private var pendingApps: [AppItem] = []
    private var pendingLeftovers: [URL: [AppLeftover]] = [:]
    /// Items as they were when cleaned: the rescan drops the removed ones, the result still names them.
    private(set) var cleanedItems: [URL: WorktreeItem] = [:]
    /// File items as they were when cleaned: the result counts them by action.
    private(set) var cleanedFiles: [URL: FileItem] = [:]

    /// Paths inside it are shown as `~/…`.
    let home: URL
    /// The project folders the last scan read the worktrees and branches from: the database card names them.
    private(set) var scannedRoots: [URL] = []
    private let environment: [String: String]
    private let scanner: any WorktreeScanning
    private let cleaner: any WorktreeCleaning
    private let databaseScanner: any DatabaseScanning
    private let databaseCleaner: any DatabaseCleaning
    private let fileScanner: any FileScanning
    private let fileCleaner: any FileCleaning
    private let appScanner: any AppScanning
    private let appCleaner: any AppCleaning
    private let appQuitter: any AppQuitting
    private let openURL: @MainActor (URL) -> Void
    private let freeSpace: @MainActor () -> Int64?
    private let trashLocator: any TrashLocating
    private let trashPurger: any TrashPurging
    private let snapshots: any SnapshotListing

    /// What the cleanup on screen moved to the Trash and could record (ruling 6): only these may be removed from it.
    /// Kept in memory until the next cleanup, which replaces them, a manual scan, or quit (ruling 8, amended by F1):
    /// the offer, the sheet and the result line then speak of the same cleanup. A purge drops all but the records
    /// whose removal failed (ruling T6b).
    private(set) var trashRecords: [TrashRecord] = []
    /// The "remove for good" window is open.
    private(set) var isConfirmingPurge = false
    /// The bytes the recorded objects took when scanned.
    var purgeableBytes: Int64 { trashRecords.reduce(0) { $0 + $1.bytes } }

    /// The defaults are the real services; tests inject fakes. The default database services read the process
    /// environment (`DUSTPAN_PG_SOCKET_DIRS`), not `environment`, which only sets the roots: a test that leaves them
    /// out would look for servers in `/tmp`, where this Mac's own servers listen. Tests always pass fakes (ruling R3).
    init(
        scanner: any WorktreeScanning = LiveWorktreeScanner(),
        cleaner: any WorktreeCleaning = LiveWorktreeCleaner(home: .homeDirectory),
        databaseScanner: any DatabaseScanning = LiveDatabaseScanner(),
        databaseCleaner: any DatabaseCleaning = LiveDatabaseCleaner(home: .homeDirectory),
        fileScanner: any FileScanning = LiveFileScanner(),
        fileCleaner: any FileCleaning = LiveFileCleaner(home: .homeDirectory),
        appScanner: any AppScanning = LiveAppScanner(),
        appCleaner: any AppCleaning = LiveAppCleaner(home: .homeDirectory),
        appQuitter: any AppQuitting = WorkspaceQuitter(),
        openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        freeSpace: @escaping @MainActor () -> Int64? = { try? FreeSpace.available(at: .homeDirectory) },
        trashLocator: any TrashLocating = SystemTrashLocator(),
        trashPurger: any TrashPurging = TrashPurger(trash: SystemTrashLocator(), freeSpaceAt: .homeDirectory),
        snapshots: any SnapshotListing = liveSnapshotListing(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = .homeDirectory
    ) {
        self.scanner = scanner
        self.cleaner = cleaner
        self.databaseScanner = databaseScanner
        self.databaseCleaner = databaseCleaner
        self.fileScanner = fileScanner
        self.fileCleaner = fileCleaner
        self.appScanner = appScanner
        self.appCleaner = appCleaner
        self.appQuitter = appQuitter
        self.openURL = openURL
        self.freeSpace = freeSpace
        self.trashLocator = trashLocator
        self.trashPurger = trashPurger
        self.snapshots = snapshots
        self.environment = environment
        self.home = home
        refreshFreeSpace()
    }

    /// The confirmation sheet is open.
    var isConfirming: Bool { !pendingConfirmation.isEmpty || !pendingDatabases.isEmpty || !pendingFiles.isEmpty }

    /// Something is selected in any section.
    var hasSelection: Bool {
        !selection.isEmpty || !selectedDatabases.isEmpty || !selectedFiles.isEmpty || !selectedApps.isEmpty
    }

    /// macOS was still asking whether dustpan may read other apps' data when the files or the apps were scanned:
    /// what lives there was left out until the user answers and scans again.
    var appDataPending: Bool { fileReport?.appDataPending == true || appReport?.appDataPending == true }

    private var items: [WorktreeItem] { report?.items ?? [] }
    private var databases: [DatabaseItem] { databaseReport?.items ?? [] }
    private var files: [FileItem] { fileReport?.items ?? [] }
    private var apps: [AppItem] { appReport?.items ?? [] }

    /// Selected databases the rules allow to drop, in the scan's order.
    private var selectedDatabases: [DatabaseItem] {
        databases.filter { databaseSelection.contains($0.id) && $0.verdict.selectable }
    }

    /// Selected file items that may be cleaned, in the scan's order.
    private var selectedFiles: [FileItem] { files.filter { fileSelection.contains($0.id) && $0.selectable } }

    /// Selected applications that may be removed, in the scan's order.
    private var selectedApps: [AppItem] { apps.filter { appSelection.contains($0.id) && $0.selectable } }

    /// The chosen leftovers of a selected application, in the scan's order.
    private func selectedLeftovers(of app: AppItem) -> [AppLeftover] {
        app.leftovers.filter { appLeftoverSelection.contains($0.id) && $0.item.selectable }
    }

    /// The selected packages and their chosen leftovers, as paths with sizes.
    private var selectedAppPaths: [(URL, Int64)] {
        selectedApps.flatMap { app in
            [(app.id, app.bundleSize)] + selectedLeftovers(of: app).map { ($0.id, $0.item.size) }
        }
    }

    /// Sum of the selected items of all sections. A path inside another selected path (a `node_modules` inside a
    /// selected worktree, a cache selected both in Junk and as a leftover) is counted once; databases are not paths.
    /// Recomputed on every change of the selection, in O(n log n).
    var selectedBytes: Int64 {
        outermostTotal(
            items.filter { selection.contains($0.id) }.map { ($0.id, $0.size) }
                + selectedFiles.map { ($0.id, $0.size) } + selectedAppPaths)
            + Self.total(selectedDatabases)
    }

    /// True when any selected worktree, file, package or leftover has a size that is only an upper bound: the
    /// Clean button then says "up to". Group and card totals are not marked (ruling 2).
    var selectedBytesIsUpperBound: Bool {
        items.contains { selection.contains($0.id) && $0.sizeIsUpperBound }
            || selectedFiles.contains(where: \.sizeIsUpperBound)
            || selectedApps.contains { $0.bundleSizeIsUpperBound || selectedLeftovers(of: $0).contains { $0.item.sizeIsUpperBound } }
    }

    /// The selected packages with their chosen leftovers: what the Apps card shows. Ruling 14: applications count
    /// only here and in "Clean N", never in "found" or "can free up to".
    var selectedAppBytes: Int64 { outermostTotal(selectedAppPaths) }

    /// Everything the rules allow to clean in all sections, whether selected or not.
    var freeableBytes: Int64 { totals.freeable }

    /// Everything found in all sections, selectable or not.
    var foundBytes: Int64 { totals.found }
    var worktreeFoundBytes: Int64 { totals.worktreesFound }
    var databaseFoundBytes: Int64 { totals.databasesFound }

    /// The figures that do not depend on the selection, computed once per report rather than on every click.
    private struct Totals {
        var found: Int64 = 0, freeable: Int64 = 0, worktreesFound: Int64 = 0, databasesFound: Int64 = 0
        var sections: [FileSection: Int64] = [:]
        var groups: [FileGroup: Int64] = [:]
    }

    private var totals = Totals()

    private func refreshTotals() {
        let databasesFound = Self.total(databases)
        totals = Totals(
            found: Self.outermostSize(items, files) + databasesFound,
            freeable: Self.outermostSize(items.filter { $0.verdict.action != .none }, files.filter(\.selectable))
                + Self.total(databases.filter(\.verdict.selectable)),
            worktreesFound: Self.outermostSize(items, []), databasesFound: databasesFound,
            sections: Dictionary(grouping: files, by: \.group.section).mapValues { Self.outermostSize([], $0) },
            groups: Dictionary(grouping: files, by: \.group).mapValues { Self.outermostSize([], $0) })
    }

    private static func total(_ databases: [DatabaseItem]) -> Int64 { databases.reduce(0) { $0 + $1.size } }

    /// Sizes of worktrees and file items together, only the outermost of each set of nested paths counted.
    private static func outermostSize(_ worktrees: [WorktreeItem], _ files: [FileItem]) -> Int64 {
        outermostTotal(worktrees.map { ($0.id, $0.size) } + files.map { ($0.id, $0.size) })
    }

    // MARK: Junk and Development, by section and group

    /// Groups of `section` that have items, in display order.
    func fileGroups(in section: FileSection) -> [FileGroup] {
        let present = Set(files.map(\.group))
        return FileGroup.allCases.filter { $0.section == section && present.contains($0) }
    }

    func fileItems(in group: FileGroup) -> [FileItem] { files.filter { $0.group == group } }

    /// Everything found in the section; nested paths counted once.
    func fileFoundBytes(in section: FileSection) -> Int64 { totals.sections[section] ?? 0 }

    func groupSize(_ group: FileGroup) -> Int64 { totals.groups[group] ?? 0 }

    func selectedFileCount(in section: FileSection) -> Int {
        selectedFiles.count { $0.group.section == section }
    }

    func selectedCount(in group: FileGroup) -> Int { selectedFiles.count { $0.group == group } }

    func selectableCount(in group: FileGroup) -> Int { fileItems(in: group).count(where: \.selectable) }

    /// What the group checkbox selects: selectable items without "apps need it" or "system", which need an
    /// individual click.
    func groupSelectableIDs(in group: FileGroup) -> Set<URL> {
        Set(
            fileItems(in: group).filter {
                $0.selectable && $0.badges.isDisjoint(with: [.keepsAppsWorking, .system])
            }.map(\.id))
    }

    enum GroupState: Equatable { case on, off, mixed }

    /// Off when nothing of the group is selected; on when every item the group checkbox selects is (items that need
    /// an individual click do not count); mixed otherwise.
    func groupState(_ group: FileGroup) -> GroupState {
        if selectedCount(in: group) == 0 { return .off }
        let ids = groupSelectableIDs(in: group)
        return !ids.isEmpty && ids.isSubset(of: fileSelection) ? .on : .mixed
    }

    /// What the section checkbox (Junk, Development) selects: what every group checkbox of the section would.
    func sectionSelectableIDs(in section: FileSection) -> Set<URL> {
        fileGroups(in: section).reduce(into: Set<URL>()) { $0.formUnion(groupSelectableIDs(in: $1)) }
    }

    /// Like `groupState`, for the whole section.
    func sectionState(_ section: FileSection) -> GroupState {
        if selectedFileCount(in: section) == 0 { return .off }
        let ids = sectionSelectableIDs(in: section)
        return !ids.isEmpty && ids.isSubset(of: fileSelection) ? .on : .mixed
    }

    /// `DUSTPAN_ROOTS` (paths separated by ":", for debugging only) or the default project folders.
    var roots: [URL] {
        let custom = (environment["DUSTPAN_ROOTS"] ?? "")
            .split(separator: ":").map { URL(filePath: String($0), directoryHint: .isDirectory) }
        return custom.isEmpty ? RepoScanner.defaultRoots(home: home) : custom
    }

    /// A manual scan: clears the last cleanup result and preselects anew.
    func scan() async {
        guard phase != .scanning, phase != .cleaning, !isConfirming, !isConfirmingPurge else { return }
        cleanupSummary = nil
        trashRecords = []
        await runScan(keepSelection: false)
    }

    /// A click on the low space notification: scan unless a scan or a cleanup is already running.
    func scanFromNotification() async {
        guard phase == .idle || phase == .results else { return }
        await scan()
    }

    /// All four sections at once.
    private func runScan(keepSelection: Bool) async {
        phase = .scanning
        let roots = roots
        scannedRoots = roots
        let scanner = scanner
        let databaseScanner = databaseScanner
        let fileScanner = fileScanner
        let appScanner = appScanner
        async let worktrees = scanner.scan(roots: roots)
        async let databases = databaseScanner.scan(roots: roots)
        async let files = fileScanner.scan(roots: roots)
        async let apps = appScanner.scan()
        let (report, databaseReport, fileReport, appReport) = await (worktrees, databases, files, apps)
        self.report = report
        self.databaseReport = databaseReport
        self.fileReport = fileReport
        self.appReport = appReport
        selection =
            keepSelection
            ? WorktreeSelection.reconcile(selection, with: report.items)
            : WorktreeSelection.preselected(report.items)
        let selectable = databaseReport.items.filter(\.verdict.selectable)
        databaseSelection =
            keepSelection
            ? databaseSelection.intersection(selectable.map(\.id))
            : Set(selectable.filter(\.verdict.preselected).map(\.id))
        let selectableFiles = fileReport.items.filter(\.selectable)
        fileSelection =
            keepSelection
            ? fileSelection.intersection(selectableFiles.map(\.id))
            : Set(selectableFiles.filter(\.preselected).map(\.id))
        // Applications are never preselected: removing one is always the user's own decision.
        if keepSelection {
            reconcileAppSelection()
        } else {
            appSelection = []
            appLeftoverSelection = []
        }
        refreshFreeSpace()
        phase = .results
    }

    /// After a rescan: what is still there and selectable stays selected, leftovers only with their application.
    private func reconcileAppSelection() {
        let kept = apps.filter { appSelection.contains($0.id) && $0.selectable }
        appSelection = Set(kept.map(\.id))
        appLeftoverSelection = appLeftoverSelection.intersection(
            kept.flatMap { $0.leftovers.filter(\.item.selectable).map(\.id) })
    }

    /// Cleans the selection. Asks first when something cannot be undone (a database, a simulator, a log emptied in
    /// place) or when a selected worktree has unsaved work or is unknown to git. Files bound for the Trash alone
    /// clean at once: the Trash is reversible.
    func clean() async {
        guard phase == .results, !isConfirming, !isConfirmingPurge else { return }
        let chosen = items.filter { selection.contains($0.id) }
        let databases = selectedDatabases
        let files = selectedFiles
        let apps = selectedApps
        guard !chosen.isEmpty || !databases.isEmpty || !files.isEmpty || !apps.isEmpty else { return }
        let needConfirmation = chosen.filter(\.verdict.requiresConfirmation)
        // Applications never ask: the package and its leftovers go to the Trash.
        if !needConfirmation.isEmpty || !databases.isEmpty || files.contains(where: Self.cannotBeUndone) {
            pendingChosen = chosen
            pendingConfirmation = needConfirmation
            pendingDatabases = databases
            pendingFiles = files
            pendingApps = apps
            pendingLeftovers = chosenLeftovers(of: apps)
            return
        }
        await perform(
            chosen, confirmed: [], databases: [], files: files, apps: apps, leftovers: chosenLeftovers(of: apps))
    }

    private func chosenLeftovers(of apps: [AppItem]) -> [URL: [AppLeftover]] {
        Dictionary(apps.map { ($0.id, selectedLeftovers(of: $0)) }, uniquingKeysWith: { first, _ in first })
    }

    /// A simulator is deleted for good and a log is emptied in place: neither goes to the Trash.
    private static func cannotBeUndone(_ item: FileItem) -> Bool { item.action != .trash }

    /// The user agreed: the items in the sheet are confirmed, with exactly the facts the sheet showed, and the
    /// rest of the selection captured with them is cleaned too.
    func confirmClean() async {
        guard isConfirming else { return }
        let confirmed = Set(pendingConfirmation.map(\.id))
        let chosen = pendingChosen
        let databases = pendingDatabases
        let files = pendingFiles
        let apps = pendingApps
        let leftovers = pendingLeftovers
        cancelClean()
        guard phase == .results else { return }
        await perform(
            chosen, confirmed: confirmed, databases: databases, files: files, apps: apps, leftovers: leftovers)
    }

    /// Nothing at all is removed.
    func cancelClean() {
        pendingConfirmation = []
        pendingChosen = []
        pendingDatabases = []
        pendingFiles = []
        pendingApps = []
        pendingLeftovers = [:]
    }

    /// Databases first (ruling 8: removing a worktree cannot make a database "more alive", and the databases are
    /// checked again against the very state the user saw), then files, then applications, then worktrees (ruling 11;
    /// apps ruling 13). A file item inside a worktree that goes to the Trash goes with it and is not touched on its
    /// own; a leftover that already went with a file item, or lies in a tree that goes, is not touched either.
    private func perform(
        _ chosen: [WorktreeItem], confirmed: Set<URL>, databases: [DatabaseItem], files: [FileItem],
        apps: [AppItem] = [], leftovers: [URL: [AppLeftover]] = [:]
    ) async {
        phase = .cleaning
        let databaseResult = databases.isEmpty ? nil : await databaseCleaner.clean(databases, roots: roots)
        let trashedTrees = chosen.filter { $0.verdict.action == .trashAndPrune || $0.verdict.action == .trashOnly }
        let fileResult = files.isEmpty ? nil : await fileCleaner.clean(files, alsoRemoved: trashedTrees.map(\.id))
        let fileActions = Dictionary(files.map { ($0.id, $0.action) }, uniquingKeysWith: { first, _ in first })
        // Only what really went to the Trash: a failed item stays, a log emptied in place keeps its file.
        let trashedFiles = (fileResult?.results ?? []).filter { $0.outcome != nil && fileActions[$0.id] == .trash }
        let appResult =
            apps.isEmpty
            ? nil
            : await appCleaner.clean(
                apps, leftovers: leftovers, alsoRemoved: trashedFiles.map(\.id) + trashedTrees.map(\.id))
        let worktreeResult =
            chosen.isEmpty
            ? nil
            : await cleaner.clean(
                chosen, confirmed: confirmed,
                freeBytes: appResult?.freeAfter ?? fileResult?.freeAfter ?? databaseResult?.freeAfter ?? freeBytes)
        cleanedItems = Dictionary(chosen.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        cleanedFiles = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Recorded now, before the rescan: what went to the Trash is still exactly where the Trash put it.
        let ledger = CleanupTrashLedger(
            trash: trashLocator, databases: databases, databaseResult: databaseResult, files: files,
            fileResult: fileResult, apps: apps, leftovers: leftovers, appResult: appResult, worktrees: chosen,
            worktreeResult: worktreeResult)
        // The summary below replaces the last one: so do the records, or the offer would name objects it does not show.
        trashRecords = ledger.records
        var summary = CleanupSummary(
            databases: databaseResult, files: fileResult, apps: appResult, worktrees: worktreeResult)
        summary.untrackedTrashCount = ledger.untracked
        summary.expectedImmediateBytes = ledger.expectedImmediateBytes
        summary.snapshotsHoldSpace = await snapshotsHoldSpace(in: summary)
        cleanupSummary = summary
        await runScan(keepSelection: true)
    }

    /// Ruling 9. The snapshots are read only when at least 1 MiB was expected back at once.
    private func snapshotsHoldSpace(in summary: CleanupSummary) async -> Bool {
        guard summary.expectedImmediateBytes >= 1_048_576 else { return false }
        return snapshotsMayHoldSpace(
            freed: summary.freedBytes, expected: summary.expectedImmediateBytes,
            snapshots: await snapshots.timeMachineSnapshots())
    }

    /// An item the rules give no action (in use, locked) cannot be selected.
    func toggle(_ id: URL) {
        guard phase != .scanning, phase != .cleaning else { return }
        selection = WorktreeSelection.toggle(id, in: selection, items: items)
    }

    /// A database the rules do not allow to drop (in use, the project's own, no permission) cannot be selected.
    func toggleDatabase(_ id: DatabaseItem.ID) {
        guard phase != .scanning, phase != .cleaning,
            databases.contains(where: { $0.id == id && $0.verdict.selectable })
        else { return }
        if databaseSelection.contains(id) {
            databaseSelection.remove(id)
        } else {
            databaseSelection.insert(id)
        }
    }

    /// A file item that may not be cleaned (in use, or the probe failed) cannot be selected.
    func toggleFile(_ id: URL) {
        guard phase != .scanning, phase != .cleaning, files.contains(where: { $0.id == id && $0.selectable })
        else { return }
        if fileSelection.contains(id) {
            fileSelection.remove(id)
        } else {
            fileSelection.insert(id)
        }
    }

    /// The group checkbox: when it is on (or has nothing of its own to select) it deselects the whole group, hand-
    /// picked items included; otherwise it selects the items it may (`groupSelectableIDs`).
    func toggleGroup(_ group: FileGroup) {
        guard phase != .scanning, phase != .cleaning else { return }
        let ids = groupSelectableIDs(in: group)
        if groupState(group) == .on || ids.isEmpty {
            fileSelection.subtract(fileItems(in: group).map(\.id))
        } else {
            fileSelection.formUnion(ids)
        }
    }

    /// The section checkbox: select all / clear all, by the same rule as `toggleGroup` across the section's groups.
    func toggleSection(_ section: FileSection) {
        guard phase != .scanning, phase != .cleaning else { return }
        let ids = sectionSelectableIDs(in: section)
        if sectionState(section) == .on || ids.isEmpty {
            fileSelection.subtract(fileGroups(in: section).flatMap { fileItems(in: $0) }.map(\.id))
        } else {
            fileSelection.formUnion(ids)
        }
    }

    /// An application that may not be removed (running, in use, or the probe failed) cannot be selected. Selecting
    /// one chooses its package and the leftovers chosen with it (ruling 10); deselecting it drops its leftovers too.
    func toggleApp(_ id: URL) {
        guard phase != .scanning, phase != .cleaning,
            let app = apps.first(where: { $0.id == id && $0.selectable })
        else { return }
        if appSelection.contains(id) {
            appSelection.remove(id)
            // A leftover another selected application also lists stays with that one.
            let others = Set(apps.filter { appSelection.contains($0.id) }.flatMap { $0.leftovers.map(\.id) })
            appLeftoverSelection.subtract(app.leftovers.map(\.id).filter { !others.contains($0) })
        } else {
            appSelection.insert(id)
            appLeftoverSelection.formUnion(app.leftovers.filter { $0.preselected && $0.item.selectable }.map(\.id))
        }
    }

    /// A leftover has its own checkbox only while its application is selected: a leftover is never removed without
    /// its application (ruling 11).
    func toggleLeftover(_ id: URL) {
        guard phase != .scanning, phase != .cleaning,
            apps.contains(where: { app in
                appSelection.contains(app.id) && app.selectable
                    && app.leftovers.contains { $0.id == id && $0.item.selectable }
            })
        else { return }
        if appLeftoverSelection.contains(id) {
            appLeftoverSelection.remove(id)
        } else {
            appLeftoverSelection.insert(id)
        }
    }

    /// Asks a running application to quit (politely: unsaved work stays the user's call), then reads the
    /// applications again; the other sections are left as they are.
    func quitApp(_ id: URL) async {
        guard phase == .results, !isConfirming,
            let app = apps.first(where: { $0.id == id && $0.badges.contains(.running) })
        else { return }
        phase = .scanning
        await appQuitter.quit(app)
        appReport = await appScanner.scan()
        reconcileAppSelection()
        phase = .results
    }

    // MARK: Removing dustpan's own objects from the Trash

    /// Opens the "remove for good" window, when there is something of dustpan's own to remove.
    func askToPurgeTrash() {
        guard phase == .results, !isConfirming, !trashRecords.isEmpty else { return }
        isConfirmingPurge = true
    }

    /// Nothing is removed.
    func cancelPurge() { isConfirmingPurge = false }

    /// The user agreed in the "remove for good" window: removes the recorded objects from the Trash, each checked
    /// again by the purger (ruling 7). Nothing happens unless the window is open (`askToPurgeTrash()`); it closes
    /// here, at once, as `confirmClean()` closes its sheet. The report joins the cleanup summary (ruling 10).
    ///
    /// Afterwards only records whose removal failed (`.removeFailed`) stay: another try may succeed. Records that
    /// are gone, changed or no longer in the Trash are dropped (ruling T6b): no try could remove them, and they are
    /// no longer dustpan's own.
    func purgeTrash() async {
        guard isConfirmingPurge else { return }
        isConfirmingPurge = false
        guard phase == .results, !isConfirming, !trashRecords.isEmpty else { return }
        phase = .cleaning
        let records = trashRecords
        let report = await trashPurger.purge(records)
        let retry = report.results.filter { if case .removeFailed = $0.error { true } else { false } }.map(\.record)
        trashRecords = trashRecords.filter { retry.contains($0) }
        if var summary = cleanupSummary {
            summary.purge = Self.joined(summary.purge, report)
            // A purge that could not measure says 0 and 0: the cleanup's own readings stay.
            if report.freeBefore != 0 || report.freeAfter != 0 {
                if summary.freeBefore == 0 && summary.freeAfter == 0 { summary.freeBefore = report.freeBefore }
                summary.freeAfter = report.freeAfter
            }
            summary.expectedImmediateBytes += report.purgedBytes
            summary.snapshotsHoldSpace = await snapshotsHoldSpace(in: summary)
            cleanupSummary = summary
        }
        refreshFreeSpace()
        phase = .results
    }

    /// A second purge retries what failed the first time: its results replace those records' earlier ones. A
    /// reading of 0 and 0 means "not measured": the other purge's reading is used.
    private static func joined(_ earlier: TrashPurgeReport?, _ report: TrashPurgeReport) -> TrashPurgeReport {
        guard let earlier else { return report }
        func measured(_ report: TrashPurgeReport) -> Bool { report.freeBefore != 0 || report.freeAfter != 0 }
        let retried = report.results.map(\.record)
        return TrashPurgeReport(
            results: earlier.results.filter { !retried.contains($0.record) } + report.results,
            freeBefore: measured(earlier) ? earlier.freeBefore : report.freeBefore,
            freeAfter: measured(report) ? report.freeAfter : earlier.freeAfter)
    }

    /// System Settings at Full Disk Access: without it some caches cannot be read.
    func openFullDiskAccessSettings() { openURL(fullDiskAccessSettingsURL) }

    private func refreshFreeSpace() {
        if let bytes = freeSpace() { freeBytes = bytes }
    }
}

/// One cleanup across all sections: free space is measured before the first and after the last.
struct CleanupSummary: Equatable {
    var databases: DatabaseCleanupReport?
    var files: FileCleanupReport?
    var apps: AppCleanupReport?
    var worktrees: CleanupReport?
    var freeBefore: Int64
    var freeAfter: Int64
    var freedBytes: Int64 { max(0, freeAfter - freeBefore) }
    /// Worktrees, file items, applications with their leftovers, and dumps: they take space until the Trash is
    /// emptied.
    var trashedBytes: Int64
    /// What of `trashedBytes` is still in the Trash: what a purge removed is not.
    var stillInTrashBytes: Int64 { max(0, trashedBytes - (purge?.purgedBytes ?? 0)) }
    /// The removal of dustpan's own objects from the Trash after this cleanup, once the user asked for it.
    var purge: TrashPurgeReport? = nil
    /// What should have come back at once (ruling 9): emptied logs, deleted simulators, dropped databases, and what
    /// was removed from the Trash. The Trash itself is not in it.
    var expectedImmediateBytes: Int64 = 0
    /// Little came back though much was expected, and local Time Machine snapshots exist that may hold the blocks.
    var snapshotsHoldSpace = false
    /// Objects that went to the Trash without a known place there, or whose place could not be recorded: they are
    /// not offered for removal from the Trash.
    var untrackedTrashCount = 0
    /// Database dumps in the Trash: never offered for removal, they are the only way back to a dropped database.
    var dumpsInTrash = 0
}

extension CleanupSummary {
    /// The sections run databases, files, applications, worktrees: the free space before comes from the first that measured,
    /// the free space after from the last. A section that did not run, or could not measure, gives way to the
    /// others. The executors report 0 before and 0 after only when neither reading worked (one working reading is
    /// used for both), so that pair means "unknown", never "the whole disk was freed".
    init(
        databases: DatabaseCleanupReport?, files: FileCleanupReport? = nil, apps: AppCleanupReport? = nil,
        worktrees: CleanupReport?
    ) {
        func measured(_ before: Int64?, _ after: Int64?) -> (before: Int64, after: Int64)? {
            guard let before, let after, before != 0 || after != 0 else { return nil }
            return (before, after)
        }
        let readings = [
            measured(databases?.freeBefore, databases?.freeAfter), measured(files?.freeBefore, files?.freeAfter),
            measured(apps?.freeBefore, apps?.freeAfter), measured(worktrees?.freeBefore, worktrees?.freeAfter),
        ].compactMap { $0 }
        let before = readings.first?.before ?? 0
        self.init(
            databases: databases, files: files, apps: apps, worktrees: worktrees, freeBefore: before,
            freeAfter: readings.last?.after ?? before,
            trashedBytes: (worktrees?.trashedBytes ?? 0) + (files?.trashedBytes ?? 0) + (apps?.trashedBytes ?? 0)
                + (databases?.dumpsTrashedBytes ?? 0),
            dumpsInTrash: databases?.results.count { $0.outcome?.wasDumped == true } ?? 0)
    }
}

/// Kilobytes and up, numeric only: "0 KB", never "Zero KB" or "0 bytes".
func formattedBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowsNonnumericFormatting = false
    formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB, .usePB]
    return formatter.string(fromByteCount: bytes)
}

/// The size of a row or of the Clean button: "up to N" when it is only an upper bound. A `Text`, so "up to" follows
/// the view's locale environment.
func sizeText(_ bytes: Int64, upperBound: Bool) -> Text {
    upperBound
        ? Text("up to \(formattedBytes(bytes))", bundle: .module) : Text(verbatim: formattedBytes(bytes))
}
