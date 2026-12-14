import Foundation
import Testing

@testable import DustpanCore

private struct FixedUsage: UsageProbing {
    var paths: Set<String> = []
    func pathsInUse() async throws -> Set<String> { paths }
}

private struct TrashBoom: Error {}

/// Fails `git update-ref -d` (branch deletion) with a canned error; everything else runs for real.
private struct FailingBranchDelete: CommandRunning {
    let inner = ProcessRunner()
    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        if args.contains("update-ref") && args.contains("-d") {
            return ProcessResult(status: 1, stdout: Data(), stderr: Data("boom: locked\nmore\n".utf8))
        }
        return try await inner.run(tool, args, cwd: cwd, env: env, unsetting: unsetting)
    }
}

/// Runs everything for real and remembers the environment of each `config` call.
private final class RecordingRunner: CommandRunning, @unchecked Sendable {
    let inner = ProcessRunner()
    private let lock = NSLock()
    private var configEnvs: [[String: String]] = []
    var configCalls: [[String: String]] { lock.withLock { configEnvs } }
    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        if args.contains("--remove-section") { lock.withLock { configEnvs.append(env) } }
        return try await inner.run(tool, args, cwd: cwd, env: env, unsetting: unsetting)
    }
}

/// Fails `git worktree list` once `dir` is gone (after the Trash took it); everything else runs for real.
private struct FailsListingOnceTrashed: CommandRunning {
    let dir: URL
    let inner = ProcessRunner()
    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        if args.contains("worktree") && !FileManager.default.fileExists(atPath: dir.path) {
            return ProcessResult(status: 128, stdout: Data(), stderr: Data("fatal: boom\n".utf8))
        }
        return try await inner.run(tool, args, cwd: cwd, env: env, unsetting: unsetting)
    }
}

/// Every create-only `update-ref` fails and no candidate pin name holds the commit; the rest runs for real.
private struct NoPinNameRunner: CommandRunning {
    let inner = ProcessRunner()
    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        let refused = ProcessResult(status: 1, stdout: Data(), stderr: Data())
        // No filter or hook names: keeps the 2000 calls quick.
        if args.contains("--list") { return ProcessResult(status: 0, stdout: Data(), stderr: Data()) }
        if args.contains("update-ref") { return refused }
        if args.contains("rev-parse") && args.contains(where: { $0.hasPrefix("refs/dustpan/kept/") }) {
            return refused
        }
        return try await inner.run(tool, args, cwd: cwd, env: env, unsetting: unsetting)
    }
}

private struct Setup {
    let fixture: GitFixture
    let trash: TestTrash
    let client: GitClient

    init(trash: TestTrash? = nil, runner: CommandRunning = ProcessRunner()) throws {
        fixture = try GitFixture()
        self.trash = try trash ?? TestTrash()
        client = GitClient(runner: runner, git: fixture.gitURL)
    }

    /// The same fixture and Trash, with git run through `runner`.
    init(sharing other: Setup, runner: CommandRunning) {
        fixture = other.fixture
        trash = other.trash
        client = GitClient(runner: runner, git: other.fixture.gitURL)
    }

    func remover(usage: Set<String> = [], now: Date = Date()) -> WorktreeRemover {
        WorktreeRemover(
            git: client, usage: FixedUsage(paths: usage), trash: trash, policy: WorktreePolicy(),
            now: { now })
    }

    func entry(for dir: URL) async throws -> GitWorktreeEntry {
        let all = try await client.worktrees(commonGitDir: fixture.commonGitDir)
        let want = canonicalURL(dir) ?? dir
        return try #require(all.first { ($0.path == want) || canonicalURL($0.path) == want })
    }

    func remove(
        _ dir: URL, usage: Set<String> = [], pr: MatchedPR? = nil, confirmed: Bool = false,
        shownUnsaved: UnsavedSnapshot? = nil, now: Date = Date()
    ) async throws -> RemovalOutcome {
        let e = try await entry(for: dir)
        return try await remover(usage: usage, now: now).remove(
            e, commonGitDir: fixture.commonGitDir, baseRef: "origin/main", localBaseBranch: "main", pr: pr,
            confirmed: confirmed, shownUnsaved: shownUnsaved)
    }

    func facts(_ dir: URL) async throws -> WorktreeFacts {
        try await client.facts(
            for: try await entry(for: dir), commonGitDir: fixture.commonGitDir, baseRef: "origin/main",
            localBaseBranch: "main")
    }

    /// Hides `pattern` from the outer repository's `git status` (as a gitignored folder would be).
    func exclude(_ pattern: String) throws {
        let file = fixture.commonGitDir.appending(path: "info/exclude")
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        try (old + pattern + "\n").write(to: file, atomically: true, encoding: .utf8)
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
        #expect(s.trash.trashedOriginals.count == 2)  // directory + worktree record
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

    @Test func confirmationIsRefusedWhenUnsavedWorkGrewSinceShown() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/grew")
        try "scratch".write(to: dir.appending(path: "note.txt"), atomically: true, encoding: .utf8)
        let shown = UnsavedSnapshot(dirtyFiles: ["note.txt"], unpushedShas: [])
        try "later".write(to: dir.appending(path: "later.txt"), atomically: true, encoding: .utf8)

        await #expect(throws: RemovalError.changedSinceConfirmation) {
            _ = try await s.remove(dir, confirmed: true, shownUnsaved: shown)
        }

        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "note.txt").path))
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "later.txt").path))
        #expect(s.trash.trashedOriginals.isEmpty)
        #expect(try s.listed().contains("feature-grew"))
    }

    @Test func confirmationIsRefusedWhenACommitWasAddedSinceShown() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/commit")
        try s.fixture.commit(in: dir, file: "a.txt", message: "one")
        let first = try s.fixture.git(["rev-parse", "HEAD"], in: dir)
        let shown = UnsavedSnapshot(dirtyFiles: [], unpushedShas: [first])
        try s.fixture.commit(in: dir, file: "b.txt", message: "two")

        await #expect(throws: RemovalError.changedSinceConfirmation) {
            _ = try await s.remove(dir, confirmed: true, shownUnsaved: shown)
        }
        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    @Test func confirmationMatchingWhatWasShownProceeds() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/same")
        try "scratch".write(to: dir.appending(path: "note.txt"), atomically: true, encoding: .utf8)
        try s.fixture.commit(in: dir, file: "a.txt", message: "one")
        let sha = try s.fixture.git(["rev-parse", "HEAD"], in: dir)
        let shown = UnsavedSnapshot(dirtyFiles: ["note.txt", "unrelated.txt"], unpushedShas: [sha])

        let outcome = try await s.remove(dir, confirmed: true, shownUnsaved: shown)

        #expect(outcome.trashedTo != nil)
        #expect(outcome.branchKept == "feature/same")
        #expect(!FileManager.default.fileExists(atPath: dir.path))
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
        // only the record moved, never a working directory
        #expect(s.trash.trashedOriginals.map(\.lastPathComponent) == ["feature-gone"])
        #expect(s.trash.trashedOriginals.allSatisfy { $0.path.contains("/.git/worktrees/") })
    }

    @Test func mainWorktreeIsRefused() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let main = try await s.entry(for: s.fixture.repo)

        await #expect(throws: RemovalError.notDeletable([])) {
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

    private struct FailingUsage: UsageProbing {
        func pathsInUse() async throws -> Set<String> { throw ProcessError.toolNotFound("lsof") }
    }

    @Test func unknownToGitInUseOrFailedProbeIsRefused() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = s.fixture.root.appending(path: "busy-leftover", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let busy = try #require(canonicalURL(dir)).path(percentEncoded: false)
        await #expect(throws: RemovalError.notDeletable([.unknownToGit, .inUse])) {
            _ = try await s.remover(usage: [busy]).removeUnknownToGit(dir, confirmed: true)
        }
        let failing = WorktreeRemover(
            git: s.client, usage: FailingUsage(), trash: s.trash, policy: WorktreePolicy(), now: { Date() })
        await #expect(throws: RemovalError.notDeletable([.unknownToGit, .inUse])) {
            _ = try await failing.removeUnknownToGit(dir, confirmed: true)
        }
        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(s.trash.trashedOriginals.isEmpty)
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

    private func mergedWorktree(_ s: Setup, _ branch: String) throws -> URL {
        let dir = try s.fixture.addWorktree(branch: branch)
        try s.fixture.commit(in: dir, file: "m.txt", message: "work")
        try s.fixture.push(branch: branch, in: dir)
        try s.fixture.merge(branch: branch, squash: false)
        return dir
    }

    @Test func otherMissingWorktreeRecordSurvives() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let a = try mergedWorktree(s, "feature/a")
        let b = try s.fixture.addWorktree(branch: "feature/b")
        try s.fixture.git(["checkout", "--detach"], in: b)
        try s.fixture.commit(in: b, file: "b.txt", message: "local only")
        let sha = try s.fixture.git(["rev-parse", "HEAD"], in: b)
        try FileManager.default.moveItem(at: b, to: s.fixture.root.appending(path: "moved-b"))

        let outcome = try await s.remove(a)

        #expect(outcome.pruned)
        #expect(try !s.listed().contains("feature-a"))
        #expect(try s.listed().contains("feature-b"))
        let record = s.fixture.commonGitDir.appending(path: "worktrees/feature-b")
        #expect(FileManager.default.fileExists(atPath: record.path))
        #expect(try s.fixture.git(["cat-file", "-t", sha], in: s.fixture.repo) == "commit")
        // the selected record went to the Trash, not away
        #expect(s.trash.trashedOriginals.contains { $0.lastPathComponent == "feature-a" && $0.path.contains("/worktrees/") })
    }

    @Test func nestedWorktreeIsNotTrashedWithItsParent() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let a2 = try s.fixture.addWorktree(branch: "feature/a2")
        let inner = a2.appending(path: ".worktrees/b")
        try s.fixture.git(["worktree", "add", "-b", "feature/b", inner.path, "main"], in: s.fixture.repo)

        await #expect(throws: RemovalError.outsideObject) { _ = try await s.remove(a2, confirmed: true) }

        #expect(FileManager.default.fileExists(atPath: inner.path))
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    @Test func unknownDirWithNestedRepoIsRefused() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = s.fixture.root.appending(path: "holder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: dir.appending(path: "sub/.git"), withIntermediateDirectories: true)

        await #expect(throws: RemovalError.outsideObject) {
            _ = try await s.remover().removeUnknownToGit(dir, confirmed: true)
        }
        #expect(FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func failedBranchDeletionIsReportedNotSwallowed() async throws {
        let s = try Setup(runner: FailingBranchDelete())
        defer { s.cleanup() }
        let dir = try mergedWorktree(s, "feature/p")

        let outcome = try await s.remove(dir)

        #expect(outcome.trashedTo != nil)
        #expect(outcome.pruned)
        #expect(outcome.branchDeleted == nil)
        #expect(outcome.branchKept == "feature/p")
        #expect(outcome.problems.count == 1)
        #expect(outcome.problems.first?.contains("boom: locked") == true)
        #expect(try s.branches().contains("feature/p"))
    }

    @Test func failedRecordRemovalIsReported() async throws {
        let s = try Setup(trash: TestTrash(failure: TrashBoom(), succeedFirst: 1))
        defer { s.cleanup() }
        let dir = try mergedWorktree(s, "feature/q")

        let outcome = try await s.remove(dir)

        #expect(outcome.trashedTo != nil)
        #expect(!outcome.pruned)
        #expect(outcome.branchDeleted == nil)
        #expect(outcome.branchKept == "feature/q")
        #expect(outcome.problems.contains { $0.hasPrefix("worktree record") })
        #expect(try s.branches().contains("feature/q"))
    }

    @Test func unreachableDetachedCommitIsPinned() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/k")
        try s.fixture.git(["checkout", "--detach"], in: dir)
        try s.fixture.commit(in: dir, file: "k.txt", message: "only here")
        let sha = try s.fixture.git(["rev-parse", "HEAD"], in: dir)

        let outcome = try await s.remove(dir, confirmed: true)

        #expect(outcome.trashedTo != nil)
        let ref = try #require(outcome.keptRef)
        #expect(ref == "refs/dustpan/kept/feature-k-\(sha.prefix(12))")
        #expect(try s.fixture.git(["rev-parse", ref], in: s.fixture.repo) == sha)
        #expect(outcome.pruned)
    }

    private func detachedWithLocalCommit(_ s: Setup, _ branch: String, file: String) throws -> (URL, String) {
        let dir = try s.fixture.addWorktree(branch: branch)
        try s.fixture.git(["checkout", "--detach"], in: dir)
        try s.fixture.commit(in: dir, file: file, message: "only here \(file)")
        return (dir, try s.fixture.git(["rev-parse", "HEAD"], in: dir))
    }

    @Test func reusedIdsDoNotOverwriteEarlierPins() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let (d1, sha1) = try detachedWithLocalCommit(s, "feature/r", file: "one.txt")
        let first = try await s.remove(d1, confirmed: true)
        // The record is gone, so git reuses the id for the next worktree of the same name.
        let (d2, sha2) = try detachedWithLocalCommit(s, "feature-r", file: "two.txt")
        let second = try await s.remove(d2, confirmed: true)

        #expect(sha1 != sha2)
        let r1 = try #require(first.keptRef)
        let r2 = try #require(second.keptRef)
        #expect(r1 != r2)
        #expect(try s.fixture.git(["rev-parse", r1], in: s.fixture.repo) == sha1)
        #expect(try s.fixture.git(["rev-parse", r2], in: s.fixture.repo) == sha2)
    }

    @Test func branchConfigIsRemovedWithTheBranch() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try mergedWorktree(s, "feature/c")
        #expect(try s.fixture.git(["config", "--get", "branch.feature/c.merge"], in: s.fixture.repo) != "")

        let outcome = try await s.remove(dir)

        #expect(outcome.branchDeleted == "feature/c")
        #expect(outcome.problems.isEmpty)
        let r = try await ProcessRunner().run(
            s.fixture.gitURL, ["--git-dir=" + s.fixture.commonGitDir.path, "config", "--get", "branch.feature/c.merge"])
        #expect(r.status == 1)
    }

    @Test func branchConfigRemovalRunsInTheCLocale() async throws {
        let runner = RecordingRunner()
        let s = try Setup(runner: runner)
        defer { s.cleanup() }
        let dir = try mergedWorktree(s, "feature/locale")

        let outcome = try await s.remove(dir)

        #expect(outcome.branchDeleted == "feature/locale")
        #expect(runner.configCalls.map { $0["LC_ALL"] } == ["C"])
    }

    @Test func relativeWorktreePathsAreUnderstood() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try mergedWorktree(s, "feature/rel")
        let record = s.fixture.commonGitDir.appending(path: "worktrees/feature-rel")
        // Rewrite both links by hand in the relative form git >= 2.48 writes.
        try "gitdir: ../../repo/.git/worktrees/feature-rel\n".write(
            to: dir.appending(path: ".git"), atomically: true, encoding: .utf8)
        try "../../../../repo-wt/feature-rel/.git\n".write(
            to: record.appending(path: "gitdir"), atomically: true, encoding: .utf8)
        #expect(try s.listed().contains("feature-rel"))

        let outcome = try await s.remove(dir)

        #expect(outcome.pruned)
        #expect(outcome.trashedTo != nil)
        #expect(try !s.listed().contains("feature-rel"))
    }

    @Test func relativeLinkOfMissingWorktreeIsMatched() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/relgone")
        let record = s.fixture.commonGitDir.appending(path: "worktrees/feature-relgone")
        try "../../../../repo-wt/feature-relgone/.git\n".write(
            to: record.appending(path: "gitdir"), atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: dir)

        let outcome = try await s.remove(dir)

        #expect(outcome.pruned)
        #expect(outcome.trashedTo == nil)
        #expect(try !s.listed().contains("feature-relgone"))
    }

    // MARK: - Other repositories inside the tree

    private static let monthLater = Date().addingTimeInterval(30 * 86_400)

    /// A clean worktree (idle a month by the remover's clock) holding a gitignored clone with an unpushed commit.
    private func treeWithNestedClone(_ s: Setup, _ branch: String) throws -> (dir: URL, inner: URL) {
        let dir = try s.fixture.addWorktree(branch: branch)
        let inner = dir.appending(path: "libs/inner", directoryHint: .isDirectory)
        try s.fixture.git(["clone", s.fixture.remote.path, inner.path], in: s.fixture.root)
        try s.fixture.git(["config", "user.name", "Fixture"], in: inner)
        try s.fixture.git(["config", "user.email", "fixture@example.com"], in: inner)
        try s.fixture.git(["config", "commit.gpgsign", "false"], in: inner)
        try s.fixture.commit(in: inner, file: "only-here.txt", message: "unpushed in the nested clone")
        try s.exclude("libs/")
        return (dir, inner)
    }

    /// A clean worktree holding a worktree of another repository, with an uncommitted file in it.
    private func treeWithForeignWorktree(_ s: Setup, _ branch: String) throws -> (dir: URL, inner: URL) {
        let dir = try s.fixture.addWorktree(branch: branch)
        let other = s.fixture.root.appending(path: "other", directoryHint: .isDirectory)
        try s.fixture.git(["init", "--initial-branch=main", other.path], in: s.fixture.root)
        try s.fixture.git(["config", "user.name", "Fixture"], in: other)
        try s.fixture.git(["config", "user.email", "fixture@example.com"], in: other)
        try s.fixture.git(["config", "commit.gpgsign", "false"], in: other)
        try s.fixture.commit(in: other, file: "o.txt", message: "other initial")
        let inner = dir.appending(path: "libs/foreign", directoryHint: .isDirectory)
        try s.fixture.git(["worktree", "add", "-b", "ft-foreign", inner.path, "main"], in: other)
        try "unsaved".write(to: inner.appending(path: "draft.txt"), atomically: true, encoding: .utf8)
        try s.exclude("libs/")
        return (dir, inner)
    }

    private func expectRefusedUntouched(_ s: Setup, dir: URL, inner: URL, marker: String) async throws {
        let facts = try await s.facts(dir)
        #expect(facts.dirtyFiles.isEmpty)
        #expect(facts.unpushedCommits.isEmpty)
        #expect(facts.nestedRepos == [try #require(canonicalURL(inner)).path(percentEncoded: false)])
        let verdict = evaluate(facts, pr: nil, inUse: false, now: Self.monthLater, policy: WorktreePolicy())
        #expect(verdict.badges.contains(.containsRepos))
        #expect(verdict.badges.contains { if case .stale = $0 { true } else { false } })
        #expect(!verdict.preselected)
        #expect(verdict.requiresConfirmation)

        await #expect(throws: RemovalError.confirmationRequired) {
            _ = try await s.remove(dir, now: Self.monthLater)
        }
        #expect(FileManager.default.fileExists(atPath: inner.appending(path: marker).path))
        #expect(FileManager.default.fileExists(atPath: inner.appending(path: ".git").path))
        #expect(s.trash.trashedOriginals.isEmpty)
        #expect(try s.listed().contains(dir.lastPathComponent))
    }

    @Test func nestedCloneWithUnpushedCommitIsNotPreselectedNorRemovedUnconfirmed() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let (dir, inner) = try treeWithNestedClone(s, "feature/nest")
        try await expectRefusedUntouched(s, dir: dir, inner: inner, marker: "only-here.txt")
    }

    @Test func nestedForeignWorktreeWithDirtyFileIsNotPreselectedNorRemovedUnconfirmed() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let (dir, inner) = try treeWithForeignWorktree(s, "feature/foreign")
        try await expectRefusedUntouched(s, dir: dir, inner: inner, marker: "draft.txt")
    }

    @Test func confirmedNestedReposMatchingWhatWasShownAreRemovedAndReported() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let (dir, _) = try treeWithNestedClone(s, "feature/nest-ok")
        let root = try #require(canonicalURL(dir)).path(percentEncoded: false)
        let shown = UnsavedSnapshot(try await s.facts(dir))

        let outcome = try await s.remove(dir, confirmed: true, shownUnsaved: shown, now: Self.monthLater)

        let trashed = try #require(outcome.trashedTo)
        #expect(outcome.nestedRepos == [root + "/libs/inner"])
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(FileManager.default.fileExists(atPath: trashed.appending(path: "libs/inner/only-here.txt").path))
    }

    @Test func confirmationIsRefusedWhenANestedRepoAppearedSinceShown() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let (dir, inner) = try treeWithNestedClone(s, "feature/nest-grew")
        let shown = UnsavedSnapshot(try await s.facts(dir))
        let late = dir.appending(path: "libs/late", directoryHint: .isDirectory)
        try s.fixture.git(["init", late.path], in: s.fixture.root)

        await #expect(throws: RemovalError.changedSinceConfirmation) {
            _ = try await s.remove(dir, confirmed: true, shownUnsaved: shown, now: Self.monthLater)
        }
        #expect(FileManager.default.fileExists(atPath: inner.appending(path: "only-here.txt").path))
        #expect(FileManager.default.fileExists(atPath: late.path))
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    // MARK: - Squash-merged pull requests

    private func squashMerged(_ s: Setup, _ branch: String) throws -> (dir: URL, tip: String) {
        let dir = try s.fixture.addWorktree(branch: branch)
        try s.fixture.commit(in: dir, file: "s.txt", message: "work")
        try s.fixture.push(branch: branch, in: dir)
        try s.fixture.merge(branch: branch, squash: true)
        try s.fixture.git(["push", "origin", "--delete", branch], in: dir)
        return (dir, try s.fixture.git(["rev-parse", "HEAD"], in: dir))
    }

    @Test func squashMergedBranchCoveredByThePRIsRemovedAndDeleted() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let (dir, tip) = try squashMerged(s, "feature/sq")

        let outcome = try await s.remove(dir, pr: MatchedPR(state: .merged, headOid: tip, coversTip: true))

        #expect(outcome.trashedTo != nil)
        #expect(outcome.pruned)
        #expect(outcome.branchDeleted == "feature/sq")
        #expect(try !s.branches().contains("feature/sq"))
    }

    @Test func tipMovedPastThePRHeadIsUnsavedAgain() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let (dir, tip) = try squashMerged(s, "feature/sq-ahead")
        // The scan saw the tip covered; a commit made since is on no server.
        let scanned = MatchedPR(state: .merged, headOid: tip, coversTip: true)
        try s.fixture.commit(in: dir, file: "after.txt", message: "after the scan")

        await #expect(throws: RemovalError.confirmationRequired) { _ = try await s.remove(dir, pr: scanned) }

        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "after.txt").path))
        #expect(try s.branches().contains("feature/sq-ahead"))
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    @Test func coverageClaimIsCheckedNotTrusted() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let (dir, _) = try squashMerged(s, "feature/sq-claim")
        let foreign = MatchedPR(state: .merged, headOid: String(repeating: "a", count: 40), coversTip: true)

        await #expect(throws: RemovalError.confirmationRequired) { _ = try await s.remove(dir, pr: foreign) }

        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(try s.branches().contains("feature/sq-claim"))
    }

    @Test func mergedPRNoLongerMatchingTheTipDoesNotDeleteTheBranch() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let (dir, tip) = try squashMerged(s, "feature/sq-reused")
        let scanned = MatchedPR(state: .merged, headOid: tip, coversTip: true)
        // The branch name is reused for new work starting from today's main (pushed, so nothing is unsaved).
        try s.fixture.git(["fetch", "origin"], in: dir)
        try s.fixture.git(["reset", "--hard", "origin/main"], in: dir)

        let outcome = try await s.remove(dir, pr: scanned)

        #expect(outcome.trashedTo != nil)
        #expect(outcome.branchDeleted == nil)
        #expect(outcome.branchKept == "feature/sq-reused")
        #expect(try s.branches().contains("feature/sq-reused"))
    }

    // MARK: - Moved and offline worktrees

    @Test func worktreeOnAnUnmountedVolumeIsNotPruned() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "feature/offline")
        try FileManager.default.removeItem(at: dir)
        let record = s.fixture.commonGitDir.appending(path: "worktrees/feature-offline")
        try "/Volumes/dustpan-absent-\(UUID().uuidString)/wt/feature-offline/.git\n".write(
            to: record.appending(path: "gitdir"), atomically: true, encoding: .utf8)
        let entry = try #require(try await s.client.worktrees(commonGitDir: s.fixture.commonGitDir).first(where: \.isPrunable))

        do {
            _ = try await s.remover().remove(
                entry, commonGitDir: s.fixture.commonGitDir, baseRef: "origin/main", localBaseBranch: "main", pr: nil,
                confirmed: true)
            Issue.record("expected notDeletable")
        } catch RemovalError.notDeletable(let badges) {
            #expect(badges.contains(.movedOrOffline))
        }
        #expect(FileManager.default.fileExists(atPath: record.path))
        #expect(s.trash.trashedOriginals.isEmpty)
    }

    @Test func listingFailureAfterTheTrashIsReportedAndKeepsTheBranch() async throws {
        let probe = try Setup()
        defer { probe.cleanup() }
        let dir = try mergedWorktree(probe, "feature/l")
        let s = Setup(sharing: probe, runner: FailsListingOnceTrashed(dir: dir))

        let outcome = try await s.remove(dir)

        #expect(outcome.trashedTo != nil)
        #expect(outcome.problems == ["worktree list: fatal: boom"])
        // Without proof that git forgot the tree, its branch is not deleted.
        #expect(!outcome.pruned)
        #expect(outcome.branchDeleted == nil && outcome.branchKept == "feature/l")
        #expect(try s.branches().contains("feature/l"))
    }

    @Test func branchConfigThatCannotBeRemovedIsReported() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = try mergedWorktree(s, "feature/cfg")
        // git takes this lock to write the config: an existing one makes the write fail.
        let lock = s.fixture.commonGitDir.appending(path: "config.lock", directoryHint: .notDirectory)
        try Data().write(to: lock)

        let outcome = try await s.remove(dir)

        #expect(outcome.branchDeleted == "feature/cfg")
        try #require(outcome.problems.count == 1)
        #expect(outcome.problems[0].hasPrefix("branch config feature/cfg: error: could not lock config file"))
        try FileManager.default.removeItem(at: lock)
        #expect(try s.fixture.git(["config", "--get", "branch.feature/cfg.merge"], in: s.fixture.repo) != "")
    }

    @Test func pinSkipsAForeignRefOfTheSameName() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let (dir, sha) = try detachedWithLocalCommit(s, "feature/f", file: "f.txt")
        let base = "refs/dustpan/kept/feature-f-\(sha.prefix(12))"
        let main = try s.fixture.git(["rev-parse", "main"], in: s.fixture.repo)
        try s.fixture.git(["update-ref", base, main], in: s.fixture.repo)

        let outcome = try await s.remove(dir, confirmed: true)

        #expect(outcome.keptRef == base + "-2")
        #expect(try s.fixture.git(["rev-parse", base + "-2"], in: s.fixture.repo) == sha)
        #expect(try s.fixture.git(["rev-parse", base], in: s.fixture.repo) == main)  // untouched
    }

    @Test func pinReusesARefAlreadyHoldingTheCommit() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let (dir, sha) = try detachedWithLocalCommit(s, "feature/h", file: "h.txt")
        let base = "refs/dustpan/kept/feature-h-\(sha.prefix(12))"
        try s.fixture.git(["update-ref", base, sha], in: s.fixture.repo)

        let outcome = try await s.remove(dir, confirmed: true)

        #expect(outcome.keptRef == base)
        let pins = try s.fixture.git(["for-each-ref", "--format=%(refname)", "refs/dustpan/kept/"], in: s.fixture.repo)
        #expect(pins == base)
    }

    @Test func noPinNameLeftMeansNothingMoves() async throws {
        let probe = try Setup()
        defer { probe.cleanup() }
        let (dir, _) = try detachedWithLocalCommit(probe, "feature/n", file: "n.txt")
        let s = Setup(sharing: probe, runner: NoPinNameRunner())

        await #expect(throws: RemovalError.outsideObject) { _ = try await s.remove(dir, confirmed: true) }

        #expect(FileManager.default.fileExists(atPath: dir.path))
        #expect(s.trash.trashedOriginals.isEmpty)
        #expect(try s.listed().contains("feature-n"))
    }

    @Test func unknownDirectoryWithADeadGitFileIsTrashed() async throws {
        let s = try Setup()
        defer { s.cleanup() }
        let dir = s.fixture.root.appending(path: "orphan", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "not a link\n".write(to: dir.appending(path: ".git"), atomically: true, encoding: .utf8)

        let outcome = try await s.remover().removeUnknownToGit(dir, confirmed: true)

        #expect(outcome.trashedTo != nil)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }
}
