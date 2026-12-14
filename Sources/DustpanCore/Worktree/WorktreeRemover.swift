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
    /// The worktree gained unsaved work the user was not shown when confirming.
    case changedSinceConfirmation
}

/// The unsaved work the user was shown when confirming a removal.
public struct UnsavedSnapshot: Equatable, Sendable {
    public var dirtyFiles: Set<String>
    public var unpushedShas: Set<String>
    /// Canonical paths of the other repositories inside the tree.
    public var nestedRepos: Set<String>

    public init(dirtyFiles: Set<String>, unpushedShas: Set<String>, nestedRepos: Set<String> = []) {
        self.dirtyFiles = dirtyFiles
        self.unpushedShas = unpushedShas
        self.nestedRepos = nestedRepos
    }

    public init(_ facts: WorktreeFacts) {
        self.init(
            dirtyFiles: Set(facts.dirtyFiles), unpushedShas: Set(facts.unpushedCommits.map(\.sha)),
            nestedRepos: Set(facts.nestedRepos))
    }

    /// True when `facts` hold a dirty file, an unpushed commit or a nested repository not in this snapshot.
    func isExceeded(by facts: WorktreeFacts) -> Bool {
        !Set(facts.dirtyFiles).isSubset(of: dirtyFiles)
            || !Set(facts.unpushedCommits.map(\.sha)).isSubset(of: unpushedShas)
            || !Set(facts.nestedRepos).isSubset(of: nestedRepos)
    }
}

public struct RemovalOutcome: Equatable, Sendable {
    public var trashedTo: URL?
    public var pruned: Bool
    public var branchDeleted: String?
    public var branchKept: String?
    /// Ref that keeps the commit of a detached worktree that no branch contained.
    public var keptRef: String?
    /// Failures after the directory was trashed; the removal itself still happened.
    public var problems: [String]
    /// Canonical paths of the other repositories that went to the Trash inside the directory.
    public var nestedRepos: [String] = []

    public init(
        trashedTo: URL? = nil, pruned: Bool = false, branchDeleted: String? = nil, branchKept: String? = nil,
        keptRef: String? = nil, problems: [String] = []
    ) {
        self.trashedTo = trashedTo
        self.pruned = pruned
        self.branchDeleted = branchDeleted
        self.branchKept = branchKept
        self.keptRef = keptRef
        self.problems = problems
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

    /// - Parameter pr: the pull request matched to this worktree by the scan; whether its head still contains the
    ///   tip is checked again here.
    /// - Parameter shownUnsaved: the unsaved work the confirmation showed; a confirmed removal is refused when
    ///   the fresh facts hold more than that.
    public func remove(
        _ entry: GitWorktreeEntry, commonGitDir: URL, baseRef: String?, localBaseBranch: String?,
        pr: MatchedPR?, confirmed: Bool, shownUnsaved: UnsavedSnapshot? = nil
    ) async throws -> RemovalOutcome {
        let common = canonicalURL(commonGitDir) ?? normalizedPath(commonGitDir.path(percentEncoded: false))
        // Scan data may be stale: re-read the list, the facts and the usage.
        let listed = try await git.worktrees(commonGitDir: common)
        let target = resolved(entry.path)
        guard let main = listed.first(where: \.isMain),
            let fresh = listed.first(where: { resolved($0.path) == target })
        else { throw RemovalError.outsideObject }

        let rawFacts = try await git.facts(
            for: fresh, commonGitDir: common, baseRef: baseRef, localBaseBranch: localBaseBranch)
        // The tip may have moved since the scan: the PR applies only as the scan's matching would apply it now.
        let matched = await rematched(pr, tip: fresh.head, common: common)
        let facts = applyPRCoverage(rawFacts, pr: matched)
        let busy = isInUse(fresh.path, inUse: try await usage.pathsInUse())
        // A tree on a disk that is not connected only looks missing: pruning its record would break it.
        let offline = fresh.isPrunable && isOnUnmountedVolume(fresh.path.path(percentEncoded: false))
        let verdict = evaluate(
            facts, pr: matched?.state, inUse: busy, now: now(), policy: policy, movedOrOffline: offline)

        if verdict.action == .none { throw RemovalError.notDeletable(verdict.badges) }
        if verdict.requiresConfirmation && !confirmed { throw RemovalError.confirmationRequired }
        if confirmed, let shownUnsaved, shownUnsaved.isExceeded(by: facts) {
            throw RemovalError.changedSinceConfirmation
        }
        guard
            isOutsideProtectedObjects(
                target, main: resolved(main.path), commonGitDir: common,
                home: resolved(FileManager.default.homeDirectoryForCurrentUser))
        else { throw RemovalError.outsideObject }
        // A nested worktree, or another entry reaching the same directory through a symlink, must survive.
        let targetPath = target.path(percentEncoded: false)
        for other in listed where other.path != fresh.path {
            let o = resolved(other.path).path(percentEncoded: false)
            if o == targetPath || o.hasPrefix(targetPath + "/") { throw RemovalError.outsideObject }
        }

        // Resolve the selected worktree's own record before touching anything.
        let record: URL
        switch verdict.action {
        case .trashAndPrune: record = try liveRecord(of: target, common: common)
        case .pruneOnly: record = try missingRecord(of: fresh.path, common: common)
        case .trashOnly, .none: throw RemovalError.notDeletable(verdict.badges)
        }

        var outcome = RemovalOutcome()
        let gitDir = GitLocation.gitDir(common)
        // A detached commit no branch holds lives only in this record: pin it before anything moves.
        if fresh.isDetached, !facts.detachedCommitReachable, let head = fresh.head {
            outcome.keptRef = try await pin(head, id: record.lastPathComponent, gitDir: gitDir)
        }
        if verdict.action == .trashAndPrune {
            outcome.trashedTo = try trash.trash(target)
            outcome.nestedRepos = facts.nestedRepos
        }

        // From here the directory is gone: report failures instead of throwing.
        var recordTrashed = false
        do {
            _ = try trash.trash(record)
            recordTrashed = true
        } catch {
            outcome.problems.append("worktree record: \(describe(error))")
        }
        do {
            let after = try await git.worktrees(commonGitDir: common)
            outcome.pruned = recordTrashed && !after.contains { resolved($0.path) == target }
        } catch {
            outcome.problems.append("worktree list: \(describe(error))")
        }

        guard let branch = fresh.branch else { return outcome }
        outcome.branchKept = branch
        if verdict.deletesBranch && outcome.pruned, let tip = fresh.head, GitClient.isObjectID(tip) {
            // Deletes only while the tip is still the evaluated commit. Names from the repository go after
            // `--end-of-options`, always under `refs/heads/` or `branch.`.
            do {
                _ = try await git.runChecked(
                    gitDir, ["update-ref", "-d", "--end-of-options", "refs/heads/" + branch, tip])
                outcome.branchDeleted = branch
                outcome.branchKept = nil
                // A future branch of the same name must not inherit this one's upstream.
                // LC_ALL=C: the stderr check below matches English messages.
                let cfg = try await git.run(
                    gitDir, ["config", "--remove-section", "--end-of-options", "branch." + branch],
                    env: ["LC_ALL": "C"])
                let err = String(decoding: cfg.stderr, as: UTF8.self)
                if cfg.status != 0 && !err.contains("no such section") {
                    outcome.problems.append(
                        "branch config \(branch): \(err.split(whereSeparator: \.isNewline).first.map(String.init) ?? "git failed")"
                    )
                }
            } catch {
                outcome.problems.append("branch \(branch): \(describe(error))")
            }
        }
        return outcome
    }

    /// `pr` with `coversTip` checked against the fresh tip; a merged or closed PR whose head no longer contains
    /// the tip does not apply (as in the scan's matching).
    private func rematched(_ pr: MatchedPR?, tip: String?, common: URL) async -> MatchedPR? {
        guard var pr else { return nil }
        pr.coversTip = await git.prHead(pr.headOid, covers: tip, commonGitDir: common)
        return pr.state == .open || pr.coversTip ? pr : nil
    }

    /// Pins `sha` under a name no earlier pin can have: create-only, `-2`, `-3`... on a clash.
    private func pin(_ sha: String, id: String, gitDir: GitLocation) async throws -> String {
        guard GitClient.isObjectID(sha) else { throw RemovalError.outsideObject }
        let base = "refs/dustpan/kept/\(id)-\(sha.prefix(12))"
        let zero = String(repeating: "0", count: sha.count)
        for n in 1...1000 {
            let ref = n == 1 ? base : "\(base)-\(n)"
            let made = try await git.run(gitDir, ["update-ref", "--end-of-options", ref, sha, zero])
            if made.status == 0 { return ref }
            let there = try await git.run(gitDir, ["rev-parse", "--verify", "-q", "--end-of-options", ref])
            if there.status == 0 && there.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == sha {
                return ref
            }
        }
        throw RemovalError.outsideObject
    }

    /// A directory git does not know about: Trash only, always confirmed.
    public func removeUnknownToGit(_ dir: URL, confirmed: Bool) async throws -> RemovalOutcome {
        guard let target = canonicalURL(dir) else { throw RemovalError.outsideObject }
        let home = resolved(FileManager.default.homeDirectoryForCurrentUser)
        guard isOutsideProtectedObjects(target, main: nil, commonGitDir: nil, home: home),
            !hasLiveGitLink(target), nestedRepositories(in: target, skipping: []) == []
        else { throw RemovalError.outsideObject }
        // Re-probe right before acting; a failed probe counts as in use.
        let busy = (try? await usage.pathsInUse()).map { isInUse(target, inUse: $0) } ?? true
        if busy { throw RemovalError.notDeletable([.unknownToGit, .inUse]) }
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

private func describe(_ error: Error) -> String {
    if case ProcessError.nonZeroExit(_, let stderr) = error {
        let line = stderr.split(whereSeparator: \.isNewline).first.map(String.init)
        return line ?? "git failed"
    }
    return String(describing: error)
}

private func fileText(_ url: URL) -> String? {
    (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// `<common>/worktrees/<id>` of a live worktree, proven by the link in both directions.
private func liveRecord(of target: URL, common: URL) throws -> URL {
    let link = target.appending(path: ".git", directoryHint: .notDirectory)
    guard let text = fileText(link), text.hasPrefix("gitdir:") else { throw RemovalError.outsideObject }
    let path = absolutePath(String(text.dropFirst("gitdir:".count)).trimmingCharacters(in: .whitespaces), base: target)
    guard let record = canonicalURL(URL(filePath: path)),
        let worktrees = canonicalURL(common.appending(path: "worktrees", directoryHint: .isDirectory)),
        normalizedPath(record.deletingLastPathComponent().path(percentEncoded: false)) == worktrees,
        let back = fileText(record.appending(path: "gitdir", directoryHint: .notDirectory)),
        canonicalURL(URL(filePath: absolutePath(back, base: record))) == canonicalURL(link)
    else { throw RemovalError.outsideObject }
    return record
}

/// The one record whose `gitdir` names `<path>/.git`, for a worktree whose directory is gone.
func missingRecord(of path: URL, common: URL) throws -> URL {
    let root = common.appending(path: "worktrees", directoryHint: .isDirectory)
    let wanted = path.path(percentEncoded: false) + "/.git"
    let ids = (try? FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false))) ?? []
    let matches = ids.compactMap { id -> URL? in
        let dir = root.appending(path: id, directoryHint: .isDirectory)
        guard let text = fileText(dir.appending(path: "gitdir", directoryHint: .notDirectory)) else { return nil }
        return absolutePath(text, base: dir) == wanted ? dir : nil
    }
    guard matches.count == 1, let record = matches.first else { throw RemovalError.outsideObject }
    return record
}

/// An absolute path as is; a relative one (`worktree.useRelativePaths`) resolved lexically against `base`.
private func absolutePath(_ path: String, base: URL) -> String {
    if path.hasPrefix("/") { return path }
    return URL(filePath: base.path(percentEncoded: false) + "/" + path).standardizedFileURL
        .path(percentEncoded: false)
}
