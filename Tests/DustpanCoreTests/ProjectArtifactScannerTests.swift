import Foundation
import Testing

@testable import DustpanCore

struct ProjectArtifactScannerTests {
    private let old = Date().addingTimeInterval(-30 * 86400)

    private func scanner(_ fixture: GitFixture, bigLogBytes: Int64 = 1_048_576) -> ProjectArtifactScanner {
        ProjectArtifactScanner(
            tools: ToolLocator(), runner: ProcessRunner(), staleAfterDays: 14, bigLogBytes: bigLogBytes,
            now: { Date() })
    }

    private func scan(
        _ fixture: GitFixture, usage: UsageSnapshot = UsageSnapshot(paths: [])
    ) async -> (items: [FileItem], skipped: [URL], gitMissing: Bool) {
        await scanner(fixture).scan(roots: [fixture.root], usage: usage)
    }

    private func write(_ dir: URL, _ relative: String, bytes: Int = 4096) throws {
        let file = dir.appending(path: relative, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: bytes).write(to: file)
    }

    /// Commits `.gitignore` with an old date and moves the index and reflog times back: an idle checkout.
    private func commitIgnore(_ fixture: GitFixture, in dir: URL, _ lines: [String], date: Date? = nil) throws {
        try (lines.joined(separator: "\n") + "\n").write(
            to: dir.appending(path: ".gitignore", directoryHint: .notDirectory), atomically: true, encoding: .utf8)
        try fixture.commit(in: dir, file: ".gitignore", message: "ignore", date: date ?? old)
        guard date == nil else { return }
        try age(fixture, dir)
    }

    private func age(_ fixture: GitFixture, _ dir: URL) throws {
        let gitDir = URL(filePath: try fixture.git(["rev-parse", "--absolute-git-dir"], in: dir), directoryHint: .isDirectory)
        for name in ["index", "logs/HEAD"] {
            try FileManager.default.setAttributes(
                [.modificationDate: old],
                ofItemAtPath: gitDir.appending(path: name, directoryHint: .notDirectory).path(percentEncoded: false))
        }
    }

    private func item(_ items: [FileItem], _ title: String) -> FileItem? { items.first { $0.title == title } }

    @Test func idleCheckoutOffersIgnoredArtifacts() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["node_modules/", "coverage/", "target/", "log/*.log"])
        try write(repo, "package.json")
        try write(repo, "node_modules/pkg/index.js")
        try write(repo, "coverage/lcov.info")
        try write(repo, "Cargo.toml")
        try write(repo, "target/debug/app")
        try write(repo, "log/test.log", bytes: 2 * 1_048_576)
        try write(repo, "log/small.log", bytes: 100 * 1024)

        let result = await scan(fixture)
        #expect(!result.gitMissing)
        let deps = try #require(item(result.items, "repo / node_modules"))
        #expect(deps.group == .projectDependencies && deps.action == .trash && deps.preselected && deps.selectable)
        #expect(deps.id == repo.appending(path: "node_modules") && deps.allowedRoot == repo && deps.size > 0)
        #expect(try #require(item(result.items, "repo / target")).group == .projectDependencies)
        #expect(try #require(item(result.items, "repo / coverage")).group == .projectJunk)
        let log = try #require(item(result.items, "repo / log/test.log"))
        #expect(log.group == .projectLogs && log.action == .truncate && log.badges == [.truncates] && log.preselected)
        #expect(log.size >= 2 * 1_048_576)
        #expect(item(result.items, "repo / log/small.log") == nil)
        #expect(result.items.count == 4)
    }

    @Test func trackedFolderIsNotOffered() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try fixture.commit(in: repo, file: "coverage/index.html", message: "tracked report", date: old)
        try commitIgnore(fixture, in: repo, ["node_modules/", "coverage/"])
        try write(repo, "package.json")
        try write(repo, "node_modules/pkg/index.js")

        let result = await scan(fixture)
        #expect(item(result.items, "repo / node_modules") != nil)  // the scan works
        #expect(item(result.items, "repo / coverage") == nil)
    }

    /// Only what git ignores is offered: an untracked folder or big log that no ignore rule covers stays.
    @Test func untrackedButNotIgnoredIsNotOffered() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["node_modules/"])
        try write(repo, "package.json")
        try write(repo, "node_modules/pkg/index.js")
        try write(repo, "coverage/lcov.info")
        try write(repo, "log/x.log", bytes: 2 * 1_048_576)

        let titles = await scan(fixture).items.map(\.title)
        #expect(titles == ["repo / node_modules"])
    }

    @Test func targetNeedsManifest() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["target/", "node_modules/"])
        try write(repo, "target/out.bin")
        try write(repo, "node_modules/pkg/index.js")  // no package.json either
        #expect(await scan(fixture).items.isEmpty)
        try write(repo, "pom.xml")
        #expect(item(await scan(fixture).items, "repo / target") != nil)
    }

    @Test func activeCheckoutOffersNothing() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["node_modules/"], date: Date())
        try write(repo, "package.json")
        try write(repo, "node_modules/pkg/index.js")
        let result = await scan(fixture)
        #expect(result.items.isEmpty && result.skipped.isEmpty)
    }

    @Test func checkoutInUseOffersNothing() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["node_modules/"])
        try write(repo, "package.json")
        try write(repo, "node_modules/pkg/index.js")
        #expect(item(await scan(fixture).items, "repo / node_modules") != nil)

        let busy = UsageSnapshot(paths: [repo.appending(path: "src").path(percentEncoded: false)])
        #expect(await scan(fixture, usage: busy).items.isEmpty)
        #expect(await scan(fixture, usage: .everythingInUse).items.isEmpty)
    }

    @Test func symlinkedNodeModulesSkipped() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["node_modules/"])
        let linked = try fixture.addWorktree(branch: "feature-x")
        try age(fixture, linked)
        try write(repo, "package.json")
        try write(repo, "node_modules/pkg/index.js")
        try write(linked, "package.json")
        try FileManager.default.createSymbolicLink(
            at: linked.appending(path: "node_modules"), withDestinationURL: repo.appending(path: "node_modules"))

        let result = await scan(fixture)
        #expect(result.items.count == 1)
        #expect(result.items.first?.id == repo.appending(path: "node_modules"))
    }

    @Test func cacheInsideOfferedNodeModulesNotSeparate() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["node_modules/"])
        try write(repo, "package.json")
        try write(repo, "node_modules/.cache/babel/a.json")
        try write(repo, "node_modules/pkg/index.js")
        var result = await scan(fixture)
        #expect(result.items.map(\.title) == ["repo / node_modules"])

        // Without a package.json the folder is not offered, but its cache still is.
        try FileManager.default.removeItem(at: repo.appending(path: "package.json"))
        result = await scan(fixture)
        let cache = try #require(result.items.first)
        #expect(result.items.count == 1 && cache.title == "repo / node_modules/.cache" && cache.group == .projectJunk)
    }

    @Test func nestedFoldersAndNestedRepositories() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["node_modules/", "tmp/cache/", "test-results/"])
        try write(repo, "web/package.json")
        try write(repo, "web/node_modules/a/b.js")
        try write(repo, "tmp/cache/x")
        try write(repo, "web/test-results/r.xml")
        try write(repo, "inner/.git/HEAD")  // another repository: left to its own scan
        try write(repo, "inner/package.json")
        try write(repo, "inner/node_modules/c.js")
        let titles = Set(await scan(fixture).items.map(\.title))
        #expect(titles == ["repo / web/node_modules", "repo / tmp/cache", "repo / web/test-results"])
    }

    @Test func hardLinkedLogIsNotOffered() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["log/*.log"])
        try write(repo, "log/linked.log", bytes: 2 * 1_048_576)
        try write(repo, "log/own.log", bytes: 2 * 1_048_576)
        let outside = fixture.root.appending(path: "outside.log")
        try FileManager.default.linkItem(at: repo.appending(path: "log/linked.log"), to: outside)

        let titles = await scan(fixture).items.map(\.title)
        #expect(titles == ["repo / log/own.log"])
        #expect(try Data(contentsOf: outside).count == 2 * 1_048_576)
    }

    @Test func trackedFileInsideOfferedFolderOnCaseInsensitiveVolume() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        let probe = repo.appending(path: "CaseProbe")
        try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: true)
        guard FileManager.default.fileExists(atPath: repo.appending(path: "caseprobe").path(percentEncoded: false))
        else {
            print("SKIPPED: case-sensitive volume: this regression needs a case-insensitive one; test not exercised")
            return
        }
        try FileManager.default.removeItem(at: probe)
        try commitIgnore(fixture, in: repo, ["test-results/", "coverage/"])
        try write(repo, "test-results/r.xml")  // the folder is created with the lower-case name
        try write(repo, "Test-Results/keep.txt")  // same folder on disk, tracked under another spelling
        try fixture.git(["add", "-f", "--", "Test-Results/keep.txt"], in: repo)
        try fixture.commit(in: repo, file: "other.txt", message: "force-added tracked file", date: old)
        try age(fixture, repo)
        try write(repo, "coverage/lcov.info")

        let titles = await scan(fixture).items.map(\.title)
        #expect(titles == ["repo / coverage"])
    }

    @Test func candidateThatIsItsOwnRepositoryIsNotOffered() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["coverage/", "test-results/"])
        try write(repo, "coverage/lcov.info")
        try write(repo, "test-results/r.xml")
        try fixture.git(["init", "-q", "coverage"], in: repo)
        #expect(await scan(fixture).items.map(\.title) == ["repo / test-results"])
    }

    /// Makes a folder `onDisk` and force-adds a tracked file under another spelling of the same folder.
    private func trackUnderOtherSpelling(
        _ fixture: GitFixture, ignore: [String], onDisk: String, tracked: String
    ) throws {
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ignore)
        try write(repo, onDisk)
        try write(repo, tracked)
        try fixture.git(["add", "-f", "--", tracked], in: repo)
        try fixture.commit(in: repo, file: "other.txt", message: "tracked under another spelling", date: old)
        try age(fixture, repo)
    }

    private func caseInsensitiveVolume(_ repo: URL) -> Bool {
        let probe = repo.appending(path: "CaseProbe")
        try? FileManager.default.createDirectory(at: probe, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: probe) }
        let insensitive = FileManager.default.fileExists(atPath: repo.appending(path: "caseprobe").path(percentEncoded: false))
        if !insensitive { print("SKIPPED: case-sensitive volume, this regression needs a case-insensitive one") }
        return insensitive
    }

    @Test func nonAsciiCaseDifferenceIsTracked() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        guard caseInsensitiveVolume(fixture.repo) else { return }
        try write(fixture.repo, "Keep/coverage/ok.txt")
        try trackUnderOtherSpelling(
            fixture, ignore: ["coverage/"], onDisk: "\u{FC}ber/coverage/a", tracked: "\u{DC}ber/coverage/keep")
        try write(fixture.repo, "Keep/coverage/ok.txt")
        #expect(await scan(fixture).items.map(\.title) == ["repo / Keep/coverage"])
    }

    /// The index holds the decomposed spelling (`core.precomposeunicode=false`), the folder on disk the composed
    /// one: git cannot match them, the Unicode fold must.
    @Test func decomposedAndComposedNamesAreTheSameFolder() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        guard caseInsensitiveVolume(repo) else { return }
        try commitIgnore(fixture, in: repo, ["coverage/"])
        let decomposed = "cafe\u{301}/coverage/keep"
        try write(repo, decomposed)
        try fixture.git(["-c", "core.precomposeunicode=false", "add", "-f", "--", decomposed], in: repo)
        try fixture.commit(in: repo, file: "other.txt", message: "decomposed name", date: old)
        let index = try fixture.git(["-c", "core.quotepath=false", "ls-files", "-z", "--", ":(top)"], in: repo)
        #expect(index.unicodeScalars.contains("\u{301}"), "the index must hold the decomposed spelling")
        // The folder is recreated under the composed spelling.
        try FileManager.default.removeItem(at: repo.appending(path: "cafe\u{301}"))
        try write(repo, "caf\u{E9}/coverage/a")
        try write(repo, "Keep/coverage/ok.txt")
        try age(fixture, repo)
        #expect(await scan(fixture).items.map(\.title) == ["repo / Keep/coverage"])
    }

    /// APFS treats U+1C80 (Cyrillic small rounded ve) and U+0412 (В) as one name; plain case folding does not.
    @Test func caseVariantThatOnlyUppercasingJoinsIsTracked() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        guard caseInsensitiveVolume(fixture.repo) else { return }
        try write(fixture.repo, "Keep/coverage/ok.txt")
        try trackUnderOtherSpelling(
            fixture, ignore: ["coverage/"], onDisk: "\u{1C80}/coverage/a", tracked: "\u{412}/coverage/keep")
        #expect(await scan(fixture).items.map(\.title) == ["repo / Keep/coverage"])
    }

    @Test func foldJoinsWhatApfsJoins() {
        let fold = ProjectArtifactScanner.folded
        #expect(fold("caf\u{E9}") == fold("CAFE\u{301}"))
        #expect(fold("\u{1C80}") == fold("\u{412}"))
        #expect(fold("\u{1C84}") == fold("\u{422}"))
        #expect(fold("\u{DC}ber") == fold("\u{FC}BER"))
        #expect(fold("a") != fold("b"))
    }

    /// A tracked path equal to the folder itself (a file once tracked under another spelling) drops the folder.
    @Test func trackedPathEqualToTheFolderDropsIt() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        guard caseInsensitiveVolume(repo) else { return }
        try commitIgnore(fixture, in: repo, ["coverage/"])
        try write(repo, "\u{FC}ber/coverage")  // a file, tracked
        try fixture.git(["add", "-f", "--", "\u{FC}ber/coverage"], in: repo)
        try fixture.commit(in: repo, file: "other.txt", message: "tracked file", date: old)
        try FileManager.default.removeItem(at: repo.appending(path: "\u{FC}ber"))
        try write(repo, "\u{DC}ber/coverage/a")  // now a folder, under another spelling
        try write(repo, "Keep/coverage/ok.txt")
        try age(fixture, repo)
        #expect(await scan(fixture).items.map(\.title) == ["repo / Keep/coverage"])
    }

    @Test func trackedLogOnCaseInsensitiveVolumeIsNotOffered() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        guard caseInsensitiveVolume(fixture.repo) else { return }
        try trackUnderOtherSpelling(
            fixture, ignore: ["log/*.log"], onDisk: "log/own.log", tracked: "Log/big.log")
        try write(fixture.repo, "log/own.log", bytes: 2 * 1_048_576)
        try write(fixture.repo, "Log/big.log", bytes: 2 * 1_048_576)
        #expect(await scan(fixture).items.map(\.title) == ["repo / log/own.log"])
    }

    @Test func folderWithRepositoryDeepInsideIsNotOffered() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["coverage/", "test-results/", "tmp/cache/", "node_modules/"])
        try write(repo, "coverage/sub/.git/HEAD")
        try write(repo, "test-results/a/b/.git")  // a file: a linked worktree or submodule
        try write(repo, "tmp/cache/x")
        // node_modules has no package.json (not offered itself); its cache holds a repository.
        try write(repo, "node_modules/.cache/inner/.git/HEAD")
        #expect(await scan(fixture).items.map(\.title) == ["repo / tmp/cache"])
    }

    /// A linked worktree in a folder of another name shows that folder: rows of two checkouts never read the same.
    @Test func linkedWorktreeTitleNamesItsFolder() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["node_modules/"])
        let linked = try fixture.addWorktree(branch: "feature-x")
        try age(fixture, linked)
        for dir in [repo, linked] {
            try write(dir, "package.json")
            try write(dir, "node_modules/pkg/index.js")
        }
        let titles = Set(await scan(fixture).items.map(\.title))
        #expect(titles == ["repo / node_modules", "repo \u{B7} feature-x / node_modules"])
    }

    /// Checkouts are scanned several at a time; the result keeps the order of `git worktree list`, whichever
    /// finishes first. The main checkout is made the slowest to size.
    @Test func checkoutOrderIsStable() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["node_modules/"])
        var dirs = [repo]
        for name in ["wt-a", "wt-b", "wt-c", "wt-d", "wt-e", "wt-f"] {
            let linked = try fixture.addWorktree(branch: name)
            try age(fixture, linked)
            dirs.append(linked)
        }
        for dir in dirs {
            try write(dir, "package.json")
            try write(dir, "node_modules/pkg/index.js")
        }
        for index in 0..<3000 { try write(repo, "node_modules/many/\(index).js", bytes: 16) }

        let porcelain = try fixture.git(["worktree", "list", "--porcelain"], in: repo)
        let listed = porcelain.split(separator: "\n").filter { $0.hasPrefix("worktree ") }
            .map { URL(filePath: String($0.dropFirst("worktree ".count))).lastPathComponent }
        let expected = listed.map { $0 == "repo" ? "repo / node_modules" : "repo \u{B7} \($0) / node_modules" }
        #expect(expected.count == 7 && expected.first == "repo / node_modules")
        for _ in 0..<3 {
            #expect(await scan(fixture).items.map(\.title) == expected)
        }
    }

    /// The `.git` search inside a candidate never follows a symlink, and an unreadable folder counts as a hit.
    @Test func gitSearchSkipsLinksAndStopsAtUnreadable() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let repo = fixture.repo
        try commitIgnore(fixture, in: repo, ["coverage/", "test-results/"])
        try write(repo, "coverage/lcov.info")
        try FileManager.default.createSymbolicLink(
            at: repo.appending(path: "coverage/linked"), withDestinationURL: fixture.repo)  // a checkout, .git inside
        try write(repo, "test-results/r.xml")
        try write(repo, "test-results/locked/r.xml")
        let locked = repo.appending(path: "test-results/locked").path(percentEncoded: false)
        chmod(locked, 0o000)
        defer { chmod(locked, 0o755) }
        #expect(await scan(fixture).items.map(\.title) == ["repo / coverage"])
    }
}
