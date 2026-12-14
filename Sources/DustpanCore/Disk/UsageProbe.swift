import Foundation

public protocol UsageProbing: Sendable {
    /// Real paths of the working directories of running processes.
    func pathsInUse() async throws -> Set<String>
}

public enum UsageProbeError: Error, Equatable {
    /// lsof did not answer in time.
    case timedOut
}

/// Finds process working directories with `lsof -b -n -P -F n0 -d cwd`.
public struct LsofUsageProbe: UsageProbing {
    public static let defaultTimeout: Duration = .seconds(10)

    private let runner: CommandRunning
    private let lsof: URL
    private let timeout: Duration

    public init(runner: CommandRunning, lsof: URL, timeout: Duration = defaultTimeout) {
        self.runner = runner
        self.lsof = lsof
        self.timeout = timeout
    }

    /// `-b` avoids kernel calls that can block (a hung network mount); past `timeout` the probe throws, which
    /// callers treat as "everything in use".
    public func pathsInUse() async throws -> Set<String> {
        let (runner, lsof) = (runner, lsof)
        let result = try await withTimeout(timeout) {
            try await runner.run(lsof, ["-b", "-n", "-P", "-F", "n0", "-d", "cwd"])
        }
        // lsof exits 1 when some processes are inaccessible, yet its output is still valid.
        if result.status != 0 && result.stdout.isEmpty {
            throw ProcessError.nonZeroExit(
                status: result.status, stderr: String(decoding: result.stderr, as: UTF8.self))
        }
        return parseLsofCwd(result.stdout)
    }
}

/// The result of `work`, or `UsageProbeError.timedOut` once `timeout` passed, without waiting for `work` (it is
/// cancelled, and may ignore that).
func withTimeout<T: Sendable>(
    _ timeout: Duration, _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    let once = ResumeOnce<T>()
    return try await withCheckedThrowingContinuation { continuation in
        once.set(continuation)
        let worker = Task {
            do { once.resume(with: .success(try await work())) } catch { once.resume(with: .failure(error)) }
        }
        Task {
            try? await Task.sleep(for: timeout)
            if once.resume(with: .failure(UsageProbeError.timedOut)) { worker.cancel() }
        }
    }
}

/// Resumes a continuation exactly once, whoever comes first.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pending: Result<T, Error>?

    func set(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let pending {
            lock.unlock()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// True when this call resumed it.
    @discardableResult
    func resume(with result: Result<T, Error>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard pending == nil else { return false }
        pending = result
        if let continuation {
            self.continuation = nil
            continuation.resume(with: result)
        }
        return true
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
