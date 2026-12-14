import Foundation

public enum PRCheckStatus: Equatable, Sendable {
    case checked, disabled, ghMissing, failed(String)
}

public struct GitHubPRClient: Sendable {
    private let runner: CommandRunning
    private let gh: URL

    public init(runner: CommandRunning, gh: URL) {
        self.runner = runner
        self.gh = gh
    }

    /// Never throws: any failure (non-zero exit, launch error, bad JSON) becomes `.failed`.
    public func states(repoDir: URL) async -> (states: [String: PRState], status: PRCheckStatus) {
        do {
            let result = try await runner.run(
                gh,
                ["pr", "list", "--state", "all", "--limit", "500", "--json", "headRefName,state"],
                cwd: repoDir,
                env: ["GH_PROMPT_DISABLED": "1", "NO_COLOR": "1"])
            guard result.status == 0 else {
                let stderr = String(decoding: result.stderr, as: UTF8.self)
                let message =
                    Self.firstNonEmptyLine(stderr) ?? "gh exited with status \(result.status)"
                return ([:], .failed(message))
            }
            return (try parsePRList(result.stdout), .checked)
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

/// Parses `gh pr list --json headRefName,state`. With several PRs per branch,
/// open beats merged beats closed. Unknown states are skipped.
public func parsePRList(_ data: Data) throws -> [String: PRState] {
    struct Item: Decodable {
        let headRefName: String
        let state: String
    }
    func rank(_ state: PRState) -> Int {
        switch state {
        case .open: 3
        case .merged: 2
        case .closed: 1
        }
    }
    var result: [String: PRState] = [:]
    for item in try JSONDecoder().decode([Item].self, from: data) {
        guard let state = PRState(rawValue: item.state.lowercased()) else { continue }
        if let existing = result[item.headRefName], rank(existing) >= rank(state) { continue }
        result[item.headRefName] = state
    }
    return result
}
