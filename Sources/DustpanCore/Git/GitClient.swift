import Foundation

public struct GitClient: Sendable {
    private let runner: CommandRunning
    private let git: URL

    public init(runner: CommandRunning, git: URL) {
        self.runner = runner
        self.git = git
    }

    private func gitDirArg(_ dir: URL) -> String { "--git-dir=" + dir.path(percentEncoded: false) }

    public func worktrees(commonGitDir: URL) async throws -> [GitWorktreeEntry] {
        let result = try await runner.runChecked(
            git, [gitDirArg(commonGitDir), "worktree", "list", "--porcelain", "-z"])
        return parseWorktreePorcelain(result.stdout)
    }

    /// `origin/main`, `main`, ... or nil when none exists.
    public func baseRef(commonGitDir: URL) async throws -> String? {
        if let head = try await originHead(commonGitDir) { return head }
        for candidate in ["origin/main", "origin/master", "main", "master"]
        where try await refExists(candidate, commonGitDir) {
            return candidate
        }
        return nil
    }

    /// `main` or `master` (or the branch `origin/HEAD` points to); nil when none exists.
    public func localBaseBranch(commonGitDir: URL) async throws -> String? {
        for candidate in ["main", "master"] where try await refExists(candidate, commonGitDir) {
            return candidate
        }
        if let head = try await originHead(commonGitDir), head.hasPrefix("origin/") {
            return String(head.dropFirst("origin/".count))
        }
        return nil
    }

    /// Status 1 means "absent" (with `-q`); any other failure, e.g. 128 for a bad git dir, throws.
    private func originHead(_ dir: URL) async throws -> String? {
        let result = try await runner.run(
            git, [gitDirArg(dir), "symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"])
        if result.status == 1 { return nil }
        try Self.requireSuccess(result)
        let name = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// `rev-parse --verify --quiet` exits 1 when the ref does not exist; other failures throw.
    private func refExists(_ ref: String, _ dir: URL) async throws -> Bool {
        let result = try await runner.run(
            git, [gitDirArg(dir), "rev-parse", "--verify", "--quiet", ref])
        if result.status == 1 { return false }
        try Self.requireSuccess(result)
        return true
    }

    private static func requireSuccess(_ result: ProcessResult) throws {
        guard result.status == 0 else {
            throw ProcessError.nonZeroExit(
                status: result.status, stderr: String(decoding: result.stderr, as: UTF8.self))
        }
    }
}
