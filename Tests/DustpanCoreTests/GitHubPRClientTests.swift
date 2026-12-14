import Foundation
import Testing

@testable import DustpanCore

private final class StubRunner: CommandRunning, @unchecked Sendable {
    struct Call: Equatable {
        let tool: URL
        let args: [String]
        let cwd: URL?
        let env: [String: String]
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private let outcome: Result<ProcessResult, ProcessError>

    init(_ outcome: Result<ProcessResult, ProcessError>) { self.outcome = outcome }

    var calls: [Call] { lock.withLock { _calls } }

    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String]) async throws
        -> ProcessResult
    {
        lock.withLock { _calls.append(Call(tool: tool, args: args, cwd: cwd, env: env)) }
        return try outcome.get()
    }
}

private func result(_ status: Int32, out: String = "", err: String = "") -> ProcessResult {
    ProcessResult(status: status, stdout: Data(out.utf8), stderr: Data(err.utf8))
}

private let gh = URL(fileURLWithPath: "/opt/homebrew/bin/gh")
private let repo = URL(fileURLWithPath: "/tmp/synthetic-repo")

@Suite struct GitHubPRClientTests {
    @Test func parsePicksOpenOverMergedOverClosed() throws {
        let json = """
            [{"headRefName":"feature/x","state":"MERGED"},
             {"headRefName":"ft-101","state":"CLOSED"},
             {"headRefName":"ft-101","state":"OPEN"}]
            """
        let parsed = try parsePRList(Data(json.utf8))
        #expect(parsed == ["feature/x": .merged, "ft-101": .open])
    }

    @Test func mergedBeatsClosedRegardlessOfOrder() throws {
        let json = """
            [{"headRefName":"b","state":"MERGED"},{"headRefName":"b","state":"CLOSED"},
             {"headRefName":"c","state":"CLOSED"},{"headRefName":"c","state":"MERGED"}]
            """
        #expect(try parsePRList(Data(json.utf8)) == ["b": .merged, "c": .merged])
    }

    @Test func emptyArrayGivesEmptyMap() throws {
        #expect(try parsePRList(Data("[]".utf8)).isEmpty)
    }

    @Test func unknownStateIsSkipped() throws {
        let json = #"[{"headRefName":"a","state":"DRAFT"},{"headRefName":"b","state":"OPEN"}]"#
        #expect(try parsePRList(Data(json.utf8)) == ["b": .open])
    }

    @Test func malformedJSONThrows() {
        #expect(throws: (any Error).self) { try parsePRList(Data("not json".utf8)) }
        #expect(throws: (any Error).self) { try parsePRList(Data(#"{"a":1}"#.utf8)) }
    }

    @Test func successRunsExactCommandAndReturnsChecked() async {
        let runner = StubRunner(
            .success(result(0, out: #"[{"headRefName":"ft-101","state":"MERGED"}]"#)))
        let out = await GitHubPRClient(runner: runner, gh: gh).states(repoDir: repo)
        #expect(out.states == ["ft-101": .merged])
        #expect(out.status == .checked)
        #expect(
            runner.calls == [
                .init(
                    tool: gh,
                    args: ["pr", "list", "--state", "all", "--limit", "500", "--json",
                           "headRefName,state"],
                    cwd: repo,
                    env: ["GH_PROMPT_DISABLED": "1", "NO_COLOR": "1"])
            ])
    }

    @Test func failedGhGivesFailedStatus() async {
        let runner = StubRunner(.success(result(1, err: "gh auth login required\nmore\n")))
        let out = await GitHubPRClient(runner: runner, gh: gh).states(repoDir: repo)
        #expect(out.status == .failed("gh auth login required"))
        #expect(out.states.isEmpty)
    }

    @Test func emptyStderrGivesStatusMessage() async {
        let runner = StubRunner(.success(result(4)))
        let out = await GitHubPRClient(runner: runner, gh: gh).states(repoDir: repo)
        #expect(out.status == .failed("gh exited with status 4"))
        #expect(out.states.isEmpty)
    }

    @Test func processErrorBecomesFailed() async {
        let runner = StubRunner(.failure(.toolNotFound("/x/gh")))
        let out = await GitHubPRClient(runner: runner, gh: gh).states(repoDir: repo)
        guard case .failed(let message) = out.status else {
            Issue.record("expected failed, got \(out.status)")
            return
        }
        #expect(!message.isEmpty && !message.contains("\n"))
        #expect(out.states.isEmpty)
    }

    @Test func malformedOutputBecomesFailed() async {
        let runner = StubRunner(.success(result(0, out: "garbage")))
        let out = await GitHubPRClient(runner: runner, gh: gh).states(repoDir: repo)
        guard case .failed = out.status else {
            Issue.record("expected failed, got \(out.status)")
            return
        }
        #expect(out.states.isEmpty)
    }
}
