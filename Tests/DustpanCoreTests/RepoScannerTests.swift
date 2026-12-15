import Foundation
import Testing

@testable import DustpanCore

/// Hand-built directory layouts in a temp directory; the scanner runs no processes.
private final class ScanSandbox: @unchecked Sendable {
    let root: URL
    private let fm = FileManager.default

    init() throws {
        let tmp = FileManager.default.temporaryDirectory.path(percentEncoded: false)
        let real = try #require(realpath(tmp, nil))
        defer { free(real) }
        root = normalizedPath(String(cString: real) + "/dustpan-scan-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func cleanup() {
        // Restore permissions possibly removed by a test, then delete.
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appending(path: "locked").path)
        try? fm.removeItem(at: root)
    }

    @discardableResult
    func dir(_ rel: String) throws -> URL {
        let url = at(rel)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Canonical-form URL (as the scanner reports them) for a path relative to the sandbox.
    func at(_ rel: String) -> URL { normalizedPath(p(root) + "/" + rel) }

    /// A repo directory with a real-looking `.git` folder; returns the `.git` URL.
    @discardableResult
    func repo(_ rel: String) throws -> URL {
        let git = try dir(rel + "/.git")
        try "ref: refs/heads/main\n".write(to: git.appending(path: "HEAD"), atomically: true, encoding: .utf8)
        try dir(rel + "/.git/objects")
        try dir(rel + "/.git/refs")
        return git
    }

    func bare(_ rel: String) throws -> URL {
        let url = try dir(rel)
        try "ref: refs/heads/main\n".write(to: url.appending(path: "HEAD", directoryHint: .notDirectory), atomically: true, encoding: .utf8)
        try dir(rel + "/objects")
        try dir(rel + "/refs")
        return url
    }

    /// A worktree directory whose `.git` file holds `gitdir: <target>`.
    @discardableResult
    func gitFile(_ rel: String, target: String) throws -> URL {
        let url = try dir(rel)
        try "gitdir: \(target)\n".write(to: url.appending(path: ".git"), atomically: true, encoding: .utf8)
        return url
    }

    /// `<common>/worktrees/<name>` administrative directory.
    @discardableResult
    func adminDir(common: URL, name: String) throws -> URL {
        let url = normalizedPath(p(common) + "/worktrees/\(name)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func symlink(_ rel: String, to target: URL) throws {
        try fm.createSymbolicLink(at: at(rel), withDestinationURL: target)
    }
}

private func p(_ url: URL) -> String { url.path(percentEncoded: false) }

@Suite struct RepoScannerTests {
    @Test func repoWithTwoWorktreesYieldsOneCommonDir() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let git = try box.repo("proj/main-repo")
        let adminA = try box.adminDir(common: git, name: "feature-a")
        let adminB = try box.adminDir(common: git, name: "feature-b")
        try box.gitFile("proj/wt/feature-a", target: p(adminA))
        try box.gitFile("proj/wt/feature-b", target: p(adminB))

        let result = RepoScanner().scan(roots: [box.root])
        #expect(result.commonGitDirs == [git])
        #expect(result.unknownToGitDirs.isEmpty)
        #expect(result.liveWorktreeRecords == [p(adminA), p(adminB)])
    }

    @Test func bareRepositoryIsFound() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let bare = try box.bare("srv/thing.git")
        let result = RepoScanner().scan(roots: [box.root])
        #expect(result.commonGitDirs == [bare])
    }

    @Test func worktreeWithDanglingGitFileIsUnknownToGit() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let gone = p(box.at("nowhere/worktrees/feature-x"))
        let orphan = try box.gitFile("wt/feature-x", target: gone)
        let result = RepoScanner().scan(roots: [box.root])
        #expect(result.unknownToGitDirs == [orphan])
        #expect(result.commonGitDirs.isEmpty)
        #expect(result.liveWorktreeRecords.isEmpty)
    }

    @Test func relativeGitdirIsResolvedAgainstTheDirectoryHoldingTheFile() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let git = try box.repo("proj/repo")
        try box.adminDir(common: git, name: "ft-101")
        try box.gitFile("proj/repo-ft-101", target: "../repo/.git/worktrees/ft-101")
        // dangling relative path
        let orphan = try box.gitFile("proj/repo-ft-102", target: "../repo/.git/worktrees/ft-102")

        let result = RepoScanner().scan(roots: [box.root])
        #expect(result.commonGitDirs == [git])
        #expect(result.unknownToGitDirs == [orphan])
    }

    @Test func submoduleGitFileIsNeitherWorktreeNorUnknown() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let git = try box.repo("super")
        let modules = try box.dir("super/.git/modules/lib")
        try box.gitFile("super/vendored-lib", target: p(modules))
        // submodule whose gitdir no longer exists must not be reported as unknown either
        try box.gitFile("super/gone-lib", target: "../.git/modules/gone")

        let result = RepoScanner().scan(roots: [box.root])
        #expect(result.commonGitDirs == [git])
        #expect(result.unknownToGitDirs.isEmpty)
    }

    @Test func skippedDirectoriesAreNotEntered() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        for name in ["node_modules", ".build", "target", "vendor", "Pods", "DerivedData"] {
            try box.repo("app/\(name)/inner")
        }
        let result = RepoScanner().scan(roots: [box.root])
        #expect(result.commonGitDirs.isEmpty)
    }

    @Test func symlinkToRepositoryDoesNotDuplicate() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let git = try box.repo("real/repo")
        try box.symlink("alias", to: normalizedPath(p(git.deletingLastPathComponent())))
        let result = RepoScanner().scan(roots: [box.root])
        #expect(result.commonGitDirs == [git])
    }

    @Test func overlappingRootsDoNotDuplicate() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let git = try box.repo("a/repo")
        let result = RepoScanner().scan(roots: [box.root, box.at("a")])
        #expect(result.commonGitDirs == [git])
    }

    @Test func depthLimitIsRespected() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let atLimit = try box.repo("a/b/c/d")
        try box.repo("a/b/c/d2/e")
        let result = RepoScanner(maxDepth: 4).scan(roots: [box.root])
        #expect(result.commonGitDirs == [atLimit])
    }

    @Test func rootItselfMayBeARepository() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let git = try box.repo("solo")
        let result = RepoScanner().scan(roots: [box.at("solo")])
        #expect(result.commonGitDirs == [git])
    }

    @Test func missingRootAndUnreadableDirectoryAreSkippedSilently() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let git = try box.repo("ok/repo")
        let locked = try box.dir("locked")
        try box.repo("locked/hidden")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let missing = box.at("does-not-exist")

        let result = RepoScanner().scan(roots: [missing, box.root])
        #expect(result.commonGitDirs == [git])
        #expect(result.unknownToGitDirs.isEmpty)
        // The missing root is no gap; the folder that exists but cannot be listed is.
        #expect(result.unreadable == [locked])
    }

    @Test func defaultRootsAreOnlyExistingFoldersInHome() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let dev = try box.dir("dev")
        let src = try box.dir("src")
        try "x".write(to: box.root.appending(path: "code"), atomically: true, encoding: .utf8)  // a file, not a folder
        let roots = RepoScanner.defaultRoots(home: box.root)
        #expect(roots == [dev, src])
        #expect(RepoScanner.defaultRootNames == ["dev", "Developer", "Projects", "code", "src"])
    }

    @Test func symlinkedDefaultRootIsKeptInItsRealForm() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let real = try box.dir("elsewhere/projects")
        try box.symlink("dev", to: real)
        try box.symlink("src", to: box.at("nowhere"))  // dangling
        try "x".write(to: box.at("file"), atomically: true, encoding: .utf8)
        try box.symlink("code", to: box.at("file"))  // a file, not a folder
        #expect(RepoScanner.defaultRoots(home: box.root) == [real])
    }

    @Test func targetOnAbsentVolumeIsNotReported() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        try box.gitFile("wt/feature-x", target: "/Volumes/dustpan-absent-\(UUID().uuidString)/repo/.git/worktrees/feature-x")
        let result = RepoScanner().scan(roots: [box.root])
        #expect(result.unknownToGitDirs.isEmpty)
        #expect(result.commonGitDirs.isEmpty)
    }

    @Test func targetBehindUnsearchableDirectoryIsNotReported() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let locked = try box.dir("locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        try box.gitFile("wt/feature-x", target: p(locked) + "/repo/.git/worktrees/feature-x")
        let result = RepoScanner().scan(roots: [box.at("wt")])
        #expect(result.unknownToGitDirs.isEmpty)
    }

    @Test func danglingNonWorktreeTargetIsNotReported() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        try box.gitFile("checkout", target: p(box.at("elsewhere/foo.git")))
        let result = RepoScanner().scan(roots: [box.root])
        #expect(result.unknownToGitDirs.isEmpty)
    }

    @Test func relativeGitdirThroughSymlinkedParentResolves() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let git = try box.repo("real/repo")
        try box.adminDir(common: git, name: "ft-1")
        try box.dir("real/wt")
        try box.symlink("link", to: box.at("real/wt"))
        try box.gitFile("real/wt/ft-1", target: "../../repo/.git/worktrees/ft-1")
        let result = RepoScanner().scan(roots: [box.at("link")])
        #expect(result.commonGitDirs == [git])
        #expect(result.unknownToGitDirs.isEmpty)
    }

    @Test func nestedCloneAndOrphanInsideWorktreeAreFound() throws {
        let box = try ScanSandbox()
        defer { box.cleanup() }
        let git = try box.repo("meta")
        let admin = try box.adminDir(common: git, name: "wt")
        try box.gitFile("meta-wt", target: p(admin))
        let nested = try box.repo("meta-wt/sub-api")
        let orphan = try box.gitFile("meta-wt/sub-wt", target: p(box.at("gone/worktrees/x")))
        let result = RepoScanner().scan(roots: [box.at("meta-wt")])
        #expect(result.commonGitDirs == [git, nested])
        #expect(result.unknownToGitDirs == [orphan])
    }
}
