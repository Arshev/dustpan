import Foundation

@testable import DustpanCore

/// A throwaway git setup: bare `remote.git` plus a clone `repo` on `main`, with a first commit
/// and `origin/HEAD`. Git runs with an isolated environment (no global/system config).
final class GitFixture: @unchecked Sendable {
    /// Directory holding `remote.git`, `repo` and worktrees; deleted by `cleanup()`.
    let root: URL
    let remote: URL
    let repo: URL
    private let worktreesDir: URL
    private let gitTool: URL
    private let runner = ProcessRunner()

    static let isolatedEnv: [String: String] = [
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_NOSYSTEM": "1",
    ]

    var commonGitDir: URL { repo.appending(path: ".git", directoryHint: .isDirectory) }
    var gitURL: URL { gitTool }

    /// - Parameter parentDirName: name of the folder holding everything (may contain spaces or Cyrillic).
    /// - Parameter withRemote: when false, `repo` is a plain `git init` repository with no remote.
    init(parentDirName: String = "dustpan-fixture", withRemote: Bool = true) throws {
        guard let git = ToolLocator().find("git") else { throw FixtureError.gitNotFound }
        gitTool = git
        // Foundation's resolvingSymlinksInPath keeps /var; git reports the real /private/var.
        let tmp = FileManager.default.temporaryDirectory.path(percentEncoded: false)
        guard let real = realpath(tmp, nil) else { throw FixtureError.gitNotFound }
        defer { free(real) }
        let base = URL(filePath: String(cString: real), directoryHint: .isDirectory)
        root = base.appending(path: "\(parentDirName)-\(UUID().uuidString)", directoryHint: .isDirectory)
        remote = root.appending(path: "remote.git", directoryHint: .isDirectory)
        repo = root.appending(path: "repo", directoryHint: .notDirectory)
        worktreesDir = root.appending(path: "repo-wt", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            try setUp(withRemote: withRemote)
        } catch {
            cleanup()
            throw error
        }
    }

    private func setUp(withRemote: Bool) throws {
        if withRemote {
            try sh(["init", "--bare", "--initial-branch=main", remote.path(percentEncoded: false)], in: root)
            try sh(["clone", remote.path(percentEncoded: false), repo.path(percentEncoded: false)], in: root)
        } else {
            try sh(["init", "--initial-branch=main", repo.path(percentEncoded: false)], in: root)
        }
        try configure(repo)
        try sh(["checkout", "-B", "main"], in: repo)
        try commit(in: repo, file: "README.md", message: "initial")
        if withRemote {
            try sh(["push", "-u", "origin", "main"], in: repo)
            // `git clone` of an empty remote does not set origin/HEAD.
            try sh(["remote", "set-head", "origin", "main"], in: repo)
        }
    }

    private func configure(_ dir: URL) throws {
        try sh(["config", "user.name", "Fixture"], in: dir)
        try sh(["config", "user.email", "fixture@example.com"], in: dir)
        try sh(["config", "init.defaultBranch", "main"], in: dir)
        try sh(["config", "commit.gpgsign", "false"], in: dir)
    }

    /// Runs git synchronously (isolated env) and returns trimmed stdout. Throws on non-zero exit.
    @discardableResult
    func git(_ args: [String], in dir: URL) throws -> String {
        try sh(args, in: dir)
    }

    @discardableResult
    private func sh(_ args: [String], in dir: URL, extraEnv: [String: String] = [:]) throws -> String {
        let process = Process()
        process.executableURL = gitTool
        process.arguments = args
        process.currentDirectoryURL = dir
        process.environment = ProcessInfo.processInfo.environment
            .merging(Self.isolatedEnv) { _, new in new }
            .merging(extraEnv) { _, new in new }
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        let errData = (try? err.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw FixtureError.gitFailed(args, String(decoding: errData, as: UTF8.self))
        }
        return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Writes `file` (unique content per call), stages and commits it. `date` sets author and committer date.
    func commit(in dir: URL, file: String, message: String, date: Date? = nil) throws {
        let url = dir.appending(path: file, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try (existing + "\(message) \(UUID().uuidString)\n").write(to: url, atomically: true, encoding: .utf8)
        try sh(["add", "--", file], in: dir)
        var env: [String: String] = [:]
        if let date {
            let stamp = "\(Int(date.timeIntervalSince1970)) +0000"
            env = ["GIT_AUTHOR_DATE": stamp, "GIT_COMMITTER_DATE": stamp]
        }
        try sh(["commit", "-m", message], in: dir, extraEnv: env)
    }

    /// Creates a new branch `branch` from `from` in its own worktree next to the repo and returns its path.
    @discardableResult
    func addWorktree(branch: String, from: String = "main", track: Bool = false) throws -> URL {
        try FileManager.default.createDirectory(at: worktreesDir, withIntermediateDirectories: true)
        let dir = worktreesDir.appending(
            path: branch.replacingOccurrences(of: "/", with: "-"), directoryHint: .notDirectory)
        try sh(
            ["worktree", "add"] + (track ? ["--track"] : []) + ["-b", branch, dir.path(percentEncoded: false), from],
            in: repo)
        try configure(dir)
        return dir
    }

    func push(branch: String, in dir: URL) throws {
        try sh(["push", "-u", "origin", branch], in: dir)
    }

    /// Merges `branch` into `target` in the main repo (squash makes its own commit), then pushes `target`.
    func merge(branch: String, into target: String = "main", squash: Bool) throws {
        try sh(["checkout", target], in: repo)
        if squash {
            try sh(["merge", "--squash", branch], in: repo)
            try sh(["commit", "-m", "squash \(branch)"], in: repo)
        } else {
            try sh(["merge", "--no-ff", "-m", "merge \(branch)", branch], in: repo)
        }
        try sh(["push", "origin", target], in: repo)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    enum FixtureError: Error {
        case gitNotFound
        case gitFailed([String], String)
    }
}
