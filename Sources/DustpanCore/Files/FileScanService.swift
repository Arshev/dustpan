import Foundation

/// Scans the Junk and Development sections as one: the home folder, the project artifacts and the simulators, all
/// judged by ONE usage snapshot, plus a read-only size line for `Docker.raw`.
public struct FileScanService: Sendable {
    /// The one folder of other apps' data this scan reads: the container caches and Docker live there.
    static let containersRelativePath = "Library/Containers"
    static let dockerRelativePath = "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"

    private let home: URL
    private let usage: any UsageSnapshotting
    private let homeScanner: HomeScanner
    private let projects: ProjectArtifactScanner
    private let simulators: SimulatorScanner
    private let appData: any AppDataProbing
    private let sizer: SizeCalculator

    public init(
        home: URL, usage: any UsageSnapshotting, homeScanner: HomeScanner, projects: ProjectArtifactScanner,
        simulators: SimulatorScanner, appData: any AppDataProbing, sizer: SizeCalculator = SizeCalculator()
    ) {
        self.home = home
        self.usage = usage
        self.homeScanner = homeScanner
        self.projects = projects
        self.simulators = simulators
        self.appData = appData
        self.sizer = sizer
    }

    public func scan(roots: [URL]) async -> FileScanReport {
        // Asked while the usage snapshot is taken: a pending answer costs the deadline once, not on top of lsof.
        let containers = (canonicalURL(home) ?? home)
            .appending(path: Self.containersRelativePath, directoryHint: .isDirectory)
        async let access = appData.access(containers)
        let snapshot = await usage.snapshot()
        let appDataPending = await access == .pending
        // The home scan is synchronous and walks the disk: keep it off the cooperative pool's critical path.
        let homeScanner = homeScanner
        async let homeResult = Task.detached(priority: .userInitiated) {
            homeScanner.scan(usage: snapshot, appDataPending: appDataPending)
        }.value
        async let projectResult = projects.scan(roots: roots, usage: snapshot)
        async let simulatorResult = simulators.scan(usage: snapshot)
        let (homePart, projectPart, simulatorPart) = await (homeResult, projectResult, simulatorResult)

        var items = homePart.items + projectPart.items + simulatorPart.items
        var missing: [String] = []
        if snapshot.probeFailed {
            // "lsof" in `missingTools` stands for the whole in-use probe (lsof and ps): `InUseProbe` does not say which failed.
            missing.append("lsof")
            items = Self.applyProbeFailure(items)
        }
        if projectPart.gitMissing { missing.append("git") }
        if simulatorPart.missingTool { missing.append("xcrun") }

        return FileScanReport(
            items: Self.ordered(items), needsFullDiskAccess: homePart.needsFullDiskAccess,
            skipped: homePart.skipped + projectPart.skipped, docker: appDataPending ? nil : dockerInfo(),
            missingTools: missing, appDataPending: appDataPending)
    }

    /// When the in-use check failed nothing may be selected: every item is busy.
    static func applyProbeFailure(_ items: [FileItem]) -> [FileItem] {
        items.map { item in
            var item = item
            item.selectable = false
            item.preselected = false
            item.badges.insert(.inUse)
            return item
        }
    }

    /// Section (junk, developer), then group order, then size descending, then path: a stable, deterministic list.
    static func ordered(_ items: [FileItem]) -> [FileItem] {
        let sections = FileSection.allCases, groups = FileGroup.allCases
        func rank(_ item: FileItem) -> (Int, Int) {
            (sections.firstIndex(of: item.group.section) ?? 0, groups.firstIndex(of: item.group) ?? 0)
        }
        return items.sorted { a, b in
            let (ra, rb) = (rank(a), rank(b))
            if ra != rb { return ra < rb }
            if a.size != b.size { return a.size > b.size }
            return a.id.path(percentEncoded: false) < b.id.path(percentEncoded: false)
        }
    }

    /// Docker is only shown: the size is the allocated blocks (the file is sparse), and it is never an item.
    private func dockerInfo() -> DockerInfo? {
        // No symlink anywhere between home and the file: the canonical path must equal the lexical one (R3), and
        // the file itself must be a regular file (lstat), never a link.
        guard let canonicalHome = canonicalURL(home) else { return nil }
        let path = canonicalHome.appending(path: Self.dockerRelativePath, directoryHint: .notDirectory)
        let lexical = path.path(percentEncoded: false)
        var info = stat()
        guard lstat(lexical, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            canonicalURL(path)?.path(percentEncoded: false) == lexical,
            let bytes = try? sizer.allocatedSize(of: path)
        else { return nil }
        return DockerInfo(path: path, allocatedBytes: bytes)
    }
}
