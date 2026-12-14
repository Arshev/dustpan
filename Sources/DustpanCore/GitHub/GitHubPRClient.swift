import Foundation

public enum PRCheckStatus: Equatable, Sendable {
    case checked, disabled, ghMissing, failed(String)
}

/// Task 9 applies a PR's state to a worktree only if it is open, or the local tip equals `headOid`, or the tip is an ancestor of it.
public struct PullRequestInfo: Equatable, Sendable {
    public var state: PRState
    public var headOid: String

    public init(state: PRState, headOid: String) {
        self.state = state
        self.headOid = headOid
    }
}

public struct GitHubPRClient: Sendable {
    private let runner: CommandRunning
    private let gh: URL

    public init(runner: CommandRunning, gh: URL) {
        self.runner = runner
        self.gh = gh
    }

    /// gh runs git in the repository itself (remotes, config): that git gets the same fixed overrides, through
    /// the environment, the same hardening environment, and no inherited git variables.
    static let environment: [String: String] = GitClient.hardeningEnv
        .merging(GitClient.hardeningConfigEnv) { _, new in new }
        .merging(["GH_PROMPT_DISABLED": "1", "NO_COLOR": "1"]) { _, new in new }

    /// Never throws: any failure (non-zero exit, launch error, bad JSON) becomes `.failed`.
    public func states(repoDir: URL) async -> (states: [String: PullRequestInfo], status: PRCheckStatus) {
        do {
            let result = try await runner.run(
                gh,
                ["pr", "list", "--state", "all", "--limit", "500", "--json", "headRefName,state,headRefOid,isCrossRepository"],
                cwd: repoDir, env: Self.environment, unsetting: GitClient.inheritedGitVariables())
            guard result.status == 0 else {
                let stderr = String(decoding: result.stderr, as: UTF8.self)
                let message =
                    Self.firstNonEmptyLine(stderr) ?? "gh exited with status \(result.status)"
                return ([:], .failed(message))
            }
            do {
                return (try parsePRList(result.stdout), .checked)
            } catch {
                return ([:], .failed("gh returned unexpected output"))
            }
        } catch {
            let message = Self.firstNonEmptyLine(String(describing: error)) ?? "gh failed"
            return ([:], .failed(message))
        }
    }

    private static func firstNonEmptyLine(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }
}

/// Parses `gh pr list --json headRefName,state,headRefOid,isCrossRepository`. Fork PRs are
/// skipped. With several PRs per branch, open beats merged beats closed; ties keep the first
/// (newest). Unknown states are skipped.
public func parsePRList(_ data: Data) throws -> [String: PullRequestInfo] {
    struct Item: Decodable {
        let headRefName: String
        let state: String
        let headRefOid: String
        let isCrossRepository: Bool
    }
    func rank(_ state: PRState) -> Int {
        switch state {
        case .open: 3
        case .merged: 2
        case .closed: 1
        }
    }
    var result: [String: PullRequestInfo] = [:]
    for item in try JSONDecoder().decode([Item].self, from: data) {
        if item.isCrossRepository { continue }
        guard let state = PRState(rawValue: item.state.lowercased()) else { continue }
        if let existing = result[item.headRefName], rank(existing.state) >= rank(state) { continue }
        result[item.headRefName] = PullRequestInfo(state: state, headOid: item.headRefOid)
    }
    return result
}
