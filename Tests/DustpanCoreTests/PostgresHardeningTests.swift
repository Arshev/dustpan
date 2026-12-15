import Foundation
import Testing

@testable import DustpanCore

/// Runs everything for real as if `inherited` were this process's environment: the child gets
/// `PostgresTestEnvironment.safeDefaults`, then `inherited` minus the names the caller unsets, then the caller's
/// `env`. Bind the same dictionary with `PostgresClient.$inheritedEnvironmentForTesting`, so the client derives the
/// names to unset from it; the real environment is never changed, and its own `PG*` variables never reach the child.
private final class InheritingRunner: CommandRunning, @unchecked Sendable {
    struct Call {
        let args: [String]
        let env: [String: String]
        let unsetting: Set<String>
    }

    let inherited: [String: String]
    private let inner = ProcessRunner()
    private let lock = NSLock()
    private var recorded: [Call] = []
    var calls: [Call] { lock.withLock { recorded } }

    init(inherited: [String: String] = [:]) { self.inherited = inherited }

    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        try requireTestCluster(args)
        lock.withLock { recorded.append(Call(args: args, env: env, unsetting: unsetting)) }
        // The safe defaults stand in for the real environment; the inherited (attack) values go over them.
        let passed = PostgresTestEnvironment.safeDefaults
            .merging(inherited.filter { !unsetting.contains($0.key) }) { _, new in new }
            .merging(env) { _, new in new }
        return try await inner.run(
            tool, args, cwd: cwd, env: passed, unsetting: unsetting.union(PostgresTestEnvironment.scrubbed()))
    }
}

/// A private directory for marker and rc files.
private struct Scratch {
    let root: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "dp-pgh-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func path(_ name: String) -> String { root.appending(path: name).path(percentEncoded: false) }
    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: path(name)) }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

private func psqlURL() async throws -> URL {
    try #require(await PostgresTools(runner: ProcessRunner()).psql()).url
}

/// The oldest `pg_dump` not older than `server`.
private func dumpTool(for server: PostgresServer) async throws -> URL {
    let major = try await clusterClient().serverMajor(server)
    return try #require(await PostgresTools(runner: ProcessRunner()).pgDump(forServerMajor: major)).url
}

/// `psql` the way any caller without the hardening would run it: same server, same database.
private func plainPsql(
    _ runner: CommandRunning, _ server: PostgresServer, _ sql: String, options: [String] = ["-X"]
) async throws -> ProcessResult {
    try await runner.run(
        try await psqlURL(),
        options + ["-w", "-At", "--dbname=" + conninfo(server, database: "postgres"), "-c", sql],
        cwd: nil, env: [:])
}

@Suite(.enabled(if: PostgresCluster.binariesAvailable || PostgresCluster.required))
struct PostgresHardeningTests {
    let cluster = PostgresCluster.shared

    @Test func everyRunCarriesTheHardening() async throws {
        let server = try await cluster.server()
        let name = "t_\(syntheticID())_hard"
        try await cluster.createDatabase(name)
        let inherited = [
            "PGHOST": "/synthetic", "PGSSLMODE": "require", "PSQLRC": "/synthetic/rc", "HOME": "/Users/synthetic",
            "XPGHOST": "kept", "PSQL_HISTORY": "/synthetic/history",
        ]
        let runner = InheritingRunner()
        let client = try await clusterClient(runner: runner)

        try await PostgresClient.$inheritedEnvironmentForTesting.withValue(inherited) {
            _ = try await client.serverMajor(server)
            _ = try await client.databases(server)
            try await client.drop(name, on: server)
        }

        let calls = runner.calls
        #expect(calls.count == 3)
        for (index, call) in calls.enumerated() {
            let prefix = PostgresClient.psqlOptions
            #expect(Array(call.args.prefix(prefix.count)) == prefix)
            #expect(
                Array(call.args.dropFirst(prefix.count).prefix(2))
                    == ["--dbname=" + conninfo(server, database: "postgres"), "-c"])
            #expect(call.args.count == prefix.count + 3)
            for (key, value) in PostgresClient.hardeningEnv { #expect(call.env[key] == value) }
            #expect(call.unsetting == ["PGHOST", "PGSSLMODE", "PSQLRC"])
            // Read-only for the scan queries only: DROP DATABASE is a write, and waits for a lock 10 s at most.
            let readOnly = index < 2
            #expect(call.env["PGOPTIONS"] == (readOnly ? PostgresClient.readOnlyEnv : PostgresClient.dropEnv)["PGOPTIONS"])
            if !readOnly {
                #expect(call.env["PGOPTIONS"]?.contains("default_transaction_read_only") == false)
            }
        }
        #expect(calls.last?.args.last == "DROP DATABASE " + PostgresClient.quoteIdentifier(name))
        // The values themselves, so that changing one is a deliberate act here too.
        #expect(
            PostgresClient.psqlOptions == [
                "-X", "-w", "-A", "-t", "-F", ",", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose",
            ])
        #expect(
            PostgresClient.hardeningEnv == [
                "PGPASSFILE": "/dev/null", "PGSERVICEFILE": "/dev/null", "PGSYSCONFDIR": "/var/empty",
                "PGCONNECT_TIMEOUT": "5", "PGAPPNAME": "dustpan", "PGGSSENCMODE": "disable", "LC_ALL": "C",
            ])
        #expect(
            PostgresClient.readOnlyEnv == [
                "PGOPTIONS": "-c default_transaction_read_only=on -c statement_timeout=15000"
            ])
        #expect(PostgresClient.dropEnv == ["PGOPTIONS": "-c lock_timeout=10000"])
    }

    /// `pg_dump` runs with the same hardening as psql: same environment, same unset names, the connection only
    /// through `--dbname`, never a password, and without the read-only options (it reads by itself).
    @Test func dumpCarriesTheHardening() async throws {
        let server = try await cluster.server()
        let name = "t_\(syntheticID())_dump"
        try await cluster.createDatabase(name)
        let scratch = try Scratch()
        defer { scratch.remove() }
        let file = scratch.root.appending(path: "out.dump", directoryHint: .notDirectory)
        let inherited = [
            "PGHOST": "/synthetic", "PGDATABASE": "nope", "PGOPTIONS": "-c search_path=x", "PSQLRC": "/synthetic/rc",
            "XPGHOST": "kept",
        ]
        let runner = InheritingRunner(inherited: inherited)
        let pgDump = try await dumpTool(for: server)

        try await PostgresClient.$inheritedEnvironmentForTesting.withValue(inherited) {
            try await PostgresDumper(runner: runner).dump(name, on: server, using: pgDump, to: file)
        }

        let calls = runner.calls
        try #require(calls.count == 1)
        #expect(
            calls[0].args == [
                "-Fc", "-w", "--no-password", "--lock-wait-timeout=10000", "-f", file.path(percentEncoded: false),
                "--dbname=" + conninfo(server, database: name),
            ])
        #expect(calls[0].env == PostgresClient.hardeningEnv)
        #expect(calls[0].unsetting == ["PGHOST", "PGDATABASE", "PGOPTIONS", "PSQLRC"])
        let size = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.size] as? Int
        #expect((size ?? 0) > 0)
    }

    @Test func psqlrcIsIgnored() async throws {
        let server = try await cluster.server()
        let scratch = try Scratch()
        defer { scratch.remove() }
        try "\\! touch '\(scratch.path("marker"))'\n".write(
            toFile: scratch.path("psqlrc"), atomically: true, encoding: .utf8)
        let inherited = ["PSQLRC": scratch.path("psqlrc")]
        let runner = InheritingRunner(inherited: inherited)

        let plain = try await plainPsql(runner, server, "SELECT 1", options: [])
        try #require(plain.status == 0)
        try #require(scratch.exists("marker"))  // the attack works on plain psql
        try FileManager.default.removeItem(atPath: scratch.path("marker"))

        let client = try await clusterClient(runner: runner)
        try await PostgresClient.$inheritedEnvironmentForTesting.withValue(inherited) {
            _ = try await client.databases(server)
            _ = try await client.serverMajor(server)
        }
        #expect(!scratch.exists("marker"))
    }

    @Test func pgEnvIsScrubbed() async throws {
        let server = try await cluster.server()
        let name = "t_\(syntheticID())_env"
        try await cluster.createDatabase(name)
        let inherited = [
            "PGHOST": "/nonexistent", "PGPORT": "1", "PGDATABASE": "nope", "PGSERVICE": "evil",
            "PGOPTIONS": "-c search_path=x",
        ]
        let runner = InheritingRunner(inherited: inherited)

        // The attack works on plain psql: the service breaks the connection, the options reach the session.
        let withService = try await plainPsql(runner, server, "SELECT 1")
        try #require(withService.status == 2)
        try #require(String(decoding: withService.stderr, as: UTF8.self).contains("evil"))
        let noService = InheritingRunner(inherited: inherited.filter { $0.key != "PGSERVICE" })
        let options = try await plainPsql(noService, server, "SHOW search_path")
        try #require(options.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == "x")

        let client = try await clusterClient(runner: runner)
        try await PostgresClient.$inheritedEnvironmentForTesting.withValue(inherited) {
            #expect(try await client.databases(server).rows.contains { $0.name == name })
            let searchPath = try await client.query("SHOW search_path", on: server)
            #expect(searchPath.trimmingCharacters(in: .whitespacesAndNewlines) == "\"$user\", public")
            try await client.drop(name, on: server)
        }
        #expect(try await !cluster.exists(name))
    }

    @Test func passfileIsNotRead() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try await cluster.withPasswordServer { server, password in
            let passfile = scratch.path("pgpass")
            try "*:*:*:*:\(password)\n".write(toFile: passfile, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: passfile)

            for inherited in [["PGPASSFILE": passfile], ["PGPASSWORD": password]] {
                let runner = InheritingRunner(inherited: inherited)
                let plain = try await plainPsql(runner, server, "SELECT 1")
                try #require(plain.status == 0, "\(inherited.keys)")  // the attack works on plain psql

                let hardened = PostgresClient(runner: runner, psql: try await psqlURL())
                let dumper = PostgresDumper(runner: runner)
                let pgDump = try await dumpTool(for: try await cluster.server())
                let file = scratch.root.appending(path: "pw.dump", directoryHint: .notDirectory)
                try await PostgresClient.$inheritedEnvironmentForTesting.withValue(inherited) {
                    await #expect(throws: PostgresError.needsPassword) { try await hardened.databases(server) }
                    let error = await #expect(throws: PostgresDumpError.self) {
                        try await dumper.dump("postgres", on: server, using: pgDump, to: file)
                    }
                    guard case .failed(let line) = try #require(error) else { return }
                    #expect(line?.contains("no password supplied") == true, "\(String(describing: line))")
                }
            }
        }
    }

    @Test func readOnlyScan() async throws {
        let client = try await clusterClient()
        let server = try await cluster.server()
        let proof = "t_\(syntheticID())_rw"
        let name = "t_\(syntheticID())_ro"

        let plain = try await plainPsql(
            InheritingRunner(), server, "CREATE DATABASE " + PostgresClient.quoteIdentifier(proof))
        try #require(plain.status == 0)
        try #require(try await cluster.exists(proof))  // a write works without the read-only option

        #expect(
            await sqlState {
                _ = try await client.query("CREATE DATABASE " + PostgresClient.quoteIdentifier(name), on: server)
            } == "25006")
        #expect(try await !cluster.exists(name))
    }
}
