import Foundation
import Testing

@testable import DustpanCore

private struct NoUsage: UsageProbing {
    func pathsInUse() async throws -> Set<String> { [] }
}

/// Runs everything for real and remembers every command line and environment.
private final class RecordingRunner: CommandRunning, @unchecked Sendable {
    struct Call {
        let tool: URL
        let args: [String]
        let env: [String: String]
        var unsetting: Set<String> = []
    }

    private let inner = ProcessRunner()
    private let lock = NSLock()
    private var recorded: [Call] = []
    var calls: [Call] { lock.withLock { recorded } }

    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        lock.withLock { recorded.append(Call(tool: tool, args: args, env: env, unsetting: unsetting)) }
        return try await inner.run(tool, args, cwd: cwd, env: env, unsetting: unsetting)
    }
}

/// A synthetic inherited environment, bound with `GitClient.$inheritedEnvironmentForTesting`; the real one is never
/// changed. Three names to scrub (one exact, one by prefix, one config pair); HOME and LANG stay.
let syntheticInherited = [
    "GIT_DIR": "/synthetic/elsewhere", "GIT_TRACE2_EVENT": "/synthetic/trace", "GIT_CONFIG_KEY_7": "core.pager",
    "HOME": "/Users/synthetic", "LANG": "en_US.UTF-8",
]
let syntheticScrubbed: Set<String> = ["GIT_DIR", "GIT_TRACE2_EVENT", "GIT_CONFIG_KEY_7"]

/// Runs everything for real in the given locale.
private struct LocaleRunner: CommandRunning {
    let locale: String
    let inner = ProcessRunner()
    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        try await inner.run(
            tool, args, cwd: cwd, env: env.merging(["LC_ALL": locale]) { _, new in new }, unsetting: unsetting)
    }
}

/// A fixture plus probe programs: each probe touches its own marker file when something runs it.
private struct HardeningSetup {
    let fixture: GitFixture
    let trash: TestTrash
    let runner = RecordingRunner()
    let markers: URL

    init() throws {
        fixture = try GitFixture()
        trash = try TestTrash()
        markers = fixture.root.appending(path: "markers", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
    }

    var client: GitClient { GitClient(runner: runner, git: fixture.gitURL) }

    /// Path of an executable that touches the marker `name`.
    func probe(_ name: String) throws -> String {
        let script = fixture.root.appending(path: "probe-\(name).sh", directoryHint: .notDirectory)
        try "#!/bin/sh\ntouch '\(marker(name))'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path(percentEncoded: false)
    }

    /// A shell one-liner that touches the marker `name`; arguments git appends go to `:`.
    func probeCommand(_ name: String) -> String { "touch '\(marker(name))'; :" }

    /// `touch <marker>` for an `ext::` URL, where "% " stands for a space inside one argument.
    func probeExtCommand(_ name: String) -> String { "touch% " + marker(name) }

    /// A clean filter that touches the marker `name` and passes its input through.
    func probeFilter(_ name: String) -> String { probeCommand(name) + "; cat" }

    private func marker(_ name: String) -> String {
        markers.appending(path: name, directoryHint: .notDirectory).path(percentEncoded: false)
    }

    /// Names of the probes that ran since the last call; clears them.
    func fired() throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: markers.path(percentEncoded: false))
        for name in names { try FileManager.default.removeItem(at: markers.appending(path: name)) }
        return names.sorted()
    }

    /// Gives `file` a new modification time, so status has to read (and filter) its content again.
    func touch(_ file: URL, secondsAgo: Double) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -secondsAgo)], ofItemAtPath: file.path)
    }

    func scan() async -> WorktreeScanReport {
        await WorktreeScanService(
            tools: ToolLocator(), runner: runner, usage: NoUsage(), sizer: SizeCalculator(),
            policy: WorktreePolicy(), checkPullRequests: false, now: { Date() }
        ).scan(roots: [fixture.root])
    }

    func entry(for dir: URL) async throws -> GitWorktreeEntry {
        let all = try await client.worktrees(commonGitDir: fixture.commonGitDir)
        let want = canonicalURL(dir) ?? dir
        return try #require(all.first { canonicalURL($0.path) == want })
    }

    func facts(_ dir: URL) async throws -> WorktreeFacts {
        try await client.facts(
            for: try await entry(for: dir), commonGitDir: fixture.commonGitDir, baseRef: "origin/main",
            localBaseBranch: "main")
    }

    func remove(_ dir: URL, pr: MatchedPR? = nil, confirmed: Bool = false) async throws -> RemovalOutcome {
        let remover = WorktreeRemover(
            git: client, usage: NoUsage(), trash: trash, policy: WorktreePolicy(), now: { Date() })
        return try await remover.remove(
            try await entry(for: dir), commonGitDir: fixture.commonGitDir, baseRef: "origin/main",
            localBaseBranch: "main", pr: pr, confirmed: confirmed)
    }

    /// A pushed branch merged into main: its removal deletes the branch with `update-ref -d`.
    func mergedWorktree(_ branch: String) throws -> URL {
        let dir = try fixture.addWorktree(branch: branch)
        try fixture.commit(in: dir, file: "\(branch).txt", message: "work")
        try fixture.push(branch: branch, in: dir)
        try fixture.merge(branch: branch, squash: false)
        return dir
    }

    /// A detached HEAD on a commit no branch holds: its removal pins the commit with `update-ref`.
    func detachedWorktree(_ branch: String) throws -> URL {
        let dir = try fixture.addWorktree(branch: branch)
        try fixture.git(["checkout", "--detach"], in: dir)
        try fixture.commit(in: dir, file: "\(branch).txt", message: "only here")
        return dir
    }

    func config(_ key: String, _ value: String) throws {
        try fixture.git(["config", key, value], in: fixture.repo)
    }

    func cleanup() {
        trash.cleanup()
        fixture.cleanup()
    }
}

@Suite struct GitHardeningTests {
    @Test func everyGitCallCarriesTheHardening() async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let merged = try s.mergedWorktree("ft-merged")
        let detached = try s.detachedWorktree("ft-detached")
        try s.config("filter.dp.clean", "cat")
        try s.config("hook.dp.command", "true")
        try s.config("filter.stray", "x")  // no driver name: nothing to switch off

        try await GitClient.$inheritedEnvironmentForTesting.withValue(syntheticInherited) {
            let report = await s.scan()
            #expect(report.items.count == 2 && report.skipped.isEmpty)
            _ = try await s.remove(merged)
            _ = try await s.remove(detached, confirmed: true)
        }

        let calls = s.runner.calls
        let prefix = GitClient.hardeningOptions
        #expect(calls.allSatisfy { $0.tool == s.fixture.gitURL })
        var subcommands = Set<String>()
        for call in calls {
            #expect(Array(call.args.prefix(prefix.count)) == prefix, "\(call.args)")
            for (key, value) in GitClient.hardeningEnv { #expect(call.env[key] == value, "\(call.args)") }
            // Exactly the names derived from the inherited environment, scan and removal alike.
            #expect(call.unsetting == syntheticScrubbed, "\(call.args)")
            let rest = call.args.dropFirst(prefix.count)
            let command = rest.first == "-C" ? rest.dropFirst(2) : rest.dropFirst()
            let subcommand = try #require(command.first)
            subcommands.insert(subcommand)
            if !GitClient.runsNoRepoPrograms.contains(subcommand) {
                // The filter driver and the hook of this repository are switched off by name.
                let count = try #require(call.env["GIT_CONFIG_COUNT"].flatMap { Int($0) })
                let overrides = Dictionary(
                    (0..<count).map { (call.env["GIT_CONFIG_KEY_\($0)"] ?? "", call.env["GIT_CONFIG_VALUE_\($0)"]) },
                    uniquingKeysWith: { first, _ in first })
                #expect(overrides["filter.dp.clean"] == "" && overrides["filter.dp.process"] == "", "\(call.args)")
                #expect(overrides["hook.dp.enabled"] == "false", "\(call.args)")
                #expect(!overrides.keys.contains { $0.hasPrefix("filter..") || $0.hasPrefix("filter.stray") })
            }
        }
        #expect(subcommands.isSuperset(of: ["worktree", "status", "log", "ls-files", "update-ref", "config"]))
    }

    @Test func repositoryFsmonitorNeverRuns() async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let merged = try s.mergedWorktree("ft-fsmonitor")
        try s.config("core.fsmonitor", try s.probe("fsmonitor"))
        try s.fixture.git(["status"], in: merged)
        try #require(try s.fired() == ["fsmonitor"])  // the attack works on plain git

        let report = await s.scan()
        _ = try await s.facts(merged)
        let outcome = try await s.remove(merged)

        #expect(try s.fired() == [])
        #expect(report.items.count == 1)
        #expect(outcome.branchDeleted == "ft-fsmonitor")
    }

    @Test func repositoryHooksNeverRunWhenBranchesAreDeletedOrCommitsPinned() async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let merged = try s.mergedWorktree("ft-hooks")
        let detached = try s.detachedWorktree("ft-pin")
        let hooks = s.fixture.commonGitDir.appending(path: "hooks", directoryHint: .isDirectory)
        for name in ["reference-transaction", "post-checkout", "post-index-change"] {
            try FileManager.default.copyItem(
                at: URL(filePath: try s.probe("hookdir")),
                to: hooks.appending(path: name, directoryHint: .notDirectory))
        }
        // Configured hooks (git 2.54) are not covered by core.hooksPath.
        try s.config("hook.dp.command", s.probeCommand("configured"))
        try s.config("hook.dp.event", "reference-transaction")
        try s.fixture.git(["update-ref", "refs/probe", "HEAD"], in: s.fixture.repo)
        try #require(try s.fired() == ["configured", "hookdir"])  // the attack works on plain git

        _ = await s.scan()
        let deleted = try await s.remove(merged)
        let pinned = try await s.remove(detached, confirmed: true)

        #expect(try s.fired() == [])
        #expect(deleted.branchDeleted == "ft-hooks")
        #expect(pinned.keptRef != nil)
    }

    @Test func repositoryFilterDriversNeverRun() async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "ft-filter")
        try s.fixture.commit(in: dir, file: "a.txt", message: "a")
        try s.fixture.commit(in: dir, file: "b.txt", message: "b")
        let attributes = s.fixture.commonGitDir.appending(path: "info/attributes", directoryHint: .notDirectory)
        try "a.txt filter=dp\nb.txt filter=x=y.z\n".write(to: attributes, atomically: true, encoding: .utf8)
        try s.config("filter.dp.clean", s.probeFilter("clean"))
        try s.config("filter.dp.required", "true")  // a filter that cannot run would make status die
        // A driver name holding "=" and "." must still be switched off.
        try s.config("filter.x=y.z.process", try s.probe("process"))
        for name in ["a.txt", "b.txt"] { try s.touch(dir.appending(path: name), secondsAgo: 100) }
        _ = try? s.fixture.git(["status"], in: dir)  // the probe does not speak the filter protocol: git dies
        try #require(try s.fired() == ["clean", "process"])  // the attack works on plain git
        for name in ["a.txt", "b.txt"] { try s.touch(dir.appending(path: name), secondsAgo: 200) }

        let report = await s.scan()
        let facts = try await s.facts(dir)

        #expect(try s.fired() == [])
        #expect(report.items.count == 1 && report.skipped.isEmpty)
        #expect(facts.dirtyFiles == [])  // the files hold what was committed
    }

    @Test func submodulesAreNotEnteredButNeedConfirmation() async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let lib = s.fixture.root.appending(path: "lib-src", directoryHint: .isDirectory)
        try s.fixture.git(["init", "--initial-branch=main", lib.path], in: s.fixture.root)
        try s.fixture.git(["config", "user.name", "Fixture"], in: lib)
        try s.fixture.git(["config", "user.email", "fixture@example.com"], in: lib)
        try "* filter=dp\n".write(to: lib.appending(path: ".gitattributes"), atomically: true, encoding: .utf8)
        try s.fixture.git(["add", ".gitattributes"], in: lib)
        try s.fixture.commit(in: lib, file: "lib.txt", message: "lib")
        let dir = try s.fixture.addWorktree(branch: "ft-sub")
        // Under a folder the nested-repository walk skips.
        try s.fixture.git(
            ["-c", "protocol.file.allow=always", "submodule", "add", lib.path, "vendor/lib"], in: dir)
        let ghost = try s.fixture.git(["rev-parse", "HEAD"], in: dir)
        try s.fixture.git(["update-index", "--add", "--cacheinfo", "160000,\(ghost),vendor/ghost"], in: dir)
        try s.fixture.git(["commit", "-m", "submodules"], in: dir)
        // Not checked out: an empty folder, as `git clone` without `--recurse-submodules` leaves it.
        try FileManager.default.createDirectory(
            at: dir.appending(path: "vendor/ghost", directoryHint: .isDirectory), withIntermediateDirectories: true)
        let sub = dir.appending(path: "vendor/lib", directoryHint: .isDirectory)
        try s.fixture.git(["config", "filter.dp.clean", s.probeFilter("submodule-clean")], in: sub)
        try s.touch(sub.appending(path: "lib.txt"), secondsAgo: 100)
        try s.fixture.git(["status"], in: dir)
        try #require(try s.fired() == ["submodule-clean"])  // the attack works on plain git
        try s.touch(sub.appending(path: "lib.txt"), secondsAgo: 200)
        try "wip".write(to: sub.appending(path: "wip.txt"), atomically: true, encoding: .utf8)

        let facts = try await s.facts(dir)

        #expect(try s.fired() == [])
        #expect(facts.dirtyFiles == [])
        // A checked-out submodule is reported like any repository inside the tree; a gitlink with nothing
        // checked out is not.
        #expect(facts.nestedRepos == [try #require(canonicalURL(sub)).path(percentEncoded: false)])
        let verdict = evaluate(
            facts, pr: nil, inUse: false, now: Date(), policy: WorktreePolicy(), movedOrOffline: false)
        #expect(verdict.requiresConfirmation && !verdict.preselected)
    }

    @Test func signatureProgramsNeverRun() async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let repo = s.fixture.repo
        let commit = """
            tree \(try s.fixture.git(["rev-parse", "HEAD^{tree}"], in: repo))
            parent \(try s.fixture.git(["rev-parse", "HEAD"], in: repo))
            author Fixture <fixture@example.com> 1700000000 +0000
            committer Fixture <fixture@example.com> 1700000000 +0000
            gpgsig -----BEGIN SSH SIGNATURE-----
             U1NIU0lH
             -----END SSH SIGNATURE-----

            signed

            """
        let file = s.fixture.root.appending(path: "signed-commit", directoryHint: .notDirectory)
        try commit.write(to: file, atomically: true, encoding: .utf8)
        let sha = try s.fixture.git(["hash-object", "-t", "commit", "-w", file.path], in: repo)
        let dir = try s.fixture.addWorktree(branch: "ft-signed", from: sha)
        try s.config("log.showSignature", "true")
        try s.config("gpg.ssh.allowedSignersFile", "/dev/null")
        try s.config("gpg.ssh.program", try s.probe("ssh-program"))
        try s.fixture.git(["log", "-1", "--format=%H", "ft-signed"], in: repo)
        try #require(try s.fired() == ["ssh-program"])  // the attack works on plain git
        // `log.showSignature=false` and `gpg.ssh.program=false` are deliberately redundant: each alone stops this,
        // so removing just one of them does not fail this test.

        let facts = try await s.facts(dir)

        #expect(try s.fired() == [])
        #expect(facts.unpushedCommits.map(\.sha) == [sha])
    }

    @Test func lazyFetchNeverRunsEvenWhenTheRepositoryAllowsTheProtocol() async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "ft-lazy")
        try s.fixture.git(["checkout", "--detach"], in: dir)
        // A HEAD the object store lacks: a partial clone fetches it from the promisor remote on first use.
        try "1111111111111111111111111111111111111111\n".write(
            to: s.fixture.commonGitDir.appending(path: "worktrees/\(dir.lastPathComponent)/HEAD"), atomically: true,
            encoding: .utf8)
        try s.config("core.repositoryformatversion", "1")
        try s.config("extensions.partialClone", "origin")
        try s.config("remote.origin.promisor", "true")
        // A repository-level policy outranks `-c protocol.allow=never`.
        try s.config("protocol.ext.allow", "always")
        try s.config("remote.origin.url", "ext::sh -c " + s.probeExtCommand("ext"))
        _ = try? s.fixture.git(["status"], in: dir)
        try #require(try s.fired() == ["ext"])  // the attack works on plain git

        let report = await s.scan()
        _ = try? await s.facts(dir)
        _ = await s.client.prHead(
            "2222222222222222222222222222222222222222", covers: "3333333333333333333333333333333333333333",
            commonGitDir: s.fixture.commonGitDir)

        #expect(try s.fired() == [])
        // The commit cannot be read without the fetch: the tree is skipped, not judged.
        #expect(report.items.isEmpty)
        #expect(report.skipped == [try #require(canonicalURL(dir)).path(percentEncoded: false)])
    }

    /// git's own regex matching depends on the locale; the result must not.
    @Test(arguments: ["C", "C.UTF-8"])
    func filterNameThatIsNotUTF8FailsClosed(locale: String) async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "ft-latin")
        try s.fixture.commit(in: dir, file: "a.txt", message: "a")
        let attributes = s.fixture.commonGitDir.appending(path: "info/attributes", directoryHint: .notDirectory)
        try (Data("a.txt filter=".utf8) + [0xFF] + Data("\n".utf8)).write(to: attributes)
        // Decoded with a replacement character, the override would name another driver.
        let config = s.fixture.commonGitDir.appending(path: "config", directoryHint: .notDirectory)
        let handle = try FileHandle(forWritingTo: config)
        try handle.seekToEnd()
        try handle.write(
            contentsOf: Data("[filter \"".utf8) + [0xFF] + Data("\"]\n\tclean = \(s.probeFilter("latin"))\n".utf8))
        try handle.close()
        try s.touch(dir.appending(path: "a.txt"), secondsAgo: 100)
        _ = try? s.fixture.git(["status"], in: dir)
        try #require(try s.fired() == ["latin"])  // the attack works on plain git
        try s.touch(dir.appending(path: "a.txt"), secondsAgo: 200)

        let client = GitClient(runner: LocaleRunner(locale: locale), git: s.fixture.gitURL)
        await #expect(throws: GitOutputError.notUTF8) {
            _ = try await client.facts(
                for: try await s.entry(for: dir), commonGitDir: s.fixture.commonGitDir, baseRef: "origin/main",
                localBaseBranch: "main")
        }

        #expect(try s.fired() == [])
    }

    @Test func gitlinkPathThatIsNotUTF8FailsClosed() async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "ft-latin-link")
        let sha = try s.fixture.git(["rev-parse", "HEAD"], in: dir)
        // Process arguments are Strings: the raw byte goes in through the index on stdin.
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = [
            "-c", "printf '160000 %s\\t\\377lib\\0' \"$1\" | \"$2\" update-index -z --index-info", "sh", sha,
            s.fixture.gitURL.path(percentEncoded: false),
        ]
        shell.currentDirectoryURL = dir
        shell.environment = ProcessInfo.processInfo.environment.merging(GitFixture.isolatedEnv) { _, new in new }
        try shell.run()
        shell.waitUntilExit()
        try #require(shell.terminationStatus == 0)
        try #require(try s.fixture.git(["ls-files", "--stage"], in: dir).contains("160000"))

        await #expect(throws: GitOutputError.notUTF8) { _ = try await s.facts(dir) }
    }

    @Test func originHeadNamingAnOptionIsNeverPassedOn() async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let dir = try s.fixture.addWorktree(branch: "ft-output")
        try s.fixture.commit(in: dir, file: "o.txt", message: "unpushed")
        // No local main or master: the local base branch would come from origin/HEAD.
        try s.fixture.git(["branch", "-m", "main", "trunk"], in: s.fixture.repo)
        let victim = s.fixture.root.appending(path: "victim.txt", directoryHint: .notDirectory)
        let victimPath = victim.path(percentEncoded: false)
        try "original".write(to: victim, atomically: true, encoding: .utf8)
        // A copied repository can hold any ref file git would refuse to create.
        let refs = s.fixture.commonGitDir.appending(path: "refs/remotes/origin", directoryHint: .isDirectory)
        let evil = refs.appending(path: "--output=" + victimPath, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: evil.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (try s.fixture.git(["rev-parse", "HEAD"], in: s.fixture.repo) + "\n").write(
            to: evil, atomically: true, encoding: .utf8)
        try "ref: refs/remotes/origin/--output=\(victimPath)\n".write(
            to: refs.appending(path: "HEAD"), atomically: true, encoding: .utf8)
        let target = try s.fixture.git(
            ["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"], in: s.fixture.repo)
        let injected = String(target.dropFirst("origin/".count))
        try s.fixture.git(["log", "--format=%H", "HEAD", "--not", "--remotes", injected, "--"], in: dir)
        // The attack works on plain git: the log output overwrote the file.
        try #require(try String(contentsOf: victim, encoding: .utf8) != "original")
        try "original".write(to: victim, atomically: true, encoding: .utf8)

        let base = try await s.client.baseRef(commonGitDir: s.fixture.commonGitDir)
        let local = try await s.client.localBaseBranch(commonGitDir: s.fixture.commonGitDir)
        _ = await s.scan()
        // Even a caller passing such a name on does not turn it into an option.
        _ = try? await s.client.facts(
            for: try await s.entry(for: dir), commonGitDir: s.fixture.commonGitDir, baseRef: injected,
            localBaseBranch: injected)

        #expect(base == "origin/main")
        #expect(local == nil)
        #expect(try String(contentsOf: victim, encoding: .utf8) == "original")
    }

    @Test func branchNamedLikeAnOptionIsDeletedAsABranch() async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let repo = s.fixture.repo
        let tip = try s.fixture.git(["rev-parse", "HEAD"], in: repo)
        try s.fixture.git(["update-ref", "refs/heads/-x", tip], in: repo)
        let dir = s.fixture.root.appending(path: "dash-x", directoryHint: .isDirectory)
        try s.fixture.git(["worktree", "add", "--detach", dir.path, "main"], in: repo)
        try s.fixture.git(["symbolic-ref", "HEAD", "refs/heads/-x"], in: dir)
        try s.config("branch.-x.remote", "origin")

        let outcome = try await s.remove(dir, pr: MatchedPR(state: .merged, headOid: tip, coversTip: true))

        #expect(outcome.branchDeleted == "-x")
        #expect(throws: (any Error).self) { try s.fixture.git(["show-ref", "--verify", "refs/heads/-x"], in: repo) }
        #expect(throws: (any Error).self) { try s.fixture.git(["config", "--get", "branch.-x.remote"], in: repo) }
        #expect(outcome.problems == [])
    }

    @Test func objectIDsThatAreNotHexAreNeverPassedOn() async throws {
        let s = try HardeningSetup()
        defer { s.cleanup() }
        let sha = try s.fixture.git(["rev-parse", "HEAD"], in: s.fixture.repo)
        let common = s.fixture.commonGitDir

        #expect(await s.client.prHead("--output=/tmp/x", covers: sha, commonGitDir: common) == false)
        #expect(await s.client.prHead(sha, covers: "--output=/tmp/x", commonGitDir: common) == false)
        #expect(await s.client.prHead(String(sha.prefix(12)), covers: sha, commonGitDir: common) == false)
        #expect(await s.client.prHead("-x", covers: "-x", commonGitDir: common) == false)
        #expect(s.runner.calls.isEmpty)
        #expect(await s.client.prHead(sha, covers: sha, commonGitDir: common))
    }
}

struct PathspecEnvironmentTests {
    private static let names = [
        "GIT_LITERAL_PATHSPECS", "GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS",
    ]

    /// Plain git, with the variable in its environment.
    private func listed(_ fixture: GitFixture, env: [String: String]) throws -> String {
        let process = Process()
        process.executableURL = fixture.gitURL
        process.arguments = ["ls-files", "--", "*.md"]
        process.currentDirectoryURL = fixture.repo
        process.environment = ProcessInfo.processInfo.environment.merging(GitFixture.isolatedEnv) { $1 }.merging(env) { $1 }
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test func pathspecVariablesChangeGitAndAreScrubbed() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        #expect(try listed(fixture, env: [:]) == "README.md")
        #expect(try listed(fixture, env: ["GIT_LITERAL_PATHSPECS": "1"]).isEmpty)  // the variable matters

        let inherited = Dictionary(uniqueKeysWithValues: Self.names.map { ($0, "1") })
        #expect(GitClient.inheritedGitVariables(in: inherited) == Set(Self.names))
    }
}
