import Foundation
import Testing

@testable import DustpanCore

struct WorktreeFactsTests {
    private func client(_ fixture: GitFixture) -> GitClient {
        GitClient(runner: ProcessRunner(), git: fixture.gitURL)
    }

    private func facts(
        _ fixture: GitFixture, branch: String? = nil, path: URL? = nil
    ) async throws -> WorktreeFacts {
        let git = client(fixture)
        let dir = fixture.commonGitDir
        let entries = try await git.worktrees(commonGitDir: dir)
        let entry = try #require(
            entries.first { e in branch.map { e.branch == $0 } ?? (e.path == path) })
        return try await git.facts(
            for: entry, commonGitDir: dir,
            baseRef: try await git.baseRef(commonGitDir: dir),
            localBaseBranch: try await git.localBaseBranch(commonGitDir: dir))
    }

    @Test func freshBranchWithoutCommitsHasNoUpstreamAndNothingUnpushed() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.addWorktree(branch: "ft-101")
        let result = try await facts(fixture, branch: "ft-101")
        #expect(!result.hasUpstream)
        #expect(!result.upstreamMergedIntoBase)
        #expect(result.unpushedCommits.isEmpty)
        #expect(result.dirtyFiles.isEmpty)
    }

    @Test func localCommitsAreUnpushed() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-102")
        try fixture.commit(in: wt, file: "a.txt", message: "first change")
        try fixture.commit(in: wt, file: "b.txt", message: "second change")
        let result = try await facts(fixture, branch: "ft-102")
        #expect(result.unpushedCommits.map(\.subject) == ["second change", "first change"])
        #expect(result.unpushedCommits.allSatisfy { $0.sha.count >= 40 })
    }

    @Test func pushedAndMergedBranchIsMergedIntoBase() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-103")
        try fixture.commit(in: wt, file: "a.txt", message: "work")
        try fixture.push(branch: "ft-103", in: wt)
        try fixture.merge(branch: "ft-103", squash: false)
        let result = try await facts(fixture, branch: "ft-103")
        #expect(result.hasUpstream)
        #expect(result.upstreamMergedIntoBase)
        #expect(result.unpushedCommits.isEmpty)
    }

    @Test func squashMergedBranchIsNotMergedByAncestry() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-105")
        try fixture.commit(in: wt, file: "a.txt", message: "work")
        try fixture.push(branch: "ft-105", in: wt)
        try fixture.merge(branch: "ft-105", squash: true)
        let result = try await facts(fixture, branch: "ft-105")
        #expect(result.hasUpstream)
        #expect(!result.upstreamMergedIntoBase)
    }

    @Test func branchTrackingBaseIsNotMerged() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.addWorktree(branch: "ft-105", from: "origin/main")
        let result = try await facts(fixture, branch: "ft-105")
        #expect(result.hasUpstream)
        #expect(!result.upstreamMergedIntoBase)
        #expect(!result.isOnBaseBranch)
    }

    @Test func branchTrackingLocalBaseIsNotMerged() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.addWorktree(branch: "ft-106", from: "main", track: true)
        let result = try await facts(fixture, branch: "ft-106")
        #expect(result.hasUpstream)
        #expect(!result.upstreamMergedIntoBase)
    }

    @Test func mainBranchIsOnBaseBranchAndNeverMerged() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let result = try await facts(fixture, branch: "main")
        #expect(result.isOnBaseBranch)
        #expect(!result.upstreamMergedIntoBase)
    }

    @Test func dirtyAndUntrackedListedIgnoredNot() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-106")
        try "*.log\n".write(
            to: wt.appending(path: ".gitignore", directoryHint: .notDirectory), atomically: true,
            encoding: .utf8)
        try fixture.git(["add", ".gitignore"], in: wt)
        try fixture.git(["commit", "-q", "-m", "ignore logs"], in: wt)
        try fixture.commit(in: wt, file: "a.txt", message: "add a")
        try "changed\n".write(
            to: wt.appending(path: "a.txt", directoryHint: .notDirectory), atomically: true,
            encoding: .utf8)
        try "new\n".write(
            to: wt.appending(path: "b.txt", directoryHint: .notDirectory), atomically: true,
            encoding: .utf8)
        try "noise\n".write(
            to: wt.appending(path: "c.log", directoryHint: .notDirectory), atomically: true,
            encoding: .utf8)
        let result = try await facts(fixture, branch: "ft-106")
        #expect(Set(result.dirtyFiles) == ["a.txt", "b.txt"])
    }

    @Test func renamedFileIsListedOnceByNewName() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-107")
        try fixture.commit(in: wt, file: "old name.txt", message: "add")
        try fixture.git(["mv", "old name.txt", "new name.txt"], in: wt)
        let result = try await facts(fixture, branch: "ft-107")
        #expect(result.dirtyFiles == ["new name.txt"])
    }

    @Test func branchMergedIntoLocalMainWithoutRemoteIsNotUnpushed() async throws {
        let fixture = try GitFixture(withRemote: false)
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-104")
        try fixture.commit(in: wt, file: "a.txt", message: "work")
        try fixture.git(["checkout", "main"], in: fixture.repo)
        try fixture.git(["merge", "--no-ff", "-m", "merge ft-104", "ft-104"], in: fixture.repo)
        let result = try await facts(fixture, branch: "ft-104")
        #expect(result.unpushedCommits.isEmpty)
        #expect(!result.hasUpstream)
        #expect(result.remoteRefsFetchedAt == nil)
    }

    @Test func detachedOnUnreachableCommitIsNotReachable() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-108")
        try fixture.git(["checkout", "--detach"], in: wt)
        var result = try await facts(fixture, path: wt)
        #expect(result.entry.isDetached)
        #expect(result.detachedCommitReachable)  // main still contains this commit

        try fixture.commit(in: wt, file: "a.txt", message: "orphan work")
        result = try await facts(fixture, path: wt)
        #expect(!result.detachedCommitReachable)
        #expect(result.unpushedCommits.map(\.subject) == ["orphan work"])

        try fixture.git(["tag", "keep-it"], in: wt)
        result = try await facts(fixture, path: wt)
        #expect(result.detachedCommitReachable)
    }

    @Test func lastActivityIsLatestOfCommitIndexAndReflog() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-109")
        let old = Date().addingTimeInterval(-30 * 86400)
        try fixture.commit(in: wt, file: "a.txt", message: "old work", date: old)
        let gitDir = URL(
            filePath: try fixture.git(["rev-parse", "--absolute-git-dir"], in: wt),
            directoryHint: .isDirectory)
        let index = gitDir.appending(path: "index", directoryHint: .notDirectory)
        let reflog = gitDir.appending(path: "logs/HEAD", directoryHint: .notDirectory)
        for file in [index, reflog] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: at(file))
        }
        var result = try await facts(fixture, branch: "ft-109")
        #expect(abs(result.lastActivity.timeIntervalSince(old)) < 1.5)

        let touched = Date()
        try FileManager.default.setAttributes([.modificationDate: touched], ofItemAtPath: at(index))
        result = try await facts(fixture, branch: "ft-109")
        #expect(abs(result.lastActivity.timeIntervalSince(touched)) < 1.5)
    }

    @Test func prunableEntryGetsEmptyFactsWithoutTouchingDisk() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-110")
        try FileManager.default.removeItem(at: wt)
        let result = try await facts(fixture, branch: "ft-110")
        #expect(result.entry.isPrunable)
        #expect(result.dirtyFiles.isEmpty)
        #expect(result.unpushedCommits.isEmpty)
        #expect(result.lastActivity == .distantPast)
    }

    @Test func fetchedAtComesFromFetchHeadAndCommonDirIsCanonical() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.addWorktree(branch: "ft-111")
        let beforeFetch = Date()
        try fixture.git(["fetch", "origin"], in: fixture.repo)
        let afterFetch = Date()
        let result = try await facts(fixture, branch: "ft-111")
        let fetched = try #require(result.remoteRefsFetchedAt)
        // Bounded by the fetch itself, not by wall-clock slack (CI runners are slow under load).
        #expect(fetched >= beforeFetch.addingTimeInterval(-2) && fetched <= afterFetch.addingTimeInterval(2))
        #expect(result.commonGitDir == URL(
            filePath: fixture.commonGitDir.path(percentEncoded: false), directoryHint: .notDirectory))
    }

    @Test func directoryNamedLikeBaseBranchDoesNotBreakFacts() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-112")
        let beforeCommit = Date()
        try fixture.commit(in: wt, file: "main/file.txt", message: "in main dir")
        let afterCommit = Date()
        let result = try await facts(fixture, branch: "ft-112")
        #expect(result.unpushedCommits.map(\.subject) == ["in main dir"])
        #expect(result.lastActivity >= beforeCommit.addingTimeInterval(-2)
            && result.lastActivity <= afterCommit.addingTimeInterval(2))
    }

    @Test func goneUpstreamMeansNoUpstreamAndCommitsStayUnpushed() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-113")
        try fixture.commit(in: wt, file: "a.txt", message: "work")
        try fixture.push(branch: "ft-113", in: wt)
        try fixture.git(["push", "origin", "--delete", "ft-113"], in: wt)
        try fixture.git(["update-ref", "-d", "refs/remotes/origin/ft-113"], in: wt)
        let result = try await facts(fixture, branch: "ft-113")
        #expect(!result.hasUpstream)
        #expect(result.unpushedCommits.map(\.subject) == ["work"])
    }

    @Test func brokenUpstreamConfigThrows() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.addWorktree(branch: "ft-114")
        try fixture.git(["config", "branch.ft-114.remote", "."], in: fixture.repo)
        try fixture.git(["config", "branch.ft-114.merge", "refs/heads/missing"], in: fixture.repo)
        await #expect(throws: ProcessError.self) {
            _ = try await facts(fixture, branch: "ft-114")
        }
    }

    @Test func nestedRepositoriesAreFoundBoundedAndCanonical() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-115")
        let fm = FileManager.default
        func mk(_ rel: String) throws { try fm.createDirectory(at: wt.appending(path: rel), withIntermediateDirectories: true) }
        try mk("a/clone/.git")  // a nested clone
        try mk("b")
        try "gitdir: ../../.git/modules/sub\n".write(to: wt.appending(path: "b/.git"), atomically: true, encoding: .utf8)
        try mk("a/clone/deeper/.git")  // inside a reported repo: not walked again
        try mk("node_modules/pkg/.git")  // skipped folder
        try mk("1/2/3/4/.git")  // depth 4: found
        try mk("x/2/3/4/5/.git")  // below the bound
        try fm.createSymbolicLink(at: wt.appending(path: "link"), withDestinationURL: fixture.repo)  // not followed
        let excludeFile = fixture.commonGitDir.appending(path: "info/exclude")
        try "a/\nb/\nnode_modules/\n1/\nx/\nlink\n".write(to: excludeFile, atomically: true, encoding: .utf8)

        let result = try await facts(fixture, branch: "ft-115")

        let root = try #require(canonicalURL(wt)).path(percentEncoded: false)
        #expect(result.nestedRepos == [root + "/1/2/3/4", root + "/a/clone", root + "/b"])
        #expect(result.dirtyFiles.isEmpty)
    }

    @Test func treeWithoutNestedRepositoriesReportsNone() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.addWorktree(branch: "ft-116")
        #expect(try await facts(fixture, branch: "ft-116").nestedRepos.isEmpty)
    }

    @Test func branchPushedBeforeAnyOwnCommitIsNotMerged() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-117")
        try fixture.push(branch: "ft-117", in: wt)
        let result = try await facts(fixture, branch: "ft-117")
        #expect(result.hasUpstream)
        #expect(!result.upstreamMergedIntoBase)
    }

    @Test func mergedBranchWithoutReflogIsNotMerged() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "ft-118")
        try fixture.commit(in: wt, file: "a.txt", message: "work")
        try fixture.push(branch: "ft-118", in: wt)
        try fixture.merge(branch: "ft-118", squash: false)
        #expect(try await facts(fixture, branch: "ft-118").upstreamMergedIntoBase)
        try FileManager.default.removeItem(at: fixture.commonGitDir.appending(path: "logs/refs/heads/ft-118"))
        #expect(!(try await facts(fixture, branch: "ft-118").upstreamMergedIntoBase))
    }

    @Test func branchTrackingAnotherRemotesBaseIsNotMerged() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.git(["remote", "add", "upstream", fixture.remote.path], in: fixture.repo)
        try fixture.git(["fetch", "upstream"], in: fixture.repo)
        let wt = try fixture.addWorktree(branch: "ft-119")
        try fixture.git(["branch", "--set-upstream-to=upstream/main"], in: wt)
        // The base moves on after the branch was created; the fork's main follows it.
        try fixture.commit(in: fixture.repo, file: "later.txt", message: "later on main")
        try fixture.git(["push", "origin", "main"], in: fixture.repo)
        try fixture.git(["fetch", "upstream"], in: fixture.repo)
        let result = try await facts(fixture, branch: "ft-119")
        #expect(result.hasUpstream)
        #expect(!result.upstreamMergedIntoBase)
    }

    private func at(_ url: URL) -> String { url.path(percentEncoded: false) }
}
