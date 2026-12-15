import Foundation
import Testing

@testable import DustpanCore

/// 2026-12-15 09:30:05 UTC: dump files of the tests are named `…-20261215-093005.dump`.
let fixedDumpDate = Date(timeIntervalSince1970: 1_797_327_005)

/// One database-removal test: its own synthetic id `t<8>`, a git fixture with a tree on `ft-111` and a database
/// `<id>_test_ft111` linked to it (so `<id>_test` is a known prefix and `<id>_test_ft999` reads as an orphan, ruling
/// R8), a `TestTrash` and a dump directory that does not exist yet. Reaches only the throwaway cluster.
struct DatabaseBench {
    let cluster = PostgresCluster.shared
    let id: String
    let fixture: GitFixture
    let trash: TestTrash
    let dumps: URL
    let server: PostgresServer
    let client: PostgresClient

    /// - Parameter trash: owned by the bench from here on: `cleanup()` (or a failing init) removes it.
    init(trash: TestTrash? = nil) async throws {
        id = "t" + syntheticID()
        dumps = FileManager.default.temporaryDirectory
            .appending(path: "dp-dumps-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "nested", directoryHint: .isDirectory)
        var fixture: GitFixture?
        var made: TestTrash? = trash
        do {
            fixture = try GitFixture()
            _ = try fixture!.addWorktree(branch: "ft-111")
            if made == nil { made = try TestTrash() }
            server = try await cluster.server()
            client = try await clusterClient()
            try await cluster.createDatabase(id + "_test_ft111")
        } catch {
            fixture?.cleanup()
            made?.cleanup()
            throw error
        }
        self.fixture = fixture!
        self.trash = made!
    }

    func cleanup() {
        fixture.cleanup()
        trash.cleanup()
        try? FileManager.default.removeItem(at: dumps.deletingLastPathComponent())
    }

    /// The live trees and branches of the fixture, read the way the app reads them.
    func inventory() async throws -> RepoInventoryResult {
        let result = await RepoInventoryReader(tools: ToolLocator(), runner: ProcessRunner())
            .read(roots: [fixture.root])
        try #require(result.isComplete)
        return result
    }

    /// The item the scan shows for `name` (exact bytes), classified with `inventory`.
    func scanItem(_ name: String, inventory: RepoInventoryResult) async throws -> DatabaseItem {
        let report = await DatabaseScanService(
            discovery: PostgresServerDiscovery(socketDirectories: [server.socketDirectory]),
            tools: PostgresTools(runner: ProcessRunner()), runner: ClusterOnlyRunner(), inventory: { inventory }
        ).scan()
        return try #require(report.items.first { Array($0.name.utf8) == Array(name.utf8) }, "\(name) not scanned")
    }

    /// The matcher the executor builds right before cleaning: fresh inventory, fresh names.
    func freshMatcher(_ inventory: RepoInventoryResult) async throws -> DatabaseNameMatcher {
        let names = try await client.databases(server).rows.map(\.name)
        return DatabaseNameMatcher(
            inventories: inventory.inventories, databaseNames: names, gaps: inventory.gaps)
    }

    /// A client that runs psql against the cluster and remembers every argument list.
    func recordingClient() async throws -> (PostgresClient, RecordingClusterRunner) {
        let runner = RecordingClusterRunner()
        return (try await clusterClient(runner: runner), runner)
    }

    func remover(
        client: PostgresClient? = nil, tools: PostgresTools = PostgresTools(runner: ProcessRunner()),
        dumper: PostgresDumper = PostgresDumper(runner: ClusterOnlyRunner()), trash: Trashing? = nil,
        freeSpace: @escaping @Sendable () -> Int64? = { Int64.max }
    ) -> DatabaseRemover {
        DatabaseRemover(
            client: client ?? self.client, tools: tools, dumper: dumper, trash: trash ?? self.trash,
            dumpDirectory: dumps, freeSpace: freeSpace, now: { fixedDumpDate })
    }

    /// Regular files in the dump directory.
    func dumpFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dumps.path(percentEncoded: false))) ?? []).sorted()
    }

    /// `pg_restore --list` of `file`: reads the file only, connects nowhere.
    func restoreList(_ file: URL) async throws -> String {
        let major = try await client.serverMajor(server)
        let pgRestore = try #require(
            await PostgresTools(runner: ProcessRunner()).all("pg_restore").filter { $0.major >= major }
                .min { $0.major < $1.major })
        let result = try await ProcessRunner().run(
            pgRestore.url, ["--list", file.path(percentEncoded: false)], cwd: nil,
            env: PostgresTestEnvironment.safeDefaults, unsetting: PostgresTestEnvironment.scrubbed())
        try #require(result.status == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        return result.stdoutString
    }
}

/// The failure `body` throws; nil when it succeeds.
func removalFailure(_ body: () async throws -> Void) async -> DatabaseFailure? {
    do {
        try await body()
        return nil
    } catch let error as DatabaseRemovalError {
        return error.failure
    } catch {
        return .failed("not a DatabaseRemovalError: \(error)")
    }
}

struct SyntheticTrashError: Error {}

/// `ClusterOnlyRunner` that remembers the arguments of every run.
final class RecordingClusterRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    var calls: [[String]] { lock.withLock { recorded } }
    /// A `DROP DATABASE` was sent.
    var dropped: Bool { calls.contains { $0.last?.hasPrefix("DROP DATABASE") == true } }

    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        lock.withLock { recorded.append(args) }
        return try await ClusterOnlyRunner().run(tool, args, cwd: cwd, env: env, unsetting: unsetting)
    }
}

/// Runs the real `pg_dump` (test cluster only), then `afterDump` with the dumped database's name.
final class AfterDumpRunner: CommandRunning, @unchecked Sendable {
    private let afterDump: @Sendable (String) async throws -> Process?
    private let lock = NSLock()
    private var held: [Process] = []

    init(_ afterDump: @escaping @Sendable (String) async throws -> Process?) { self.afterDump = afterDump }

    /// Opens a session on the database after the dump.
    static func holdingConnection() -> AfterDumpRunner {
        AfterDumpRunner { try await PostgresCluster.shared.holdConnection(to: $0) }
    }

    /// Drops the database and creates it again under the same name after the dump.
    static func recreating() -> AfterDumpRunner {
        AfterDumpRunner { name in
            try await PostgresCluster.shared.execute("DROP DATABASE " + PostgresClient.quoteIdentifier(name))
            try await PostgresCluster.shared.createDatabase(name)
            return nil
        }
    }

    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        let result = try await ClusterOnlyRunner().run(tool, args, cwd: cwd, env: env, unsetting: unsetting)
        let target = try #require(args.first { $0.hasPrefix("--dbname=") })
        let quoted = try #require(target.firstMatch(of: /dbname='((?:[^'\\]|\\.)*)'(?: requirepeer='[^']*')?$/)).1
        let name = String(quoted).replacing(/\\(.)/) { String($0.1) }
        if let process = try await afterDump(name) { lock.withLock { held.append(process) } }
        return result
    }

    /// Ends the sessions (`waitUntilExit` can hang on a cooperative thread, so it is not waited for).
    func release() {
        for process in lock.withLock({ held }) { process.terminate() }
    }
}

/// Moves the item like `TestTrash`, but does not say where it went.
struct SilentTrash: Trashing {
    let inner: TestTrash
    func trash(_ url: URL) throws -> URL? {
        _ = try inner.trash(url)
        return nil
    }
}
