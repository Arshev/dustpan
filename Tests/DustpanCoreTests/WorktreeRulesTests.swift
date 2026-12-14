import Foundation
import Testing

@testable import DustpanCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func facts(
    daysAgo: Double = 0, branch: String? = "feature-x", upstream: Bool = false, merged: Bool = false,
    dirty: [String] = [], unpushed: Int = 0, detached: Bool = false, reachable: Bool = true,
    locked: Bool = false, prunable: Bool = false, main: Bool = false, bare: Bool = false,
    onBase: Bool = false, lastActivity: Date? = nil, nested: [String] = []
) -> WorktreeFacts {
    WorktreeFacts(
        entry: GitWorktreeEntry(
            path: URL(filePath: "/tmp/dustpan-rules/feature-x", directoryHint: .isDirectory),
            head: "abc123", branch: detached ? nil : branch, isBare: bare, isDetached: detached,
            isLocked: locked, isPrunable: prunable, isMain: main),
        commonGitDir: URL(filePath: "/tmp/dustpan-rules/.git", directoryHint: .isDirectory),
        hasUpstream: upstream, upstreamMergedIntoBase: merged, isOnBaseBranch: onBase,
        // The real collector reports `false` (unknown) for prunable and bare entries.
        detachedCommitReachable: reachable && !prunable && !bare,
        dirtyFiles: dirty,
        unpushedCommits: (0..<unpushed).map { CommitSummary(sha: "sha\($0)", subject: "wip \($0)") },
        lastActivity: lastActivity ?? now.addingTimeInterval(-daysAgo * 86_400),
        remoteRefsFetchedAt: nil, nestedRepos: nested)
}

private struct Case: Sendable, CustomTestStringConvertible {
    var name: String
    var facts: WorktreeFacts
    var pr: PRState? = nil
    var inUse = false
    var policy = WorktreePolicy()
    var preselected: Bool? = nil
    var action: WorktreeAction? = nil
    var confirmation: Bool? = nil
    var deletesBranch: Bool? = nil
    var badges: Set<WorktreeBadge>? = nil
    var has: Set<WorktreeBadge> = []
    var lacks: Set<WorktreeBadge> = []
    var testDescription: String { name }
}

private let cases: [Case] = [
    Case(name: "fresh branch, no upstream, active today", facts: facts(), preselected: false, lacks: [.merged]),
    Case(
        name: "fresh branch, 20 days idle", facts: facts(daysAgo: 20), preselected: true,
        has: [.stale(days: 20)]),
    Case(
        name: "upstream merged, clean", facts: facts(upstream: true, merged: true), preselected: true,
        action: .trashAndPrune, confirmation: false, deletesBranch: true, has: [.merged]),
    Case(
        name: "PR closed, upstream not merged", facts: facts(upstream: true), pr: .closed,
        preselected: true, action: .trashAndPrune, confirmation: false, deletesBranch: false,
        has: [.prClosed]),
    Case(name: "PR merged (squash)", facts: facts(), pr: .merged, preselected: true,
        action: .trashAndPrune, confirmation: false, deletesBranch: true, has: [.prMerged]),
    Case(name: "PR open, active today", facts: facts(), pr: .open, preselected: false, has: [.prOpen]),
    Case(
        name: "dirty tree, 30 days", facts: facts(daysAgo: 30, dirty: ["a.txt"]), preselected: false,
        action: .trashAndPrune, confirmation: true, has: [.unsavedWork]),
    Case(
        name: "1 unpushed commit, upstream merged",
        facts: facts(upstream: true, merged: true, unpushed: 1), preselected: false, confirmation: true,
        deletesBranch: false, has: [.unsavedWork]),
    Case(
        name: "dirty tree, PR merged: branch still deletable only without unpushed",
        facts: facts(dirty: ["a.txt"]), pr: .merged, preselected: false, deletesBranch: true),
    Case(
        name: "unpushed commits, PR merged: branch kept", facts: facts(unpushed: 2), pr: .merged,
        preselected: false, deletesBranch: false),
    Case(
        name: "in use, 30 days", facts: facts(daysAgo: 30), inUse: true, preselected: false, action: WorktreeAction.none,
        deletesBranch: false, has: [.inUse, .stale(days: 30)]),
    Case(
        name: "locked, 30 days", facts: facts(daysAgo: 30, locked: true), preselected: false, action: WorktreeAction.none,
        deletesBranch: false, has: [.locked, .stale(days: 30)]),
    Case(
        name: "locked and merged", facts: facts(upstream: true, merged: true, locked: true),
        preselected: false, action: WorktreeAction.none, deletesBranch: false, has: [.locked, .merged]),
    Case(
        name: "prunable", facts: facts(prunable: true, lastActivity: .distantPast), preselected: true,
        action: .pruneOnly, confirmation: false, deletesBranch: false, badges: [.missingDirectory]),
    Case(
        name: "prunable and locked", facts: facts(locked: true, prunable: true, lastActivity: .distantPast),
        preselected: false, action: WorktreeAction.none, has: [.locked, .missingDirectory]),
    Case(
        name: "prunable and in use", facts: facts(prunable: true, lastActivity: .distantPast), inUse: true,
        preselected: false, action: WorktreeAction.none, has: [.inUse, .missingDirectory]),
    Case(
        name: "main", facts: facts(daysAgo: 90, upstream: true, merged: true, main: true), preselected: false,
        action: WorktreeAction.none, confirmation: false, deletesBranch: false, badges: []),
    Case(
        name: "bare", facts: facts(bare: true, lastActivity: .distantPast), preselected: false, action: WorktreeAction.none,
        confirmation: false, deletesBranch: false, badges: []),
    Case(
        name: "detached, unreachable commit, 30 days", facts: facts(daysAgo: 30, detached: true, reachable: false),
        preselected: false, confirmation: true, has: [.detached]),
    Case(
        name: "detached, reachable commit, 30 days", facts: facts(daysAgo: 30, detached: true, reachable: true),
        preselected: true, confirmation: false, deletesBranch: false, has: [.detached]),
    Case(
        name: "threshold 7, idle 10 days", facts: facts(daysAgo: 10), policy: WorktreePolicy(staleAfterDays: 7),
        preselected: true, has: [.stale(days: 10)]),
    Case(
        name: "exactly at threshold", facts: facts(daysAgo: 14), preselected: true, has: [.stale(days: 14)]),
    Case(
        name: "just under threshold", facts: facts(daysAgo: 13.9), preselected: false,
        lacks: [.stale(days: 13)]),
    Case(
        name: "no upstream: not merged even if flag set", facts: facts(upstream: false, merged: true),
        preselected: false, deletesBranch: false, lacks: [.merged]),
    Case(
        name: "prunable detached: unknown reachability needs confirmation",
        facts: facts(detached: true, prunable: true, lastActivity: .distantPast), preselected: false,
        action: .pruneOnly, confirmation: true, deletesBranch: false, badges: [.missingDirectory, .detached]),
    Case(
        name: "on base branch, 30 days idle: stale but branch kept", facts: facts(daysAgo: 30, onBase: true),
        preselected: true, deletesBranch: false, has: [.stale(days: 30)]),
    Case(
        name: "on base branch with merged flag: not merged, not deleted",
        facts: facts(upstream: true, merged: true, onBase: true), pr: .merged, deletesBranch: false,
        lacks: [.merged]),
    Case(
        name: "upstream is base (merged=false from collector): not merged",
        facts: facts(upstream: true, merged: false), preselected: false, deletesBranch: false,
        lacks: [.merged]),
    Case(
        name: "future lastActivity is never stale", facts: facts(daysAgo: -3), preselected: false,
        badges: []),
    Case(
        name: "other repositories inside a merged, idle tree: never preselected, confirmed",
        facts: facts(daysAgo: 30, upstream: true, merged: true, nested: ["/tmp/dustpan-rules/feature-x/lib"]),
        pr: .merged, preselected: false, action: .trashAndPrune, confirmation: true, deletesBranch: true,
        has: [.containsRepos, .merged, .stale(days: 30)]),
    Case(
        name: "no other repositories inside: no badge", facts: facts(daysAgo: 30), preselected: true,
        confirmation: false, lacks: [.containsRepos]),
    Case(
        name: "detached has no branch to delete", facts: facts(daysAgo: 30, detached: true), pr: .merged,
        deletesBranch: false),
]

@Test(arguments: cases) private func rules(_ c: Case) {
    let v = evaluate(c.facts, pr: c.pr, inUse: c.inUse, now: now, policy: c.policy)
    if let p = c.preselected { #expect(v.preselected == p) }
    if let a = c.action { #expect(v.action == a) }
    if let r = c.confirmation { #expect(v.requiresConfirmation == r) }
    if let d = c.deletesBranch { #expect(v.deletesBranch == d) }
    if let b = c.badges { #expect(v.badges == b) }
    for b in c.has { #expect(v.badges.contains(b), "missing \(b) in \(v.badges)") }
    for b in c.lacks { #expect(!v.badges.contains(b), "unexpected \(b) in \(v.badges)") }
}

@Test func unknownToGitInUseOffersNothing() {
    let v = evaluateUnknownToGit(inUse: true)
    #expect(v.badges == [.unknownToGit, .inUse])
    #expect(v.action == .none)
    #expect(!v.requiresConfirmation)
    #expect(!v.preselected)
}

@Test func unknownToGit() {
    let v = evaluateUnknownToGit(inUse: false)
    #expect(v.badges == [.unknownToGit])
    #expect(!v.preselected)
    #expect(v.action == .trashOnly)
    #expect(v.requiresConfirmation)
    #expect(!v.deletesBranch)
}


@Test func staleThresholdIsClampedToOneDay() {
    #expect(WorktreePolicy(staleAfterDays: 0).staleAfterDays == 1)
    #expect(WorktreePolicy(staleAfterDays: -5).staleAfterDays == 1)
    let v = evaluate(facts(daysAgo: 0), pr: nil, inUse: false, now: now, policy: WorktreePolicy(staleAfterDays: 0))
    #expect(!v.preselected)
}

@Test func prCoverageClearsUnpushedOnlyForAMergedPRContainingTheTip() {
    let f = facts(unpushed: 2)
    func cover(_ state: PRState, _ covers: Bool) -> MatchedPR { MatchedPR(state: state, headOid: "abc123", coversTip: covers) }
    #expect(applyPRCoverage(f, pr: cover(.merged, true)).unpushedCommits.isEmpty)
    #expect(applyPRCoverage(f, pr: cover(.merged, false)).unpushedCommits.count == 2)
    #expect(applyPRCoverage(f, pr: cover(.closed, true)).unpushedCommits.count == 2)
    #expect(applyPRCoverage(f, pr: cover(.open, true)).unpushedCommits.count == 2)
    #expect(applyPRCoverage(f, pr: nil) == f)
    var rest = applyPRCoverage(f, pr: cover(.merged, true))
    rest.unpushedCommits = f.unpushedCommits
    #expect(rest == f)
}

@Test func movedOrOfflineEntryIsNeverPruned() {
    let v = evaluate(
        facts(prunable: true, lastActivity: .distantPast), pr: nil, inUse: false, now: now, policy: WorktreePolicy(),
        movedOrOffline: true)
    #expect(v.badges == [.movedOrOffline])
    #expect(v.action == .none)
    #expect(!v.preselected)
    #expect(!v.requiresConfirmation)
    // Only a missing directory can be moved or offline: a present tree is judged as usual.
    let present = evaluate(
        facts(daysAgo: 30), pr: nil, inUse: false, now: now, policy: WorktreePolicy(), movedOrOffline: true)
    #expect(present == evaluate(facts(daysAgo: 30), pr: nil, inUse: false, now: now, policy: WorktreePolicy()))
}

@Test func calendarDaysCountMidnightsNotHours() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
    let evening = Date(timeIntervalSince1970: 1_799_971_200 + 23 * 3600)  // 23:00 UTC, a midnight + 23 h
    let nextMorning = evening.addingTimeInterval(2 * 3600)  // 01:00 the next day
    #expect(calendarDaysSince(evening, now: evening.addingTimeInterval(30 * 60), calendar: calendar) == 0)
    #expect(calendarDaysSince(evening, now: nextMorning, calendar: calendar) == 1)
    #expect(calendarDaysSince(evening, now: nextMorning.addingTimeInterval(86_400), calendar: calendar) == 2)
    #expect(calendarDaysSince(nextMorning, now: evening, calendar: calendar) == 0)
}
