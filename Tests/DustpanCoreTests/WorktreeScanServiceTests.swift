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
        #expect(found.verdict == evaluateUnknownToGit())
        #expect(found.size > 0)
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
        #expect(found.pr == .merged)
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
        #expect(item(report, "ft-anc")?.pr == .merged)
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
}
