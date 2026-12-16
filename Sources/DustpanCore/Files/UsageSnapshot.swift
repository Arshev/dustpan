import Foundation

/// What running programs are using right now: working directories, open files, and paths in process arguments.
/// A cleanup target is "in use" when any of these lies inside it. When the probe could not run, everything is.
public struct UsageSnapshot: Sendable, Equatable {
    /// Nothing can be proved free: every path is in use.
    public static let everythingInUse = UsageSnapshot(paths: [], probeFailed: true)

    /// Canonical paths (no trailing "/") of working directories and open files, from `lsof`, plus path tokens
    /// from process arguments, from `ps`.
    public var paths: Set<String>
    /// Raw process argument lines from `ps`: a path with spaces cannot be recovered by splitting on whitespace.
    public var argumentLines: [String]
    public var probeFailed: Bool

    public init(paths: Set<String>, argumentLines: [String] = [], probeFailed: Bool = false) {
        self.paths = paths
        self.argumentLines = argumentLines
        self.probeFailed = probeFailed
    }

    /// True when the probe failed, when some used path equals `url` or lies inside it (boundary at "/"), or when an
    /// argument line mentions `url` followed by "/", a space or the end of the line. The space case trades a false
    /// "in use" (a folder `/x/My` next to a used `/x/My Cache`) for never missing a path with spaces.
    public func isInUse(_ url: URL) -> Bool {
        if probeFailed { return true }
        let given = normalizedPath(url.path(percentEncoded: false)).path(percentEncoded: false)
        let canonical = canonicalURL(url)?.path(percentEncoded: false) ?? given
        let prefix = canonical.hasSuffix("/") ? canonical : canonical + "/"
        if paths.contains(where: { $0 == canonical || $0.hasPrefix(prefix) }) { return true }
        // Raw lines are not canonicalized, so a symlinked prefix (/tmp vs /private/tmp) needs both spellings.
        var roots: Set<String> = [canonical, given]
        for root in roots { roots.formUnion(Self.systemAliases(of: root)) }
        return argumentLines.contains { line in roots.contains { lineMentions(line, root: $0) } }
    }

    /// Characters that may follow a path inside an argument line: separators of path lists (`:`, `,`, `;`), option
    /// values (`=`), quotes, a space (a path with spaces is not tokenized) and "/".
    private static let boundaries: Set<Character> = ["/", " ", ":", ",", "\"", "'", ";", "="]

    /// The macOS root symlinks (`/tmp` -> `/private/tmp`, also `/var`, `/etc`) spelled the other way round, so a
    /// line written with either spelling matches a target written with either.
    private static func systemAliases(of path: String) -> [String] {
        var result: [String] = []
        for name in ["tmp", "var", "etc"] {
            let short = "/" + name, long = "/private/" + name
            if path == short || path.hasPrefix(short + "/") { result.append(long + path.dropFirst(short.count)) }
            if path == long || path.hasPrefix(long + "/") { result.append(short + path.dropFirst(long.count)) }
        }
        return result
    }

    private func lineMentions(_ line: String, root: String) -> Bool {
        var searchRange = line.startIndex..<line.endIndex
        while let found = line.range(of: root, options: .literal, range: searchRange) {
            if found.upperBound == line.endIndex { return true }
            if root.hasSuffix("/") || Self.boundaries.contains(line[found.upperBound]) { return true }
            searchRange = found.upperBound..<line.endIndex
        }
        return false
    }
}

public protocol UsageSnapshotting: Sendable {
    func snapshot() async -> UsageSnapshot
}

/// Builds a `UsageSnapshot` from `lsof -b -n -P -F n0` and `ps -axww -o args=`, run in parallel under one timeout.
public struct InUseProbe: UsageSnapshotting {
    public static let defaultTimeout: Duration = .seconds(20)

    private let runner: CommandRunning
    private let lsof: URL?
    private let ps: URL?
    private let timeout: Duration

    public init(runner: CommandRunning, lsof: URL?, ps: URL?, timeout: Duration = defaultTimeout) {
        self.runner = runner
        self.lsof = lsof
        self.ps = ps
        self.timeout = timeout
    }

    /// A missing tool, empty output, an error or a timeout give `everythingInUse`.
    public func snapshot() async -> UsageSnapshot {
        guard let lsof, let ps else { return .everythingInUse }
        let runner = runner
        do {
            return try await withTimeout(timeout) {
                async let lsofResult = runner.run(lsof, ["-b", "-n", "-P", "-F", "n0"])
                async let psResult = runner.run(ps, ["-axww", "-o", "args="])
                let (lsofOut, psOut) = try await (lsofResult, psResult)
                // lsof exits 1 when some processes are inaccessible, yet its output is still valid.
                // Both tools always list at least themselves: empty output means the probe did not work.
                guard !lsofOut.stdout.isEmpty, !psOut.stdout.isEmpty else { return .everythingInUse }
                let lines = String(decoding: psOut.stdout, as: UTF8.self)
                    .split(whereSeparator: \.isNewline).map(String.init)
                return UsageSnapshot(
                    paths: parseLsofNames(lsofOut.stdout).union(parsePsArgumentPaths(psOut.stdout)),
                    argumentLines: lines)
            }
        } catch {
            return .everythingInUse
        }
    }
}

/// Every absolute "n" field of `lsof -F n0` output: working directories and open files alike.
func parseLsofNames(_ data: Data) -> Set<String> { parseLsofCwd(data) }

/// Whitespace-separated tokens of `ps -o args=` output that start with "/" (options such as `--root=/x` are not
/// taken). A path that exists is resolved with `realpath`; otherwise it is kept without a trailing "/".
func parsePsArgumentPaths(_ data: Data) -> Set<String> {
    var paths = Set<String>()
    let text = String(decoding: data, as: UTF8.self)
    for token in text.split(whereSeparator: { $0.isWhitespace }) where token.hasPrefix("/") {
        let url = normalizedPath(String(token))
        paths.insert((canonicalURL(url) ?? url).path(percentEncoded: false))
    }
    return paths
}
