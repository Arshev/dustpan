import Foundation
import Testing

@testable import DustpanCore

/// Answers every git command with fixed bytes.
private struct FixedRunner: CommandRunning {
    var stdout: Data
    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        ProcessResult(status: 0, stdout: stdout, stderr: Data())
    }
}

@Suite struct RepoInventoryTests {
    private func reader(tools: ToolLocator = ToolLocator()) -> RepoInventoryReader {
        RepoInventoryReader(tools: tools, runner: ProcessRunner())
    }

    private func owner(_ result: RepoInventoryResult, branch: String) -> DatabaseOwner? {
        result.inventories.flatMap(\.owners).first { $0.branch == branch }
    }

    @Test func ownersCoverTreesAndBranchesWithoutTrees() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let tree = try fixture.addWorktree(branch: "ft-1")
        try fixture.git(["branch", "ft-2"], in: fixture.repo)

        let result = await reader().read(roots: [fixture.root])
        #expect(result.isComplete)
        // The fixture's bare `remote.git` is a repository too: named without ".git", no tree, only its branch.
        #expect(result.inventories.map(\.repoName).sorted() == ["remote", "repo"])
        let remote = try #require(result.inventories.first { $0.repoName == "remote" })
        #expect(remote.owners == [DatabaseOwner(repoName: "remote", branch: "main", worktreePath: nil)])
        let inventory = try #require(result.inventories.first { $0.repoName == "repo" })
        #expect(
            inventory.owners
                == [
                    DatabaseOwner(repoName: "repo", branch: "ft-1", worktreePath: tree),
                    DatabaseOwner(repoName: "repo", branch: "ft-2", worktreePath: nil),
                    DatabaseOwner(repoName: "repo", branch: "main", worktreePath: fixture.repo),
                ])
    }

    @Test func branchWithSlashAndCyrillic() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.git(["branch", "feat/ветка-5"], in: fixture.repo)

        let result = await reader().read(roots: [fixture.root])
        #expect(owner(result, branch: "feat/ветка-5") == DatabaseOwner(
            repoName: "repo", branch: "feat/ветка-5", worktreePath: nil))
    }

    @Test func brokenRepoIsReported() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let broken = fixture.root.appending(path: "broken", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try fixture.git(["init", "--initial-branch=main"], in: broken)
        try "garbage\n".write(
            to: broken.appending(path: ".git/HEAD", directoryHint: .notDirectory), atomically: true,
            encoding: .utf8)

        let result = await reader().read(roots: [fixture.root])
        #expect(!result.isComplete)
        #expect(!result.gitMissing)
        #expect(result.failedRepos == [canonicalURL(broken.appending(path: ".git", directoryHint: .isDirectory))])
        #expect(result.inventories.map(\.repoName).sorted() == ["remote", "repo"])
    }

    @Test func missingGitIsIncomplete() async throws {
        let empty = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-empty-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }

        let result = await reader(tools: ToolLocator(searchPaths: [empty])).read(roots: [empty])
        #expect(result.gitMissing)
        #expect(!result.isComplete)
        #expect(result.inventories.isEmpty)
    }

    @Test func prunableTreeIsNotAnOwner() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let tree = try fixture.addWorktree(branch: "ft-gone")
        try FileManager.default.removeItem(at: tree)

        let result = await reader().read(roots: [fixture.root])
        #expect(result.isComplete)
        let owners = result.inventories.flatMap(\.owners)
        #expect(!owners.contains { $0.worktreePath == tree })
        #expect(owners.contains(DatabaseOwner(repoName: "repo", branch: "ft-gone", worktreePath: nil)))
    }

    @Test func localBranchesRejectsNonUTF8() async throws {
        let git = URL(filePath: "/usr/bin/git")
        let client = GitClient(
            runner: FixedRunner(stdout: Data("refs/heads/a".utf8) + [0xFF, 0x00, 0x0A]), git: git)
        await #expect(throws: GitOutputError.notUTF8) {
            _ = try await client.localBranches(commonGitDir: URL(filePath: "/tmp/x/.git"))
        }
    }

    @Test func localBranchesAreShortNames() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.git(["branch", "feat/a"], in: fixture.repo)
        let names = try await GitClient(runner: ProcessRunner(), git: fixture.gitURL)
            .localBranches(commonGitDir: fixture.commonGitDir)
        #expect(names == ["feat/a", "main"])
    }

    @Test func detachedWorktreeIsAnOwnerWithoutBranch() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let tree = try fixture.addWorktree(branch: "ft-det")
        try fixture.git(["checkout", "--detach"], in: tree)
        try fixture.git(["branch", "-D", "ft-det"], in: fixture.repo)

        let result = await reader().read(roots: [fixture.root])
        let owners = result.inventories.flatMap(\.owners)
        #expect(owners.contains(DatabaseOwner(repoName: "repo", branch: nil, worktreePath: tree)))
        #expect(!owners.contains { $0.branch == "ft-det" })
    }

    private func lock(_ url: URL) throws {
        try #require(getuid() != 0, "chmod 000 does not block reads for root")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path(percentEncoded: false))
    }

    private func unlock(_ url: URL) {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: url.path(percentEncoded: false))
    }

    @Test func unreadableFolderWithARepositoryMakesTheListIncomplete() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let locked = fixture.root.appending(path: "locked", directoryHint: .isDirectory)
        let hidden = locked.appending(path: "hidden", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try fixture.git(["init", "--initial-branch=main"], in: hidden)
        try lock(locked)
        defer { unlock(locked) }

        let result = await reader().read(roots: [fixture.root])
        #expect(!result.isComplete)
        #expect(result.unreadablePaths == [canonicalURL(locked)])
        #expect(result.failedRepos.isEmpty)
    }

    @Test func unreadableFolderInsideACheckoutIsNotAGap() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let data = fixture.repo.appending(path: "docker-data", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try lock(data)
        defer { unlock(data) }

        let result = await reader().read(roots: [fixture.root])
        #expect(result.isComplete)
        #expect(result.unreadablePaths.isEmpty)
    }

    /// "Inside a checkout" compares whole path components: `repo-2` next to the checkout `repo` is not inside it.
    @Test func unreadableSiblingWithACheckoutNamePrefixIsAGap() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let sibling = fixture.root.appending(path: fixture.repo.lastPathComponent + "-2", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try lock(sibling)
        defer { unlock(sibling) }

        let result = await reader().read(roots: [fixture.root])
        let checkout = result.inventories.flatMap(\.owners).compactMap(\.worktreePath)
        try #require(checkout.map(\.lastPathComponent) == ["repo"], "\(checkout)")
        #expect(!result.isComplete)
        #expect(result.unreadablePaths == [canonicalURL(sibling)])
    }

    @Test func missingRootIsNotAGap() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let missing = fixture.root.appending(path: "no-such-root", directoryHint: .isDirectory)

        let result = await reader().read(roots: [missing, fixture.root])
        #expect(result.isComplete)
        #expect(result.inventories.map(\.repoName).sorted() == ["remote", "repo"])
    }
}
