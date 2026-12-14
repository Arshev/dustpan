import Foundation
import Testing

@testable import DustpanCore

private struct FixedUsage: UsageProbing {
    var paths: Set<String> = []
    func pathsInUse() async throws -> Set<String> { paths }
}

/// Every command fails with `stderr`.
private struct FailingRunner: CommandRunning {
    let stderr: String
    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        ProcessResult(status: 128, stdout: Data(), stderr: Data(stderr.utf8))
    }
}

private struct CleanupSetup {
    let fixture: GitFixture
    let trash: TestTrash
    let client: GitClient

    init() throws {
        fixture = try GitFixture()
        trash = try TestTrash()
        client = GitClient(runner: ProcessRunner(), git: fixture.gitURL)
    }

    func executor(usage: Set<String> = [], git: GitClient? = nil) -> CleanupExecutor {
        let remover = WorktreeRemover(
            git: git ?? client, usage: FixedUsage(paths: usage), trash: trash, policy: WorktreePolicy(),
            now: { Date() })
        return CleanupExecutor(remover: remover, freeSpaceAt: fixture.root)
    }

    /// The item the scan would produce for `dir`, with a synthetic size.
    func item(_ dir: URL, size: Int64, inUse: Bool = false) async throws -> WorktreeItem {
        let entries = try await client.worktrees(commonGitDir: fixture.commonGitDir)
        let want = canonicalURL(dir) ?? dir
        let entry = try #require(entries.first { $0.path == want || canonicalURL($0.path) == want })
        let facts = try await client.facts(
            for: entry, commonGitDir: fixture.commonGitDir, baseRef: "origin/main", localBaseBranch: "main")
        return WorktreeItem(
            id: canonicalURL(entry.path) ?? entry.path, repoName: "repo",
            kind: .registered(facts, baseRef: "origin/main", localBaseBranch: "main"), size: size, pr: nil,
            verdict: evaluate(facts, pr: nil, inUse: inUse, now: Date(), policy: WorktreePolicy()))
    }

    func unknownItem(_ dir: URL, size: Int64) -> WorktreeItem {
        WorktreeItem(
            id: canonicalURL(dir) ?? dir, repoName: dir.lastPathComponent, kind: .unknownToGit, size: size, pr: nil,
            verdict: evaluateUnknownToGit(inUse: false))
    }

    /// A worktree whose branch is pushed and merged: removable without confirmation.
    func mergedTree(_ branch: String) throws -> URL {
        let dir = try fixture.addWorktree(branch: branch)
        try fixture.commit(in: dir, file: "\(branch).txt", message: "work")
        try fixture.push(branch: branch, in: dir)
        try fixture.merge(branch: branch, squash: false)
        return dir
    }

    func dirtyTree(_ branch: String) throws -> URL {
        let dir = try fixture.addWorktree(branch: branch)
        try "scratch".write(to: dir.appending(path: "note.txt"), atomically: true, encoding: .utf8)
        return dir
    }

    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    func cleanup() {
        trash.cleanup()
        fixture.cleanup()
    }
}

@Suite struct CleanupExecutorTests {
    @Test func cleansSelectedAndContinuesAfterError() async throws {
        let s = try CleanupSetup()
        defer { s.cleanup() }
        let busy = try s.mergedTree("ft-101")
        let free = try s.mergedTree("ft-102")
        let busyPath = try #require(canonicalURL(busy)).path(percentEncoded: false)
        // The busy tree goes first: its failure must not stop the second one.
        let items = [try await s.item(busy, size: 100), try await s.item(free, size: 200)]

        let report = await s.executor(usage: [busyPath]).clean(items, confirmed: [])

        try #require(report.results.map(\.id) == items.map(\.id))
        #expect(report.results[0].error == .inUse)
        #expect(report.results[0].outcome == nil)
        #expect(s.exists(busy))
        #expect(report.results[1].error == nil)
        #expect(report.results[1].outcome?.trashedTo != nil)
        #expect(report.results[1].outcome?.branchDeleted == "ft-102")
        #expect(!s.exists(free))
    }

    @Test func unconfirmedUnsavedIsSkipped() async throws {
        let s = try CleanupSetup()
        defer { s.cleanup() }
        let dirty = try s.dirtyTree("ft-103")
        let item = try await s.item(dirty, size: 100)
        #expect(item.verdict.requiresConfirmation)

        let report = await s.executor().clean([item], confirmed: [])

        try #require(report.results.count == 1)
        #expect(report.results[0].error == .notConfirmed)
        #expect(report.results[0].outcome == nil)
        #expect(s.exists(dirty.appending(path: "note.txt")))
        #expect(s.trash.trashedOriginals.isEmpty)
        #expect(report.trashedBytes == 0)
    }

    @Test func confirmationIsPerItem() async throws {
        let s = try CleanupSetup()
        defer { s.cleanup() }
        let confirmedDir = try s.dirtyTree("ft-104")
        let otherDir = try s.dirtyTree("ft-105")
        let confirmed = try await s.item(confirmedDir, size: 100)
        let other = try await s.item(otherDir, size: 100)

        let report = await s.executor().clean([confirmed, other], confirmed: [confirmed.id])
        try #require(report.results.count == 2)

        #expect(report.results[0].error == nil)
        #expect(report.results[0].outcome?.branchKept == "ft-104")
        #expect(!s.exists(confirmedDir))
        #expect(report.results[1].error == .notConfirmed)
        #expect(s.exists(otherDir))
        // The unsaved file went to the Trash with its directory.
        let trashed = try #require(report.results[0].outcome?.trashedTo)
        #expect(s.exists(trashed.appending(path: "note.txt")))
    }

    @Test func reportCountsTrashedBytes() async throws {
        let s = try CleanupSetup()
        defer { s.cleanup() }
        let first = try s.mergedTree("ft-106")
        let second = try s.mergedTree("ft-107")
        let refused = try s.dirtyTree("ft-108")
        // A prune-only entry: nothing goes to the Trash, so its size must not count.
        let gone = try s.fixture.addWorktree(branch: "ft-109")
        try FileManager.default.removeItem(at: gone)
        let goneItem = try await s.item(gone, size: 8000)
        #expect(goneItem.verdict.action == .pruneOnly)
        let items = [
            try await s.item(first, size: 1000), try await s.item(second, size: 2000),
            try await s.item(refused, size: 4000), goneItem,
        ]

        let report = await s.executor().clean(items, confirmed: [])

        try #require(report.results.map(\.error) == [nil, nil, .notConfirmed, nil])
        #expect(report.results[3].outcome?.pruned == true)
        #expect(report.results[3].outcome?.trashedTo == nil)
        #expect(report.trashedBytes == 3000)
    }

    @Test func unknownToGitDirIsTrashedOnlyWhenConfirmed() async throws {
        let s = try CleanupSetup()
        defer { s.cleanup() }
        let kept = s.fixture.root.appending(path: "leftover-a", directoryHint: .isDirectory)
        let trashed = s.fixture.root.appending(path: "leftover-b", directoryHint: .isDirectory)
        for dir in [kept, trashed] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "x".write(to: dir.appending(path: "f.txt"), atomically: true, encoding: .utf8)
        }
        let items = [s.unknownItem(kept, size: 10), s.unknownItem(trashed, size: 20)]

        let report = await s.executor().clean(items, confirmed: [items[1].id])
        try #require(report.results.count == 2)

        #expect(report.results[0].error == .notConfirmed)
        #expect(s.exists(kept))
        #expect(report.results[1].outcome?.trashedTo != nil)
        #expect(!s.exists(trashed))
        #expect(report.trashedBytes == 20)
    }

    @Test func refusedTargetIsReported() async throws {
        let s = try CleanupSetup()
        defer { s.cleanup() }
        // The main worktree's folder is never the object of an unknown-to-git removal.
        let report = await s.executor().clean([s.unknownItem(s.fixture.repo, size: 10)], confirmed: [s.fixture.repo])
        try #require(report.results.count == 1)

        #expect(report.results[0].error == .refused)
        #expect(s.exists(s.fixture.repo))
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    @Test func confirmationCoversOnlyTheUnsavedWorkShown() async throws {
        let s = try CleanupSetup()
        defer { s.cleanup() }
        let dir = try s.dirtyTree("ft-110")
        let shown = try await s.item(dir, size: 100)
        try "later".write(to: dir.appending(path: "later.txt"), atomically: true, encoding: .utf8)

        let report = await s.executor().clean([shown], confirmed: [shown.id])

        try #require(report.results.count == 1)
        #expect(report.results[0].error == .changedSinceConfirmation)
        #expect(s.exists(dir.appending(path: "later.txt")))
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    @Test func processFailuresAreReadable() async throws {
        let s = try CleanupSetup()
        defer { s.cleanup() }
        let item = try await s.item(try s.mergedTree("ft-111"), size: 100)
        let missing = GitClient(runner: ProcessRunner(), git: s.fixture.root.appending(path: "no-such-git"))
        let noisy = GitClient(runner: FailingRunner(stderr: "fatal: first line\nsecond\n"), git: s.fixture.gitURL)
        let silent = GitClient(runner: FailingRunner(stderr: ""), git: s.fixture.gitURL)

        let errors = [
            await s.executor(git: missing).clean([item], confirmed: []).results.first?.error,
            await s.executor(git: noisy).clean([item], confirmed: []).results.first?.error,
            await s.executor(git: silent).clean([item], confirmed: []).results.first?.error,
        ]

        #expect(errors == [.gitNotFound, .gitFailed("fatal: first line"), .gitFailed(nil)])
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    @Test func measuresFreeSpaceAroundTheRun() async throws {
        let s = try CleanupSetup()
        defer { s.cleanup() }

        let report = await s.executor().clean([], confirmed: [])

        #expect(report.results.isEmpty)
        #expect(report.freeBefore > 0)
        #expect(report.freeAfter > 0)
        #expect(report.freedBytes == max(0, report.freeAfter - report.freeBefore))
    }

    @Test func deeperItemsAreRemovedFirstAndResultsKeepTheGivenOrder() async throws {
        let s = try CleanupSetup()
        defer { s.cleanup() }
        let outer = try s.mergedTree("ft-112")
        let inner = outer.appending(path: ".worktrees/ft-113", directoryHint: .isDirectory)
        try s.fixture.git(["worktree", "add", "-b", "ft-113", inner.path, "main"], in: s.fixture.repo)
        let exclude = s.fixture.commonGitDir.appending(path: "info/exclude")
        try ".worktrees/\n".write(to: exclude, atomically: true, encoding: .utf8)
        // The outer tree holds the inner one: it needs confirmation, and only goes after the inner one went.
        let outerItem = try await s.item(outer, size: 9000)
        #expect(outerItem.verdict.requiresConfirmation)
        let items = [outerItem, try await s.item(inner, size: 10)]

        let report = await s.executor().clean(items, confirmed: [outerItem.id])

        try #require(report.results.map(\.id) == items.map(\.id))
        #expect(report.results.map(\.error) == [nil, nil])
        #expect(!s.exists(outer))
        #expect(s.trash.trashedOriginals.first?.lastPathComponent == "ft-113")
    }

    @Test func unmeasurableFreeSpaceCountsAsUnchanged() async throws {
        let s = try CleanupSetup()
        defer { s.cleanup() }
        let item = try await s.item(try s.mergedTree("ft-114"), size: 100)
        let remover = WorktreeRemover(
            git: s.client, usage: FixedUsage(), trash: s.trash, policy: WorktreePolicy(), now: { Date() })
        let missing = s.fixture.root.appending(path: "no-such-volume", directoryHint: .isDirectory)

        let report = await CleanupExecutor(remover: remover, freeSpaceAt: missing).clean([item], confirmed: [])

        #expect(report.results.map(\.error) == [nil])
        #expect(report.freeBefore == 0 && report.freeAfter == 0 && report.freedBytes == 0)
        #expect(report.trashedBytes == 100)
    }
}
