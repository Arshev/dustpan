import Foundation

public struct WorktreeItem: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case registered(WorktreeFacts, baseRef: String?, localBaseBranch: String?)
        case unknownToGit
    }

    /// `realpath` of the directory (the git-reported path when the directory is missing).
    public var id: URL
    /// Folder name of the main worktree (a bare repository: its name without ".git"); for a directory
    /// unknown to git, the directory's own name.
    public var repoName: String
    public var kind: Kind
    public var size: Int64
    /// The pull request matched to this worktree's branch and tip; nil when none matched.
    public var pr: MatchedPR?
    public var verdict: WorktreeVerdict
}

public struct WorktreeScanReport: Equatable, Sendable {
    public var items: [WorktreeItem]
    public var prCheck: PRCheckStatus
    /// "git" when git was not found; the report is then empty.
    public var missingTool: String?
    /// The oldest `FETCH_HEAD` modification date among the repositories.
    public var remoteRefsFetchedAt: Date?
    /// The in-use probe failed: every worktree is treated as in use, so nothing is preselected.
    public var usageCheckFailed: Bool
    /// Canonical paths of repositories (common git dirs) that failed entirely and of single worktrees
    /// that were skipped. A repository with no linked worktrees is not a failure.
    public var skipped: [String]

    public init(
        items: [WorktreeItem] = [], prCheck: PRCheckStatus = .checked, missingTool: String? = nil,
        remoteRefsFetchedAt: Date? = nil, usageCheckFailed: Bool = false, skipped: [String] = []
    ) {
        self.items = items
        self.prCheck = prCheck
        self.missingTool = missingTool
        self.remoteRefsFetchedAt = remoteRefsFetchedAt
        self.usageCheckFailed = usageCheckFailed
        self.skipped = skipped
    }
}

/// Composes repository discovery, git facts, PR states, disk usage and the rules into one report.
public struct WorktreeScanService: Sendable {
    private static let maxConcurrentRepositories = 4

    private let tools: ToolLocator
    private let runner: CommandRunning
    private let usage: UsageProbing
    private let sizer: SizeCalculator
    private let policy: WorktreePolicy
    private let checkPullRequests: Bool
    private let now: @Sendable () -> Date

    public init(
        tools: ToolLocator, runner: CommandRunning, usage: UsageProbing, sizer: SizeCalculator,
        policy: WorktreePolicy, checkPullRequests: Bool, now: @escaping @Sendable () -> Date
    ) {
        self.tools = tools
        self.runner = runner
        self.usage = usage
        self.sizer = sizer
        self.policy = policy
        self.checkPullRequests = checkPullRequests
        self.now = now
    }

    private struct RepoOutcome: Sendable {
        var items: [WorktreeItem] = []
        var prStatus: PRCheckStatus = .checked
        var fetchedAt: Date?
        var skipped: [String] = []
    }

    public func scan(roots: [URL]) async -> WorktreeScanReport {
        guard let gitURL = tools.find("git") else {
            return WorktreeScanReport(
                prCheck: checkPullRequests ? .checked : .disabled, missingTool: "git")
        }
        let found = await offPool { RepoScanner().scan(roots: roots) }

        // One probe per scan; a failure is the fail-safe direction: everything counts as in use.
        let inUse: Set<String>?
        do { inUse = try await usage.pathsInUse() } catch { inUse = nil }

        let ghURL = checkPullRequests ? tools.find("gh") : nil
        let git = GitClient(runner: runner, git: gitURL)
        let commonDirs = found.commonGitDirs

        var outcomes = [Int: RepoOutcome]()
        await withTaskGroup(of: (Int, RepoOutcome?).self) { group in
            var next = 0
            func startNext() {
                guard next < commonDirs.count else { return }
                let index = next
                next += 1
                group.addTask {
                    (index, await scanRepository(
                        commonDirs[index], git: git, gitURL: gitURL, gh: ghURL, inUse: inUse,
                        liveRecords: found.liveWorktreeRecords))
                }
            }
            for _ in 0..<Self.maxConcurrentRepositories { startNext() }
            while let (index, outcome) = await group.next() {
                if let outcome { outcomes[index] = outcome }
                startNext()
            }
        }

        var items: [WorktreeItem] = []
        var prStatus: PRCheckStatus = .checked
        var fetchedAt: Date?
        var skipped: [String] = []
        for index in 0..<commonDirs.count {
            guard let outcome = outcomes[index] else {
                skipped.append(commonDirs[index].path(percentEncoded: false))
                continue
            }
            items += outcome.items
            skipped += outcome.skipped
            if prStatus == .checked, outcome.prStatus != .checked { prStatus = outcome.prStatus }
            if let date = outcome.fetchedAt { fetchedAt = min(fetchedAt ?? date, date) }
        }
        for dir in found.unknownToGitDirs {
            items.append(
                WorktreeItem(
                    id: dir, repoName: dir.lastPathComponent, kind: .unknownToGit,
                    size: await size(of: dir), pr: nil,
                    verdict: evaluateUnknownToGit(inUse: inUse.map { isInUse(dir, inUse: $0) } ?? true)))
        }
        items.sort {
            $0.repoName != $1.repoName
                ? $0.repoName.localizedStandardCompare($1.repoName) == .orderedAscending
                : ($0.size != $1.size ? $0.size > $1.size : $0.id.path < $1.id.path)
        }

        let prCheck: PRCheckStatus =
            !checkPullRequests ? .disabled : (ghURL == nil ? .ghMissing : prStatus)
        return WorktreeScanReport(
            items: items, prCheck: prCheck, missingTool: nil, remoteRefsFetchedAt: fetchedAt,
            usageCheckFailed: inUse == nil, skipped: skipped)
    }

    /// nil when the repository cannot be read: its items are skipped, other repositories are unaffected.
    private func scanRepository(
        _ commonDir: URL, git: GitClient, gitURL: URL, gh: URL?, inUse: Set<String>?, liveRecords: Set<String>
    ) async -> RepoOutcome? {
        do {
            let entries = try await git.worktrees(commonGitDir: commonDir)
            guard let main = entries.first else { return nil }
            let baseRef = try await git.baseRef(commonGitDir: commonDir)
            let localBase = try await git.localBaseBranch(commonGitDir: commonDir)
            let linked = entries.filter { !$0.isMain }

            var outcome = RepoOutcome()
            var prStates: [String: PullRequestInfo] = [:]
            if let gh, !linked.isEmpty {
                let answer = await GitHubPRClient(runner: runner, gh: gh).states(repoDir: main.path)
                prStates = answer.states
                outcome.prStatus = answer.status
            }
            let repoName = Self.repoName(of: main)
            let at = now()
            for entry in linked {
                // One failing worktree is skipped and reported; its siblings are unaffected.
                guard
                    let rawFacts = try? await git.facts(
                        for: entry, commonGitDir: commonDir, baseRef: baseRef, localBaseBranch: localBase)
                else {
                    outcome.skipped.append(
                        (canonicalURL(entry.path) ?? entry.path).path(percentEncoded: false))
                    continue
                }
                if let date = rawFacts.remoteRefsFetchedAt {
                    outcome.fetchedAt = min(outcome.fetchedAt ?? date, date)
                }
                let id = canonicalURL(entry.path) ?? entry.path
                let pr = await matchedPR(for: rawFacts, states: prStates, git: gitURL)
                let facts = applyPRCoverage(rawFacts, pr: pr)
                let busy = inUse.map { isInUse(id, inUse: $0) } ?? true
                let moved =
                    entry.isPrunable && Self.isMovedOrOffline(entry, commonDir: commonDir, liveRecords: liveRecords)
                outcome.items.append(
                    WorktreeItem(
                        id: id, repoName: repoName,
                        kind: .registered(facts, baseRef: baseRef, localBaseBranch: localBase),
                        size: entry.isPrunable ? 0 : await size(of: id), pr: pr,
                        verdict: evaluate(
                            facts, pr: pr?.state, inUse: busy, now: at, policy: policy, movedOrOffline: moved)))
            }
            return outcome
        } catch {
            return nil
        }
    }

    /// A missing worktree directory whose record a live `.git` file found by the scan points to (the tree was
    /// moved), or that lies on a volume that is not mounted.
    private static func isMovedOrOffline(_ entry: GitWorktreeEntry, commonDir: URL, liveRecords: Set<String>) -> Bool {
        if isOnUnmountedVolume(entry.path.path(percentEncoded: false)) { return true }
        guard let record = try? missingRecord(of: entry.path, common: commonDir), let real = canonicalURL(record)
        else { return false }
        return liveRecords.contains(real.path(percentEncoded: false))
    }

    private static func repoName(of main: GitWorktreeEntry) -> String {
        let name = main.path.lastPathComponent
        return main.isBare && name.hasSuffix(".git") && name.count > 4 ? String(name.dropLast(4)) : name
    }

    /// A PR applies when it is open, or the local tip equals its head, or the tip is an ancestor of it.
    /// Branch names get reused; a merged PR for an unrelated earlier branch must not mark this one.
    private func matchedPR(
        for facts: WorktreeFacts, states: [String: PullRequestInfo], git: URL
    ) async -> MatchedPR? {
        let entry = facts.entry
        guard !entry.isDetached, let branch = entry.branch, let info = states[branch] else { return nil }
        let covers = await prHead(
            info.headOid, covers: entry.head, commonGitDir: facts.commonGitDir, runner: runner, git: git)
        if info.state != .open && !covers { return nil }
        return MatchedPR(state: info.state, headOid: info.headOid, coversTip: covers)
    }

    /// Runs the slow synchronous walk off the cooperative pool. A failure gives 0, not a dropped item.
    private func size(of url: URL) async -> Int64 {
        let sizer = sizer
        return await offPool { (try? sizer.allocatedSize(of: url)) ?? 0 }
    }

    /// Runs blocking synchronous work on a dispatch queue, bridged with a continuation.
    private func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }
}

/// True when `tip` is `headOid` or an ancestor of it. Unknown (no tip, the head not in the repository, git
/// failing) is false.
func prHead(
    _ headOid: String, covers tip: String?, commonGitDir: URL, runner: CommandRunning, git: URL
) async -> Bool {
    guard let tip else { return false }
    if tip == headOid { return true }
    let result = try? await runner.run(
        git,
        ["--git-dir=" + commonGitDir.path(percentEncoded: false), "merge-base", "--is-ancestor", tip, headOid])
    return result?.status == 0
}
