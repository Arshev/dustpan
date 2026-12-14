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

    /// Subcommands that never run a filter driver or a hook. Any other one (`status` runs clean filters on
    /// files whose stat data changed, `update-ref` runs the reference-transaction hook) first gets the
    /// repository's filter drivers and configured hooks switched off by name.
    static let runsNoRepoPrograms: Set<String> = [
        "config", "for-each-ref", "log", "ls-files", "merge-base", "reflog", "rev-parse", "symbolic-ref",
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
        return try await runner.run(git, Self.hardeningOptions + location.arguments + command, cwd: nil, env: env)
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
        var env = ["GIT_CONFIG_COUNT": String(overrides.count)]
        for (index, (key, value)) in overrides.enumerated() {
            env["GIT_CONFIG_KEY_\(index)"] = key
            env["GIT_CONFIG_VALUE_\(index)"] = value
        }
        return overrides.isEmpty ? [:] : env
    }

    public func worktrees(commonGitDir: URL) async throws -> [GitWorktreeEntry] {
        let result = try await runChecked(.gitDir(commonGitDir), ["worktree", "list", "--porcelain", "-z"])
        return parseWorktreePorcelain(result.stdout)
    }

    /// `origin/main`, `main`, ... or nil when none exists.
    public func baseRef(commonGitDir: URL) async throws -> String? {
        if let head = try await originHead(commonGitDir) { return head }
        for candidate in ["origin/main", "origin/master", "main", "master"]
        where try await refExists(candidate, commonGitDir) {
            return candidate
        }
        return nil
    }

    /// `main` or `master` (or the branch `origin/HEAD` points to); nil when none exists.
    public func localBaseBranch(commonGitDir: URL) async throws -> String? {
        for candidate in ["main", "master"] where try await refExists(candidate, commonGitDir) {
            return candidate
        }
        if let head = try await originHead(commonGitDir), head.hasPrefix("origin/") {
            return String(head.dropFirst("origin/".count))
        }
        return nil
    }

    /// Status 1 means "absent" (with `-q`); any other failure, e.g. 128 for a bad git dir, throws.
    private func originHead(_ dir: URL) async throws -> String? {
        let result = try await run(.gitDir(dir), ["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"])
        if result.status == 1 { return nil }
        try Self.requireSuccess(result)
        let name = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// `rev-parse --verify --quiet` exits 1 when the ref does not exist; other failures throw.
    private func refExists(_ ref: String, _ dir: URL) async throws -> Bool {
        let result = try await run(.gitDir(dir), ["rev-parse", "--verify", "--quiet", ref])
        if result.status == 1 { return false }
        try Self.requireSuccess(result)
        return true
    }

    /// True when `tip` is `headOid` or an ancestor of it. Unknown (no tip, the head not in the repository, git
    /// failing) is false.
    func prHead(_ headOid: String, covers tip: String?, commonGitDir: URL) async -> Bool {
        guard let tip else { return false }
        if tip == headOid { return true }
        let result = try? await run(.gitDir(commonGitDir), ["merge-base", "--is-ancestor", tip, headOid])
        return result?.status == 0
    }

    static func requireSuccess(_ result: ProcessResult) throws {
        guard result.status == 0 else {
            throw ProcessError.nonZeroExit(
                status: result.status, stderr: String(decoding: result.stderr, as: UTF8.self))
        }
    }
}
