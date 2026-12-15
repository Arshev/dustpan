import Foundation

/// `pg_dump` failed: its first diagnostic line, nil when it printed none.
public enum PostgresDumpError: Error, Equatable, Sendable {
    case failed(String?)
}

/// The only way DustpanCore runs `pg_dump`: with the hardening of `PostgresClient` (same environment, same unset
/// variables, the connection only through `--dbname`), never a password.
public struct PostgresDumper: Sendable {
    private let runner: CommandRunning

    public init(runner: CommandRunning) {
        self.runner = runner
    }

    /// Custom format (`pg_restore` reads it), never a password prompt, and a table locked by someone else fails the
    /// dump after 10 seconds instead of hanging. The file is written by `pg_dump` itself.
    static let dumpOptions = ["-Fc", "-w", "--no-password", "--lock-wait-timeout=10000"]

    /// `pg_dump -Fc -w --no-password --lock-wait-timeout=10000 -f <file> --dbname=<conninfo(server, name)>`.
    /// Throws `PostgresDumpError.failed` when `pg_dump` exits with an error; the file may then hold part of a dump.
    public func dump(_ name: String, on server: PostgresServer, using pgDump: URL, to file: URL) async throws {
        let result = try await PostgresClient.runHardened(
            runner, pgDump, options: Self.dumpOptions + ["-f", file.path(percentEncoded: false)], server: server,
            database: name)
        guard result.status == 0 else {
            throw PostgresDumpError.failed(PostgresClient.diagnostics(result.stderr).first { !$0.isEmpty })
        }
    }
}
