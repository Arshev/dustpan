import Foundation

@testable import DustpanCore

/// A throwaway Postgres cluster for tests: its own socket directory `/tmp/dp-pg-<random>` (short, because a
/// socket path is limited to 104 bytes), its own port, no TCP. Never connects to a server of the user's.
/// Stopped and deleted by an `atexit` hook, so a test run leaves no process or directory behind.
actor PostgresCluster {
    static let shared = PostgresCluster()

    /// `initdb` and `pg_ctl` exist in a directory of `PostgresTools.defaultSearchDirectories()`.
    static var binariesAvailable: Bool { Self.binDirectory() != nil }

    /// `DUSTPAN_REQUIRE_POSTGRES=1` (CI): the cluster tests fail instead of being skipped.
    static var required: Bool { ProcessInfo.processInfo.environment["DUSTPAN_REQUIRE_POSTGRES"] == "1" }

    enum ClusterError: Error {
        case binariesNotFound
        case startFailed(String)
        case commandFailed(String)
    }

    private struct Instance {
        let directory: URL
        let server: PostgresServer
    }

    private let runner = ProcessRunner()
    /// One start per process, even when tests call `server()` concurrently (actor methods are re-entrant).
    private var mainStart: Task<Instance, Error>?
    private var binDir: URL?

    func server() async throws -> PostgresServer {
        try await mainInstance().server
    }

    func createDatabase(_ name: String) async throws {
        let instance = try await mainInstance()
        _ = try await psql(instance.server, "CREATE DATABASE \(Self.quoteIdentifier(name))", database: "postgres")
    }

    func exists(_ name: String) async throws -> Bool {
        let instance = try await mainInstance()
        let out = try await psql(
            instance.server, "SELECT 1 FROM pg_database WHERE datname = \(Self.quoteLiteral(name))",
            database: "postgres")
        return out.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    /// Runs `sql` as the cluster's superuser on `database` (roles, grants, tables and the like).
    func execute(_ sql: String, database: String = "postgres") async throws {
        let instance = try await mainInstance()
        _ = try await psql(instance.server, sql, database: database)
    }

    /// A `psql` session on `name` that sleeps for 60 seconds. The test ends it itself.
    func holdConnection(to name: String) async throws -> Process {
        let instance = try await mainInstance()
        let bin = try await resolveBinaryDirectory()
        let process = Process()
        process.executableURL = bin.appending(path: "psql", directoryHint: .notDirectory)
        process.arguments = Self.connectionArguments(instance.server, database: name) + ["-c", "SELECT pg_sleep(60)"]
        process.environment = PostgresTestEnvironment.processEnvironment()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        // Wait until the server sees the session, so the caller can count on it.
        for _ in 0..<100 {
            let n = try await psql(
                instance.server,
                "SELECT count(*) FROM pg_stat_activity WHERE datname = \(Self.quoteLiteral(name)) AND query LIKE '%pg_sleep%' AND pid <> pg_backend_pid()",
                database: "postgres")
            if Int(n.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 > 0 { return process }
            try await Task.sleep(for: .milliseconds(50))
        }
        process.terminate()
        throw ClusterError.commandFailed("held connection did not appear")
    }

    /// A `psql` session on `postgres` holding a lock on database `name` for 60 seconds: an open transaction that
    /// commented on it (`COMMENT ON DATABASE` locks the database until the transaction ends). The test ends it itself.
    func holdDatabaseLock(_ name: String) async throws -> Process {
        let instance = try await mainInstance()
        let bin = try await resolveBinaryDirectory()
        let process = Process()
        process.executableURL = bin.appending(path: "psql", directoryHint: .notDirectory)
        process.arguments =
            Self.connectionArguments(instance.server, database: "postgres") + [
                "-c", "BEGIN; COMMENT ON DATABASE \(Self.quoteIdentifier(name)) IS 'held'; SELECT pg_sleep(60)",
            ]
        process.environment = PostgresTestEnvironment.processEnvironment()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        for _ in 0..<100 {
            let n = try await psql(
                instance.server,
                """
                SELECT count(*) FROM pg_locks l JOIN pg_database d ON l.objid = d.oid \
                WHERE l.locktype = 'object' AND l.classid = 'pg_database'::regclass AND l.granted \
                AND d.datname = \(Self.quoteLiteral(name)) AND l.pid <> pg_backend_pid()
                """,
                database: "postgres")
            if Int(n.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 > 0 { return process }
            try await Task.sleep(for: .milliseconds(50))
        }
        process.terminate()
        throw ClusterError.commandFailed("held lock did not appear")
    }

    /// A second cluster that wants a password (`scram-sha-256`). The password is synthetic and handed to the test.
    func withPasswordServer<T>(_ body: (PostgresServer, _ password: String) async throws -> T) async throws -> T {
        let password = "dp-synthetic-\(UUID().uuidString.prefix(8).lowercased())"
        let pwFile = FileManager.default.temporaryDirectory
            .appending(path: "dp-pw-\(UUID().uuidString)", directoryHint: .notDirectory)
        try Data(password.utf8).write(to: pwFile, options: .atomic)
        defer { try? FileManager.default.removeItem(at: pwFile) }
        let instance = try await launch(
            extraInitdbArgs: ["--auth=scram-sha-256", "--pwfile=\(pwFile.path(percentEncoded: false))"])
        do {
            let result = try await body(instance.server, password)
            await stop(instance)
            return result
        } catch {
            await stop(instance)
            throw error
        }
    }

    // MARK: - Internals

    private func mainInstance() async throws -> Instance {
        if let mainStart { return try await mainStart.value }
        let start = Task { try await launch(extraInitdbArgs: []) }
        mainStart = start
        return try await start.value
    }

    private static func binDirectory() -> URL? {
        let fm = FileManager.default
        func has(_ dir: URL, _ name: String) -> Bool {
            fm.isExecutableFile(atPath: dir.appending(path: name).path(percentEncoded: false))
        }
        return PostgresTools.defaultSearchDirectories().first { has($0, "initdb") && has($0, "pg_ctl") }
    }

    /// The directory with the newest `initdb` (psql and pg_ctl come from the same build).
    private func resolveBinaryDirectory() async throws -> URL {
        if let binDir { return binDir }
        let tools = PostgresTools(runner: runner)
        let newest = await tools.all("initdb").max { $0.major < $1.major }
        guard let newest else { throw ClusterError.binariesNotFound }
        let dir = newest.url.deletingLastPathComponent()
        binDir = dir
        return dir
    }

    private static func connectionArguments(_ server: PostgresServer, database: String) -> [String] {
        [
            // One conninfo string, so a database name holding `=` or a quote stays one value.
            "--dbname=" + conninfo(server, database: database), "-U", NSUserName(), "-X", "-w",
        ]
    }

    private func psql(_ server: PostgresServer, _ sql: String, database: String) async throws -> String {
        let bin = try await resolveBinaryDirectory()
        let result = try await runner.run(
            bin.appending(path: "psql", directoryHint: .notDirectory),
            Self.connectionArguments(server, database: database) + ["-At", "-v", "ON_ERROR_STOP=1", "-c", sql],
            cwd: nil, env: PostgresTestEnvironment.safeDefaults, unsetting: PostgresTestEnvironment.scrubbed())
        guard result.status == 0 else {
            throw ClusterError.commandFailed(String(decoding: result.stderr, as: UTF8.self))
        }
        return result.stdoutString
    }

    private static func quoteIdentifier(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func quoteLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    private func launch(extraInitdbArgs: [String]) async throws -> Instance {
        let bin = try await resolveBinaryDirectory()
        let initdb = bin.appending(path: "initdb", directoryHint: .notDirectory)
        let pgCtl = bin.appending(path: "pg_ctl", directoryHint: .notDirectory)

        let directory = try Self.makeDirectory()
        let data = directory.appending(path: "data", directoryHint: .isDirectory)
        // Registered before anything starts, so a crash in between still cleans up.
        ExitCleanup.register(pgCtl: pgCtl, directory: directory)
        let env = PostgresTestEnvironment.safeDefaults
        let unset = PostgresTestEnvironment.scrubbed()

        do {
            let initResult = try await runner.run(
                initdb,
                [
                    "-D", data.path(percentEncoded: false), "-A", "trust", "-U", NSUserName(), "-E", "UTF8",
                    "--locale=C", "--no-instructions",
                ] + extraInitdbArgs, cwd: nil, env: env, unsetting: unset)
            guard initResult.status == 0 else {
                throw ClusterError.startFailed("initdb: " + String(decoding: initResult.stderr, as: UTF8.self))
            }

            var lastError = ""
            for _ in 0..<5 {
                let port = Int.random(in: 40000...59999)
                let start = try await runner.run(
                    pgCtl,
                    [
                        "-D", data.path(percentEncoded: false), "-l",
                        directory.appending(path: "log").path(percentEncoded: false), "-w", "-o",
                        "-k \(directory.path(percentEncoded: false)) -c listen_addresses= -p \(port)", "start",
                    ], cwd: nil, env: env, unsetting: unset)
                if start.status == 0 {
                    return Instance(directory: directory, server: PostgresServer(socketDirectory: directory, port: port))
                }
                lastError = String(decoding: start.stderr, as: UTF8.self)
            }
            throw ClusterError.startFailed(lastError)
        } catch {
            ExitCleanup.runNow(directory: directory)
            throw error
        }
    }

    private func stop(_ instance: Instance) async {
        ExitCleanup.runNow(directory: instance.directory)
    }

    /// `/tmp/dp-pg-<6 of [a-z0-9]>`, created with mode 0700; returned as a real path.
    private static func makeDirectory() throws -> URL {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let suffix = String((0..<6).map { _ in alphabet.randomElement()! })
        let path = "/tmp/dp-pg-\(suffix)"
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard let real = realpath(path, nil) else { throw ClusterError.startFailed("realpath \(path)") }
        defer { free(real) }
        return URL(filePath: String(cString: real), directoryHint: .isDirectory)
    }
}

/// Process-wide list of clusters to stop at exit. Global state, because an `atexit` handler cannot capture.
private enum ExitCleanup {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [(pgCtl: URL, directory: URL)] = []
    nonisolated(unsafe) private static var hooked = false

    static func register(pgCtl: URL, directory: URL) {
        lock.lock()
        defer { lock.unlock() }
        entries.append((pgCtl, directory))
        if !hooked {
            hooked = true
            atexit { ExitCleanup.runAll() }
        }
    }

    /// Stops and deletes one cluster now (and forgets it).
    static func runNow(directory: URL) {
        lock.lock()
        let mine = entries.filter { $0.directory == directory }
        entries.removeAll { $0.directory == directory }
        lock.unlock()
        mine.forEach(cleanUp)
    }

    static func runAll() {
        lock.lock()
        let all = entries
        entries.removeAll()
        lock.unlock()
        all.forEach(cleanUp)
    }

    private static func cleanUp(_ entry: (pgCtl: URL, directory: URL)) {
        let data = entry.directory.appending(path: "data").path(percentEncoded: false)
        if FileManager.default.fileExists(atPath: data + "/postmaster.pid") {
            let stop = Process()
            stop.executableURL = entry.pgCtl
            stop.arguments = ["-D", data, "-m", "immediate", "-w", "stop"]
            stop.environment = PostgresTestEnvironment.processEnvironment()
            stop.standardOutput = FileHandle.nullDevice
            stop.standardError = FileHandle.nullDevice
            stop.standardInput = FileHandle.nullDevice
            try? stop.run()
            stop.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: entry.directory)
    }
}
