import Foundation
import Testing

@testable import DustpanCore

struct GitClientTests {
    private func client(_ fixture: GitFixture) -> GitClient {
        GitClient(runner: ProcessRunner(), git: fixture.gitURL)
    }

    @Test func worktreesListsMainAndAdded() async throws {
        let fixture = try GitFixture(parentDirName: "Проекты с пробелом")
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "feature/x")

        let entries = try await client(fixture).worktrees(commonGitDir: fixture.commonGitDir)
        #expect(entries.count == 2)
        #expect(entries[0].isMain)
        #expect(entries[0].branch == "main")
        #expect(entries[0].path == fixture.repo)
        #expect(entries[1].branch == "feature/x")
        #expect(entries[1].path == wt)
        #expect(!entries[1].isMain)
    }

    @Test func baseRefPrefersOriginHead() async throws {
        let fixture = try GitFixture(parentDirName: "Проекты с пробелом")
        defer { fixture.cleanup() }
        let git = client(fixture)
        #expect(try await git.baseRef(commonGitDir: fixture.commonGitDir) == "origin/main")
        #expect(try await git.localBaseBranch(commonGitDir: fixture.commonGitDir) == "main")
    }

    @Test func baseRefFallsBackToLocalMainWithoutRemote() async throws {
        let fixture = try GitFixture(parentDirName: "Проекты с пробелом", withRemote: false)
        defer { fixture.cleanup() }
        let git = client(fixture)
        #expect(try await git.baseRef(commonGitDir: fixture.commonGitDir) == "main")
        #expect(try await git.localBaseBranch(commonGitDir: fixture.commonGitDir) == "main")
    }

    @Test func baseRefFallsBackToOriginMainWhenOriginHeadUnset() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.git(["remote", "set-head", "origin", "--delete"], in: fixture.repo)
        #expect(try await client(fixture).baseRef(commonGitDir: fixture.commonGitDir) == "origin/main")
    }

    @Test func fixtureCommitDateAndMergeAreUsable() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let wt = try fixture.addWorktree(branch: "feature/y")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try fixture.commit(in: wt, file: "y.txt", message: "work", date: date)
        try fixture.push(branch: "feature/y", in: wt)
        try fixture.merge(branch: "feature/y", into: "main", squash: true)
        #expect(try fixture.git(["log", "-1", "--format=%ct", "feature/y"], in: fixture.repo) == "1700000000")
        #expect(try fixture.git(["ls-tree", "--name-only", "origin/main"], in: fixture.repo).contains("y.txt"))
    }

    @Test func baseRefThrowsForNonRepository() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let notRepo = fixture.root.appending(path: "plain", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: notRepo, withIntermediateDirectories: true)
        await #expect(throws: ProcessError.self) {
            _ = try await client(fixture).baseRef(commonGitDir: notRepo)
        }
        await #expect(throws: ProcessError.self) {
            _ = try await client(fixture).localBaseBranch(commonGitDir: notRepo)
        }
    }

    @Test func localBaseBranchFollowsOriginHeadWithoutMainOrMaster() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.git(["branch", "-m", "main", "trunk"], in: fixture.repo)
        try fixture.git(["push", "-u", "origin", "trunk"], in: fixture.repo)
        try fixture.git(["remote", "set-head", "origin", "trunk"], in: fixture.repo)

        let git = client(fixture)
        #expect(try await git.localBaseBranch(commonGitDir: fixture.commonGitDir) == "trunk")
        #expect(try await git.baseRef(commonGitDir: fixture.commonGitDir) == "origin/trunk")
    }
}
