import Foundation

/// The environment of every Postgres program a test starts itself (initdb, pg_ctl, psql). libpq reads the password
/// file on every connection, so none may see the user's own: no inherited `PG*` or `PSQLRC`, and defaults that point
/// the password, service and system config files at nothing.
enum PostgresTestEnvironment {
    /// `/var/empty` is root-owned and empty: `none` cannot exist.
    static let safeDefaults = [
        "PGPASSFILE": "/var/empty/none", "PGSERVICEFILE": "/dev/null", "PGSYSCONFDIR": "/var/empty",
    ]

    /// The names this process's environment holds that no test program may inherit.
    static func scrubbed() -> Set<String> {
        Set(ProcessInfo.processInfo.environment.keys.filter { $0.hasPrefix("PG") || $0 == "PSQLRC" })
    }

    /// For a `Process` started directly: this process's environment without `scrubbed()`, plus `safeDefaults`.
    static func processEnvironment() -> [String: String] {
        let names = scrubbed()
        return ProcessInfo.processInfo.environment.filter { !names.contains($0.key) }
            .merging(safeDefaults) { _, new in new }
    }
}
