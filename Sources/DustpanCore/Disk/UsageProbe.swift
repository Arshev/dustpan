import Foundation

public protocol UsageProbing: Sendable {
    /// Real paths of the working directories of running processes.
    func pathsInUse() async throws -> Set<String>
}

/// Finds process working directories with `lsof -n -P -F n0 -d cwd`.
public struct LsofUsageProbe: UsageProbing {
    private let runner: CommandRunning
    private let lsof: URL

    public init(runner: CommandRunning, lsof: URL) {
        self.runner = runner
        self.lsof = lsof
    }

    public func pathsInUse() async throws -> Set<String> {
        let result = try await runner.run(lsof, ["-n", "-P", "-F", "n0", "-d", "cwd"])
        // lsof exits 1 when some processes are inaccessible, yet its output is still valid.
        if result.status != 0 && result.stdout.isEmpty {
            throw ProcessError.nonZeroExit(
                status: result.status, stderr: String(decoding: result.stderr, as: UTF8.self))
        }
        return parseLsofCwd(result.stdout)
    }
}

/// Parses `lsof -F n0` output: NUL-terminated fields, so a path may contain a newline.
/// Only absolute names from "n" fields are accepted.
public func parseLsofCwd(_ data: Data) -> Set<String> {
    var paths = Set<String>()
    for field in data.split(separator: 0) {
        let text = String(decoding: field, as: UTF8.self)
        guard text.hasPrefix("n/") else { continue }
        var path = String(text.dropFirst())
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        paths.insert(path)
    }
    return paths
}

/// True when some process directory equals `path` or lies inside it (boundary at "/").
public func isInUse(_ path: URL, inUse: Set<String>) -> Bool {
    let canonical = canonicalURL(path) ?? normalizedPath(path.path(percentEncoded: false))
    let root = canonical.path(percentEncoded: false)
    let prefix = root.hasSuffix("/") ? root : root + "/"
    return inUse.contains { dir in
        var dir = dir
        while dir.count > 1 && dir.hasSuffix("/") { dir.removeLast() }
        return dir == root || dir.hasPrefix(prefix)
    }
}
