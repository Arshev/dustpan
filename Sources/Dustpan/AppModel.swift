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

    func scan() async {
        guard phase != .scanning else { return }
        phase = .scanning
        let defaults = UserDefaults.standard
        let runner = ProcessRunner()
        let tools = ToolLocator()
        let service = WorktreeScanService(
            tools: tools, runner: runner, usage: usageProbe(runner: runner, tools: tools),
            sizer: SizeCalculator(),
            policy: WorktreePolicy(staleAfterDays: defaults.object(forKey: SettingsKey.staleAfterDays) as? Int ?? 14),
            checkPullRequests: defaults.object(forKey: SettingsKey.checkPullRequests) as? Bool ?? true,
            now: { Date() })
        // The service is nonisolated and offloads its blocking work: the main actor stays free.
        let report = await service.scan(roots: roots)
        self.report = report
        selection = WorktreeSelection.preselected(report.items)
        refreshFreeSpace()
        phase = .results
    }

    /// An item the rules give no action (in use, locked) cannot be selected.
    func toggle(_ id: URL) {
        selection = WorktreeSelection.toggle(id, in: selection, items: items)
    }

    /// A missing lsof makes the probe fail, which the scan treats as "everything in use" (nothing preselected).
    private func usageProbe(runner: ProcessRunner, tools: ToolLocator) -> UsageProbing {
        guard let lsof = tools.find("lsof") else { return UnavailableUsageProbe() }
        return LsofUsageProbe(runner: runner, lsof: lsof)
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
