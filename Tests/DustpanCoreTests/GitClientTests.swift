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

    @Test func inheritedGitVariablesAreScrubbedAndTheRestKept() {
        let inherited = [
            "GIT_DIR": "/elsewhere", "GIT_WORK_TREE": "/w", "GIT_INDEX_FILE": "/i", "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": "core.fsmonitor", "GIT_CONFIG_VALUE_0": "/p", "GIT_CONFIG_PARAMETERS": "'a=b'",
            "GIT_TRACE": "1", "GIT_TRACE2_EVENT": "/t", "GIT_SSH_COMMAND": "x", "SSH_ASKPASS": "x",
            "GIT_EXTERNAL_DIFF": "x", "GIT_EXEC_PATH": "/x", "GIT_PAGER": "less",
            "HOME": "/Users/synthetic", "PATH": "/usr/bin", "LANG": "en_US.UTF-8", "GIT_AUTHOR_NAME": "Synthetic",
        ]
        #expect(
            GitClient.inheritedGitVariables(in: inherited)
                == Set(inherited.keys).subtracting(["HOME", "PATH", "LANG", "GIT_AUTHOR_NAME"]))
    }

    @Test func objectIDsAreFullLowercaseHex() {
        #expect(GitClient.isObjectID(String(repeating: "a", count: 40)))
        #expect(GitClient.isObjectID(String(repeating: "0", count: 64)))
        #expect(!GitClient.isObjectID(String(repeating: "a", count: 39)))
        #expect(!GitClient.isObjectID(String(repeating: "A", count: 40)))
        #expect(!GitClient.isObjectID("--output=" + String(repeating: "a", count: 31)))
    }

    @Test func originHeadWithoutALocalBranchOfThatNameGivesNoLocalBase() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.git(["push", "origin", "main:develop"], in: fixture.repo)
        try fixture.git(["remote", "set-head", "origin", "develop"], in: fixture.repo)
        try fixture.git(["branch", "-m", "main", "trunk"], in: fixture.repo)

        let git = client(fixture)
        #expect(try await git.localBaseBranch(commonGitDir: fixture.commonGitDir) == nil)
        #expect(try await git.baseRef(commonGitDir: fixture.commonGitDir) == "origin/develop")
    }
}

struct GitCheckIgnoredTests {
    private func client(_ fixture: GitFixture) -> GitClient {
        GitClient(runner: ProcessRunner(), git: fixture.gitURL)
    }

    @Test func reportsOnlyIgnoredUntrackedPaths() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.commit(in: fixture.repo, file: "coverage/keep.txt", message: "tracked")
        try "node_modules/\ncoverage/\n*.log\n".write(
            to: fixture.repo.appending(path: ".gitignore"), atomically: true, encoding: .utf8)
        let ignored = try await client(fixture).checkIgnored(
            ["node_modules/", "coverage/", "src/", "log/a.log", "Проекты/x.log", ":(glob)*.log"], in: fixture.repo)
        #expect(ignored == ["node_modules/", "log/a.log", "Проекты/x.log"])
    }

    @Test func nothingIgnoredIsEmptyNotAnError() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        #expect(try await client(fixture).checkIgnored(["a/", "b.txt"], in: fixture.repo).isEmpty)
        #expect(try await client(fixture).checkIgnored([], in: fixture.repo).isEmpty)
    }

    @Test func manyPathsAreChunked() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try "*.tmp\n".write(to: fixture.repo.appending(path: ".gitignore"), atomically: true, encoding: .utf8)
        let paths = (0..<450).map { "f\($0).tmp" }
        #expect(try await client(fixture).checkIgnored(paths, in: fixture.repo) == Set(paths))
    }

    @Test func gitErrorThrows() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let missing = fixture.root.appending(path: "no-such-dir")
        await #expect(throws: (any Error).self) { try await client(fixture).checkIgnored(["a/"], in: missing) }
    }

    @Test func quotedOutputIsDecoded() {
        #expect(GitClient.unquotedPath(Data("plain/x".utf8)) == "plain/x")
        #expect(GitClient.unquotedPath(Data(#""\320\237/a\"b""#.utf8)) == "П/a\"b")
        #expect(GitClient.unquotedPath(Data(#""\377""#.utf8)) == nil)
    }
}
