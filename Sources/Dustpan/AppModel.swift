import DustpanCore
import Foundation
import Observation

/// `@AppStorage` keys shared by the settings scene and the scan.
enum SettingsKey {
    static let staleAfterDays = "staleAfterDays"
    static let checkPullRequests = "checkPullRequests"
}

@MainActor @Observable final class AppModel {
    enum Phase: Equatable { case idle, scanning, results, cleaning, done }

    var phase: Phase = .idle
    var report: WorktreeScanReport?
    var selection: Set<URL> = []
    var freeBytes: Int64 = 0
    /// The last cleanup; stays visible through the automatic rescan until the next manual scan.
    var cleanupReport: CleanupReport?
    /// Selected items that need the user's confirmation; the sheet is shown while this is not empty.
    var pendingConfirmation: [WorktreeItem] = []
    /// The whole selection as it was when the sheet opened: exactly this is cleaned on confirmation.
    private var pendingChosen: [WorktreeItem] = []
    /// Items as they were when cleaned: the rescan drops the removed ones, the result still names them.
    private(set) var cleanedItems: [URL: WorktreeItem] = [:]

    private let home = URL.homeDirectory

    init() {
        refreshFreeSpace()
    }

    private var items: [WorktreeItem] { report?.items ?? [] }

    /// Sum of the selected items; an item inside another selected item is not counted twice.
    var selectedBytes: Int64 { WorktreeSelection.totalSize(selection, items: items) }

    /// Everything the rules allow to clean, whether selected or not.
    var freeableBytes: Int64 {
        WorktreeSelection.totalSize(Set(items.filter { $0.verdict.action != .none }.map(\.id)), items: items)
    }

    /// Everything found, selectable or not.
    var foundBytes: Int64 { WorktreeSelection.totalSize(Set(items.map(\.id)), items: items) }

    /// `DUSTPAN_ROOTS` (paths separated by ":", for debugging only) or the default project folders.
    var roots: [URL] {
        let custom = (ProcessInfo.processInfo.environment["DUSTPAN_ROOTS"] ?? "")
            .split(separator: ":").map { URL(filePath: String($0), directoryHint: .isDirectory) }
        return custom.isEmpty ? RepoScanner.defaultRoots(home: home) : custom
    }

    /// A manual scan: clears the last cleanup result and preselects anew.
    func scan() async {
        guard phase != .scanning, phase != .cleaning, pendingConfirmation.isEmpty else { return }
        cleanupReport = nil
        await runScan(keepSelection: false)
    }

    private func runScan(keepSelection: Bool) async {
        phase = .scanning
        let runner = ProcessRunner()
        let tools = ToolLocator()
        let service = WorktreeScanService(
            tools: tools, runner: runner, usage: usageProbe(runner: runner, tools: tools),
            sizer: SizeCalculator(), policy: policy,
            checkPullRequests: UserDefaults.standard.object(forKey: SettingsKey.checkPullRequests) as? Bool ?? true,
            now: { Date() })
        // The service is nonisolated and offloads its blocking work: the main actor stays free.
        let report = await service.scan(roots: roots)
        self.report = report
        selection =
            keepSelection
            ? WorktreeSelection.reconcile(selection, with: report.items)
            : WorktreeSelection.preselected(report.items)
        refreshFreeSpace()
        phase = .results
    }

    /// Cleans the selection, asking first when some selected item has unsaved work or is unknown to git.
    func clean() async {
        guard phase == .results, pendingConfirmation.isEmpty else { return }
        let chosen = items.filter { selection.contains($0.id) }
        guard !chosen.isEmpty else { return }
        let needConfirmation = chosen.filter(\.verdict.requiresConfirmation)
        if !needConfirmation.isEmpty {
            pendingChosen = chosen
            pendingConfirmation = needConfirmation
            return
        }
        await perform(chosen, confirmed: [])
    }

    /// The user agreed: the items in the sheet are confirmed, with exactly the facts the sheet showed, and the
    /// rest of the selection captured with them is cleaned too.
    func confirmClean() async {
        let confirmed = Set(pendingConfirmation.map(\.id))
        let chosen = pendingChosen
        cancelClean()
        guard phase == .results, !confirmed.isEmpty else { return }
        await perform(chosen, confirmed: confirmed)
    }

    /// Nothing at all is removed.
    func cancelClean() {
        pendingConfirmation = []
        pendingChosen = []
    }

    private func perform(_ chosen: [WorktreeItem], confirmed: Set<URL>) async {
        phase = .cleaning
        let runner = ProcessRunner()
        let tools = ToolLocator()
        let result: CleanupReport
        if let git = tools.find("git") {
            let remover = WorktreeRemover(
                git: GitClient(runner: runner, git: git), usage: usageProbe(runner: runner, tools: tools),
                trash: FileManagerTrash(), policy: policy, now: { Date() })
            result = await CleanupExecutor(remover: remover, freeSpaceAt: home).clean(chosen, confirmed: confirmed)
        } else {
            let free = freeBytes
            result = CleanupReport(
                results: chosen.map { CleanupResult(id: $0.id, error: .gitNotFound) },
                freeBefore: free, freeAfter: free, trashedBytes: 0)
        }
        cleanedItems = Dictionary(chosen.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        cleanupReport = result
        await runScan(keepSelection: true)
    }

    /// An item the rules give no action (in use, locked) cannot be selected.
    func toggle(_ id: URL) {
        guard phase != .scanning, phase != .cleaning else { return }
        selection = WorktreeSelection.toggle(id, in: selection, items: items)
    }

    /// A missing lsof makes the probe fail, which the scan treats as "everything in use" (nothing preselected).
    private func usageProbe(runner: ProcessRunner, tools: ToolLocator) -> UsageProbing {
        guard let lsof = tools.find("lsof") else { return UnavailableUsageProbe() }
        return LsofUsageProbe(runner: runner, lsof: lsof)
    }

    private var policy: WorktreePolicy {
        WorktreePolicy(staleAfterDays: UserDefaults.standard.object(forKey: SettingsKey.staleAfterDays) as? Int ?? 14)
    }

    private func refreshFreeSpace() {
        if let bytes = try? FreeSpace.available(at: home) { freeBytes = bytes }
    }
}

private struct UnavailableUsageProbe: UsageProbing {
    struct Missing: Error {}
    func pathsInUse() async throws -> Set<String> { throw Missing() }
}

/// Kilobytes and up, numeric only: "0 KB", never "Zero KB" or "0 bytes".
func formattedBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowsNonnumericFormatting = false
    formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB, .usePB]
    return formatter.string(fromByteCount: bytes)
}
