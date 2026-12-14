import Foundation

@testable import DustpanCore

/// Synthetic worktrees with verdicts from the real rules. Paths are never touched: no git, no disk.
enum Fixture {
    /// A fixed "now" (2027-01-15) so ages and badges do not depend on the day the tests run.
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let root = "/tmp/dustpan-app-fixture"

    static func url(_ name: String) -> URL { URL(filePath: "\(root)/\(name)", directoryHint: .notDirectory) }

    static func facts(
        _ name: String, branch: String? = nil, daysIdle: Double = 2, upstreamMerged: Bool = false,
        dirty: [String] = [], unpushed: [CommitSummary] = [], nested: [String] = [], detached: Bool = false,
        reachable: Bool = true, prunable: Bool = false, fetchedDaysAgo: Double? = 1
    ) -> WorktreeFacts {
        WorktreeFacts(
            entry: GitWorktreeEntry(
                path: url(name), head: "0123456789abcdef0123456789abcdef01234567",
                branch: detached ? nil : (branch ?? name), isDetached: detached, isPrunable: prunable),
            commonGitDir: URL(filePath: "\(root)/shop/.git", directoryHint: .isDirectory),
            hasUpstream: upstreamMerged, upstreamMergedIntoBase: upstreamMerged, isOnBaseBranch: false,
            detachedCommitReachable: reachable && !prunable, dirtyFiles: dirty, unpushedCommits: unpushed,
            lastActivity: prunable ? .distantPast : now.addingTimeInterval(-daysIdle * 86_400),
            remoteRefsFetchedAt: fetchedDaysAgo.map { now.addingTimeInterval(-$0 * 86_400) },
            nestedRepos: nested)
    }

    static func registered(
        _ facts: WorktreeFacts, repo: String = "shop", size: Int64, pr: PRState? = nil, inUse: Bool = false,
        movedOrOffline: Bool = false
    ) -> WorktreeItem {
        WorktreeItem(
            id: facts.entry.path, repoName: repo,
            kind: .registered(facts, baseRef: "origin/main", localBaseBranch: "main"), size: size,
            pr: pr.map { MatchedPR(state: $0, headOid: facts.entry.head ?? "", coversTip: true) },
            verdict: evaluate(
                facts, pr: pr, inUse: inUse, now: now, policy: WorktreePolicy(), movedOrOffline: movedOrOffline))
    }

    static func unknownToGit(_ name: String, size: Int64, inUse: Bool = false) -> WorktreeItem {
        WorktreeItem(
            id: url(name), repoName: name, kind: .unknownToGit, size: size, pr: nil,
            verdict: evaluateUnknownToGit(inUse: inUse))
    }

    // MARK: The representative set

    /// Merged upstream, clean: preselected, no confirmation.
    static let merged = registered(facts("checkout-redesign", upstreamMerged: true), size: 312_000_000)
    /// Idle for a month, clean: preselected as stale.
    static let stale = registered(facts("spike-search", daysIdle: 31), size: 96_000_000)
    /// Recent and unmerged: selectable, not preselected, no confirmation.
    static let fresh = registered(facts("pricing-table", daysIdle: 0), size: 12_000_000)
    /// Unsaved files and unpushed commits: selectable, asks for confirmation.
    static let unsaved = registered(
        facts(
            "invoice-export", daysIdle: 3, dirty: ["Sources/Invoice.swift", "README.md"],
            unpushed: [
                CommitSummary(sha: "a1b2c3d4e5f6a7b8c9d0", subject: "Draft CSV export"),
                CommitSummary(sha: "0f9e8d7c6b5a49382716", subject: "Add totals row"),
            ]),
        size: 130_000_000)
    /// A running program uses it: no action, never selectable.
    static let inUse = registered(facts("dev-server", daysIdle: 40, upstreamMerged: true), size: 64_000_000, inUse: true)
    /// A folder git does not know: Trash only, always confirmed.
    static let unknown = unknownToGit("old-clone", size: 150_000_000)
    /// Other repositories live inside: confirmed, not preselected.
    static let containsRepos = registered(
        facts("vendor-sync", daysIdle: 20, nested: ["\(root)/vendor-sync/vendor/payments-sdk"]),
        size: 88_000_000)
    /// The directory is on a disk that is not connected: no action.
    static let movedOrOffline = registered(
        facts("archive-2025", prunable: true), size: 0, movedOrOffline: true)

    /// Sizes keep every total below 1 GB, so byte counts show no decimal separator (it follows the Mac's region).
    static let representative: [WorktreeItem] = [
        merged, stale, fresh, unsaved, inUse, unknown, containsRepos, movedOrOffline,
    ]

    static func report(_ items: [WorktreeItem], fetchedDaysAgo: Double? = 1) -> WorktreeScanReport {
        WorktreeScanReport(
            items: items, prCheck: .checked,
            remoteRefsFetchedAt: fetchedDaysAgo.map { now.addingTimeInterval(-$0 * 86_400) })
    }

    /// Every item removed cleanly to the Trash.
    static func removedAll(_ items: [WorktreeItem], freeBefore: Int64 = 10_000_000_000) -> CleanupReport {
        CleanupReport(
            results: items.map { CleanupResult(id: $0.id, outcome: RemovalOutcome(trashedTo: url(".Trash/x"), pruned: true)) },
            freeBefore: freeBefore, freeAfter: freeBefore + 1_000_000,
            trashedBytes: items.reduce(0) { $0 + $1.size })
    }
}
