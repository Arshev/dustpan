import Foundation

public enum PRState: String, Sendable, Codable { case open, merged, closed }

/// The pull request matched to a worktree's branch.
public struct MatchedPR: Equatable, Sendable {
    public var state: PRState
    public var headOid: String
    /// The local tip is the PR head or an ancestor of it: the branch's commits are on the server
    /// (`refs/pull/N/head`) even after the PR branch was deleted.
    public var coversTip: Bool

    public init(state: PRState, headOid: String, coversTip: Bool) {
        self.state = state
        self.headOid = headOid
        self.coversTip = coversTip
    }
}

/// A merged PR whose head contains the tip: its commits are on the server and in the base, so none of them is
/// unpushed (a squash merge leaves them on no remote branch). Pure.
public func applyPRCoverage(_ facts: WorktreeFacts, pr: MatchedPR?) -> WorktreeFacts {
    guard let pr, pr.state == .merged, pr.coversTip else { return facts }
    var covered = facts
    covered.unpushedCommits = []
    return covered
}

public enum WorktreeBadge: Hashable, Sendable {
    case merged, prMerged, prClosed, prOpen, stale(days: Int), unsavedWork, inUse, detached, locked
    case missingDirectory, unknownToGit
    /// Other repositories live inside the tree and would go to the Trash with it.
    case containsRepos
    /// The directory git remembers is missing, but the tree was moved (its `.git` still points to the record) or
    /// sits on a disk that is not mounted: pruning the record would break it.
    case movedOrOffline
}

public enum WorktreeAction: Equatable, Sendable { case trashAndPrune, pruneOnly, trashOnly, none }

public struct WorktreeVerdict: Equatable, Sendable {
    public var badges: Set<WorktreeBadge>
    public var preselected: Bool
    public var action: WorktreeAction
    public var requiresConfirmation: Bool
    /// Only a merged branch with no unpushed commits is deleted: unpushed commits live nowhere else.
    public var deletesBranch: Bool

    public init(
        badges: Set<WorktreeBadge> = [], preselected: Bool = false, action: WorktreeAction = .none,
        requiresConfirmation: Bool = false, deletesBranch: Bool = false
    ) {
        self.badges = badges
        self.preselected = preselected
        self.action = action
        self.requiresConfirmation = requiresConfirmation
        self.deletesBranch = deletesBranch
    }
}

public struct WorktreePolicy: Sendable {
    public private(set) var staleAfterDays: Int = 14
    /// At least 1: a threshold of 0 would call every worktree stale.
    public init(staleAfterDays: Int = 14) { self.staleAfterDays = max(1, staleAfterDays) }
}

/// Whole calendar days from `date` to `now` (0 for today and for a future date, 1 for yesterday).
public func calendarDaysSince(_ date: Date, now: Date, calendar: Calendar = .current) -> Int {
    let days = calendar.dateComponents(
        [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)
    ).day ?? 0
    return max(0, days)
}

/// Decides badges, preselection, action and confirmation for one worktree. Pure: no git, no filesystem.
/// - Parameter movedOrOffline: for an entry whose directory is missing: the tree was found elsewhere or its
///   volume is not mounted.
public func evaluate(
    _ f: WorktreeFacts, pr: PRState?, inUse: Bool, now: Date, policy: WorktreePolicy, movedOrOffline: Bool = false
) -> WorktreeVerdict {
    let entry = f.entry
    // The main (and bare) entry is never removable.
    if entry.isMain || entry.isBare { return WorktreeVerdict() }

    var badges: Set<WorktreeBadge> = []
    if entry.isLocked { badges.insert(.locked) }
    if inUse { badges.insert(.inUse) }
    let blocked = entry.isLocked || inUse

    // A prunable entry has no directory, so its facts are "unknown", not "clean and old":
    // no merged/stale/unsaved rule may run on them.
    if entry.isPrunable {
        if movedOrOffline {
            badges.insert(.movedOrOffline)
            return WorktreeVerdict(badges: badges, preselected: false, action: .none)
        }
        badges.insert(.missingDirectory)
        // Pruning drops the admin HEAD and its reflog, the last root of a detached local-only commit;
        // for a prunable entry reachability is unknown.
        let detachedUnknown = entry.isDetached
        if detachedUnknown { badges.insert(.detached) }
        return WorktreeVerdict(
            badges: badges, preselected: !blocked && !detachedUnknown, action: blocked ? .none : .pruneOnly,
            requiresConfirmation: !blocked && detachedUnknown)
    }

    let unsaved = !f.dirtyFiles.isEmpty || !f.unpushedCommits.isEmpty
    let merged = f.hasUpstream && f.upstreamMergedIntoBase && !f.isOnBaseBranch
    let idleDays = Int(now.timeIntervalSince(f.lastActivity) / 86_400)
    let stale = idleDays >= policy.staleAfterDays
    let unreachable = entry.isDetached && !f.detachedCommitReachable
    // Their unsaved work and unpushed commits are invisible to this tree's git: never chosen silently.
    let holdsRepos = !f.nestedRepos.isEmpty

    if unsaved { badges.insert(.unsavedWork) }
    if merged { badges.insert(.merged) }
    if stale { badges.insert(.stale(days: idleDays)) }
    if entry.isDetached { badges.insert(.detached) }
    if holdsRepos { badges.insert(.containsRepos) }
    switch pr {
    case .merged: badges.insert(.prMerged)
    case .closed: badges.insert(.prClosed)
    case .open: badges.insert(.prOpen)
    case nil: break
    }

    if blocked {
        return WorktreeVerdict(badges: badges, preselected: false, action: .none)
    }
    let preselected =
        !unsaved && !unreachable && !holdsRepos && (merged || pr == .merged || pr == .closed || stale)
    let deletesBranch =
        entry.branch != nil && !f.isOnBaseBranch && (merged || pr == .merged)
        && f.unpushedCommits.isEmpty
    return WorktreeVerdict(
        badges: badges, preselected: preselected, action: .trashAndPrune,
        requiresConfirmation: unsaved || unreachable || holdsRepos, deletesBranch: deletesBranch)
}

/// A directory git does not know about: only the Trash action, always confirmed.
/// A directory in use (an orphaned tree is where a forgotten dev server runs) offers no action at all.
public func evaluateUnknownToGit(inUse: Bool) -> WorktreeVerdict {
    if inUse { return WorktreeVerdict(badges: [.unknownToGit, .inUse], action: .none) }
    return WorktreeVerdict(badges: [.unknownToGit], action: .trashOnly, requiresConfirmation: true)
}
