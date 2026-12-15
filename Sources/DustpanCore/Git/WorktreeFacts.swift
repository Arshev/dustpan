import Foundation

public struct CommitSummary: Equatable, Sendable {
    public var sha: String
    public var subject: String

    public init(sha: String, subject: String) {
        self.sha = sha
        self.subject = subject
    }
}

public struct WorktreeFacts: Equatable, Sendable {
    public var entry: GitWorktreeEntry
    public var commonGitDir: URL
    public var hasUpstream: Bool
    public var upstreamMergedIntoBase: Bool
    /// The worktree sits on the local base branch itself (`main`/`master`).
    public var isOnBaseBranch: Bool
    public var detachedCommitReachable: Bool
    public var dirtyFiles: [String]
    public var unpushedCommits: [CommitSummary]
    public var lastActivity: Date
    public var remoteRefsFetchedAt: Date?
    /// Canonical paths of directories below the worktree that hold their own `.git` (clones, worktrees of
    /// other repositories, submodules): `git status` of this tree does not see their work.
    public var nestedRepos: [String] = []
}

public enum FactsError: Error, Equatable {
    /// A folder inside the worktree could not be listed, so other repositories in it cannot be ruled out.
    case unreadableDirectory(String)
}

extension GitClient {
    /// Collects the facts the deletion rules need. Never fetches; a prunable or bare entry has no
    /// working directory to inspect, so no git command runs for it.
    public func facts(
        for entry: GitWorktreeEntry, commonGitDir: URL, baseRef: String?, localBaseBranch: String?
    ) async throws -> WorktreeFacts {
        let commonDir = canonicalDirectoryURL(commonGitDir)
        let fetchedAt = Self.modificationDate(commonDir.appending(path: "FETCH_HEAD", directoryHint: .notDirectory))
        var facts = WorktreeFacts(
            entry: entry, commonGitDir: commonDir, hasUpstream: false, upstreamMergedIntoBase: false,
            isOnBaseBranch: entry.branch != nil && entry.branch == localBaseBranch,
            detachedCommitReachable: false, dirtyFiles: [], unpushedCommits: [],
            lastActivity: .distantPast, remoteRefsFetchedAt: fetchedAt)
        if entry.isPrunable || entry.isBare { return facts }

        let path = entry.path.path(percentEncoded: false)
        let onBase = facts.isOnBaseBranch
        async let dirty = dirtyFiles(path)
        async let upstream = upstreamFacts(
            path, entry: entry, baseRef: baseRef, localBaseBranch: localBaseBranch, isOnBaseBranch: onBase)
        async let unpushed = unpushedCommits(path, localBaseBranch: localBaseBranch)
        async let activity = lastActivity(worktree: entry.path)
        async let reachable = detachedReachable(path, entry: entry)

        facts.dirtyFiles = try await dirty
        (facts.hasUpstream, facts.upstreamMergedIntoBase) = try await upstream
        facts.unpushedCommits = try await unpushed
        facts.lastActivity = try await activity
        facts.detachedCommitReachable = try await reachable
        let root = canonicalURL(entry.path) ?? entry.path
        guard let nested = nestedRepositories(in: root) else {
            throw FactsError.unreadableDirectory(root.path(percentEncoded: false))
        }
        facts.nestedRepos = Set(nested + (try await submodules(path, root: root))).sorted()
        return facts
    }

    /// Canonical paths of the checked-out submodules (gitlinks whose directory holds a `.git`), at any depth and
    /// inside folders the nested-repository walk skips: status does not look into them (see `dirtyFiles`).
    /// A worktree with a checked-out submodule therefore always needs confirmation; that is also right because
    /// the submodule's git dir (its commits and branches) lives under the record `worktrees/<id>/modules`, which
    /// goes to the Trash with the worktree.
    private func submodules(_ path: String, root: URL) async throws -> [String] {
        let result = try await runChecked(.directory(path), ["ls-files", "--stage", "-z"])
        return try result.stdout.split(separator: 0).compactMap { field in
            // "<mode> <object> <stage>\t<path>"; a path that is not UTF-8 could name another folder.
            guard let record = String(bytes: field, encoding: .utf8) else { throw GitOutputError.notUTF8 }
            guard record.hasPrefix("160000 "), let tab = record.firstIndex(of: "\t") else { return nil }
            let dir = root.appending(path: String(record[record.index(after: tab)...]), directoryHint: .isDirectory)
            var info = stat()
            guard lstat(dir.appending(path: ".git").path(percentEncoded: false), &info) == 0 else { return nil }
            return canonicalURL(dir)?.path(percentEncoded: false)
        }
    }

    private func gitIn(_ path: String, _ args: [String]) async throws -> ProcessResult {
        try await run(.directory(path), args)
    }

    private func dirtyFiles(_ path: String) async throws -> [String] {
        // --ignore-submodules=dirty: looking inside a submodule's files means starting git in it, under the
        // submodule's own config, whose filter drivers were not switched off. A submodule whose checked-out
        // commit moved is still listed; one with work of its own is among `nestedRepos` (see `submodules`).
        let result = try await runChecked(
            .directory(path),
            ["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=dirty"])
        var names: [String] = []
        var fields = result.stdout.split(separator: 0, omittingEmptySubsequences: true).makeIterator()
        while let field = fields.next() {
            let record = String(decoding: field, as: UTF8.self)
            guard record.count > 3 else { continue }
            names.append(String(record.dropFirst(3)))
            // Renames and copies carry the original path as a separate field.
            if record.hasPrefix("R") || record.hasPrefix("C") || record.dropFirst().hasPrefix("R")
                || record.dropFirst().hasPrefix("C")
            {
                _ = fields.next()
            }
        }
        return names
    }

    /// `@{u}` fails with 128 when there is no upstream; other failures throw.
    private func upstreamFacts(
        _ path: String, entry: GitWorktreeEntry, baseRef: String?, localBaseBranch: String?,
        isOnBaseBranch: Bool
    ) async throws -> (hasUpstream: Bool, merged: Bool) {
        if entry.isDetached || entry.branch == nil { return (false, false) }
        // LC_ALL=C: the stderr check below matches English messages.
        let result = try await run(
            .directory(path), ["rev-parse", "--symbolic-full-name", "@{u}"], env: ["LC_ALL": "C"])
        if result.status == 128 {
            // 128 is git's generic die code: only these two messages mean "no usable upstream".
            let stderr = String(decoding: result.stderr, as: UTF8.self)
            if stderr.contains("no upstream configured for branch")
                || stderr.contains("not stored as a remote-tracking branch")
            {
                return (false, false)
            }
            // A deleted remote branch (tracking ref pruned) shows up as "unknown revision":
            // gone only if the branch tracks a configured remote; a "." (local) upstream
            // pointing nowhere is a broken config and throws.
            if stderr.contains("unknown revision or path"), let branch = entry.branch,
                try await tracksConfiguredRemote(path, branch: branch)
            {
                return (false, false)
            }
        }
        try Self.requireSuccess(result)
        let upstream = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !upstream.isEmpty else { return (false, false) }
        // Only a remote-tracking upstream can prove the work landed: a local upstream (`--track ... main`)
        // is just the branch's starting point.
        guard let baseRef, !isOnBaseBranch, upstream.hasPrefix("refs/remotes/") else { return (true, false) }
        // A branch tracking the base itself (`worktree add -b x <path> origin/main`) is trivially an
        // ancestor of it; that says nothing about the branch's own work being merged.
        // `--end-of-options` before every revision: a name from the repository or the caller is never an option.
        let base = try await gitIn(
            path, ["rev-parse", "--verify", "--quiet", "--symbolic-full-name", "--end-of-options", baseRef])
        if base.status == 0, base.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == upstream {
            return (true, false)
        }
        // Another remote's base branch (`upstream/main` in a fork) is not the branch's own work either.
        if let localBaseBranch, upstream.hasSuffix("/" + localBaseBranch) { return (true, false) }
        let merged = try await gitIn(path, ["merge-base", "--is-ancestor", "--end-of-options", upstream, baseRef])
        if merged.status == 1 { return (true, false) }
        try Self.requireSuccess(merged)
        // A branch pushed before its first own commit has its upstream at the commit it started from, which
        // is trivially in the base. Unknown start (no reflog) is not merged.
        guard let branch = entry.branch, let start = try await creationPoint(path, branch: branch) else {
            return (true, false)
        }
        let tip = try await runChecked(
            .directory(path), ["rev-parse", "--verify", "--quiet", "--end-of-options", upstream])
        return (true, tip.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) != start)
    }

    /// The commit the branch was created at: the oldest entry of its reflog. Nil when the reflog is missing
    /// or cannot be read.
    private func creationPoint(_ path: String, branch: String) async throws -> String? {
        let result = try await gitIn(
            path, ["reflog", "show", "--format=%H", "--end-of-options", "refs/heads/" + branch, "--"])
        guard result.status == 0 else { return nil }
        let oldest = result.stdoutString.split(whereSeparator: \.isNewline).last.map(String.init)
        return oldest?.isEmpty == false ? oldest : nil
    }

    /// `git config --get` exits 1 for a missing key; other failures throw.
    private func configValue(_ path: String, _ key: String) async throws -> String? {
        let result = try await gitIn(path, ["config", "--get", "--end-of-options", key])
        if result.status == 1 { return nil }
        try Self.requireSuccess(result)
        return result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func tracksConfiguredRemote(_ path: String, branch: String) async throws -> Bool {
        guard let remote = try await configValue(path, "branch.\(branch).remote"), remote != ".",
            try await configValue(path, "branch.\(branch).merge") != nil
        else { return false }
        return try await configValue(path, "remote.\(remote).url") != nil
    }

    private func unpushedCommits(_ path: String, localBaseBranch: String?) async throws -> [CommitSummary] {
        guard try await hasCommits(path) else { return [] }
        // HEAD minus every remote branch and the local base branch. The pseudo-option `--remotes` must come before
        // `--end-of-options`, hence `--not --remotes --not` (negate, then back) ahead of the plain revisions.
        var args = ["log", "--format=%H%x1f%s", "--not", "--remotes", "--not", "--end-of-options", "HEAD"]
        if let localBaseBranch { args.append("^refs/heads/" + localBaseBranch) }
        args.append("--")  // a top-level file or directory named like a ref must not be ambiguous
        let result = try await runChecked(.directory(path), args)
        return result.stdoutString.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            return CommitSummary(sha: String(parts[0]), subject: String(parts[1]))
        }
    }

    /// An unborn branch has no HEAD commit; `rev-parse --verify -q` exits 1 then.
    private func hasCommits(_ path: String) async throws -> Bool {
        let result = try await gitIn(path, ["rev-parse", "--verify", "--quiet", "HEAD"])
        if result.status == 1 { return false }
        try Self.requireSuccess(result)
        return true
    }

    /// The latest of: the HEAD commit date, the mtime of `index`, and the mtime of the HEAD reflog.
    public func lastActivity(worktree: URL) async throws -> Date {
        let path = worktree.path(percentEncoded: false)
        var latest = Date.distantPast
        if try await hasCommits(path) {
            let result = try await runChecked(
                .directory(path), ["log", "-1", "--format=%ct", "--end-of-options", "HEAD", "--"])
            if let seconds = TimeInterval(result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)) {
                latest = Date(timeIntervalSince1970: seconds)
            }
        }
        let gitDir = try await runChecked(.directory(path), ["rev-parse", "--absolute-git-dir"])
        let dir = URL(
            filePath: gitDir.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines),
            directoryHint: .isDirectory)
        for name in ["index", "logs/HEAD"] {
            if let date = Self.modificationDate(dir.appending(path: name, directoryHint: .notDirectory)),
                date > latest
            {
                latest = date
            }
        }
        return latest
    }

    /// For a detached HEAD: is the commit contained in a branch, remote branch or tag?
    /// A worktree on a branch is trivially reachable.
    private func detachedReachable(_ path: String, entry: GitWorktreeEntry) async throws -> Bool {
        guard entry.isDetached, let head = entry.head else { return true }
        // Not an object id: nothing can be shown to hold it, so it counts as unreachable (and the pin refuses it).
        guard Self.isObjectID(head) else { return false }
        let result = try await runChecked(
            .directory(path),
            ["for-each-ref", "--contains=" + head, "--count=1", "--format=%(refname)", "--end-of-options",
             "refs/heads", "refs/remotes", "refs/tags"])
        return !result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func modificationDate(_ url: URL) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        return attributes?[.modificationDate] as? Date
    }
}

/// `realpath` form when the directory exists, otherwise the plain normalized path.
private func canonicalDirectoryURL(_ url: URL) -> URL {
    let path = url.path(percentEncoded: false)
    if let real = realpath(path, nil) {
        defer { free(real) }
        return normalizedPath(String(cString: real))
    }
    return normalizedPath(path)
}
