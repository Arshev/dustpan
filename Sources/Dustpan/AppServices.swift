import AppKit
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

/// Finds the Postgres databases and links them to the worktrees under the roots. The app uses `LiveDatabaseScanner`;
/// tests pass a fake.
protocol DatabaseScanning: Sendable {
    func scan(roots: [URL]) async -> DatabaseScanReport
}

/// Drops the chosen databases, dumping first where the rules say so. The app uses `LiveDatabaseCleaner`; tests pass a
/// fake.
protocol DatabaseCleaning: Sendable {
    /// - Parameter roots: where the worktrees are read again before the first `DROP` (ruling 7).
    func clean(_ items: [DatabaseItem], roots: [URL]) async -> DatabaseCleanupReport
}

/// Where the servers' sockets are looked for: `DUSTPAN_PG_SOCKET_DIRS` (folders separated by ":", for debugging only,
/// like `DUSTPAN_ROOTS`), or `/tmp`, where Postgres.app and Homebrew put them.
func postgresSocketDirectories(environment: [String: String]) -> [URL] {
    let custom = (environment["DUSTPAN_PG_SOCKET_DIRS"] ?? "")
        .split(separator: ":").map { URL(filePath: String($0), directoryHint: .isDirectory) }
    return custom.isEmpty ? [URL(filePath: "/tmp", directoryHint: .isDirectory)] : custom
}

/// The real database scan: `psql` over the local sockets, git for the worktrees and branches.
struct LiveDatabaseScanner: DatabaseScanning {
    var socketDirectories: [URL]
    /// Finds git for the worktrees and branches.
    var tools = ToolLocator()
    /// Where `psql` builds are looked for; nil: the usual places, read at each scan.
    var postgresSearchDirectories: [URL]?

    init(environment: [String: String] = ProcessInfo.processInfo.environment, tools: ToolLocator = ToolLocator()) {
        socketDirectories = postgresSocketDirectories(environment: environment)
        self.tools = tools
    }

    func scan(roots: [URL]) async -> DatabaseScanReport {
        let runner = ProcessRunner()
        let inventory = RepoInventoryReader(tools: tools, runner: runner)
        let service = DatabaseScanService(
            discovery: PostgresServerDiscovery(socketDirectories: socketDirectories),
            tools: postgresTools(postgresSearchDirectories, runner: runner), runner: runner,
            inventory: { await inventory.read(roots: roots) })
        return await service.scan()
    }
}

/// The real cleanup: dumps go to `~/Library/Caches/io.github.arshev.dustpan/dumps` and from there to the Trash, free
/// space is measured at `home`.
struct LiveDatabaseCleaner: DatabaseCleaning {
    let home: URL
    var socketDirectories: [URL]
    /// Finds git for the worktrees and branches.
    var tools = ToolLocator()
    /// Where `psql` and `pg_dump` builds are looked for; nil: the usual places, read at each cleanup.
    var postgresSearchDirectories: [URL]?

    init(
        home: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
        tools: ToolLocator = ToolLocator()
    ) {
        self.home = home
        socketDirectories = postgresSocketDirectories(environment: environment)
        self.tools = tools
    }

    var dumpDirectory: URL {
        home.appending(path: "Library/Caches/io.github.arshev.dustpan/dumps", directoryHint: .isDirectory)
    }

    func clean(_ items: [DatabaseItem], roots: [URL]) async -> DatabaseCleanupReport {
        let runner = ProcessRunner()
        let postgres = postgresTools(postgresSearchDirectories, runner: runner)
        guard !items.isEmpty, let psql = await postgres.psql() else {
            // Nothing to drop, or no psql to drop with: nothing changed on the disk.
            let free = (try? FreeSpace.available(at: home)) ?? 0
            return DatabaseCleanupReport(
                results: items.map { DatabaseCleanupResult(id: $0.id, name: $0.name, error: .psqlMissing) },
                freeBefore: free, freeAfter: free, dumpsTrashedBytes: 0)
        }
        let client = PostgresClient(runner: runner, psql: psql.url)
        let home = home
        let remover = DatabaseRemover(
            client: client, tools: postgres, dumper: PostgresDumper(runner: runner), trash: FileManagerTrash(),
            dumpDirectory: dumpDirectory, freeSpace: { try? FreeSpace.available(at: home) }, now: { Date() })
        let inventory = RepoInventoryReader(tools: tools, runner: runner)
        return await DatabaseCleanupExecutor(
            remover: remover, client: client,
            discovery: PostgresServerDiscovery(socketDirectories: socketDirectories),
            inventory: { await inventory.read(roots: roots) }, freeSpaceAt: home
        ).clean(items)
    }
}

private func postgresTools(_ searchDirectories: [URL]?, runner: ProcessRunner) -> PostgresTools {
    PostgresTools(searchDirectories: searchDirectories ?? PostgresTools.defaultSearchDirectories(), runner: runner)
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

/// Finds the Junk and Development items. The app uses `LiveFileScanner`; tests pass a fake.
protocol FileScanning: Sendable {
    func scan(roots: [URL]) async -> FileScanReport
}

/// Cleans the chosen file items. The app uses `LiveFileCleaner`; tests pass a fake.
protocol FileCleaning: Sendable {
    /// - Parameter alsoRemoved: worktrees the same cleanup moves to the Trash whole: items inside them are skipped.
    func clean(_ items: [FileItem], alsoRemoved: [URL]) async -> FileCleanupReport
}

/// The real file scan: the home folder's caches, logs and installers, the artifacts of idle checkouts under the
/// roots and the unavailable simulators, all judged by one lsof and ps snapshot. The idle threshold is the
/// worktrees' setting, read when the scan starts.
struct LiveFileScanner: FileScanning {
    var home: URL = .homeDirectory
    var tools = ToolLocator()

    func scan(roots: [URL]) async -> FileScanReport {
        let runner = ProcessRunner()
        let now: @Sendable () -> Date = { Date() }
        let service = FileScanService(
            home: home, usage: inUseProbe(runner: runner, tools: tools),
            homeScanner: HomeScanner(home: home, now: now),
            projects: ProjectArtifactScanner(
                tools: tools, runner: runner, staleAfterDays: currentPolicy().staleAfterDays, now: now),
            simulators: SimulatorScanner(
                client: SimulatorClient(runner: runner, xcrun: tools.find("xcrun")),
                devicesRoot: simulatorDevicesRoot(home: home)),
            appData: AppDataProbe())
        return await service.scan(roots: roots)
    }
}

/// The real file cleanup: the Trash, `truncate` and `simctl delete`, each after a fresh lsof and ps snapshot; free
/// space is measured at `home`.
struct LiveFileCleaner: FileCleaning {
    let home: URL
    var tools = ToolLocator()

    func clean(_ items: [FileItem], alsoRemoved: [URL]) async -> FileCleanupReport {
        let runner = ProcessRunner()
        let remover = FileRemover(
            trash: FileManagerTrash(), simulators: SimulatorClient(runner: runner, xcrun: tools.find("xcrun")))
        return await FileCleanupExecutor(
            remover: remover, usage: inUseProbe(runner: runner, tools: tools), freeSpaceAt: home
        ).clean(items, alsoRemoved: alsoRemoved)
    }
}

/// Where Xcode keeps the simulator devices of the user whose home this is.
func simulatorDevicesRoot(home: URL) -> URL {
    home.appending(path: "Library/Developer/CoreSimulator/Devices", directoryHint: .isDirectory)
}

/// A missing lsof or ps makes the snapshot "everything in use": nothing is preselected or cleaned.
private func inUseProbe(runner: ProcessRunner, tools: ToolLocator) -> InUseProbe {
    InUseProbe(runner: runner, lsof: tools.find("lsof"), ps: tools.find("ps"))
}

// MARK: - Time Machine snapshots

/// `tmutil listlocalsnapshots /` when tmutil is found; otherwise a listing that never answers, so no snapshot line.
func liveSnapshotListing(tools: ToolLocator = ToolLocator()) -> any SnapshotListing {
    guard let tmutil = tools.find("tmutil") else { return UnavailableSnapshots() }
    return TmutilSnapshots(runner: ProcessRunner(), tmutil: tmutil)
}

private struct UnavailableSnapshots: SnapshotListing {
    func timeMachineSnapshots() async -> [String]? { nil }
}

/// System Settings, Privacy & Security, Full Disk Access.
let fullDiskAccessSettingsURL = URL(
    string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

// MARK: - Apps

/// Lists the installed applications with their leftovers. The app uses `LiveAppScanner`; tests pass a fake.
protocol AppScanning: Sendable {
    func scan() async -> AppScanReport
}

/// Moves the chosen applications and their chosen leftovers to the Trash. The app uses `LiveAppCleaner`; tests pass
/// a fake.
protocol AppCleaning: Sendable {
    /// - Parameters:
    ///   - leftovers: the chosen leftovers of each application, by its id.
    ///   - alsoRemoved: paths the same cleanup already moved, or will move, to the Trash: leftovers inside them go
    ///     with them.
    func clean(_ apps: [AppItem], leftovers: [URL: [AppLeftover]], alsoRemoved: [URL]) async -> AppCleanupReport
}

/// Asks a running application to quit. The app uses `WorkspaceQuitter`; tests pass a fake.
protocol AppQuitting: Sendable {
    /// A polite `terminate()`, never a forced one; returns when it quit or after a while.
    func quit(_ app: AppItem) async
}

/// dustpan's own identifier: never listed, whatever the running build says.
private let dustpanBundleID = "io.github.arshev.dustpan"

/// The real application scan: the top level of `/Applications` and `~/Applications`, leftovers in `~/Library`, one
/// lsof and ps snapshot, the running applications and Spotlight's last-used dates.
struct LiveAppScanner: AppScanning {
    var home: URL = FileManager.default.homeDirectoryForCurrentUser
    var tools = ToolLocator()

    func scan() async -> AppScanReport {
        let roots = [
            URL(filePath: "/Applications", directoryHint: .isDirectory),
            home.appending(path: "Applications", directoryHint: .isDirectory),
        ]
        var excludedIDs: Set<String> = [dustpanBundleID]
        if let own = Bundle.main.bundleIdentifier { excludedIDs.insert(own) }
        let scanner = AppScanner(
            roots: roots, otherAppRoots: roots + [URL(filePath: "/System/Applications", directoryHint: .isDirectory)],
            library: home.appending(path: "Library", directoryHint: .isDirectory), excludedBundleIDs: excludedIDs,
            excludedPaths: [Bundle.main.bundleURL], isReadOnlyVolume: isOnReadOnlyVolume,
            running: WorkspaceRunningApps(), lastUsed: SpotlightLastUsed(), appData: AppDataProbe())
        let usage = await inUseProbe(runner: ProcessRunner(), tools: tools).snapshot()
        return await scanner.scan(usage: usage)
    }
}

/// Unknown counts as read-only: such a package is not listed, the safe direction.
@Sendable private func isOnReadOnlyVolume(_ url: URL) -> Bool {
    (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? true
}

/// The real cleanup: packages through Finder (`NSWorkspace.recycle`, which asks for a password when needed),
/// leftovers through the Trash, each after a fresh lsof and ps snapshot; free space is measured at `home`.
struct LiveAppCleaner: AppCleaning {
    let home: URL
    var tools = ToolLocator()

    func clean(_ apps: [AppItem], leftovers: [URL: [AppLeftover]], alsoRemoved: [URL]) async -> AppCleanupReport {
        let runner = ProcessRunner()
        // Leftovers only ever go to the Trash: no simulator is deleted here.
        let files = FileRemover(trash: FileManagerTrash(), simulators: SimulatorClient(runner: runner, xcrun: nil))
        return await AppCleanupExecutor(
            remover: AppRemover(recycler: WorkspaceRecycler(), running: WorkspaceRunningApps()), files: files,
            usage: inUseProbe(runner: runner, tools: tools), freeSpaceAt: home
        ).clean(apps, leftovers: leftovers, alsoRemoved: alsoRemoved)
    }
}

/// The applications running now, as Launch Services knows them.
struct WorkspaceRunningApps: RunningAppsListing {
    func running() async -> [RunningApp] {
        await MainActor.run {
            NSWorkspace.shared.runningApplications.map {
                RunningApp(bundleURL: $0.bundleURL, bundleID: $0.bundleIdentifier, processID: $0.processIdentifier)
            }
        }
    }
}

/// Spotlight's `kMDItemLastUsedDate`; nil when Spotlight is off or never saw it opened.
struct SpotlightLastUsed: LastUsedReading {
    func lastUsed(_ app: URL) -> Date? {
        NSMetadataItem(url: app)?.value(forAttribute: kMDItemLastUsedDate as String) as? Date
    }
}

/// Moves a package to the Trash through Finder. Whether it really left its place is `AppRemover`'s check.
struct WorkspaceRecycler: AppRecycling {
    func recycle(_ app: URL) async throws -> URL? {
        let moved = try await NSWorkspace.shared.recycle([app])
        // One package in, at most one place out, whatever spelling of the URL Finder keys it by.
        return moved[app] ?? moved.values.first
    }
}

/// Asks the application's processes to quit with `terminate()` (never `forceTerminate()`: unsaved work stays the
/// user's call), then waits up to five seconds for them to go.
struct WorkspaceQuitter: AppQuitting {
    static let patience: Duration = .seconds(5)
    static let pollInterval: Duration = .milliseconds(200)

    /// The scanner's "running" rule: a process of the same canonical package, or with the same bundle identifier.
    /// - Parameter target: the `realpath` of the package (nil when it is gone).
    static func isProcess(
        bundleURL: URL?, bundleID: String?, ofPackage target: String?, identifiedAs appID: String?
    ) -> Bool {
        if let bundleURL, let target, realPath(bundleURL) == target { return true }
        if let appID, bundleID == appID { return true }
        return false
    }

    func quit(_ app: AppItem) async {
        let target = realPath(app.id)
        let bundleID = app.info.bundleID
        let pids: [pid_t] = await MainActor.run {
            let matching = NSWorkspace.shared.runningApplications.filter { running in
                Self.isProcess(
                    bundleURL: running.bundleURL, bundleID: running.bundleIdentifier, ofPackage: target,
                    identifiedAs: bundleID)
            }
            for running in matching { running.terminate() }
            return matching.map(\.processIdentifier)
        }
        guard !pids.isEmpty else { return }
        let deadline = ContinuousClock.now + Self.patience
        while ContinuousClock.now < deadline {
            let gone = await MainActor.run {
                pids.allSatisfy { NSRunningApplication(processIdentifier: $0)?.isTerminated ?? true }
            }
            if gone { return }
            try? await Task.sleep(for: Self.pollInterval)
        }
    }
}

/// The `realpath(3)` of a path without a trailing slash; nil when it does not exist.
private func realPath(_ url: URL) -> String? {
    guard let real = realpath(url.path(percentEncoded: false), nil) else { return nil }
    defer { free(real) }
    return String(cString: real)
}
