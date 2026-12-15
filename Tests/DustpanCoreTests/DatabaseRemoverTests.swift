import Foundation
import Testing

@testable import DustpanCore

/// Answers each run with the next scripted result.
private final class ScriptedRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var results: [ProcessResult]
    private var recorded: [[String]] = []
    var calls: [[String]] { lock.withLock { recorded } }

    init(_ results: [ProcessResult]) { self.results = results }

    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        try lock.withLock {
            recorded.append(args)
            guard !results.isEmpty else { throw UnexpectedRun() }
            return results.removeFirst()
        }
    }

    struct UnexpectedRun: Error {}
}

/// Says every executable is `pg_dump` of `major`; runs nothing.
private struct VersionRunner: CommandRunning {
    let major: Int
    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        guard args == ["--version"] else { throw ScriptedRunner.UnexpectedRun() }
        return ProcessResult(status: 0, stdout: Data("pg_dump (PostgreSQL) \(major).1\n".utf8), stderr: Data())
    }
}

/// Plays a `pg_dump` that wrote part of the file and failed. Still refuses any server but the test cluster.
private struct FailingDumpRunner: CommandRunning {
    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        try requireTestCluster(args)
        let index = try #require(args.firstIndex(of: "-f"))
        try Data("PGDMP partial".utf8).write(to: URL(filePath: args[index + 1]))
        let stderr = """
            WARNING: password file "/dev/null" is not a plain file
            pg_dump: error: query failed: synthetic failure
            pg_dump: detail: query was: SELECT 1

            """
        return ProcessResult(status: 1, stdout: Data(), stderr: Data(stderr.utf8))
    }
}

/// Plays a `pg_dump` that succeeded: writes a few bytes to the `-f` file.
private struct WritingDumpRunner: CommandRunning {
    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        let index = try #require(args.firstIndex(of: "-f"))
        try Data("PGDMP synthetic".utf8).write(to: URL(filePath: args[index + 1]))
        return ProcessResult(status: 0, stdout: Data(), stderr: Data())
    }
}

private func hex(_ text: String) -> String {
    Data(text.utf8).map { String(format: "%02x", $0) }.joined()
}

private let fakeServer = PostgresServer(
    socketDirectory: URL(filePath: "/tmp/dp-sock-fake", directoryHint: .isDirectory), port: 5544)

private func fakeItem(_ name: String, oid: UInt32 = 16384, status: DatabaseLinkStatus = .orphan) -> DatabaseItem {
    let row = DatabaseRow(
        oid: oid, name: name, isTemplate: false, allowsConnections: true, size: 100, connections: 0, canDrop: true)
    return DatabaseItem(
        id: DatabaseItem.ID(server: fakeServer, oid: oid), name: name, serverMajor: 17, size: 100, row: row,
        status: status, verdict: evaluateDatabase(row, status: status))
}

/// These tests stop before any dump: a Trash call is a failure.
private struct NoTrash: Trashing {
    func trash(_ url: URL) throws -> URL? { throw ScriptedRunner.UnexpectedRun() }
}

private func scriptedRemover(_ runner: CommandRunning) throws -> DatabaseRemover {
    DatabaseRemover(
        client: PostgresClient(runner: runner, psql: URL(filePath: "/nonexistent/psql")),
        tools: PostgresTools(searchDirectories: [], runner: runner), dumper: PostgresDumper(runner: runner),
        trash: NoTrash(), dumpDirectory: URL(filePath: "/nonexistent/dumps"), freeSpace: { nil },
        now: { fixedDumpDate })
}

private let noOwners = DatabaseNameMatcher(inventories: [], databaseNames: [], gaps: InventoryGaps())

@Suite struct DatabaseRemoverUnitTests {
    @Test func dumpFileNameIsSafeAndStamped() {
        let at = fixedDumpDate
        #expect(DatabaseRemover.dumpFileName(for: "shop_dev_ft999", at: at) == "shop_dev_ft999-20261215-093005.dump")
        #expect(DatabaseRemover.dumpFileName(for: "a b/ё\"x;", at: at) == "a_b___x_-20261215-093005.dump")
        #expect(DatabaseRemover.dumpFileName(for: "-rf", at: at) == "db-rf-20261215-093005.dump")
        #expect(DatabaseRemover.dumpFileName(for: ".hidden", at: at) == "db.hidden-20261215-093005.dump")
        #expect(DatabaseRemover.dumpFileName(for: "", at: at) == "db-20261215-093005.dump")
        #expect(DatabaseRemover.dumpFileName(for: "../x", at: at) == "db.._x-20261215-093005.dump")
    }

    @Test func reservedDumpFileNeverOverwrites() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "dp-reserve-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = try DatabaseRemover.reserveFile(named: "a-1.dump", in: dir)
        try Data("kept".utf8).write(to: first)
        let second = try DatabaseRemover.reserveFile(named: "a-1.dump", in: dir)
        let third = try DatabaseRemover.reserveFile(named: "a-1.dump", in: dir)

        #expect(first.lastPathComponent == "a-1.dump")
        #expect(second.lastPathComponent == "a-1-2.dump")
        #expect(third.lastPathComponent == "a-1-3.dump")
        #expect(try String(contentsOf: first, encoding: .utf8) == "kept")
        let attributes = try FileManager.default.attributesOfItem(atPath: second.path(percentEncoded: false))
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    /// Ruling 7: shown owners bound the confirmation; a lost owner is fine; system and project bases never go.
    @Test func freshStatusAgainstShown() {
        let a = DatabaseOwner(repoName: "shop", branch: "ft-999", worktreePath: nil)
        let b = DatabaseOwner(repoName: "shop", branch: "fix/ft-999", worktreePath: nil)
        func check(_ now: DatabaseLinkStatus, shown: DatabaseLinkStatus) -> DatabaseFailure? {
            do {
                try DatabaseRemover.checkStatus(now, shown: shown)
                return nil
            } catch {
                return (error as? DatabaseRemovalError)?.failure ?? .failed("\(error)")
            }
        }
        #expect(check(.orphan, shown: .orphan) == nil)
        #expect(check(.unlinked, shown: .orphan) == nil)
        #expect(check(.orphan, shown: .linked([a, b])) == nil)
        #expect(check(.linked([a]), shown: .linked([a, b])) == nil)
        #expect(check(.linked([a]), shown: .linked([a])) == nil)
        #expect(check(.linked([a, b]), shown: .linked([a])) == .changedSinceConfirmation)
        #expect(check(.linked([a]), shown: .orphan) == .changedSinceConfirmation)
        #expect(check(.linked([a]), shown: .unlinked) == .changedSinceConfirmation)
        #expect(check(.projectBase, shown: .linked([a])) == .notAllowed)
        #expect(check(.system, shown: .orphan) == .notAllowed)
        #expect(check(.unlinked, shown: .projectBase) == .notAllowed)
        #expect(check(.orphan, shown: .system) == .notAllowed)
    }

    @Test func dropErrorsMapToFailures() {
        func sql(_ state: String) -> PostgresError { .sql(state: state, message: "synthetic \(state)") }
        #expect(DatabaseRemover.dropFailure(sql("55006")) == .inUse)
        // lock_timeout: another session holds a lock on the database, so it is in use.
        #expect(DatabaseRemover.dropFailure(sql("55P03")) == .inUse)
        #expect(DatabaseRemover.dropFailure(sql("3D000")) == .gone)
        #expect(DatabaseRemover.dropFailure(sql("42501")) == .noPermission)
        #expect(DatabaseRemover.dropFailure(PostgresError.needsPassword) == .needsPassword)
        #expect(DatabaseRemover.dropFailure(sql("XX000")) == .failed("synthetic XX000"))
        #expect(DatabaseRemover.dropFailure(PostgresError.connectionFailed("lost")) == .failed("lost"))
    }

    @Test func listFailuresStopBeforeAnything() async throws {
        let password = ScriptedRunner([
            ProcessResult(status: 2, stdout: Data(), stderr: Data("fe_sendauth: no password supplied\n".utf8))
        ])
        #expect(
            await removalFailure { _ = try await scriptedRemover(password).remove(fakeItem("a_test"), fresh: noOwners) }
                == .needsPassword)
        #expect(password.calls.count == 1)

        let garbage = ScriptedRunner([ProcessResult(status: 0, stdout: Data("nonsense\n".utf8), stderr: Data())])
        let failure = await removalFailure {
            _ = try await scriptedRemover(garbage).remove(fakeItem("a_test"), fresh: noOwners)
        }
        guard case .failed = failure else {
            Issue.record("failure \(String(describing: failure))")
            return
        }
        #expect(garbage.calls.count == 1)
    }

    /// Without the CONNECT privilege the size is unknown: the space for the dump cannot be checked, so nothing runs.
    @Test func unknownSizeRefusesTheDump() async throws {
        let runner = ScriptedRunner([
            ProcessResult(status: 0, stdout: Data("16384,\(hex("a_dev")),f,t,,0,t\n".utf8), stderr: Data())
        ])
        let remover = DatabaseRemover(
            client: PostgresClient(runner: runner, psql: URL(filePath: "/nonexistent/psql")),
            tools: PostgresTools(searchDirectories: [], runner: runner), dumper: PostgresDumper(runner: runner),
            trash: NoTrash(), dumpDirectory: URL(filePath: "/nonexistent/dumps"), freeSpace: { Int64.max },
            now: { fixedDumpDate })
        #expect(await removalFailure { _ = try await remover.remove(fakeItem("a_dev"), fresh: noOwners) } == .sizeUnknown)
        #expect(runner.calls.count == 1)
    }

    /// The row is found by its exact bytes: `é` precomposed and decomposed are equal as Swift strings.
    @Test func rowIsMatchedByBytesNotByCanonicalEquivalence() async throws {
        let shown = "a_test_caf\u{E9}"
        let other = "a_test_cafe\u{301}"
        #expect(shown == other)
        let runner = ScriptedRunner([
            ProcessResult(status: 0, stdout: Data("16384,\(hex(other)),f,t,100,0,t\n".utf8), stderr: Data())
        ])
        #expect(
            await removalFailure { _ = try await scriptedRemover(runner).remove(fakeItem(shown), fresh: noOwners) }
                == .gone)
        #expect(runner.calls.count == 1)
    }

    /// The `DROP` itself fails after the dump went to the Trash: the error carries the dump.
    @Test func dropFailureAfterDumpCarriesTheDump() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "dp-dropfail-\(UUID().uuidString)", directoryHint: .isDirectory)
        let bin = dir.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let trash = try TestTrash()
        defer {
            try? FileManager.default.removeItem(at: dir)
            trash.cleanup()
        }
        let fake = bin.appending(path: "pg_dump", directoryHint: .notDirectory)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: fake)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: fake.path(percentEncoded: false))
        let row = ProcessResult(status: 0, stdout: Data("16384,\(hex("a_dev")),f,t,100,0,t\n".utf8), stderr: Data())
        let client = ScriptedRunner([
            row, row,
            ProcessResult(
                status: 1, stdout: Data(),
                stderr: Data("ERROR:  55006: database \"a_dev\" is being accessed by other users\n".utf8)),
        ])
        let remover = DatabaseRemover(
            client: PostgresClient(runner: client, psql: URL(filePath: "/nonexistent/psql")),
            tools: PostgresTools(searchDirectories: [bin], runner: VersionRunner(major: 17)),
            dumper: PostgresDumper(runner: WritingDumpRunner()), trash: trash,
            dumpDirectory: dir.appending(path: "dumps", directoryHint: .isDirectory), freeSpace: { Int64.max },
            now: { fixedDumpDate })

        do {
            _ = try await remover.remove(fakeItem("a_dev"), fresh: noOwners)
            Issue.record("no error")
        } catch let error as DatabaseRemovalError {
            #expect(error.failure == .inUse)
            #expect(error.dumped?.wasDumped == true && error.dumped?.dumpTrashedTo != nil)
        }
        #expect(client.calls.count == 3)
        #expect(client.calls.last?.last == "DROP DATABASE \"a_dev\"")
    }

    @Test func lostPrivilegeIsRefused() async throws {
        let runner = ScriptedRunner([
            ProcessResult(status: 0, stdout: Data("16384,\(hex("a_test")),f,t,100,0,f\n".utf8), stderr: Data())
        ])
        #expect(
            await removalFailure { _ = try await scriptedRemover(runner).remove(fakeItem("a_test"), fresh: noOwners) }
                == .noPermission)
        #expect(runner.calls.count == 1)
    }
}

@Suite(.enabled(if: PostgresCluster.binariesAvailable || PostgresCluster.required))
struct DatabaseRemoverTests {
    let cluster = PostgresCluster.shared

    @Test func dropsOrphanTestDatabaseWithoutDump() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_test_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        try #require(item.status == .orphan)

        let outcome = try await bench.remover().remove(item, fresh: try await bench.freshMatcher(inventory))

        #expect(outcome == DatabaseRemovalOutcome(dumpTrashedTo: nil, dumpBytes: 0))
        #expect(try await !cluster.exists(name))
        #expect(bench.trash.trashedOriginals.isEmpty)
        #expect(bench.dumpFiles().isEmpty)
        #expect(try await cluster.exists(bench.id + "_test_ft111"))
    }

    @Test func dumpsNonTestDatabaseToTrashFirst() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_dev_ft999"
        let table = "synthetic_rows_\(bench.id)"
        try await cluster.createDatabase(name)
        try await cluster.execute("CREATE TABLE \(table) (id int); INSERT INTO \(table) VALUES (1)", database: name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        try #require(item.verdict.badges.contains(.dumpFirst))

        let outcome = try await bench.remover().remove(item, fresh: try await bench.freshMatcher(inventory))

        #expect(try await !cluster.exists(name))
        let expected = bench.dumps.appending(path: name + "-20261215-093005.dump", directoryHint: .notDirectory)
        #expect(bench.trash.trashedOriginals == [expected])
        let trashed = try #require(outcome.dumpTrashedTo)
        #expect(trashed.path(percentEncoded: false).hasPrefix(bench.trash.folder.path(percentEncoded: false)))
        let size = try #require(
            try FileManager.default.attributesOfItem(atPath: trashed.path(percentEncoded: false))[.size] as? Int64)
        #expect(size > 0 && outcome.dumpBytes == size)
        #expect(try await bench.restoreList(trashed).contains("TABLE public \(table)"))
        #expect(bench.dumpFiles().isEmpty)
    }

    @Test func recreatedDatabaseIsRefused() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_test_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        try await cluster.execute("DROP DATABASE " + PostgresClient.quoteIdentifier(name))
        try await cluster.createDatabase(name)

        let failure = await removalFailure {
            _ = try await bench.remover().remove(item, fresh: try await bench.freshMatcher(inventory))
        }

        #expect(failure == .changedSinceConfirmation)
        #expect(try await cluster.exists(name))
    }

    @Test func droppedByHandIsGone() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_test_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        try await cluster.execute("DROP DATABASE " + PostgresClient.quoteIdentifier(name))

        let failure = await removalFailure {
            _ = try await bench.remover().remove(item, fresh: try await bench.freshMatcher(inventory))
        }

        #expect(failure == .gone)
    }

    @Test func connectionAfterScanIsRefused() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_test_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        let held = try await cluster.holdConnection(to: name)
        defer { held.terminate() }

        let failure = await removalFailure {
            _ = try await bench.remover().remove(item, fresh: try await bench.freshMatcher(inventory))
        }

        #expect(failure == .inUse)
        #expect(try await cluster.exists(name))
    }

    @Test func newOwnerAfterScanIsRefused() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_test_ft999"
        try await cluster.createDatabase(name)
        let item = try await bench.scanItem(name, inventory: try await bench.inventory())
        try #require(item.status == .orphan)
        try bench.fixture.git(["branch", "ft-999"], in: bench.fixture.repo)

        let fresh = try await bench.freshMatcher(try await bench.inventory())
        let failure = await removalFailure { _ = try await bench.remover().remove(item, fresh: fresh) }

        #expect(failure == .changedSinceConfirmation)
        #expect(try await cluster.exists(name))
    }

    @Test func secondOwnerAfterScanIsRefused() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_test_ft999"
        try await cluster.createDatabase(name)
        try bench.fixture.git(["branch", "ft-999"], in: bench.fixture.repo)
        let item = try await bench.scanItem(name, inventory: try await bench.inventory())
        guard case .linked(let shown) = item.status, shown.count == 1 else {
            Issue.record("status \(item.status)")
            return
        }
        try bench.fixture.git(["branch", "fix/ft-999"], in: bench.fixture.repo)

        let fresh = try await bench.freshMatcher(try await bench.inventory())
        let failure = await removalFailure { _ = try await bench.remover().remove(item, fresh: fresh) }

        #expect(failure == .changedSinceConfirmation)
        #expect(try await cluster.exists(name))
    }

    @Test func lostOwnerDoesNotBlock() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_test_ft999"
        try await cluster.createDatabase(name)
        try bench.fixture.git(["branch", "ft-999"], in: bench.fixture.repo)
        let item = try await bench.scanItem(name, inventory: try await bench.inventory())
        guard case .linked = item.status else {
            Issue.record("status \(item.status)")
            return
        }
        try bench.fixture.git(["branch", "-D", "ft-999"], in: bench.fixture.repo)

        let fresh = try await bench.freshMatcher(try await bench.inventory())
        _ = try await bench.remover().remove(item, fresh: fresh)

        #expect(try await !cluster.exists(name))
    }

    @Test func becameProjectBaseIsRefused() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_test"
        try await cluster.createDatabase(name)
        // Shown before the tree was known: no naming convention, selectable.
        let item = try await bench.scanItem(name, inventory: RepoInventoryResult())
        try #require(item.status == .unlinked)

        let fresh = try await bench.freshMatcher(try await bench.inventory())
        let failure = await removalFailure { _ = try await bench.remover().remove(item, fresh: fresh) }

        #expect(failure == .notAllowed)
        #expect(try await cluster.exists(name))
    }

    @Test func becameTemplateIsRefused() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_tpl_test"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        try await cluster.execute("ALTER DATABASE \(PostgresClient.quoteIdentifier(name)) WITH IS_TEMPLATE true")

        let failure = await removalFailure {
            _ = try await bench.remover().remove(item, fresh: try await bench.freshMatcher(inventory))
        }

        #expect(failure == .notAllowed)
        #expect(try await cluster.exists(name))
    }

    @Test func lostPermissionOnTheServerIsRefused() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let q = PostgresClient.quoteIdentifier
        let (owner, member) = ("o_\(bench.id)", "r_\(bench.id)")
        let name = bench.id + "_test_ft999"
        try await cluster.execute("CREATE ROLE \(q(owner)) NOLOGIN")
        try await cluster.execute("CREATE ROLE \(q(member)) LOGIN NOINHERIT")
        try await cluster.execute("GRANT \(q(owner)) TO \(q(member))")
        try await cluster.execute("CREATE DATABASE \(q(name)) OWNER \(q(owner))")
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        try #require(item.row.canDrop)  // the scan ran as the cluster's superuser

        let asMember = try await clusterClient(runner: RoleRunner(role: member))
        let failure = await removalFailure {
            _ = try await bench.remover(client: asMember).remove(item, fresh: try await bench.freshMatcher(inventory))
        }

        #expect(failure == .noPermission)
        #expect(try await cluster.exists(name))
    }

    @Test func noSuitableDumpTool() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_dev_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        let bin = bench.fixture.root.appending(path: "old-bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appending(path: "pg_dump", directoryHint: .notDirectory)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: fake)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: fake.path(percentEncoded: false))
        let tools = PostgresTools(searchDirectories: [bin], runner: VersionRunner(major: item.serverMajor - 1))

        let failure = await removalFailure {
            _ = try await bench.remover(tools: tools).remove(item, fresh: try await bench.freshMatcher(inventory))
        }

        #expect(failure == .dumpToolMissing(serverMajor: item.serverMajor))
        #expect(try await cluster.exists(name))
        #expect(bench.dumpFiles().isEmpty)
    }

    @Test func notEnoughSpace() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_dev_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        let fresh = try await bench.freshMatcher(inventory)

        for free: Int64? in [1, nil] {
            let failure = await removalFailure {
                _ = try await bench.remover(freeSpace: { free }).remove(item, fresh: fresh)
            }
            #expect(failure == .notEnoughSpaceForDump, "free \(String(describing: free))")
        }

        #expect(try await cluster.exists(name))
        #expect(bench.dumpFiles().isEmpty)
        #expect(bench.trash.trashedOriginals.isEmpty)
    }

    @Test func dumpFailureKeepsDatabase() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_dev_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)

        let failure = await removalFailure {
            _ = try await bench.remover(dumper: PostgresDumper(runner: FailingDumpRunner()))
                .remove(item, fresh: try await bench.freshMatcher(inventory))
        }

        #expect(failure == .dumpFailed("pg_dump: error: query failed: synthetic failure"))
        #expect(try await cluster.exists(name))
        #expect(bench.dumpFiles().isEmpty)
        #expect(bench.trash.trashedOriginals.isEmpty)
    }

    @Test func trashFailureKeepsDatabase() async throws {
        let bench = try await DatabaseBench(trash: try TestTrash(failure: SyntheticTrashError()))
        defer { bench.cleanup() }
        let name = bench.id + "_dev_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)

        let failure = await removalFailure {
            _ = try await bench.remover().remove(item, fresh: try await bench.freshMatcher(inventory))
        }

        let path = bench.dumps.appending(path: name + "-20261215-093005.dump").path(percentEncoded: false)
        #expect(failure == .dumpNotTrashed(path: path))
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(try await cluster.exists(name))
    }

    /// The dump took time: the database is read once more before the `DROP`. A session that appeared during the
    /// dump stops it there, and the error still says where the dump is.
    @Test func connectionAfterDumpIsRefusedBeforeDrop() async throws {
        try await refusedAfterDump(AfterDumpRunner.holdingConnection(), expect: .inUse)
    }

    /// A database dropped and created again during the dump is another database: refused, the new one stays.
    @Test func recreatedDuringDumpIsRefusedBeforeDrop() async throws {
        try await refusedAfterDump(AfterDumpRunner.recreating(), expect: .changedSinceConfirmation)
    }

    private func refusedAfterDump(_ runner: AfterDumpRunner, expect expected: DatabaseFailure) async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_dev_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        defer { runner.release() }
        let (client, recorder) = try await bench.recordingClient()

        do {
            _ = try await bench.remover(client: client, dumper: PostgresDumper(runner: runner))
                .remove(item, fresh: try await bench.freshMatcher(inventory))
            Issue.record("dropped a database that changed during the dump")
        } catch let error as DatabaseRemovalError {
            #expect(error.failure == expected)
            let dumped = try #require(error.dumped)
            #expect(dumped.wasDumped && dumped.dumpTrashedTo != nil)
            #expect(bench.trash.trashedOriginals.count == 1)
        }
        #expect(!recorder.dropped)
        #expect(try await cluster.exists(name))
    }

    /// Ruling R12: a fresh inventory that could not be read whole refuses the drop, before any dump.
    @Test func incompleteFreshInventoryRefuses() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_dev_ft999"
        try await cluster.createDatabase(name)
        let item = try await bench.scanItem(name, inventory: try await bench.inventory())
        let (client, recorder) = try await bench.recordingClient()

        let fresh = try await bench.freshMatcher(RepoInventoryResult(gitMissing: true))
        let failure = await removalFailure { _ = try await bench.remover(client: client).remove(item, fresh: fresh) }

        #expect(failure == .ownersNotVerified(InventoryGaps(gitMissing: true)))
        #expect(recorder.calls.isEmpty)
        #expect(bench.dumpFiles().isEmpty && bench.trash.trashedOriginals.isEmpty)
        #expect(try await cluster.exists(name))
    }

    /// The Trash took the dump without saying where: no made-up path, the bytes still count.
    @Test func trashThatDoesNotSayWhereStillCounts() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_dev_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)

        let outcome = try await bench.remover(trash: SilentTrash(inner: bench.trash))
            .remove(item, fresh: try await bench.freshMatcher(inventory))

        #expect(outcome.dumpTrashedTo == nil)
        #expect(outcome.wasDumped && outcome.dumpBytes > 0)
        #expect(bench.trash.trashedOriginals.count == 1)
        #expect(bench.dumpFiles().isEmpty)
        #expect(try await !cluster.exists(name))
    }

    /// A name that needs quoting in the conninfo: `pg_dump` dumps exactly that database, the `DROP` drops only it.
    @Test func strangeNonTestNameDumpsExactlyThat() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let plain = bench.id + "_dev_ft999"
        let strange = bench.id + "_dev_ft999 'a=b\\"
        for (name, table) in [(plain, "plain_rows"), (strange, "strange_rows")] {
            try await cluster.createDatabase(name)
            try await cluster.execute("CREATE TABLE \(table) (id int); INSERT INTO \(table) VALUES (1)", database: name)
        }
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(strange, inventory: inventory)

        let outcome = try await bench.remover().remove(item, fresh: try await bench.freshMatcher(inventory))

        let list = try await bench.restoreList(try #require(outcome.dumpTrashedTo))
        #expect(list.contains("TABLE public strange_rows"))
        #expect(!list.contains("plain_rows"))
        #expect(try await !cluster.exists(strange))
        #expect(try await cluster.exists(plain))
    }

    @Test func strangeNameDropsExactlyThat() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let plain = bench.id + "_test_ft999"
        let strange = bench.id + "_test_ft999\"; DROP DATABASE x; --"
        try await cluster.createDatabase(plain)
        try await cluster.createDatabase(strange)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(strange, inventory: inventory)

        _ = try await bench.remover().remove(item, fresh: try await bench.freshMatcher(inventory))

        #expect(try await !cluster.exists(strange))
        #expect(try await cluster.exists(plain))
    }
}
