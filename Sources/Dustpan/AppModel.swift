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

    /// Sum of the selected items; an item inside another selected item is not counted twice.
    var selectedBytes: Int64 {
        Self.totalSize(of: report?.items.filter { selection.contains($0.id) } ?? [])
    }

    /// Everything the rules allow to clean, whether selected or not.
    var freeableBytes: Int64 {
        Self.totalSize(of: report?.items.filter { $0.verdict.action != .none } ?? [])
    }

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
        let service = WorktreeScanService(
            tools: ToolLocator(), runner: runner,
            usage: LsofUsageProbe(runner: runner, lsof: URL(filePath: "/usr/sbin/lsof")),
            sizer: SizeCalculator(),
            policy: WorktreePolicy(staleAfterDays: defaults.object(forKey: SettingsKey.staleAfterDays) as? Int ?? 14),
            checkPullRequests: defaults.object(forKey: SettingsKey.checkPullRequests) as? Bool ?? true,
            now: { Date() })
        // The service is nonisolated and offloads its blocking work: the main actor stays free.
        let report = await service.scan(roots: roots)
        self.report = report
        selection = Set(report.items.filter(\.verdict.preselected).map(\.id))
        refreshFreeSpace()
        phase = .results
    }

    /// An item the rules give no action (in use, locked) cannot be selected.
    func toggle(_ id: URL) {
        guard let item = report?.items.first(where: { $0.id == id }), item.verdict.action != .none else { return }
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
    }

    private func refreshFreeSpace() {
        if let bytes = try? FreeSpace.available(at: home) { freeBytes = bytes }
    }

    /// Sizes summed once per outermost path: a nested item is already inside its parent's size.
    static func totalSize(of items: [WorktreeItem]) -> Int64 {
        items
            .filter { item in !items.contains { $0.id != item.id && isInside(item.id, $0.id) } }
            .reduce(0) { $0 + $1.size }
    }

    private static func isInside(_ inner: URL, _ outer: URL) -> Bool {
        let root = outer.path(percentEncoded: false)
        return inner.path(percentEncoded: false).hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}

func formattedBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}
