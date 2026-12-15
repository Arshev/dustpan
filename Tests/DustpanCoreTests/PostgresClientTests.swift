import Foundation
import Testing

@testable import DustpanCore

/// Answers each run with the next scripted result and remembers the arguments.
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

private func result(_ status: Int32, out: String = "", err: String = "") -> ProcessResult {
    ProcessResult(status: status, stdout: Data(out.utf8), stderr: Data(err.utf8))
}

private let fakeServer = PostgresServer(
    socketDirectory: URL(filePath: "/tmp/dp-sock-fake", directoryHint: .isDirectory), port: 5544)
private let fakePsql = URL(filePath: "/nonexistent/psql")
/// libpq prints this on every connection, because `PGPASSFILE=/dev/null` is not a plain file.
private let passfileWarning = "WARNING: password file \"/dev/null\" is not a plain file\n"

/// How psql reports a connection it could not make.
private func connectFailed(_ reason: String) -> String {
    "psql: error: connection to server on socket \"/tmp/dp-sock-fake/.s.PGSQL.5544\" failed: \(reason)\n"
}

private func hex(_ text: String) -> String {
    Data(text.utf8).map { String(format: "%02x", $0) }.joined()
}

@Suite struct PostgresClientTests {
    @Test func conninfoEscapes() {
        let server = PostgresServer(
            socketDirectory: URL(filePath: "/tmp/dp-sock-a b'c", directoryHint: .isDirectory), port: 5544)
        let user = NSUserName()
        #expect(
            conninfo(server, database: #"a'b\c"#)
                == #"host='/tmp/dp-sock-a b\'c' port='5544' dbname='a\'b\\c' requirepeer='"# + user + "'")
    }

    /// libpq checks that the process behind the socket runs as this user (`getpeereid`): a socket put in place by
    /// someone else between the discovery's `lstat` and the connection is refused.
    @Test func conninfoRequiresThePeerToBeThisUser() {
        #expect(conninfo(fakeServer, database: "x").hasSuffix(" requirepeer='\(NSUserName())'"))
    }

    @Test func quoteIdentifierDoublesQuotes() {
        #expect(PostgresClient.quoteIdentifier(#"a"b"#) == #""a""b""#)
        #expect(PostgresClient.quoteIdentifier(#""""#) == #""""""""#)
    }

    @Test func parsesRowsWithHexNamesAndSkipsNonUTF8() throws {
        let output = [
            "16384,\(hex("a,b\nc")),f,t,7952063,2,t",
            "1,\(hex("template1")),t,t,7791119,0,f",
            "16390,ff00,f,t,10,0,t",  // not UTF-8
            "16391,\(hex("locked")),f,f,,0,t",  // no CONNECT: no size
            "",
        ].joined(separator: "\n")

        let parsed = try PostgresClient.parseDatabases(output)

        #expect(parsed.skippedNonUTF8 == 1)
        #expect(
            parsed.rows == [
                DatabaseRow(
                    oid: 16384, name: "a,b\nc", isTemplate: false, allowsConnections: true, size: 7_952_063,
                    connections: 2, canDrop: true),
                DatabaseRow(
                    oid: 1, name: "template1", isTemplate: true, allowsConnections: true, size: 7_791_119,
                    connections: 0, canDrop: false),
                DatabaseRow(
                    oid: 16391, name: "locked", isTemplate: false, allowsConnections: false, size: nil,
                    connections: 0, canDrop: true),
            ])
    }

    @Test(arguments: [
        "16384,61,f,t,1,0",  // six fields
        "16384,61,f,t,1,0,t,x",  // eight
        "x,61,f,t,1,0,t",  // oid
        "16384,6,f,t,1,0,t",  // odd hex
        "16384,zz,f,t,1,0,t",  // not hex
        "16384,61,yes,t,1,0,t",  // not a psql boolean
        "16384,61,f,t,big,0,t",  // size
        "16384,61,f,t,1,,t",  // connections
        "16384,61,f,t,1,0,",  // canDrop NULL
    ])
    func malformedRowsAreUnparsable(row: String) {
        #expect(throws: PostgresError.unparsable) { try PostgresClient.parseDatabases(row + "\n") }
    }

    @Test func classifiesFailures() {
        func error(_ status: Int32, _ stderr: String) -> PostgresError {
            PostgresClient.failure(result(status, err: stderr))
        }
        #expect(
            error(2, passfileWarning + "psql: error: connection to server on socket \"/x/.s.PGSQL.1\" failed: "
                + "fe_sendauth: no password supplied\n") == .needsPassword)
        #expect(
            error(2, "psql: error: ... FATAL:  password authentication failed for user \"u\"\n") == .needsPassword)
        #expect(
            error(2, passfileWarning + "psql: error: connection failed: No such file\n\tIs the server running?\n")
                == .connectionFailed("psql: error: connection failed: No such file"))
        let inUse = [
            "NOTICE:  00000: something", "ERROR:  55006: database \"x\" is being accessed by other users",
            "DETAIL:  There is 1 other session using the database.", "LOCATION:  dropdb, dbcommands.c:1",
        ]
        #expect(
            error(1, passfileWarning + inUse.joined(separator: "\n") + "\n")
                == .sql(state: "55006", message: "database \"x\" is being accessed by other users"))
        // The server's own language may not be English: the severity word is not relied on.
        #expect(
            error(1, "ОШИБКА:  3D000: база данных \"x\" не существует\n")
                == .sql(state: "3D000", message: "база данных \"x\" не существует"))
        #expect(error(1, passfileWarning + "something else\n") == .unparsable)
        // A message may quote any text: only a connection failure can be a password request.
        #expect(
            error(1, "ERROR:  3D000: database \"password authentication failed\" does not exist\n")
                == .sql(state: "3D000", message: "database \"password authentication failed\" does not exist"))
        #expect(error(2, passfileWarning) == .connectionFailed(""))
    }

    @Test func retriesOnTemplate1WhenPostgresIsMissing() async throws {
        let runner = ScriptedRunner([
            result(2, err: passfileWarning + connectFailed("FATAL:  database \"postgres\" does not exist")),
            result(0, out: "170002\n"),
        ])
        let client = PostgresClient(runner: runner, psql: fakePsql)

        #expect(try await client.serverMajor(fakeServer) == 17)

        let databases = runner.calls.map { $0.first { $0.hasPrefix("--dbname=") } }
        #expect(
            databases == [
                "--dbname=" + conninfo(fakeServer, database: "postgres"),
                "--dbname=" + conninfo(fakeServer, database: "template1"),
            ])
    }

    @Test func failedRetryReportsTheFirstFailure() async {
        let first = connectFailed("FATAL:  база данных \"postgres\" не существует")
        let runner = ScriptedRunner([
            result(2, err: first), result(2, err: connectFailed("No such file or directory")),
        ])
        let client = PostgresClient(runner: runner, psql: fakePsql)
        await #expect(throws: PostgresError.connectionFailed(first.trimmingCharacters(in: .newlines))) {
            try await client.serverMajor(fakeServer)
        }
        #expect(runner.calls.count == 2)
    }

    @Test func errorOfTheRetryIsReported() async {
        let runner = ScriptedRunner([
            result(2, err: connectFailed("FATAL:  database \"postgres\" does not exist")),
            result(1, err: "ERROR:  3D000: database \"x\" does not exist\n"),
        ])
        let client = PostgresClient(runner: runner, psql: fakePsql)
        await #expect(throws: PostgresError.sql(state: "3D000", message: "database \"x\" does not exist")) {
            try await client.drop("x", on: fakeServer)
        }
    }

    /// The statement may have run: a DROP is never sent a second time.
    @Test func lostConnectionIsNotRetried() async {
        let lost = "FATAL:  57P01: terminating connection due to administrator command"
        let runner = ScriptedRunner([result(2, err: lost + "\nserver closed the connection unexpectedly\n")])
        let client = PostgresClient(runner: runner, psql: fakePsql)
        await #expect(throws: PostgresError.connectionFailed(lost)) { try await client.drop("x", on: fakeServer) }
        #expect(runner.calls.count == 1)
    }

    @Test func passwordIsNotRetried() async {
        let runner = ScriptedRunner([result(2, err: connectFailed("fe_sendauth: no password supplied"))])
        let client = PostgresClient(runner: runner, psql: fakePsql)
        await #expect(throws: PostgresError.needsPassword) { try await client.databases(fakeServer) }
        #expect(runner.calls.count == 1)
    }

    @Test func sqlErrorIsNotRetried() async {
        let runner = ScriptedRunner([result(1, err: "ERROR:  3D000: database \"x\" does not exist\n")])
        let client = PostgresClient(runner: runner, psql: fakePsql)
        await #expect(throws: PostgresError.sql(state: "3D000", message: "database \"x\" does not exist")) {
            try await client.drop("x", on: fakeServer)
        }
        #expect(runner.calls.count == 1)
    }

    /// The server cuts an identifier to 63 bytes without a word: a longer name would drop another database.
    @Test func dropRefusesNamesTheServerWouldTruncate() async throws {
        let runner = ScriptedRunner([result(0)])
        let client = PostgresClient(runner: runner, psql: fakePsql)
        for name in [String(repeating: "a", count: 64), String(repeating: "я", count: 32)] {
            await #expect(throws: PostgresError.nameTooLong) { try await client.drop(name, on: fakeServer) }
        }
        #expect(runner.calls.isEmpty)

        try await client.drop(String(repeating: "a", count: 63), on: fakeServer)
        #expect(runner.calls.count == 1)
    }

    @Test func unreadableVersionIsUnparsable() async {
        let runner = ScriptedRunner([result(0, out: "seventeen\n")])
        let client = PostgresClient(runner: runner, psql: fakePsql)
        await #expect(throws: PostgresError.unparsable) { try await client.serverMajor(fakeServer) }
    }
}

/// A fresh name per test: the cluster is shared by tests running in parallel.
func syntheticID() -> String { String(UUID().uuidString.prefix(8)).lowercased() }

/// The SQLSTATE `body` fails with; nil when it succeeds.
func sqlState(_ body: () async throws -> Void) async -> String? {
    do {
        try await body()
        return nil
    } catch PostgresError.sql(let state, _) {
        return state
    } catch {
        return "not an SQL error: \(error)"
    }
}

struct NotATestClusterError: Error {
    let args: [String]
}

/// Throws unless `args` connect to a test cluster's socket (`/private/tmp/dp-pg-…`) through exactly one `--dbname`.
/// A broken conninfo would otherwise fall back to the default socket in `/tmp`, where the user's own servers listen.
func requireTestCluster(_ args: [String]) throws {
    let targets = args.filter { $0.hasPrefix("--dbname=") }
    guard targets.count == 1, targets[0].hasPrefix("--dbname=host='/private/tmp/dp-pg-") else {
        throw NotATestClusterError(args: args)
    }
}

/// Runs everything for real, but only against a test cluster, and never with the user's password or service files.
struct ClusterOnlyRunner: CommandRunning {
    private let inner = ProcessRunner()
    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        try requireTestCluster(args)
        return try await inner.run(
            tool, args, cwd: cwd, env: PostgresTestEnvironment.safeDefaults.merging(env) { _, new in new },
            unsetting: unsetting.union(PostgresTestEnvironment.scrubbed()))
    }
}

/// Connects as `role` instead of the user (the cluster trusts every role on its socket).
struct RoleRunner: CommandRunning {
    let role: String
    private let inner = ClusterOnlyRunner()
    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        try await inner.run(
            tool, args, cwd: cwd, env: env.merging(["PGUSER": role]) { _, new in new }, unsetting: unsetting)
    }
}

func clusterClient(runner: CommandRunning = ClusterOnlyRunner()) async throws -> PostgresClient {
    let psql = try #require(await PostgresTools(runner: ProcessRunner()).psql())
    return PostgresClient(runner: runner, psql: psql.url)
}

@Suite(.enabled(if: PostgresCluster.binariesAvailable || PostgresCluster.required))
struct PostgresClientClusterTests {
    let cluster = PostgresCluster.shared

    @Test func listsDatabasesWithSizeAndConnections() async throws {
        let client = try await clusterClient()
        let server = try await cluster.server()
        let name = "t_\(syntheticID())_list"
        try await cluster.createDatabase(name)

        let row = try #require(try await client.databases(server).rows.first { $0.name == name })
        #expect((row.size ?? 0) > 0)
        #expect(row.connections == 0)
        #expect(row.canDrop && !row.isTemplate && row.allowsConnections)

        let held = try await cluster.holdConnection(to: name)
        defer { held.terminate() }
        let busy = try #require(try await client.databases(server).rows.first { $0.name == name })
        #expect(busy.connections == 1)
        #expect(busy.oid == row.oid)
    }

    @Test func strangeNamesRoundTrip() async throws {
        let client = try await clusterClient()
        let server = try await cluster.server()
        let id = syntheticID()
        let names = [
            "t_\(id) 'q\"", "t_\(id)\\x", "-t_\(id)", "t_\(id)=host", "т_\(id)_База", "T_\(id)_UP",
        ]
        for name in names { try await cluster.createDatabase(name) }

        let listed = Set(try await client.databases(server).rows.map(\.name))
        #expect(listed.isSuperset(of: names))

        for (index, name) in names.enumerated() {
            try await client.drop(name, on: server)
            let now = Set(try await client.databases(server).rows.map(\.name))
            #expect(!now.contains(name))
            #expect(now.isSuperset(of: names[(index + 1)...]), "dropping \(name) took another one")
            #expect(try await !cluster.exists(name))
        }
    }

    @Test func dropInUseFails() async throws {
        let client = try await clusterClient()
        let server = try await cluster.server()
        let name = "t_\(syntheticID())_busy"
        try await cluster.createDatabase(name)
        let held = try await cluster.holdConnection(to: name)
        defer { held.terminate() }

        #expect(await sqlState { try await client.drop(name, on: server) } == "55006")
        #expect(try await cluster.exists(name))
    }

    /// A `DROP` that waits for a lock gives up after `lock_timeout` (10 s) with `55P03` instead of hanging the
    /// cleanup. The lock: another session's open transaction that commented on the database.
    @Test func dropWaitingForALockTimesOut() async throws {
        let client = try await clusterClient()
        let server = try await cluster.server()
        let name = "t_\(syntheticID())_lock"
        try await cluster.createDatabase(name)
        let held = try await cluster.holdDatabaseLock(name)
        defer { held.terminate() }

        let started = ContinuousClock.now
        #expect(await sqlState { try await client.drop(name, on: server) } == "55P03")
        #expect(ContinuousClock.now - started < .seconds(30))
        #expect(try await cluster.exists(name))
    }

    /// A server that does not run as the user named in `requirepeer` is refused before anything is sent.
    @Test func requirepeerRefusesAnotherServerUser() async throws {
        let server = try await cluster.server()
        let psql = try #require(await PostgresTools(runner: ProcessRunner()).psql()).url
        func run(_ peer: String?) async throws -> ProcessResult {
            try await ClusterOnlyRunner().run(
                psql,
                ["-X", "-w", "-At", "--dbname=" + conninfo(server, database: "postgres", requirePeer: peer),
                 "-c", "SELECT 1"],
                cwd: nil, env: PostgresClient.hardeningEnv)
        }
        let mine = try await run(effectiveUserName())
        #expect(mine.status == 0 && mine.stdoutString == "1\n")
        let other = try await run("dp_synthetic_nobody")
        #expect(other.status == 2)
        #expect(String(decoding: other.stderr, as: UTF8.self).contains("requirepeer"))
    }

    @Test func dropMissingFails() async throws {
        let client = try await clusterClient()
        let server = try await cluster.server()
        #expect(await sqlState { try await client.drop("t_\(syntheticID())_never", on: server) } == "3D000")
    }

    @Test func serverMajorMatchesInitdb() async throws {
        let client = try await clusterClient()
        let server = try await cluster.server()
        let initdb = try #require(
            await PostgresTools(runner: ProcessRunner()).all("initdb").max { $0.major < $1.major })
        #expect(try await client.serverMajor(server) == initdb.major)
    }

    /// Postgres checks ownership with the owner's privileges, not mere membership: a NOINHERIT member of the owning
    /// role cannot drop the database, and the list must say so.
    @Test func canDropFollowsPrivilegesNotMembership() async throws {
        let server = try await cluster.server()
        let id = syntheticID()
        let (owner, member, heir) = ("o_\(id)", "r_\(id)", "i_\(id)")
        let name = "t_\(id)_owned"
        let q = PostgresClient.quoteIdentifier
        try await cluster.execute("CREATE ROLE \(q(owner)) NOLOGIN")
        try await cluster.execute("CREATE ROLE \(q(member)) LOGIN NOINHERIT")
        try await cluster.execute("CREATE ROLE \(q(heir)) LOGIN INHERIT")
        try await cluster.execute("GRANT \(q(owner)) TO \(q(member)), \(q(heir))")
        try await cluster.execute("CREATE DATABASE \(q(name)) OWNER \(q(owner))")
        let asMember = try await clusterClient(runner: RoleRunner(role: member))
        let asHeir = try await clusterClient(runner: RoleRunner(role: heir))

        let memberRow = try #require(try await asMember.databases(server).rows.first { $0.name == name })
        #expect(!memberRow.canDrop)
        // The server agrees: "must be owner of database".
        #expect(await sqlState { try await asMember.drop(name, on: server) } == "42501")
        #expect(try await cluster.exists(name))

        let heirRow = try #require(try await asHeir.databases(server).rows.first { $0.name == name })
        #expect(heirRow.canDrop)
        try await asHeir.drop(name, on: server)
        #expect(try await !cluster.exists(name))
    }

    @Test func passwordServerSaysNeedsPassword() async throws {
        let client = try await clusterClient()
        try await cluster.withPasswordServer { server, _ in
            await #expect(throws: PostgresError.needsPassword) { try await client.databases(server) }
            // The server still answers: the password is the only thing missing.
            #expect(FileManager.default.fileExists(atPath: server.socketDirectory.path(percentEncoded: false)))
        }
    }
}
