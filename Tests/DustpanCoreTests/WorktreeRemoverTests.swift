import Foundation
import Testing

@testable import DustpanCore

private struct FixedUsage: UsageProbing {
    var paths: Set<String> = []
    func pathsInUse() async throws -> Set<String> { paths }
}

private struct TrashBoom: Error {}

private struct Setup {
    let fixture: GitFixture
    let trash: TestTrash
    let client: GitClient

    init(trash: TestTrash? = nil) throws {
        fixture = try GitFixture()
        self.trash = try trash ?? TestTrash()
        client = GitClient(runner: ProcessRunner(), git: fixture.gitURL)
    }

    func remover(usage: Set<String> = []) -> WorktreeRemover {
        WorktreeRemover(
            git: client, usage: FixedUsage(paths: usage), trash: trash, policy: WorktreePolicy(),
            now: { Date() })
    }

    func entry(for dir: URL) async throws -> GitWorktreeEntry {
        let all = try await client.worktrees(commonGitDir: fixture.commonGitDir)
        let want = canonicalURL(dir) ?? dir
        return try #require(all.first { ($0.path == want) || canonicalURL($0.path) == want })
    }

    func remove(
        _ dir: URL, usage: Set<String> = [], pr: PRState? = nil, confirmed: Bool = false
    ) async throws -> RemovalOutcome {
        let e = try await entry(for: dir)
        return try await remover(usage: usage).remove(
            e, commonGitDir: fixture.commonGitDir, baseRef: "origin/main", localBaseBranch: "main", pr: pr,
            confirmed: confirmed)
    }

    func listed() throws -> String { try fixture.git(["worktree", "list", "--porcelain"], in: fixture.repo) }
    func branches() throws -> String { try fixture.git(["branch", "--list"], in: fixture.repo) }

    func cleanup() {
        trash.cleanup()
        fixture.cleanup()
    }
}

@Suite struct WorktreeRemoverTests {
    @Test func mergedTreeIsTrashedPrunedAndBranchDeleted() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/x")
        try s.fixture.commit(in: dir, file: "x.txt", message: "work")
        try s.fixture.push(branch: "feature/x", in: dir)
        try s.fixture.merge(branch: "feature/x", squash: false)

        let outcome = try await s.remove(dir)

        #expect(outcome.branchDeleted == "feature/x")
        #expect(outcome.branchKept == nil)
        #expect(outcome.pruned)
        #expect(outcome.trashedTo != nil)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(try !s.listed().contains("feature-x"))
        #expect(try !s.branches().contains("feature/x"))
        #expect(s.trash.trashedOriginals.count == 1)
    }

    @Test func unsavedTreeNeedsConfirmation() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/dirty")
        try "scratch".write(to: dir.appending(path: "note.txt"), atomically: true, encoding: .utf8)

        await #expect(throws: RemovalError.confirmationRequired) { _ = try await s.remove(dir) }

        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "note.txt").path))
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    @Test func confirmedUnpushedTreeKeepsBranch() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/y")
        try s.fixture.push(branch: "feature/y", in: dir)
        try s.fixture.commit(in: dir, file: "a.txt", message: "one")
        try s.fixture.commit(in: dir, file: "b.txt", message: "two")
        let tip = try s.fixture.git(["rev-parse", "feature/y"], in: s.fixture.repo)

        let outcome = try await s.remove(dir, confirmed: true)

        #expect(outcome.trashedTo != nil)
        #expect(outcome.branchDeleted == nil)
        #expect(outcome.branchKept == "feature/y")
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(try s.fixture.git(["rev-parse", "feature/y"], in: s.fixture.repo) == tip)
    }

    @Test func inUseTreeIsRefused() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/busy")
        let path = try #require(canonicalURL(dir)).path(percentEncoded: false)

        do {
            _ = try await s.remove(dir, usage: [path], confirmed: true)
            Issue.record("expected notDeletable")
        } catch RemovalError.notDeletable(let badges) {
            #expect(badges.contains(.inUse))
        }
        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    @Test func prunableTreeIsOnlyPruned() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/gone")
        try FileManager.default.removeItem(at: dir)

        let outcome = try await s.remove(dir)

        #expect(outcome.trashedTo == nil)
        #expect(outcome.pruned)
        #expect(try !s.listed().contains("feature-gone"))
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    @Test func mainWorktreeIsRefused() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let main = try await s.entry(for: s.fixture.repo)

        await #expect(throws: RemovalError.self) {
            _ = try await s.remover().remove(
                main, commonGitDir: s.fixture.commonGitDir, baseRef: "origin/main", localBaseBranch: "main",
                pr: nil, confirmed: true)
        }
        #expect(FileManager.default.fileExists(atPath: s.fixture.repo.path))
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    @Test func trashFailureKeepsEntryAndBranch() async throws {
        let s = try Setup(trash: TestTrash(failure: TrashBoom()))
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/z")
        try s.fixture.commit(in: dir, file: "z.txt", message: "z")
        try s.fixture.push(branch: "feature/z", in: dir)
        try s.fixture.merge(branch: "feature/z", squash: false)

        await #expect(throws: TrashBoom.self) { _ = try await s.remove(dir) }

        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(try s.listed().contains("feature-z"))
        #expect(try s.branches().contains("feature/z"))
    }

    @Test func containmentGuardRefusesMainItsAncestorsAndGitDir() throws {
        let main = URL(filePath: "/tmp/p/repo")
        let common = URL(filePath: "/tmp/p/repo/.git")
        let home = URL(filePath: "/Users/someone")
        func ok(_ p: String) -> Bool {
            isOutsideProtectedObjects(URL(filePath: p), main: main, commonGitDir: common, home: home)
        }
        #expect(!ok("/tmp/p/repo"))
        #expect(!ok("/tmp/p"))
        #expect(!ok("/tmp"))
        #expect(!ok("/"))
        #expect(!ok("/tmp/p/repo/.git"))
        #expect(!ok("/tmp/p/repo/.git/worktrees/x"))
        #expect(!ok("/Users/someone"))
        #expect(!ok("/Users"))
        #expect(ok("/tmp/p/repo-wt/feature-x"))
        #expect(ok("/tmp/p/repo2"))
    }

    @Test func unknownToGitDirNeedsConfirmationThenTrashed() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = s.fixture.root.appending(path: "leftover", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "x".write(to: dir.appending(path: "f.txt"), atomically: true, encoding: .utf8)
        // A dangling worktree link is not a live one.
        try "gitdir: /nonexistent/dustpan/worktrees/gone\n".write(
            to: dir.appending(path: ".git"), atomically: true, encoding: .utf8)
        let remover = s.remover()

        await #expect(throws: RemovalError.confirmationRequired) {
            _ = try await remover.removeUnknownToGit(dir, confirmed: false)
        }
        #expect(FileManager.default.fileExists(atPath: dir.path))

        let outcome = try await remover.removeUnknownToGit(dir, confirmed: true)
        #expect(outcome.trashedTo != nil)
        #expect(!outcome.pruned)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func unknownToGitRefusesLiveWorktreeRootAndHome() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let live = try s.fixture.addWorktree(branch: "feature/live")
        let remover = s.remover()

        await #expect(throws: RemovalError.outsideObject) {
            _ = try await remover.removeUnknownToGit(live, confirmed: true)
        }
        await #expect(throws: RemovalError.outsideObject) {
            _ = try await remover.removeUnknownToGit(URL(filePath: "/"), confirmed: true)
        }
        await #expect(throws: RemovalError.outsideObject) {
            _ = try await remover.removeUnknownToGit(
                FileManager.default.homeDirectoryForCurrentUser, confirmed: true)
        }
        #expect(FileManager.default.fileExists(atPath: live.path))
        #expect(s.trash.trashedOriginals.isEmpty)
    }
}
