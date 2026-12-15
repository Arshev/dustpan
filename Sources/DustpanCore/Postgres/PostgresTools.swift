import Foundation

public struct PostgresBinary: Equatable, Sendable {
    public var url: URL
    public var major: Int

    public init(url: URL, major: Int) {
        self.url = url
        self.major = major
    }
}

/// "pg_dump (PostgreSQL) 17.2" → 17, "psql (PostgreSQL) 9.6.24" → 9, "18beta1" → 18.
public func parsePostgresMajor(_ versionOutput: String) -> Int? {
    guard let match = versionOutput.firstMatch(of: /\(PostgreSQL\)\s+(\d+)/) else { return nil }
    return Int(match.1)
}

/// Finds `psql` and `pg_dump` builds by version. A dump must come from a build at least as new as the server,
/// and the one on `PATH` is often older, so every installed build is a candidate.
public struct PostgresTools: Sendable {
    private let searchDirectories: [URL]
    private let runner: CommandRunning

    /// Postgres.app `Versions/*/bin` (not the `latest` symlink), Homebrew `postgresql@*/bin`, then the plain
    /// Homebrew bin directories — in that order, existing ones only.
    public static func defaultSearchDirectories() -> [URL] {
        let fm = FileManager.default
        func sortedNames(in parent: String) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: parent)) ?? [])
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }

        let versions = "/Applications/Postgres.app/Contents/Versions"
        // `Versions/latest` is a symlink to one of the real versions.
        var candidates = sortedNames(in: versions)
            .filter { (try? fm.destinationOfSymbolicLink(atPath: "\(versions)/\($0)")) == nil }
            .map { URL(filePath: "\(versions)/\($0)/bin", directoryHint: .isDirectory) }
        for prefix in ["/opt/homebrew/opt", "/usr/local/opt"] {
            let formulas = sortedNames(in: prefix).filter { $0.hasPrefix("postgresql@") }
            candidates += formulas.map { URL(filePath: "\(prefix)/\($0)/bin", directoryHint: .isDirectory) }
        }
        candidates += ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(filePath: $0, directoryHint: .isDirectory) }
        return candidates.filter { fm.fileExists(atPath: $0.path(percentEncoded: false)) }
    }

    public init(searchDirectories: [URL] = PostgresTools.defaultSearchDirectories(), runner: CommandRunning) {
        self.searchDirectories = searchDirectories
        self.runner = runner
    }

    /// Every executable `name` with a readable version; the same real path counts once.
    public func all(_ name: String) async -> [PostgresBinary] {
        var seen = Set<String>()
        var found: [PostgresBinary] = []
        for directory in searchDirectories {
            let url = directory.appending(path: name, directoryHint: .notDirectory)
            let path = url.path(percentEncoded: false)
            guard FileManager.default.isExecutableFile(atPath: path) else { continue }
            let real = url.resolvingSymlinksInPath().path(percentEncoded: false)
            guard seen.insert(real).inserted else { continue }
            guard let result = try? await runner.run(url, ["--version"]), result.status == 0,
                let major = parsePostgresMajor(result.stdoutString)
            else { continue }
            found.append(PostgresBinary(url: url, major: major))
        }
        return found
    }

    /// The newest `psql`: it talks to any older server.
    public func psql() async -> PostgresBinary? {
        await all("psql").max { $0.major < $1.major }
    }

    /// The oldest `pg_dump` that is not older than the server.
    public func pgDump(forServerMajor major: Int) async -> PostgresBinary? {
        await all("pg_dump").filter { $0.major >= major }.min { $0.major < $1.major }
    }
}
