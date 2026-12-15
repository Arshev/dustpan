import Foundation

/// Where a git command runs: on a git directory, or in a working tree.
enum GitLocation: Sendable {
    case gitDir(URL)
    case directory(String)

    var arguments: [String] {
        switch self {
        case .gitDir(let dir): ["--git-dir=" + dir.path(percentEncoded: false)]
        case .directory(let path): ["-C", path]
        }
    }
}

/// git printed a name that is not UTF-8: it cannot be passed on exactly, so nothing that depends on it runs.
public enum GitOutputError: Error, Equatable {
    case notUTF8
}

/// The only way DustpanCore runs git. dustpan runs git inside any repository found under the user's folders,
/// and a copied (not cloned) project brings its own `.git/config`: every command is hardened so that config
/// cannot make git run a program.
public struct GitClient: Sendable {
    private let runner: CommandRunning
    private let git: URL

    public init(runner: CommandRunning, git: URL) {
        self.runner = runner
        self.git = git
    }

    /// Put before every command; `-c` outranks every config file. Checked against git 2.54.
    static let hardeningOptions: [String] = [
        "-c", "core.fsmonitor=false",  // status would run the fsmonitor hook or start the daemon
        "-c", "core.hooksPath=/dev/null",  // .git/hooks: update-ref runs reference-transaction
        "-c", "core.untrackedCache=false",
        "-c", "core.sshCommand=false",
        "-c", "core.askPass=",  // empty: no askpass program, SSH_ASKPASS not consulted either
        "-c", "credential.helper=",  // empty resets the helper list
        // Empty is not "unset" for git: a diff-producing command would fail on it instead of running the
        // repository's program. dustpan runs none; keep it that way (or pass --no-ext-diff --no-textconv).
        "-c", "diff.external=",
        "-c", "core.pager=cat",
        "-c", "pager.status=false",
        // log and reflog verify signatures when the repository sets log.showSignature; gpg.program covers
        // only OpenPGP signatures, an SSH-signed commit runs gpg.ssh.program.
        "-c", "log.showSignature=false",
        "-c", "gpg.program=false",
        "-c", "gpg.ssh.program=false",
        "-c", "gpg.x509.program=false",
        "-c", "protocol.allow=never",  // no transport at all, remote helpers included: dustpan never fetches
        "-c", "core.attributesFile=/dev/null",
        // Status must not refresh (rewrite) the index, which would fake activity.
        "--no-optional-locks",
    ]

    /// `GIT_NO_LAZY_FETCH` and `GIT_ALLOW_PROTOCOL` matter because config cannot be trusted here: a partial clone
    /// (`extensions.partialClone`) fetches a missing object from its promisor remote on first use (status, log,
    /// merge-base, for-each-ref), and a repository's own `protocol.<name>.allow=always` outranks
    /// `-c protocol.allow=never`, so `ext::<command>` or `remote.<name>.uploadpack` would run. The environment wins
    /// over every config file.
    static let hardeningEnv: [String: String] = [
        "GIT_TERMINAL_PROMPT": "0", "GIT_PAGER": "cat", "GIT_OPTIONAL_LOCKS": "0", "GIT_ATTR_NOSYSTEM": "1",
        "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "none",
    ]

    /// Inherited variables no git process may see: they would point git at another repository, index, object
    /// store or config, or name a program to run. Everything else (HOME, PATH, LANG, ...) is kept.
    static let scrubbedVariables: Set<String> = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_COMMON_DIR", "GIT_NAMESPACE", "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
        "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_SSH", "GIT_SSH_COMMAND", "GIT_SSH_VARIANT",
        "GIT_EXTERNAL_DIFF", "GIT_EXEC_PATH", "GIT_ASKPASS", "SSH_ASKPASS", "GIT_PROXY_COMMAND", "GIT_EDITOR",
        "GIT_SEQUENCE_EDITOR", "GIT_PAGER",
    ]
    static let scrubbedPrefixes = ["GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_", "GIT_TRACE"]

    /// Tests only: the environment `inheritedGitVariables()` reads instead of this process's, for the task that
    /// binds it and its child tasks. A task-local, so tests never change the real environment (`setenv` while
    /// other tests start processes races on `environ`).
    @TaskLocal static var inheritedEnvironmentForTesting: [String: String]?

    /// The names in `environment` (by default this process's) that `scrubbedVariables` and `scrubbedPrefixes`
    /// take away from git, and from gh, which runs git itself.
    static func inheritedGitVariables(in environment: [String: String]? = nil) -> Set<String> {
        let environment = environment ?? inheritedEnvironmentForTesting ?? ProcessInfo.processInfo.environment
        return Set(
            environment.keys.filter { name in
                scrubbedVariables.contains(name) || scrubbedPrefixes.contains { name.hasPrefix($0) }
            })
    }

    /// `hardeningOptions`' `-c` settings as `GIT_CONFIG_COUNT`/`KEY_n`/`VALUE_n`, for a program that starts git
    /// itself (gh).
    static let hardeningConfigEnv: [String: String] = {
        var pairs: [(String, String)] = []
        var args = hardeningOptions.makeIterator()
        while let arg = args.next() {
            guard arg == "-c", let setting = args.next(), let equals = setting.firstIndex(of: "=") else { continue }
            pairs.append((String(setting[..<equals]), String(setting[setting.index(after: equals)...])))
        }
        return configEnv(pairs)
    }()

    static func configEnv(_ pairs: [(String, String)]) -> [String: String] {
        var env = ["GIT_CONFIG_COUNT": String(pairs.count)]
        for (index, (key, value)) in pairs.enumerated() {
            env["GIT_CONFIG_KEY_\(index)"] = key
            env["GIT_CONFIG_VALUE_\(index)"] = value
        }
        return env
    }

    /// 40 (SHA-1) or 64 (SHA-256) lowercase hex digits: never mistaken for an option or a ref name.
    static func isObjectID(_ text: String) -> Bool {
        (text.utf8.count == 40 || text.utf8.count == 64)
            && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// Subcommands that never run a filter driver or a hook. Any other one (`status` runs clean filters on
    /// files whose stat data changed, `update-ref` runs the reference-transaction hook) first gets the
    /// repository's filter drivers and configured hooks switched off by name.
    static let runsNoRepoPrograms: Set<String> = [
        "check-ignore", "config", "for-each-ref", "log", "ls-files", "merge-base", "reflog", "rev-parse", "symbolic-ref",
        "worktree",
    ]

    /// Runs `git <hardening> <location> <command>`. `env` cannot override the hardening environment.
    func run(_ location: GitLocation, _ command: [String], env: [String: String] = [:]) async throws
        -> ProcessResult
    {
        var env = env.merging(Self.hardeningEnv) { _, hardening in hardening }
        if let subcommand = command.first, !Self.runsNoRepoPrograms.contains(subcommand) {
            env.merge(try await switchedOffDrivers(location)) { _, new in new }
        }
        return try await runner.run(
            git, Self.hardeningOptions + location.arguments + command, cwd: nil, env: env,
            unsetting: Self.inheritedGitVariables())
    }

    /// Like `run`, but throws `ProcessError.nonZeroExit` on a non-zero exit status.
    func runChecked(_ location: GitLocation, _ command: [String], env: [String: String] = [:]) async throws
        -> ProcessResult
    {
        let result = try await run(location, command, env: env)
        try Self.requireSuccess(result)
        return result
    }

    /// `filter.<driver>.*` and `hook.<name>.*` take names the repository chooses, so no fixed `-c` reaches them:
    /// reads the names (reading config runs nothing) and returns `GIT_CONFIG_COUNT`/`KEY_n`/`VALUE_n` that
    /// empties every filter driver and disables every configured hook (`core.hooksPath` does not cover those).
    /// Keys travel apart from values, so a name holding "=" stays intact. Command-scope config also reaches the
    /// git processes git starts itself.
    ///
    /// Trade-off: drivers of every scope are switched off, the user's own global git-lfs or git-crypt included.
    /// Such a file whose stat data changed is then compared raw and reads as dirty: a false "unsaved work", which
    /// only asks for confirmation. Keeping the global drivers (`--show-scope`) would not be safe: global git-lfs
    /// itself runs the repository's `lfs.extension.<name>.clean` programs.
    private func switchedOffDrivers(_ location: GitLocation) async throws -> [String: String] {
        // Every name, matched here byte by byte: in a UTF-8 locale git's `--get-regexp` silently skips a name that
        // is not valid UTF-8, while status still runs that driver.
        let result = try await runChecked(location, ["config", "-z", "--name-only", "--list"])
        var overrides: [(String, String)] = []
        var seen = Set<String>()
        for field in result.stdout.split(separator: 0)
        where field.starts(with: Data("filter.".utf8)) || field.starts(with: Data("hook.".utf8)) {
            // section.subsection.variable: the subsection is everything between the first and the last dot.
            // A name that is not UTF-8 cannot be named back exactly (a replacement character would name another
            // driver): nothing runs.
            guard let key = String(bytes: field, encoding: .utf8) else { throw GitOutputError.notUTF8 }
            guard let first = key.firstIndex(of: "."), let last = key.lastIndex(of: "."), first < last else {
                continue
            }
            let section = String(key[..<first])
            let name = String(key[key.index(after: first)..<last])
            guard seen.insert(section + "." + name).inserted else { continue }
            let prefix = section + "." + name + "."
            if section == "filter" {
                overrides += [
                    (prefix + "clean", ""), (prefix + "smudge", ""), (prefix + "process", ""),
                    (prefix + "required", "false"),
                ]
            } else {
                overrides.append((prefix + "enabled", "false"))
            }
        }
        return overrides.isEmpty ? [:] : Self.configEnv(overrides)
    }

    /// How many paths one `check-ignore` call takes (stdin is not available, so they travel as arguments).
    static let checkIgnoreChunk = 200

    /// Which of `relativePaths` (relative to `worktree`; a folder ends with "/") git ignores. A tracked path is
    /// never reported (no `--no-index`). The paths in the result are spelled as given. A path that is not valid
    /// UTF-8 in git's output, that contains a newline or that starts with ":" is treated as not ignored.
    public func checkIgnored(_ relativePaths: [String], in worktree: URL) async throws -> Set<String> {
        let location = GitLocation.directory(worktree.path(percentEncoded: false))
        var ignored = Set<String>()
        // check-ignore reads its arguments as pathspecs and refuses magic: a leading ":" would be taken as magic.
        let candidates = relativePaths.filter { !$0.isEmpty && !$0.contains("\n") && !$0.hasPrefix(":") }
        for start in stride(from: 0, to: candidates.count, by: Self.checkIgnoreChunk) {
            let chunk = Array(candidates[start..<min(start + Self.checkIgnoreChunk, candidates.count)])
            let result = try await run(location, ["check-ignore", "--"] + chunk)
            if result.status == 1 { continue }  // none of them
            try Self.requireSuccess(result)  // 128: an error
            let asked = Set(chunk)
            for line in result.stdout.split(separator: UInt8(ascii: "\n")) {
                if let path = Self.unquotedPath(Data(line)), asked.contains(path) { ignored.insert(path) }
            }
        }
        return ignored
    }

    /// The paths in the index (tracked) that lie inside any of `folders` (relative, no trailing "/"), matched
    /// case-insensitively: on a case-insensitive volume `Test-Results/x` tracked next to an ignored `test-results/`
    /// is the same folder on disk. Throws `GitOutputError.notUTF8` for a name that is not UTF-8.
    public func trackedPaths(inside folders: [String], in worktree: URL) async throws -> [String] {
        let location = GitLocation.directory(worktree.path(percentEncoded: false))
        var tracked: [String] = []
        for start in stride(from: 0, to: folders.count, by: Self.checkIgnoreChunk) {
            let chunk = folders[start..<min(start + Self.checkIgnoreChunk, folders.count)]
            let specs = chunk.map { ":(icase,literal)" + $0 + "/" }
            let result = try await runChecked(location, ["ls-files", "-z", "--cached", "--"] + specs)
            for field in result.stdout.split(separator: 0) {
                guard let path = String(bytes: field, encoding: .utf8) else { throw GitOutputError.notUTF8 }
                tracked.append(path)
            }
        }
        return tracked
    }

    /// One line of git's path output: plain, or C-quoted (`"` ... `"` with `\\`, `\"`, `\n`, `\t`... and octal bytes
    /// for non-ASCII). Nil when the bytes are not valid UTF-8.
    static func unquotedPath(_ line: Data) -> String? {
        guard line.first == UInt8(ascii: "\""), line.count >= 2, line.last == UInt8(ascii: "\"") else {
            return String(data: line, encoding: .utf8)
        }
        let body = Array(line.dropFirst().dropLast())
        var bytes: [UInt8] = []
        var index = 0
        while index < body.count {
            let byte = body[index]
            index += 1
            guard byte == UInt8(ascii: "\\") else {
                bytes.append(byte)
                continue
            }
            guard index < body.count else { return nil }
            let escaped = body[index]
            index += 1
            switch escaped {
            case UInt8(ascii: "a"): bytes.append(7)
            case UInt8(ascii: "b"): bytes.append(8)
            case UInt8(ascii: "f"): bytes.append(12)
            case UInt8(ascii: "n"): bytes.append(10)
            case UInt8(ascii: "r"): bytes.append(13)
            case UInt8(ascii: "t"): bytes.append(9)
            case UInt8(ascii: "v"): bytes.append(11)
            case UInt8(ascii: "\\"), UInt8(ascii: "\""): bytes.append(escaped)
            case UInt8(ascii: "0")...UInt8(ascii: "3"):
                guard index + 1 < body.count else { return nil }
                let digits = [escaped, body[index], body[index + 1]]
                guard digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "7")).contains($0) }) else { return nil }
                bytes.append(digits.reduce(0) { $0 * 8 + ($1 - UInt8(ascii: "0")) })
                index += 2
            default: return nil
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    public func worktrees(commonGitDir: URL) async throws -> [GitWorktreeEntry] {
        let result = try await runChecked(.gitDir(commonGitDir), ["worktree", "list", "--porcelain", "-z"])
        return parseWorktreePorcelain(result.stdout)
    }

    /// Short names of `refs/heads/*`. A name that is not UTF-8 cannot be passed on exactly: `GitOutputError.notUTF8`.
    public func localBranches(commonGitDir: URL) async throws -> [String] {
        let result = try await runChecked(
            .gitDir(commonGitDir), ["for-each-ref", "--format=%(refname)%00", "refs/heads/"])
        // for-each-ref ends every record with a newline after the NUL; a ref name cannot hold one.
        return try result.stdout.split(separator: 0).compactMap { field in
            let bytes = field.drop { $0 == 0x0A }
            guard !bytes.isEmpty else { return nil }
            guard let ref = String(bytes: bytes, encoding: .utf8) else { throw GitOutputError.notUTF8 }
            let prefix = "refs/heads/"
            return ref.hasPrefix(prefix) ? String(ref.dropFirst(prefix.count)) : ref
        }
    }

    /// `origin/main`, `main`, ... or nil when none exists.
    public func baseRef(commonGitDir: URL) async throws -> String? {
        if let name = try await originHead(commonGitDir) { return "origin/" + name }
        for (short, full) in [
            ("origin/main", "refs/remotes/origin/main"), ("origin/master", "refs/remotes/origin/master"),
            ("main", "refs/heads/main"), ("master", "refs/heads/master"),
        ] where try await refExists(full, commonGitDir) {
            return short
        }
        return nil
    }

    /// `main` or `master` (or the local branch named like the one `origin/HEAD` points to); nil when none exists.
    public func localBaseBranch(commonGitDir: URL) async throws -> String? {
        for candidate in ["main", "master"] where try await refExists("refs/heads/" + candidate, commonGitDir) {
            return candidate
        }
        if let name = try await originHead(commonGitDir), try await refExists("refs/heads/" + name, commonGitDir) {
            return name
        }
        return nil
    }

    /// The branch name after `refs/remotes/origin/` that `origin/HEAD` points to, when that ref exists. The name
    /// comes from the repository: one starting with "-" (a copied repository can hold `--output=<path>`) would
    /// read as an option where it is passed on, so it does not count. Status 1 means "absent" (with `-q`); any
    /// other failure, e.g. 128 for a bad git dir, throws.
    private func originHead(_ dir: URL) async throws -> String? {
        let result = try await run(.gitDir(dir), ["symbolic-ref", "-q", "refs/remotes/origin/HEAD"])
        if result.status == 1 { return nil }
        try Self.requireSuccess(result)
        let target = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "refs/remotes/origin/"
        guard target.hasPrefix(prefix) else { return nil }
        let name = String(target.dropFirst(prefix.count))
        guard !name.isEmpty, !name.hasPrefix("-"), try await refExists(target, dir) else { return nil }
        return name
    }

    /// `rev-parse --verify --quiet` exits 1 when the ref does not exist; other failures throw.
    private func refExists(_ ref: String, _ dir: URL) async throws -> Bool {
        let result = try await run(.gitDir(dir), ["rev-parse", "--verify", "--quiet", "--end-of-options", ref])
        if result.status == 1 { return false }
        try Self.requireSuccess(result)
        return true
    }

    /// True when `tip` is `headOid` or an ancestor of it. Unknown (no tip, either one not an object id, the head
    /// not in the repository, git failing) is false.
    func prHead(_ headOid: String, covers tip: String?, commonGitDir: URL) async -> Bool {
        guard let tip, Self.isObjectID(tip), Self.isObjectID(headOid) else { return false }
        if tip == headOid { return true }
        let result = try? await run(
            .gitDir(commonGitDir), ["merge-base", "--is-ancestor", "--end-of-options", tip, headOid])
        return result?.status == 0
    }

    static func requireSuccess(_ result: ProcessResult) throws {
        guard result.status == 0 else {
            throw ProcessError.nonZeroExit(
                status: result.status, stderr: String(decoding: result.stderr, as: UTF8.self))
        }
    }
}
