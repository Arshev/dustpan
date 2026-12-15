import Foundation
import Testing

@testable import DustpanCore

private struct StubUsage: UsageProbing {
    var result: Result<Set<String>, ProcessError> = .success([])
    func pathsInUse() async throws -> Set<String> { try result.get() }
}

@Suite struct WorktreeScanServiceTests {
    private let now = Date()

    private func service(
        tools: ToolLocator = ToolLocator(), usage: StubUsage = StubUsage(), checkPR: Bool = false
    ) -> WorktreeScanService {
        WorktreeScanService(
            tools: tools, runner: ProcessRunner(), usage: usage, sizer: SizeCalculator(),
            policy: WorktreePolicy(), checkPullRequests: checkPR, now: { Date() })
    }

    private func item(_ report: WorktreeScanReport, _ branch: String) -> WorktreeItem? {
        report.items.first {
            if case .registered(let facts, _, _) = $0.kind { return facts.entry.branch == branch }
            return false
        }
    }

    @Test func endToEnd() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let merged = try fixture.addWorktree(branch: "ft-merged", track: false)
        try fixture.commit(in: merged, file: "m.txt", message: "work")
        try fixture.push(branch: "ft-merged", in: merged)
        try fixture.merge(branch: "ft-merged", squash: false)
        let dirty = try fixture.addWorktree(branch: "ft-dirty")
        try "x".write(to: dirty.appending(path: "wip.txt"), atomically: true, encoding: .utf8)
        try fixture.addWorktree(branch: "ft-fresh")

        let report = await service().scan(roots: [fixture.root])
        #expect(report.items.count == 3)
        #expect(report.missingTool == nil)
        #expect(!report.usageCheckFailed)
        #expect(item(report, "ft-merged")?.verdict.preselected == true)
        #expect(item(report, "ft-dirty")?.verdict.badges.contains(.unsavedWork) == true)
        #expect(item(report, "ft-dirty")?.verdict.preselected == false)
        #expect(item(report, "ft-fresh")?.verdict.preselected == false)
        #expect(report.items.allSatisfy { $0.size > 0 && $0.repoName == "repo" })
        let sizes = report.items.map(\.size)
        #expect(sizes == sizes.sorted(by: >))
    }

    @Test func missingGitIsReported() async throws {
        let empty = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-empty-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        let report = await service(tools: ToolLocator(searchPaths: [empty])).scan(roots: [empty])
        #expect(report.missingTool == "git")
        #expect(report.items.isEmpty)
    }

    @Test func prDisabledIsReported() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let report = await service(checkPR: false).scan(roots: [fixture.root])
        #expect(report.prCheck == .disabled)
    }

    @Test func ghMissingIsReported() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let git = try #require(ToolLocator().find("git"))
        let only = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-gitonly-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: only, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: only) }
        try FileManager.default.createSymbolicLink(
            at: only.appending(path: "git"), withDestinationURL: git)
        let report = await service(tools: ToolLocator(searchPaths: [only]), checkPR: true)
            .scan(roots: [fixture.root])
        #expect(report.prCheck == .ghMissing)
        #expect(report.missingTool == nil)
    }

    @Test func unknownToGitDirIsListed() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-gone")
        try FileManager.default.removeItem(at: fixture.commonGitDir.appending(path: "worktrees"))
        let report = await service().scan(roots: [fixture.root])
        let found = try #require(report.items.first { $0.kind == .unknownToGit })
        #expect(found.id == canonicalURL(wt))
        #expect(found.verdict == evaluateUnknownToGit(inUse: false))
        #expect(found.size > 0)
    }

    @Test func unknownToGitDirInUseOrFailedProbeOffersNothing() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-gone")
        try FileManager.default.removeItem(at: fixture.commonGitDir.appending(path: "worktrees"))
        let busy = try #require(canonicalURL(wt)).path(percentEncoded: false)
        let inUse = await service(usage: StubUsage(result: .success([busy]))).scan(roots: [fixture.root])
        #expect(inUse.items.first { $0.kind == .unknownToGit }?.verdict == evaluateUnknownToGit(inUse: true))
        let failed = await service(usage: StubUsage(result: .failure(.toolNotFound("lsof"))))
            .scan(roots: [fixture.root])
        #expect(failed.items.first { $0.kind == .unknownToGit }?.verdict == evaluateUnknownToGit(inUse: true))
    }

    // MARK: - Several repositories

    private func git(_ args: [String], in dir: URL) throws {
        let tool = try #require(ToolLocator().find("git"))
        let process = Process()
        process.executableURL = tool
        process.arguments = args
        process.currentDirectoryURL = dir
        process.environment = ProcessInfo.processInfo.environment.merging(GitFixture.isolatedEnv) { _, n in n }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "git \(args)")
    }

    /// `<root>/<name>` with one commit on main and one linked worktree `<name>-wt` of `extraFiles` files.
    @discardableResult
    private func makeRepo(_ name: String, in root: URL, extraFiles: Int) throws -> URL {
        let repo = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "--initial-branch=main"], in: repo)
        try git(["config", "user.name", "T"], in: repo)
        try git(["config", "user.email", "t@example.com"], in: repo)
        try git(["config", "commit.gpgsign", "false"], in: repo)
        try "x".write(to: repo.appending(path: "a.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."], in: repo)
        try git(["commit", "-m", "initial"], in: repo)
        let wt = root.appending(path: "\(name)-wt", directoryHint: .isDirectory)
        try git(["worktree", "add", "-b", "ft-\(name)", wt.path(percentEncoded: false)], in: repo)
        for i in 0..<extraFiles {
            try String(repeating: "y", count: 10_000).write(
                to: wt.appending(path: "f\(i).txt"), atomically: true, encoding: .utf8)
        }
        return repo
    }

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-multi-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func sixRepositoriesAreAllReportedInOrder() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // Created out of name order; more than the concurrency bound of 4.
        for name in ["delta", "alpha", "foxtrot", "bravo", "echo", "charlie"] {
            try makeRepo(name, in: root, extraFiles: 1)
        }
        let report = await service().scan(roots: [root])
        #expect(report.items.map(\.repoName) == ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot"])
        #expect(report.skipped.isEmpty)
    }

    @Test func sizeOrdersItemsWithinOneRepository() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try makeRepo("alpha", in: root, extraFiles: 1)
        let big = root.appending(path: "alpha-big", directoryHint: .isDirectory)
        try git(["worktree", "add", "-b", "ft-big", big.path(percentEncoded: false)], in: repo)
        for i in 0..<20 {
            try String(repeating: "z", count: 50_000).write(
                to: big.appending(path: "g\(i).txt"), atomically: true, encoding: .utf8)
        }
        let report = await service().scan(roots: [root])
        #expect(report.items.count == 2)
        #expect(report.items[0].size > report.items[1].size)
        #expect(report.items[0].id == canonicalURL(big))
    }

    @Test func brokenRepositoryIsSkippedAndReported() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["alpha", "charlie"] { try makeRepo(name, in: root, extraFiles: 0) }
        let broken = root.appending(path: "bravo", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try git(["init", "--initial-branch=main"], in: broken)
        let head = broken.appending(path: ".git/HEAD")
        try "garbage\n".write(to: head, atomically: true, encoding: .utf8)

        let report = await service().scan(roots: [root])
        #expect(report.items.map(\.repoName) == ["alpha", "charlie"])
        let brokenGit = try #require(canonicalURL(broken.appending(path: ".git"))).path(percentEncoded: false)
        #expect(report.skipped == [brokenGit])
    }

    @Test func repositoryWithoutLinkedWorktreesIsNotAFailure() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lone = root.appending(path: "lone", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: lone, withIntermediateDirectories: true)
        try git(["init", "--initial-branch=main"], in: lone)
        let report = await service().scan(roots: [root])
        #expect(report.items.isEmpty)
        #expect(report.skipped.isEmpty)
    }

    @Test func usageProbeFailureMarksEverythingInUse() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.addWorktree(branch: "ft-a")
        let usage = StubUsage(result: .failure(.toolNotFound("lsof")))
        let report = await service(usage: usage).scan(roots: [fixture.root])
        #expect(report.usageCheckFailed)
        #expect(report.items.count == 1)
        #expect(report.items[0].verdict.badges.contains(.inUse))
        #expect(!report.items[0].verdict.preselected)
    }

    @Test func worktreeInUseGetsBadge() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-busy")
        let busy = try #require(canonicalURL(wt)).path(percentEncoded: false)
        let report = await service(usage: StubUsage(result: .success([busy + "/sub"])))
            .scan(roots: [fixture.root])
        #expect(!report.usageCheckFailed)
        #expect(report.items[0].verdict.badges.contains(.inUse))
    }

    // MARK: - PR matching through a fake gh

    private func fakeGh(json: String) throws -> (tools: ToolLocator, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-gh-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appending(path: "gh")
        try "#!/bin/sh\ncat <<'EOF'\n\(json)\nEOF\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let tools = ToolLocator(searchPaths: [dir] + ToolLocator.defaultSearchPaths)
        return (tools, { try? FileManager.default.removeItem(at: dir) })
    }

    private func prJSON(branch: String, state: String, oid: String) -> String {
        #"[{"headRefName":"\#(branch)","state":"\#(state)","headRefOid":"\#(oid)","isCrossRepository":false}]"#
    }

    @Test func mergedPRWithMatchingTipIsApplied() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-pr")
        let tip = try fixture.git(["rev-parse", "HEAD"], in: wt)
        let gh = try fakeGh(json: prJSON(branch: "ft-pr", state: "MERGED", oid: tip))
        defer { gh.cleanup() }
        let report = await service(tools: gh.tools, checkPR: true).scan(roots: [fixture.root])
        #expect(report.prCheck == .checked)
        let found = try #require(item(report, "ft-pr"))
        #expect(found.pr == MatchedPR(state: .merged, headOid: tip, coversTip: true))
        #expect(found.verdict.badges.contains(.prMerged))
    }

    @Test func prWithForeignHeadOidIsIgnored() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.addWorktree(branch: "ft-reused")
        let gh = try fakeGh(
            json: prJSON(branch: "ft-reused", state: "MERGED", oid: String(repeating: "a", count: 40)))
        defer { gh.cleanup() }
        let report = await service(tools: gh.tools, checkPR: true).scan(roots: [fixture.root])
        #expect(report.prCheck == .checked)
        #expect(item(report, "ft-reused")?.pr == nil)
    }

    @Test func mergedPRWithAncestorTipIsApplied() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-anc")
        try fixture.commit(in: wt, file: "a.txt", message: "later")
        let newer = try fixture.git(["rev-parse", "HEAD"], in: wt)
        let older = try fixture.git(["rev-parse", "HEAD~1"], in: wt)
        // PR head is the older commit; local tip moved on: not an ancestor of headOid -> no match.
        let gh = try fakeGh(json: prJSON(branch: "ft-anc", state: "MERGED", oid: older))
        defer { gh.cleanup() }
        var report = await service(tools: gh.tools, checkPR: true).scan(roots: [fixture.root])
        #expect(item(report, "ft-anc")?.pr == nil)
        // PR head is newer than the local tip (tip is its ancestor): match. Reset the tip back.
        try fixture.git(["reset", "--hard", "HEAD~1"], in: wt)
        let gh2 = try fakeGh(json: prJSON(branch: "ft-anc", state: "MERGED", oid: newer))
        defer { gh2.cleanup() }
        report = await service(tools: gh2.tools, checkPR: true).scan(roots: [fixture.root])
        #expect(item(report, "ft-anc")?.pr?.state == .merged)
        #expect(item(report, "ft-anc")?.pr?.coversTip == true)
    }

    @Test func failingGhIsReported() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.addWorktree(branch: "ft-x")
        let gh = try fakeGh(json: "not json")
        defer { gh.cleanup() }
        let report = await service(tools: gh.tools, checkPR: true).scan(roots: [fixture.root])
        #expect(report.prCheck == .failed("gh returned unexpected output"))
    }

    // MARK: - Squash-merged pull requests

    /// A branch with one commit, pushed, squash-merged into main, its remote branch deleted afterwards.
    private func squashMergedTree(_ fixture: GitFixture, _ branch: String) throws -> (dir: URL, tip: String) {
        let wt = try fixture.addWorktree(branch: branch)
        try fixture.commit(in: wt, file: "\(branch).txt", message: "work on \(branch)")
        try fixture.push(branch: branch, in: wt)
        try fixture.merge(branch: branch, squash: true)
        try fixture.git(["push", "origin", "--delete", branch], in: wt)
        return (wt, try fixture.git(["rev-parse", "HEAD"], in: wt))
    }

    private func registeredFacts(_ item: WorktreeItem?) -> WorktreeFacts? {
        if case .registered(let facts, _, _)? = item?.kind { return facts }
        return nil
    }

    @Test func squashMergedPRCoveringTheTipLeavesNothingUnpushed() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let (_, tip) = try squashMergedTree(fixture, "ft-squash")
        let gh = try fakeGh(json: prJSON(branch: "ft-squash", state: "MERGED", oid: tip))
        defer { gh.cleanup() }

        let report = await service(tools: gh.tools, checkPR: true).scan(roots: [fixture.root])

        let found = try #require(item(report, "ft-squash"))
        #expect(found.pr == MatchedPR(state: .merged, headOid: tip, coversTip: true))
        #expect(registeredFacts(found)?.unpushedCommits.isEmpty == true)
        #expect(!found.verdict.badges.contains(.unsavedWork))
        #expect(found.verdict.preselected)
        #expect(!found.verdict.requiresConfirmation)
        #expect(found.verdict.deletesBranch)
    }

    @Test func localCommitPastTheMergedPRHeadStaysUnsaved() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let (dir, tip) = try squashMergedTree(fixture, "ft-ahead")
        try fixture.commit(in: dir, file: "after.txt", message: "after the merge")
        let gh = try fakeGh(json: prJSON(branch: "ft-ahead", state: "MERGED", oid: tip))
        defer { gh.cleanup() }

        let report = await service(tools: gh.tools, checkPR: true).scan(roots: [fixture.root])

        let found = try #require(item(report, "ft-ahead"))
        #expect(found.pr == nil)
        #expect(registeredFacts(found)?.unpushedCommits.map(\.subject) == ["after the merge", "work on ft-ahead"])
        #expect(found.verdict.badges.contains(.unsavedWork))
        #expect(!found.verdict.preselected)
        #expect(!found.verdict.deletesBranch)
    }

    // MARK: - Moved and offline worktrees

    @Test func worktreeMovedWithMvIsNotOfferedForPrune() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-moved")
        try FileManager.default.moveItem(at: wt, to: fixture.root.appending(path: "elsewhere-ft-moved"))
        try fixture.addWorktree(branch: "ft-gone")
        try FileManager.default.removeItem(at: fixture.root.appending(path: "repo-wt/ft-gone"))

        let report = await service().scan(roots: [fixture.root])

        let moved = try #require(item(report, "ft-moved"))
        #expect(moved.verdict.badges == [.movedOrOffline])
        #expect(moved.verdict.action == .none)
        #expect(!moved.verdict.preselected)
        // A tree that is really gone is still offered for prune.
        let gone = try #require(item(report, "ft-gone"))
        #expect(gone.verdict.action == .pruneOnly)
        #expect(gone.verdict.preselected)
    }

    @Test func worktreeOnAnUnmountedVolumeIsNotOfferedForPrune() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-offline")
        try FileManager.default.removeItem(at: wt)
        let absent = "/Volumes/dustpan-absent-\(UUID().uuidString)/wt/ft-offline"
        try "\(absent)/.git\n".write(
            to: fixture.commonGitDir.appending(path: "worktrees/ft-offline/gitdir"), atomically: true, encoding: .utf8)

        let report = await service().scan(roots: [fixture.root])

        let offline = try #require(item(report, "ft-offline"))
        #expect(offline.id.path(percentEncoded: false) == absent)
        #expect(offline.verdict.badges == [.movedOrOffline])
        #expect(offline.verdict.action == .none)
    }

    @Test func worktreeWithAnUnreadableFolderIsSkippedAndItsSiblingsAreNot() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let locked = try fixture.addWorktree(branch: "ft-locked")
        let folder = locked.appending(path: "private", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        try fixture.addWorktree(branch: "ft-open")

        let report = await service().scan(roots: [fixture.root])

        // Repositories inside the unreadable folder cannot be ruled out: the tree is not offered at all.
        #expect(report.skipped == [try #require(canonicalURL(locked)).path(percentEncoded: false)])
        #expect(item(report, "ft-locked") == nil)
        #expect(item(report, "ft-open") != nil)
    }

    @Test func oldestFetchTimeAcrossRepositoriesIsReported() async throws {
        let older = try GitFixture()
        let newer = try GitFixture()
        let never = try GitFixture()
        defer { [older, newer, never].forEach { $0.cleanup() } }
        let dates = [Date(timeIntervalSince1970: 1_700_000_000), Date(timeIntervalSince1970: 1_750_000_000)]
        for (fixture, date) in zip([older, newer], dates) {
            let fetchHead = fixture.commonGitDir.appending(path: "FETCH_HEAD", directoryHint: .notDirectory)
            try Data().write(to: fetchHead)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fetchHead.path)
        }
        for fixture in [older, newer, never] { try fixture.addWorktree(branch: "ft-x") }

        let report = await service().scan(roots: [older.root, newer.root, never.root])

        #expect(report.items.count == 3)
        // A repository never fetched does not hide how stale the others are.
        #expect(report.remoteRefsFetchedAt == dates[0])
    }
}
