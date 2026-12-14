import Foundation
import Testing

@testable import DustpanCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func facts(
    daysAgo: Double = 0, branch: String? = "feature-x", upstream: Bool = false, merged: Bool = false,
    dirty: [String] = [], unpushed: Int = 0, detached: Bool = false, reachable: Bool = true,
    locked: Bool = false, prunable: Bool = false, main: Bool = false, bare: Bool = false,
    lastActivity: Date? = nil
) -> WorktreeFacts {
    WorktreeFacts(
        entry: GitWorktreeEntry(
            path: URL(filePath: "/tmp/dustpan-rules/feature-x", directoryHint: .isDirectory),
            head: "abc123", branch: detached ? nil : branch, isBare: bare, isDetached: detached,
            isLocked: locked, isPrunable: prunable, isMain: main),
        commonGitDir: URL(filePath: "/tmp/dustpan-rules/.git", directoryHint: .isDirectory),
        hasUpstream: upstream, upstreamMergedIntoBase: merged, detachedCommitReachable: reachable,
        dirtyFiles: dirty,
        unpushedCommits: (0..<unpushed).map { CommitSummary(sha: "sha\($0)", subject: "wip \($0)") },
        lastActivity: lastActivity ?? now.addingTimeInterval(-daysAgo * 86_400),
        remoteRefsFetchedAt: nil)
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
        deletesBranch: true, has: [.merged]),
    Case(
        name: "PR closed, upstream not merged", facts: facts(upstream: true), pr: .closed,
        preselected: true, deletesBranch: false, has: [.prClosed]),
    Case(name: "PR merged (squash)", facts: facts(), pr: .merged, preselected: true, deletesBranch: true, has: [.prMerged]),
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
        name: "in use, 30 days", facts: facts(daysAgo: 30), inUse: true, preselected: false, action: .none,
        deletesBranch: false, has: [.inUse, .stale(days: 30)]),
    Case(
        name: "locked, 30 days", facts: facts(daysAgo: 30, locked: true), preselected: false, action: .none,
        deletesBranch: false, has: [.locked, .stale(days: 30)]),
    Case(
        name: "locked and merged", facts: facts(upstream: true, merged: true, locked: true),
        preselected: false, action: .none, deletesBranch: false, has: [.locked, .merged]),
    Case(
        name: "prunable", facts: facts(prunable: true, lastActivity: .distantPast), preselected: true,
        action: .pruneOnly, confirmation: false, deletesBranch: false, has: [.missingDirectory],
        lacks: [.stale(days: 0)]),
    Case(
        name: "prunable and locked", facts: facts(locked: true, prunable: true, lastActivity: .distantPast),
        preselected: false, action: .none, has: [.locked, .missingDirectory]),
    Case(
        name: "prunable and in use", facts: facts(prunable: true, lastActivity: .distantPast), inUse: true,
        preselected: false, action: .none, has: [.inUse, .missingDirectory]),
    Case(
        name: "main", facts: facts(daysAgo: 90, upstream: true, merged: true, main: true), preselected: false,
        action: .none, deletesBranch: false),
    Case(
        name: "bare", facts: facts(bare: true, lastActivity: .distantPast), preselected: false, action: .none,
        deletesBranch: false, lacks: [.stale(days: 0)]),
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
        name: "detached has no branch to delete", facts: facts(daysAgo: 30, detached: true), pr: .merged,
        deletesBranch: false),
]

@Test(arguments: cases) private func rules(_ c: Case) {
    let v = evaluate(c.facts, pr: c.pr, inUse: c.inUse, now: now, policy: c.policy)
    if let p = c.preselected { #expect(v.preselected == p) }
    if let a = c.action { #expect(v.action == a) }
    if let r = c.confirmation { #expect(v.requiresConfirmation == r) }
    if let d = c.deletesBranch { #expect(v.deletesBranch == d) }
    for b in c.has { #expect(v.badges.contains(b), "missing \(b) in \(v.badges)") }
    for b in c.lacks { #expect(!v.badges.contains(b), "unexpected \(b) in \(v.badges)") }
}

@Test func unknownToGit() {
    let v = evaluateUnknownToGit()
    #expect(v.badges == [.unknownToGit])
    #expect(!v.preselected)
    #expect(v.action == .trashOnly)
    #expect(v.requiresConfirmation)
    #expect(!v.deletesBranch)
}
