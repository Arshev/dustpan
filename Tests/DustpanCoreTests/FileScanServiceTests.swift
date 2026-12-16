import Foundation
import Testing

@testable import DustpanCore

private struct FakeUsage: UsageSnapshotting {
    let value: UsageSnapshot
    func snapshot() async -> UsageSnapshot { value }
}

struct FileScanServiceTests {
    private let udid = "AAAAAAAA-1111-2222-3333-444444444444"
    private let old = Date().addingTimeInterval(-30 * 86400)

    private struct Setup {
        var home: TempHome
        var fixture: GitFixture
        var service: FileScanService
    }

    private func makeService(
        usage: UsageSnapshot = UsageSnapshot(paths: []), withSimulator: Bool = true,
        appData: any AppDataProbing = FakeAppDataProbe()
    ) throws -> Setup {
        let home = try TempHome()
        let fixture = try GitFixture()
        // Junk: an app cache. Developer: DerivedData, an unavailable simulator, project node_modules.
        try home.make("Library/Caches/com.example.app/blob.bin", size: 64 * 1024)
        try home.make("Library/Developer/Xcode/DerivedData/App-abc/a.o", size: 16 * 1024)
        let devices = try home.folder("Library/Developer/CoreSimulator/Devices")
        try home.make("Library/Developer/CoreSimulator/Devices/\(udid)/data/file.bin", size: 32 * 1024)
        let data = devices.appending(path: "\(udid)/data", directoryHint: .isDirectory)
        let list = withSimulator
            ? """
            { "devices" : { "com.apple.CoreSimulator.SimRuntime.iOS-18-2" : [ {
              "dataPath" : "\(data.path(percentEncoded: false))", "udid" : "\(udid)", "isAvailable" : false,
              "name" : "Old Phone" } ] } }
            """
            : #"{ "devices" : { } }"#

        let repo = fixture.repo
        try "node_modules/\n".write(
            to: repo.appending(path: ".gitignore", directoryHint: .notDirectory), atomically: true, encoding: .utf8)
        try fixture.commit(in: repo, file: ".gitignore", message: "ignore", date: old)
        let gitDir = URL(filePath: try fixture.git(["rev-parse", "--absolute-git-dir"], in: repo), directoryHint: .isDirectory)
        for name in ["index", "logs/HEAD"] {
            try FileManager.default.setAttributes(
                [.modificationDate: old],
                ofItemAtPath: gitDir.appending(path: name, directoryHint: .notDirectory).path(percentEncoded: false))
        }
        try Data(repeating: 0x41, count: 4096).write(to: repo.appending(path: "package.json"))
        let modules = repo.appending(path: "node_modules/pkg", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 200 * 1024).write(to: modules.appending(path: "index.js"))

        let runner = ProcessRunner()
        let service = FileScanService(
            home: home.url, usage: FakeUsage(value: usage),
            homeScanner: HomeScanner(home: home.url, now: { Date() }),
            projects: ProjectArtifactScanner(
                tools: ToolLocator(), runner: runner, staleAfterDays: 14, now: { Date() }),
            simulators: SimulatorScanner(
                client: SimulatorClient(
                    runner: FakeSimctl(listJSON: Data(list.utf8)), xcrun: URL(filePath: "/usr/bin/xcrun")),
                devicesRoot: devices),
            appData: appData)
        return Setup(home: home, fixture: fixture, service: service)
    }

    @Test func combinesAllSources() async throws {
        let setup = try makeService()
        defer { setup.fixture.cleanup() }
        let report = await setup.service.scan(roots: [setup.fixture.root])
        #expect(report.missingTools.isEmpty)
        let groups = report.items.map(\.group)
        #expect(groups == [.appCaches, .xcodeDerivedData, .simulators, .projectDependencies])
        let sections = report.items.map(\.group.section)
        #expect(sections == [.junk, .developer, .developer, .developer])
        #expect(report.items.allSatisfy { $0.preselected && $0.selectable })
        #expect(report.docker == nil)
        #expect(!report.appDataPending)
    }

    /// While macOS asks about other apps' data, nothing under `~/Library/Containers` is read: no container caches,
    /// no Docker line; the rest of the scan goes on and the report says why.
    @Test func pendingAppDataSetsFlagAndSkipsDocker() async throws {
        let probe = FakeAppDataProbe(pending: ["Containers"])
        let setup = try makeService(appData: probe)
        defer { setup.fixture.cleanup() }
        try setup.home.make("Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", size: 64 * 1024)
        try setup.home.make("Library/Containers/x.y.z/Data/Library/Caches/blob", size: 64 * 1024)

        let report = await setup.service.scan(roots: [setup.fixture.root])
        #expect(report.appDataPending)
        #expect(report.docker == nil)
        #expect(!report.items.contains { $0.group == .containerCaches })
        #expect(report.items.contains { $0.group == .appCaches })
        #expect(report.skipped.isEmpty && !report.needsFullDiskAccess)
        // Group Containers is never read by this scan, so it is not asked about.
        #expect(probe.askedFolders == ["Containers"])

        let readable = try makeService()
        defer { readable.fixture.cleanup() }
        try readable.home.make("Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", size: 64 * 1024)
        let shown = await readable.service.scan(roots: [readable.fixture.root])
        #expect(!shown.appDataPending)
        #expect(shown.docker != nil)
    }

    @Test func dockerShownByAllocatedSize() async throws {
        let setup = try makeService()
        defer { setup.fixture.cleanup() }
        let dir = try setup.home.folder("Library/Containers/com.docker.docker/Data/vms/0/data")
        let raw = dir.appending(path: "Docker.raw", directoryHint: .notDirectory)
        #expect(FileManager.default.createFile(atPath: raw.path(percentEncoded: false), contents: nil))
        let handle = try FileHandle(forWritingTo: raw)
        try handle.seek(toOffset: 1 << 30)
        try handle.write(contentsOf: Data(repeating: 0x41, count: 4096))
        try handle.close()

        let report = await setup.service.scan(roots: [setup.fixture.root])
        let docker = try #require(report.docker)
        #expect(docker.path == canonicalURL(raw) || docker.path == raw)
        #expect(docker.allocatedBytes > 0 && docker.allocatedBytes <= 1_048_576)
        // Docker is a line, never an item.
        #expect(!report.items.contains { $0.group == .docker })
    }

    @Test func failedUsageProbeSelectsNothing() async throws {
        let setup = try makeService(usage: .everythingInUse)
        defer { setup.fixture.cleanup() }
        let report = await setup.service.scan(roots: [setup.fixture.root])
        #expect(!report.items.isEmpty)
        for item in report.items {
            #expect(!item.selectable && !item.preselected && item.badges.contains(.inUse))
        }
        #expect(report.missingTools.contains("lsof"))
    }

    @Test func missingToolsFromScanners() async throws {
        let setup = try makeService()
        defer { setup.fixture.cleanup() }
        let noTools = FileScanService(
            home: setup.home.url, usage: FakeUsage(value: UsageSnapshot(paths: [])),
            homeScanner: HomeScanner(home: setup.home.url, now: { Date() }),
            projects: ProjectArtifactScanner(
                tools: ToolLocator(searchPaths: []), runner: ProcessRunner(), staleAfterDays: 14, now: { Date() }),
            simulators: SimulatorScanner(client: SimulatorClient(runner: ProcessRunner(), xcrun: nil)),
            appData: FakeAppDataProbe())
        let report = await noTools.scan(roots: [setup.fixture.root])
        #expect(report.missingTools.sorted() == ["git", "xcrun"])
    }

    @Test func probeFailureOverrideOnItsOwn() {
        let item = FileItem(
            id: URL(filePath: "/x/a"), group: .appCaches, title: "a", size: 1, action: .trash,
            allowedRoot: URL(filePath: "/x"), badges: [], selectable: true, preselected: true)
        let result = FileScanService.applyProbeFailure([item])
        #expect(result.count == 1 && !result[0].selectable && !result[0].preselected)
        #expect(result[0].badges.contains(.inUse))
    }

    private func bigFile(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 1 << 20).write(to: url)
    }

    @Test func dockerSymlinkFileIsNotShown() async throws {
        let setup = try makeService()
        defer { setup.fixture.cleanup() }
        let target = setup.home.path("elsewhere/big.raw")
        try bigFile(target)
        try setup.home.symlink("Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", to: target)
        let report = await setup.service.scan(roots: [setup.fixture.root])
        #expect(report.docker == nil)
    }

    @Test func dockerBehindSymlinkedContainersIsNotShown() async throws {
        let setup = try makeService()
        defer { setup.fixture.cleanup() }
        try bigFile(setup.home.path("elsewhere/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"))
        try setup.home.symlink("Library/Containers", to: setup.home.url.appending(path: "elsewhere/Containers"))
        let report = await setup.service.scan(roots: [setup.fixture.root])
        #expect(report.docker == nil)
    }
}
