import Foundation

/// Scans the Junk and Development sections as one: the home folder, the project artifacts and the simulators, all
/// judged by ONE usage snapshot, plus a read-only size line for `Docker.raw`.
public struct FileScanService: Sendable {
    static let dockerRelativePath = "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"

    private let home: URL
    private let usage: any UsageSnapshotting
    private let homeScanner: HomeScanner
    private let projects: ProjectArtifactScanner
    private let simulators: SimulatorScanner
    private let sizer: SizeCalculator

    public init(
        home: URL, usage: any UsageSnapshotting, homeScanner: HomeScanner, projects: ProjectArtifactScanner,
        simulators: SimulatorScanner, sizer: SizeCalculator = SizeCalculator()
    ) {
        self.home = home
        self.usage = usage
        self.homeScanner = homeScanner
        self.projects = projects
        self.simulators = simulators
        self.sizer = sizer
    }

    public func scan(roots: [URL]) async -> FileScanReport {
        let snapshot = await usage.snapshot()
        // The home scan is synchronous and walks the disk: keep it off the cooperative pool's critical path.
        let homeScanner = homeScanner
        async let homeResult = Task.detached(priority: .userInitiated) { homeScanner.scan(usage: snapshot) }.value
        async let projectResult = projects.scan(roots: roots, usage: snapshot)
        async let simulatorResult = simulators.scan(usage: snapshot)
        let (homePart, projectPart, simulatorPart) = await (homeResult, projectResult, simulatorResult)

        var items = homePart.items + projectPart.items + simulatorPart.items
        var missing: [String] = []
        // `InUseProbe` does not say which of its two tools failed; "lsof" names the probe.
        if snapshot.probeFailed {
            missing.append("lsof")
            for index in items.indices {
                items[index].selectable = false
                items[index].preselected = false
                items[index].badges.insert(.inUse)
            }
        }
        if projectPart.gitMissing { missing.append("git") }
        if simulatorPart.missingTool { missing.append("xcrun") }

        return FileScanReport(
            items: Self.ordered(items), needsFullDiskAccess: homePart.needsFullDiskAccess,
            skipped: homePart.skipped + projectPart.skipped, docker: dockerInfo(), missingTools: missing)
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
        let path = home.appending(path: Self.dockerRelativePath, directoryHint: .notDirectory)
        guard FileManager.default.fileExists(atPath: path.path(percentEncoded: false)),
            let bytes = try? sizer.allocatedSize(of: path)
        else { return nil }
        return DockerInfo(path: path, allocatedBytes: bytes)
    }
}
