import Foundation

public protocol Trashing: Sendable {
    /// Moves `url` to the Trash and returns where it ended up, when known.
    func trash(_ url: URL) throws -> URL?
}

public struct FileManagerTrash: Trashing {
    public init() {}

    public func trash(_ url: URL) throws -> URL? {
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
    }
}

public enum RemovalError: Error, Equatable {
    case notDeletable(Set<WorktreeBadge>)
    case confirmationRequired
    case outsideObject
}

public struct RemovalOutcome: Equatable, Sendable {
    public var trashedTo: URL?
    public var pruned: Bool
    public var branchDeleted: String?
    public var branchKept: String?

    public init(
        trashedTo: URL? = nil, pruned: Bool = false, branchDeleted: String? = nil, branchKept: String? = nil
    ) {
        self.trashedTo = trashedTo
        self.pruned = pruned
        self.branchDeleted = branchDeleted
        self.branchKept = branchKept
    }
}

/// Removes one git worktree without losing commits: the directory goes to the Trash, then git forgets it,
/// then the branch is deleted only when the verdict says it is fully merged and pushed.
/// Everything is re-read right before acting; `--force` is never used.
public struct WorktreeRemover: Sendable {
    private let git: GitClient
    private let usage: UsageProbing
    private let trash: Trashing
    private let policy: WorktreePolicy
    private let now: @Sendable () -> Date

    public init(
        git: GitClient, usage: UsageProbing, trash: Trashing, policy: WorktreePolicy,
        now: @escaping @Sendable () -> Date
    ) {
        self.git = git
        self.usage = usage
        self.trash = trash
        self.policy = policy
        self.now = now
    }

    /// - Parameter pr: the pull request state already matched to this worktree by the caller.
    public func remove(
        _ entry: GitWorktreeEntry, commonGitDir: URL, baseRef: String?, localBaseBranch: String?,
        pr: PRState?, confirmed: Bool
    ) async throws -> RemovalOutcome {
        let common = canonicalURL(commonGitDir) ?? normalizedPath(commonGitDir.path(percentEncoded: false))
        // Scan data may be stale: re-read the list, the facts and the usage.
        let listed = try await git.worktrees(commonGitDir: common)
        let target = resolved(entry.path)
        guard let main = listed.first(where: \.isMain),
            let fresh = listed.first(where: { resolved($0.path) == target })
        else { throw RemovalError.outsideObject }

        let facts = try await git.facts(
            for: fresh, commonGitDir: common, baseRef: baseRef, localBaseBranch: localBaseBranch)
        let busy = isInUse(fresh.path, inUse: try await usage.pathsInUse())
        let verdict = evaluate(facts, pr: pr, inUse: busy, now: now(), policy: policy)

        if verdict.action == .none { throw RemovalError.notDeletable(verdict.badges) }
        if verdict.requiresConfirmation && !confirmed { throw RemovalError.confirmationRequired }
        guard
            isOutsideProtectedObjects(
                target, main: resolved(main.path), commonGitDir: common,
                home: resolved(FileManager.default.homeDirectoryForCurrentUser))
        else { throw RemovalError.outsideObject }

        var outcome = RemovalOutcome()
        switch verdict.action {
        case .trashAndPrune:
            outcome.trashedTo = try trash.trash(target)
        case .pruneOnly:
            break
        case .trashOnly, .none:
            throw RemovalError.notDeletable(verdict.badges)
        }

        let gitDir = "--git-dir=" + common.path(percentEncoded: false)
        _ = try await git.runner.runChecked(git.git, [gitDir, "worktree", "prune"])
        // `prune` forgets every missing worktree; the selected one must be among them.
        let after = try await git.worktrees(commonGitDir: common)
        outcome.pruned = !after.contains { resolved($0.path) == target }

        guard let branch = fresh.branch else { return outcome }
        if verdict.deletesBranch && outcome.pruned {
            let result = try await git.runner.run(git.git, [gitDir, "branch", "-D", "--", branch])
            if result.status == 0 {
                outcome.branchDeleted = branch
                return outcome
            }
        }
        outcome.branchKept = branch
        return outcome
    }

    /// A directory git does not know about: Trash only, always confirmed.
    public func removeUnknownToGit(_ dir: URL, confirmed: Bool) async throws -> RemovalOutcome {
        guard let target = canonicalURL(dir) else { throw RemovalError.outsideObject }
        let home = resolved(FileManager.default.homeDirectoryForCurrentUser)
        guard isOutsideProtectedObjects(target, main: nil, commonGitDir: nil, home: home),
            !hasLiveGitLink(target)
        else { throw RemovalError.outsideObject }
        guard confirmed else { throw RemovalError.confirmationRequired }
        return RemovalOutcome(trashedTo: try trash.trash(target))
    }
}

/// realpath when the path exists; otherwise the realpath of its parent plus the last component.
private func resolved(_ url: URL) -> URL {
    if let real = canonicalURL(url) { return real }
    let path = normalizedPath(url.path(percentEncoded: false))
    let parent = path.deletingLastPathComponent()
    guard let realParent = canonicalURL(parent) else { return path }
    return normalizedPath(realParent.path(percentEncoded: false) + "/" + path.lastPathComponent)
}

/// False when `target` is "/", the home directory or one of its ancestors, the main worktree or one of its
/// ancestors, or the common git dir (or inside it, or one of its ancestors). All paths are canonical.
func isOutsideProtectedObjects(_ target: URL, main: URL?, commonGitDir: URL?, home: URL) -> Bool {
    let t = target.path(percentEncoded: false)
    if t == "/" { return false }
    func isSameOrAncestor(of other: URL) -> Bool {
        let o = other.path(percentEncoded: false)
        return o == t || o.hasPrefix(t + "/")
    }
    if isSameOrAncestor(of: home) { return false }
    if let main, isSameOrAncestor(of: main) { return false }
    if let commonGitDir {
        if isSameOrAncestor(of: commonGitDir) { return false }
        if t.hasPrefix(commonGitDir.path(percentEncoded: false) + "/") { return false }
    }
    return true
}

/// True when `dir/.git` is a working link git would still honour: a `.git` directory with a HEAD, or a
/// `.git` file whose `gitdir:` target exists.
private func hasLiveGitLink(_ dir: URL) -> Bool {
    let link = dir.appending(path: ".git", directoryHint: .notDirectory)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: link.path(percentEncoded: false), isDirectory: &isDir) else {
        return false
    }
    if isDir.boolValue {
        return FileManager.default.fileExists(atPath: link.appending(path: "HEAD").path(percentEncoded: false))
    }
    guard let text = try? String(contentsOf: link, encoding: .utf8), text.hasPrefix("gitdir:") else {
        return false
    }
    var path = String(text.dropFirst("gitdir:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
    if !path.hasPrefix("/") { path = dir.path(percentEncoded: false) + "/" + path }
    return FileManager.default.fileExists(atPath: path)
}
