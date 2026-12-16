import Foundation
import Testing

@testable import Dustpan
@testable import DustpanCore

/// The production wiring, on an empty temp folder only: no project is scanned and nothing is removed. The database
/// services always get `DUSTPAN_PG_SOCKET_DIRS` set to an empty temp folder: they never see a server of this Mac.
@Suite struct LiveServicesTests {
    private static func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(
            path: "dustpan-live-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static let noTools = ToolLocator(
        searchPaths: [URL(filePath: "/nonexistent/dustpan-no-tools", directoryHint: .isDirectory)])

    /// Quit picks processes by the scanner's "running" rule: the same canonical package (through a symlink too) or the
    /// same bundle identifier. Only the predicate runs: no process is asked to quit.
    @Test func quitterMatchesByCanonicalPackageOrIdentifier() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = dir.appending(path: "Sample.app", directoryHint: .isDirectory)
        let other = dir.appending(path: "Other.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let link = dir.appending(path: "Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
        let target = realpath(app.path(percentEncoded: false), nil).map { defer { free($0) }; return String(cString: $0) }
        let id = "com.example.sample"
        func matches(_ url: URL?, _ bundleID: String?, target: String? = target, appID: String? = id) -> Bool {
            WorkspaceQuitter.isProcess(bundleURL: url, bundleID: bundleID, ofPackage: target, identifiedAs: appID)
        }
        #expect(matches(app, nil))
        #expect(matches(link, "com.example.other"))
        // Another copy at another path, launched under the same identifier: the scanner calls the app running too.
        #expect(matches(other, id))
        #expect(matches(nil, id))
        #expect(!matches(other, "com.example.other"))
        #expect(!matches(nil, nil))
        #expect(!matches(other, nil, appID: nil))
        // The package is gone: only the identifier can match.
        #expect(!matches(app, nil, target: nil))
        #expect(matches(app, id, target: nil))
    }

    /// Without tmutil the listing answers nil (no snapshot line) and runs nothing.
    @Test func snapshotListingWithoutTmutilAnswersNothing() async {
        #expect(await liveSnapshotListing(tools: Self.noTools).timeMachineSnapshots() == nil)
    }

    @Test func scannerWithoutGitReportsTheMissingTool() async {
        let report = await LiveWorktreeScanner(tools: Self.noTools).scan(roots: [URL(filePath: "/nonexistent")])
        #expect(report.missingTool == "git")
        #expect(report.items.isEmpty)
    }

    /// Hermetic: the only tool on the search path is a stub named `git`, needed only to get past the "git missing"
    /// check; with no repository under the root no git command runs (the stub would exit 97 if it did). No lsof means
    /// the usage probe fails closed, and no gh means no pull request lookup, whatever this Mac has installed. The
    /// "check pull requests" setting is still read from the defaults, so either PR status is accepted.
    @Test func scannerFindsNothingInAnEmptyFolder() async throws {
        let dir = try Self.tempDir()
        let bin = try Self.tempDir()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: bin)
        }
        let stub = bin.appending(path: "git")
        try Data("#!/bin/sh\nexit 97\n".utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path(percentEncoded: false))

        let report = await LiveWorktreeScanner(tools: ToolLocator(searchPaths: [bin])).scan(roots: [dir])
        #expect(report.missingTool == nil)
        #expect(report.items.isEmpty)
        #expect(report.skipped.isEmpty)
        #expect(report.usageCheckFailed, "lsof is not on the search path: the probe must fail closed")
        #expect(report.prCheck == .disabled || report.prCheck == .ghMissing)
    }

    @Test func cleanerWithoutGitFailsEveryItemAndKeepsFreeSpace() async {
        let items = [Fixture.merged, Fixture.unknown]
        let report = await LiveWorktreeCleaner(home: URL(filePath: "/nonexistent"), tools: Self.noTools)
            .clean(items, confirmed: [Fixture.unknown.id], freeBytes: 4_242)
        #expect(report.results == items.map { CleanupResult(id: $0.id, error: .gitNotFound) })
        #expect(report.freeBefore == 4_242 && report.freeAfter == 4_242 && report.trashedBytes == 0)
    }

    @Test func cleanerWithNothingChosenRemovesNothing() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = await LiveWorktreeCleaner(home: dir).clean([], confirmed: [], freeBytes: 0)
        #expect(report.results.isEmpty)
        #expect(report.trashedBytes == 0)
    }

    // MARK: Databases

    /// An empty socket folder of its own, as the database services' whole environment.
    private static func noServers() throws -> (environment: [String: String], dir: URL) {
        let dir = try tempDir()
        return (["DUSTPAN_PG_SOCKET_DIRS": dir.path(percentEncoded: false)], dir)
    }

    private static let noPostgres = [URL(filePath: "/nonexistent/dustpan-no-postgres", directoryHint: .isDirectory)]

    @Test func socketDirectoriesComeFromTheEnvironmentOrTmp() {
        #expect(
            postgresSocketDirectories(environment: ["DUSTPAN_PG_SOCKET_DIRS": "/a/sockets:/b"]) == [
                URL(filePath: "/a/sockets", directoryHint: .isDirectory), URL(filePath: "/b", directoryHint: .isDirectory),
            ])
        // Only the value: no test looks into /tmp, where this Mac's own servers live.
        let tmp = [URL(filePath: "/tmp", directoryHint: .isDirectory)]
        #expect(postgresSocketDirectories(environment: [:]) == tmp)
        #expect(postgresSocketDirectories(environment: ["DUSTPAN_PG_SOCKET_DIRS": ""]) == tmp)
        #expect(LiveDatabaseScanner(environment: ["DUSTPAN_PG_SOCKET_DIRS": "/a"]).socketDirectories == [URL(filePath: "/a", directoryHint: .isDirectory)])
        let cleaner = LiveDatabaseCleaner(home: URL(filePath: "/Users/someone"), environment: ["DUSTPAN_PG_SOCKET_DIRS": "/b"])
        #expect(cleaner.socketDirectories == [URL(filePath: "/b", directoryHint: .isDirectory)])
        #expect(
            cleaner.dumpDirectory.path(percentEncoded: false)
                == "/Users/someone/Library/Caches/io.github.arshev.dustpan/dumps/")
    }

    @Test func databaseScannerWithoutPsqlReportsTheMissingTool() async throws {
        let (environment, sockets) = try Self.noServers()
        defer { try? FileManager.default.removeItem(at: sockets) }
        var scanner = LiveDatabaseScanner(environment: environment, tools: Self.noTools)
        scanner.postgresSearchDirectories = Self.noPostgres
        let report = await scanner.scan(roots: [URL(filePath: "/nonexistent")])
        #expect(report.missingTool == "psql")
        #expect(report.items.isEmpty && report.servers.isEmpty)
    }

    /// With the psql builds this Mac has (if any): the empty socket folder holds no server.
    @Test func databaseScannerFindsNoServerInAnEmptySocketFolder() async throws {
        let (environment, sockets) = try Self.noServers()
        let root = try Self.tempDir()
        defer {
            try? FileManager.default.removeItem(at: sockets)
            try? FileManager.default.removeItem(at: root)
        }
        let report = await LiveDatabaseScanner(environment: environment).scan(roots: [root])
        #expect(report.servers.isEmpty)
        #expect(report.items.isEmpty)
        #expect(report.missingTool == nil || report.missingTool == "psql")
    }

    @Test func databaseCleanerWithNothingChosenRemovesNothing() async throws {
        let (environment, sockets) = try Self.noServers()
        defer { try? FileManager.default.removeItem(at: sockets) }
        let report = await LiveDatabaseCleaner(home: sockets, environment: environment).clean([], roots: [sockets])
        #expect(report.results.isEmpty)
        #expect(report.dumpsTrashedBytes == 0 && report.freedBytes == 0)
    }

    @Test func databaseCleanerWithoutPsqlFailsEveryDatabase() async throws {
        let (environment, sockets) = try Self.noServers()
        defer { try? FileManager.default.removeItem(at: sockets) }
        var cleaner = LiveDatabaseCleaner(home: sockets, environment: environment, tools: Self.noTools)
        cleaner.postgresSearchDirectories = Self.noPostgres
        let items = [DatabaseFixture.orphan, DatabaseFixture.orphanDump]
        let report = await cleaner.clean(items, roots: [sockets])
        #expect(report.results == items.map { DatabaseCleanupResult(id: $0.id, name: $0.name, error: .psqlMissing) })
        #expect(report.freeBefore == report.freeAfter && report.dumpsTrashedBytes == 0)
    }

    /// A database on a server whose socket folder is empty: the fresh check cannot read it, so nothing is dumped or
    /// dropped, whatever this Mac has installed (no psql, no git, or a connection that finds no socket).
    @Test func databaseCleanerDropsNothingOnAServerThatIsNotThere() async throws {
        let (environment, sockets) = try Self.noServers()
        let root = try Self.tempDir()
        defer {
            try? FileManager.default.removeItem(at: sockets)
            try? FileManager.default.removeItem(at: root)
        }
        let absent = PostgresServer(socketDirectory: sockets, port: 5999)
        let items = [
            DatabaseFixture.database("shop_dev_ft404", oid: 16_401, size: 1_000, status: .orphan, on: absent),
            DatabaseFixture.database("shop_test_ft404", oid: 16_402, size: 1_000, status: .orphan, on: absent),
        ]
        let cleaner = LiveDatabaseCleaner(home: root, environment: environment)
        let report = await cleaner.clean(items, roots: [root])
        #expect(report.results.map(\.name) == items.map(\.name))
        for result in report.results {
            #expect(result.error != nil, "\(result.name) must not be dropped")
            #expect(result.outcome == nil, "\(result.name) must not be dumped")
        }
        #expect(!FileManager.default.fileExists(atPath: cleaner.dumpDirectory.path(percentEncoded: false)))
    }

    // MARK: Junk and Development

    /// An empty temp home and no tools on the search path: lsof, ps, git and xcrun never run, the real home is never
    /// read, and the in-use check fails closed.
    @Test func fileScannerOnAnEmptyHomeWithoutToolsFindsNothing() async throws {
        let home = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let report = await LiveFileScanner(home: home, tools: Self.noTools).scan(roots: [home])
        #expect(report.items.isEmpty)
        #expect(Set(report.missingTools) == ["lsof", "git", "xcrun"])
        #expect(report.docker == nil && !report.needsFullDiskAccess)
        #expect(LiveFileScanner().home == .homeDirectory)
        #expect(
            simulatorDevicesRoot(home: URL(filePath: "/Users/someone", directoryHint: .isDirectory))
                .path(percentEncoded: false) == "/Users/someone/Library/Developer/CoreSimulator/Devices/")
    }

    /// Without lsof and ps nothing can be proved free: the item is refused as in use and stays where it is. The
    /// Trash is never reached.
    @Test func fileCleanerWithoutTheInUseCheckRemovesNothing() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // The remover compares the item with its realpath (/var is /private/var).
        let real = try #require(realpath(dir.path(percentEncoded: false), nil))
        defer { free(real) }
        let canonical = String(cString: real)
        let path = canonical + "/stale-cache"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let item = FileItem(
            id: URL(filePath: path, directoryHint: .notDirectory), group: .appCaches, title: "stale-cache", size: 1,
            action: .trash, allowedRoot: URL(filePath: canonical, directoryHint: .isDirectory), preselected: true)
        let report = await LiveFileCleaner(home: dir, tools: Self.noTools).clean([item], alsoRemoved: [])
        #expect(report.results == [FileCleanupResult(id: item.id, title: item.title, error: .inUse)])
        #expect(report.trashedBytes == 0)
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test func fileCleanerWithNothingChosenRemovesNothing() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = await LiveFileCleaner(home: dir, tools: Self.noTools).clean([], alsoRemoved: [])
        #expect(report.results.isEmpty && report.trashedBytes == 0)
    }
}
