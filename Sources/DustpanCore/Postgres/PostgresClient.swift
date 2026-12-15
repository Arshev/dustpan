import Foundation

/// libpq conninfo for `database` on `server`'s socket: every value in single quotes, `\` → `\\`, `'` → `\'`. One
/// string, so a database name holding `=`, a space or a leading `-` stays one value.
///
/// `requirepeer` names this process's effective user: libpq asks the kernel who runs the process behind the socket
/// (`getpeereid`) and refuses any other, which closes the gap between the discovery's ownership check and the
/// connection. Left out only when the user name cannot be read (the discovery's check still applies).
public func conninfo(_ server: PostgresServer, database: String) -> String {
    conninfo(server, database: database, requirePeer: effectiveUserName())
}

func conninfo(_ server: PostgresServer, database: String, requirePeer: String?) -> String {
    func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }
    var host = server.socketDirectory.path(percentEncoded: false)
    while host.count > 1, host.hasSuffix("/") { host.removeLast() }
    var info = "host=\(quoted(host)) port=\(quoted(String(server.port))) dbname=\(quoted(database))"
    if let requirePeer { info += " requirepeer=\(quoted(requirePeer))" }
    return info
}

/// The name of the effective user (`getpwuid(geteuid())`); nil when it cannot be read or is empty.
func effectiveUserName() -> String? {
    guard let entry = getpwuid(geteuid()), let name = entry.pointee.pw_name else { return nil }
    let text = String(cString: name)
    return text.isEmpty ? nil : text
}

public enum PostgresError: Error, Equatable {
    /// The server asks for a password; dustpan never looks for one.
    case needsPassword
    /// psql exited with 2: no connection, or it was lost. The first line psql printed.
    case connectionFailed(String)
    /// The server refused the statement: `ERROR:  <SQLSTATE>: <text>`.
    case sql(state: String, message: String)
    /// The output did not read as expected.
    case unparsable
    /// Over 63 bytes: the server would cut the name and drop another database. Nothing ran.
    case nameTooLong
}

public struct DatabaseRow: Equatable, Sendable {
    public var oid: UInt32
    public var name: String
    public var isTemplate: Bool
    public var allowsConnections: Bool
    /// nil without the CONNECT privilege.
    public var size: Int64?
    public var connections: Int
    /// Superuser, or holds the owning role's privileges (`USAGE`: a NOINHERIT member does not, and cannot drop).
    public var canDrop: Bool

    public init(
        oid: UInt32, name: String, isTemplate: Bool, allowsConnections: Bool, size: Int64?, connections: Int,
        canDrop: Bool
    ) {
        self.oid = oid
        self.name = name
        self.isTemplate = isTemplate
        self.allowsConnections = allowsConnections
        self.size = size
        self.connections = connections
        self.canDrop = canDrop
    }
}

/// The only way DustpanCore runs `psql`. Everything a libpq program reads besides its arguments is shut off: the
/// inherited `PG*` variables (another host, port, database, service, options or password file), `PSQLRC` and
/// `~/.psqlrc` (`\!` runs a program), the password and service files. The connection is the user's own over the
/// server's socket; a server that wants a password gets none.
public struct PostgresClient: Sendable {
    private let runner: CommandRunning
    private let psql: URL

    public init(runner: CommandRunning, psql: URL) {
        self.runner = runner
        self.psql = psql
    }

    /// Before the connection and the statement of every psql run: no rc file, never a password prompt, unaligned
    /// tuples only, comma-separated, stop on the first error, SQLSTATE in every error.
    static let psqlOptions = ["-X", "-w", "-A", "-t", "-F", ",", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose"]

    /// The environment of every psql run, and of `pg_dump`. `/dev/null` is not a plain file, so libpq reads no
    /// password from it (and says so on stderr: `diagnostics` drops that line). `LC_ALL=C` keeps libpq's own
    /// messages in English, which `failure(_:)` reads.
    static let hardeningEnv: [String: String] = [
        "PGPASSFILE": "/dev/null", "PGSERVICEFILE": "/dev/null", "PGSYSCONFDIR": "/var/empty",
        "PGCONNECT_TIMEOUT": "5", "PGAPPNAME": "dustpan", "PGGSSENCMODE": "disable", "LC_ALL": "C",
    ]

    /// Added for the scan queries (version, list) only, never for `DROP`.
    static let readOnlyEnv = ["PGOPTIONS": "-c default_transaction_read_only=on -c statement_timeout=15000"]

    /// Added for `DROP` only: a lock someone else holds on the database fails the `DROP` after 10 seconds (`55P03`)
    /// instead of leaving the cleanup waiting forever. Never read-only, and no statement timeout: removing the files
    /// of a large database may take long, and cancelling it halfway helps no one.
    static let dropEnv = ["PGOPTIONS": "-c lock_timeout=10000"]

    /// Tests only: the environment `inheritedPostgresVariables()` reads instead of this process's, for the task that
    /// binds it and its child tasks. A task-local, so tests never change the real environment.
    @TaskLocal static var inheritedEnvironmentForTesting: [String: String]?

    /// The names in `environment` (by default this process's) no libpq program of dustpan's may inherit: every
    /// `PG*` and `PSQLRC`. `hardeningEnv` then sets its own values.
    static func inheritedPostgresVariables(in environment: [String: String]? = nil) -> Set<String> {
        let environment = environment ?? inheritedEnvironmentForTesting ?? ProcessInfo.processInfo.environment
        return Set(environment.keys.filter { $0.hasPrefix("PG") || $0 == "PSQLRC" })
    }

    /// `SHOW server_version_num` / 10000: 170002 → 17, 90624 → 9.
    public func serverMajor(_ server: PostgresServer) async throws -> Int {
        let text = try await query("SHOW server_version_num", on: server)
        guard let number = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), number > 0 else {
            throw PostgresError.unparsable
        }
        return number / 10000
    }

    /// Every database by name. A name that is not UTF-8 cannot be shown or named back exactly: it is counted in
    /// `skippedNonUTF8` instead.
    public func databases(_ server: PostgresServer) async throws -> (rows: [DatabaseRow], skippedNonUTF8: Int) {
        try Self.parseDatabases(try await query(Self.listQuery, on: server))
    }

    /// The longest identifier Postgres keeps (NAMEDATALEN - 1 bytes); it cuts a longer one without a word.
    static let maxNameBytes = 63

    /// `DROP DATABASE` without `FORCE`: a database in use stays (`55006`), a lock held for over 10 seconds fails it
    /// (`55P03`, `dropEnv`). A name over `maxNameBytes` is refused
    /// before anything runs: the server would cut it and drop the database the shorter name belongs to.
    public func drop(_ name: String, on server: PostgresServer) async throws {
        guard name.utf8.count <= Self.maxNameBytes else { throw PostgresError.nameTooLong }
        _ = try await run("DROP DATABASE " + Self.quoteIdentifier(name), on: server, readOnly: false)
    }

    /// `"…"`, inner `"` doubled.
    public static func quoteIdentifier(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// The name travels hex-encoded, so neither a comma nor a line break in it breaks the parse.
    static let listQuery = """
        SELECT d.oid, encode(textsend(d.datname::text), 'hex'), d.datistemplate, d.datallowconn, \
        CASE WHEN has_database_privilege(d.oid, 'CONNECT') THEN pg_database_size(d.oid) END, \
        (SELECT count(*) FROM pg_stat_activity a WHERE a.datid = d.oid), \
        (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) OR pg_has_role(current_user, d.datdba, 'USAGE') \
        FROM pg_database d ORDER BY d.datname
        """

    /// A scan query: read-only transaction, statement timeout. Its stdout.
    func query(_ sql: String, on server: PostgresServer) async throws -> String {
        try await run(sql, on: server, readOnly: true)
    }

    /// Runs `sql` connected to `postgres`. When that connection cannot be made (the database may have been dropped
    /// by hand; the server's wording depends on its language, so psql's own English prefix is what is read), once
    /// more connected to `template1`. A connection lost during the statement is never repeated.
    private func run(_ sql: String, on server: PostgresServer, readOnly: Bool) async throws -> String {
        func attempt(_ database: String) async throws -> ProcessResult {
            try await Self.runHardened(
                runner, psql, options: Self.psqlOptions, server: server, database: database, trailing: ["-c", sql],
                extraEnv: readOnly ? Self.readOnlyEnv : Self.dropEnv)
        }

        let first = try await attempt("postgres")
        if first.status == 0 { return first.stdoutString }
        let failure = Self.failure(first)
        guard case .connectionFailed(let message) = failure, message.hasPrefix(Self.connectPrefix) else {
            throw failure
        }
        let second = try await attempt("template1")
        if second.status == 0 { return second.stdoutString }
        let retried = Self.failure(second)
        if case .connectionFailed = retried { throw failure }
        throw retried
    }

    /// How every libpq program of dustpan's runs (`psql` here, `pg_dump` in `PostgresDumper`): `hardeningEnv` plus
    /// `extraEnv`, every inherited `PG*` and `PSQLRC` unset, and `--dbname=<conninfo>` as the one connection argument,
    /// between the program's own `options` and `trailing`.
    static func runHardened(
        _ runner: CommandRunning, _ tool: URL, options: [String], server: PostgresServer, database: String,
        trailing: [String] = [], extraEnv: [String: String] = [:]
    ) async throws -> ProcessResult {
        try await runner.run(
            tool, options + ["--dbname=" + conninfo(server, database: database)] + trailing, cwd: nil,
            env: hardeningEnv.merging(extraEnv) { _, new in new }, unsetting: inheritedPostgresVariables())
    }

    /// How psql (in the C locale) starts a failure to connect, as opposed to a connection lost later.
    static let connectPrefix = "psql: error: connection to server"

    /// What a failed psql run means. Only exit status 2 (connection) can be a password request: an SQL error message
    /// may quote any text, a database name included.
    static func failure(_ result: ProcessResult) -> PostgresError {
        let lines = diagnostics(result.stderr)
        if result.status == 2 {
            let text = lines.joined(separator: "\n")
            if text.contains("fe_sendauth: no password supplied") || text.contains("password authentication failed") {
                return .needsPassword
            }
            return .connectionFailed(lines.first ?? "")
        }
        // The severity word is in the server's language; the SQLSTATE is not. Notices (class 00) and warnings (01)
        // may come first.
        for line in lines {
            guard let match = line.wholeMatch(of: /(?:psql:.*?: )?[^\s:]+:  ([0-9A-Z]{5}): (.*)/),
                !match.1.hasPrefix("00"), !match.1.hasPrefix("01")
            else { continue }
            return .sql(state: String(match.1), message: String(match.2))
        }
        return .unparsable
    }

    /// stderr lines, without the warning libpq prints on every connection because `PGPASSFILE` is `/dev/null`.
    static func diagnostics(_ stderr: Data) -> [String] {
        let warning = "WARNING: password file \"/dev/null\" is not a plain file"
        return String(decoding: stderr, as: UTF8.self).split(separator: "\n").map(String.init)
            .filter { $0 != warning }
    }

    /// `listQuery` output: `oid,hexname,t|f,t|f,size or empty,connections,t|f` per line.
    static func parseDatabases(_ output: String) throws -> (rows: [DatabaseRow], skippedNonUTF8: Int) {
        var rows: [DatabaseRow] = []
        var skipped = 0
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count == 7, let oid = UInt32(fields[0]), let bytes = hexBytes(fields[1]),
                let isTemplate = bool(fields[2]), let allowsConnections = bool(fields[3]),
                let connections = Int(fields[5]), let canDrop = bool(fields[6])
            else { throw PostgresError.unparsable }
            var size: Int64?
            if !fields[4].isEmpty {
                guard let value = Int64(fields[4]) else { throw PostgresError.unparsable }
                size = value
            }
            let name = String(decoding: bytes, as: UTF8.self)
            guard Array(name.utf8) == bytes else {
                skipped += 1
                continue
            }
            rows.append(
                DatabaseRow(
                    oid: oid, name: name, isTemplate: isTemplate, allowsConnections: allowsConnections, size: size,
                    connections: connections, canDrop: canDrop))
        }
        return (rows, skipped)
    }

    private static func bool(_ field: Substring) -> Bool? {
        switch field {
        case "t": true
        case "f": false
        default: nil
        }
    }

    private static func hexBytes(_ field: Substring) -> [UInt8]? {
        let digits = Array(field.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        var index = 0
        while index < digits.count {
            guard let high = hexValue(digits[index]), let low = hexValue(digits[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        return bytes
    }

    private static func hexValue(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
