import AppKit
import DustpanCore
import Foundation
import Observation

/// `@AppStorage` keys shared by the settings scene and the scan.
enum SettingsKey {
    static let staleAfterDays = "staleAfterDays"
    static let checkPullRequests = "checkPullRequests"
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
    private let openURL: @MainActor (URL) -> Void
    private let freeSpace: @MainActor () -> Int64?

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
        openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        freeSpace: @escaping @MainActor () -> Int64? = { try? FreeSpace.available(at: .homeDirectory) },
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = .homeDirectory
    ) {
        self.scanner = scanner
        self.cleaner = cleaner
        self.databaseScanner = databaseScanner
        self.databaseCleaner = databaseCleaner
        self.fileScanner = fileScanner
        self.fileCleaner = fileCleaner
        self.openURL = openURL
        self.freeSpace = freeSpace
        self.environment = environment
        self.home = home
        refreshFreeSpace()
    }

    /// The confirmation sheet is open.
    var isConfirming: Bool { !pendingConfirmation.isEmpty || !pendingDatabases.isEmpty || !pendingFiles.isEmpty }

    /// Something is selected in any section.
    var hasSelection: Bool { !selection.isEmpty || !selectedDatabases.isEmpty || !selectedFiles.isEmpty }

    private var items: [WorktreeItem] { report?.items ?? [] }
    private var databases: [DatabaseItem] { databaseReport?.items ?? [] }
    private var files: [FileItem] { fileReport?.items ?? [] }

    /// Selected databases the rules allow to drop, in the scan's order.
    private var selectedDatabases: [DatabaseItem] {
        databases.filter { databaseSelection.contains($0.id) && $0.verdict.selectable }
    }

    /// Selected file items that may be cleaned, in the scan's order.
    private var selectedFiles: [FileItem] { files.filter { fileSelection.contains($0.id) && $0.selectable } }

    /// Sum of the selected items of all sections. A path inside another selected path (a `node_modules` inside a
    /// selected worktree, a cache inside a selected cache) is counted once; databases are not paths. Recomputed on
    /// every change of the selection, in O(n log n).
    var selectedBytes: Int64 {
        Self.outermostSize(items.filter { selection.contains($0.id) }, selectedFiles)
            + Self.total(selectedDatabases)
    }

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

    /// `DUSTPAN_ROOTS` (paths separated by ":", for debugging only) or the default project folders.
    var roots: [URL] {
        let custom = (environment["DUSTPAN_ROOTS"] ?? "")
            .split(separator: ":").map { URL(filePath: String($0), directoryHint: .isDirectory) }
        return custom.isEmpty ? RepoScanner.defaultRoots(home: home) : custom
    }

    /// A manual scan: clears the last cleanup result and preselects anew.
    func scan() async {
        guard phase != .scanning, phase != .cleaning, !isConfirming else { return }
        cleanupSummary = nil
        await runScan(keepSelection: false)
    }

    /// Both sections at once.
    private func runScan(keepSelection: Bool) async {
        phase = .scanning
        let roots = roots
        scannedRoots = roots
        let scanner = scanner
        let databaseScanner = databaseScanner
        let fileScanner = fileScanner
        async let worktrees = scanner.scan(roots: roots)
        async let databases = databaseScanner.scan(roots: roots)
        async let files = fileScanner.scan(roots: roots)
        let (report, databaseReport, fileReport) = await (worktrees, databases, files)
        self.report = report
        self.databaseReport = databaseReport
        self.fileReport = fileReport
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
        refreshFreeSpace()
        phase = .results
    }

    /// Cleans the selection. Asks first when something cannot be undone (a database, a simulator, a log emptied in
    /// place) or when a selected worktree has unsaved work or is unknown to git. Files bound for the Trash alone
    /// clean at once: the Trash is reversible.
    func clean() async {
        guard phase == .results, !isConfirming else { return }
        let chosen = items.filter { selection.contains($0.id) }
        let databases = selectedDatabases
        let files = selectedFiles
        guard !chosen.isEmpty || !databases.isEmpty || !files.isEmpty else { return }
        let needConfirmation = chosen.filter(\.verdict.requiresConfirmation)
        if !needConfirmation.isEmpty || !databases.isEmpty || files.contains(where: Self.cannotBeUndone) {
            pendingChosen = chosen
            pendingConfirmation = needConfirmation
            pendingDatabases = databases
            pendingFiles = files
            return
        }
        await perform(chosen, confirmed: [], databases: [], files: files)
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
        cancelClean()
        guard phase == .results else { return }
        await perform(chosen, confirmed: confirmed, databases: databases, files: files)
    }

    /// Nothing at all is removed.
    func cancelClean() {
        pendingConfirmation = []
        pendingChosen = []
        pendingDatabases = []
        pendingFiles = []
    }

    /// Databases first (ruling 8: removing a worktree cannot make a database "more alive", and the databases are
    /// checked again against the very state the user saw), then files, then worktrees (ruling 11). A file item inside
    /// a worktree that goes to the Trash goes with it and is not touched on its own.
    private func perform(
        _ chosen: [WorktreeItem], confirmed: Set<URL>, databases: [DatabaseItem], files: [FileItem]
    ) async {
        phase = .cleaning
        let databaseResult = databases.isEmpty ? nil : await databaseCleaner.clean(databases, roots: roots)
        let trashedTrees = chosen.filter { $0.verdict.action == .trashAndPrune || $0.verdict.action == .trashOnly }
        let fileResult = files.isEmpty ? nil : await fileCleaner.clean(files, alsoRemoved: trashedTrees.map(\.id))
        let worktreeResult =
            chosen.isEmpty
            ? nil
            : await cleaner.clean(
                chosen, confirmed: confirmed,
                freeBytes: fileResult?.freeAfter ?? databaseResult?.freeAfter ?? freeBytes)
        cleanedItems = Dictionary(chosen.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        cleanedFiles = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        cleanupSummary = CleanupSummary(databases: databaseResult, files: fileResult, worktrees: worktreeResult)
        await runScan(keepSelection: true)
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
    var worktrees: CleanupReport?
    var freeBefore: Int64
    var freeAfter: Int64
    var freedBytes: Int64 { max(0, freeAfter - freeBefore) }
    /// Worktrees, file items and dumps: they take space until the Trash is emptied.
    var trashedBytes: Int64
}

extension CleanupSummary {
    /// The sections run databases, files, worktrees: the free space before comes from the first that measured,
    /// the free space after from the last. A section that did not run, or could not measure, gives way to the
    /// others. The executors report 0 before and 0 after only when neither reading worked (one working reading is
    /// used for both), so that pair means "unknown", never "the whole disk was freed".
    init(databases: DatabaseCleanupReport?, files: FileCleanupReport? = nil, worktrees: CleanupReport?) {
        func measured(_ before: Int64?, _ after: Int64?) -> (before: Int64, after: Int64)? {
            guard let before, let after, before != 0 || after != 0 else { return nil }
            return (before, after)
        }
        let readings = [
            measured(databases?.freeBefore, databases?.freeAfter), measured(files?.freeBefore, files?.freeAfter),
            measured(worktrees?.freeBefore, worktrees?.freeAfter),
        ].compactMap { $0 }
        let before = readings.first?.before ?? 0
        self.init(
            databases: databases, files: files, worktrees: worktrees, freeBefore: before,
            freeAfter: readings.last?.after ?? before,
            trashedBytes: (worktrees?.trashedBytes ?? 0) + (files?.trashedBytes ?? 0)
                + (databases?.dumpsTrashedBytes ?? 0))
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
