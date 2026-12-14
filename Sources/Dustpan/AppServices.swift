import DustpanCore
import Foundation

/// Finds the worktrees under the roots. The app uses `LiveWorktreeScanner`; tests pass a fake.
protocol WorktreeScanning: Sendable {
    func scan(roots: [URL]) async -> WorktreeScanReport
}

/// Removes the chosen items. The app uses `LiveWorktreeCleaner`; tests pass a fake.
protocol WorktreeCleaning: Sendable {
    /// - Parameters:
    ///   - confirmed: ids whose unsaved work the user agreed to move to the Trash.
    ///   - freeBytes: the free space last measured, reported as unchanged when git cannot run at all.
    func clean(_ items: [WorktreeItem], confirmed: Set<URL>, freeBytes: Int64) async -> CleanupReport
}

/// The real scan: git, gh, lsof and the disk, with the settings as they are when the scan starts.
struct LiveWorktreeScanner: WorktreeScanning {
    var tools = ToolLocator()

    func scan(roots: [URL]) async -> WorktreeScanReport {
        let runner = ProcessRunner()
        let service = WorktreeScanService(
            tools: tools, runner: runner, usage: usageProbe(runner: runner, tools: tools),
            sizer: SizeCalculator(), policy: currentPolicy(),
            checkPullRequests: UserDefaults.standard.object(forKey: SettingsKey.checkPullRequests) as? Bool ?? true,
            now: { Date() })
        // The service is nonisolated and offloads its blocking work: the main actor stays free.
        return await service.scan(roots: roots)
    }
}

/// The real cleanup: the executor moves the directories to the Trash and measures free space at `home`.
struct LiveWorktreeCleaner: WorktreeCleaning {
    let home: URL
    var tools = ToolLocator()

    func clean(_ items: [WorktreeItem], confirmed: Set<URL>, freeBytes: Int64) async -> CleanupReport {
        let runner = ProcessRunner()
        guard let git = tools.find("git") else {
            return CleanupReport(
                results: items.map { CleanupResult(id: $0.id, error: .gitNotFound) },
                freeBefore: freeBytes, freeAfter: freeBytes, trashedBytes: 0)
        }
        let remover = WorktreeRemover(
            git: GitClient(runner: runner, git: git), usage: usageProbe(runner: runner, tools: tools),
            trash: FileManagerTrash(), policy: currentPolicy(), now: { Date() })
        return await CleanupExecutor(remover: remover, freeSpaceAt: home).clean(items, confirmed: confirmed)
    }
}

/// A missing lsof makes the probe fail, which the scan treats as "everything in use" (nothing preselected).
private func usageProbe(runner: ProcessRunner, tools: ToolLocator) -> UsageProbing {
    guard let lsof = tools.find("lsof") else { return UnavailableUsageProbe() }
    return LsofUsageProbe(runner: runner, lsof: lsof)
}

private func currentPolicy() -> WorktreePolicy {
    WorktreePolicy(staleAfterDays: UserDefaults.standard.object(forKey: SettingsKey.staleAfterDays) as? Int ?? 14)
}

private struct UnavailableUsageProbe: UsageProbing {
    struct Missing: Error {}
    func pathsInUse() async throws -> Set<String> { throw Missing() }
}
