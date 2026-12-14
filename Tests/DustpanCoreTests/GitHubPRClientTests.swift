import Foundation
import Testing

@testable import DustpanCore

private final class StubRunner: CommandRunning, @unchecked Sendable {
    struct Call: Equatable {
        let tool: URL
        let args: [String]
        let cwd: URL?
        let env: [String: String]
        var unsetting: Set<String> = []
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private let outcome: Result<ProcessResult, ProcessError>

    init(_ outcome: Result<ProcessResult, ProcessError>) { self.outcome = outcome }

    var calls: [Call] { lock.withLock { _calls } }

    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String]) async throws
        -> ProcessResult
    {
        try await run(tool, args, cwd: cwd, env: env, unsetting: [])
    }

    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        lock.withLock { _calls.append(Call(tool: tool, args: args, cwd: cwd, env: env, unsetting: unsetting)) }
        return try outcome.get()
    }
}

private func result(_ status: Int32, out: String = "", err: String = "") -> ProcessResult {
    ProcessResult(status: status, stdout: Data(out.utf8), stderr: Data(err.utf8))
}

private let gh = URL(fileURLWithPath: "/opt/homebrew/bin/gh")
private let repo = URL(fileURLWithPath: "/tmp/synthetic-repo")

@Suite struct GitHubPRClientTests {
    private func pr(_ b: String, _ st: String, _ oid: String, cross: Bool = false) -> String {
        #"{"headRefName":"\#(b)","state":"\#(st)","headRefOid":"\#(oid)","isCrossRepository":\#(cross)}"#
    }

    @Test func parsePicksOpenOverMergedOverClosed() throws {
        let json = "[" + [pr("feature/x", "MERGED", "a1"), pr("ft-101", "CLOSED", "b1"),
                          pr("ft-101", "OPEN", "b2")].joined(separator: ",") + "]"
        let parsed = try parsePRList(Data(json.utf8))
        #expect(
            parsed == [
                "feature/x": PullRequestInfo(state: .merged, headOid: "a1"),
                "ft-101": PullRequestInfo(state: .open, headOid: "b2"),
            ])
    }

    @Test func reusedBranchMergedThenOpenGivesOpen() throws {
        let json = "[" + [pr("ft-1", "MERGED", "m1"), pr("ft-1", "OPEN", "o1")]
            .joined(separator: ",") + "]"
        #expect(
            try parsePRList(Data(json.utf8)) == [
                "ft-1": PullRequestInfo(state: .open, headOid: "o1")
            ])
    }

    @Test func tieKeepsFirstInGhOrder() throws {
        let json = "[" + [pr("b", "MERGED", "new"), pr("b", "MERGED", "old"),
                          pr("c", "CLOSED", "x1"), pr("c", "MERGED", "x2")]
            .joined(separator: ",") + "]"
        #expect(
            try parsePRList(Data(json.utf8)) == [
                "b": PullRequestInfo(state: .merged, headOid: "new"),
                "c": PullRequestInfo(state: .merged, headOid: "x2"),
            ])
    }

    @Test func crossRepositoryPRIsIgnored() throws {
        let json = "[" + [pr("main", "MERGED", "f1", cross: true),
                          pr("fix", "CLOSED", "f2", cross: true),
                          pr("ft-2", "OPEN", "k1")].joined(separator: ",") + "]"
        #expect(
            try parsePRList(Data(json.utf8)) == [
                "ft-2": PullRequestInfo(state: .open, headOid: "k1")
            ])
    }

    @Test func emptyArrayGivesEmptyMap() throws {
        #expect(try parsePRList(Data("[]".utf8)).isEmpty)
    }

    @Test func unknownStateIsSkipped() throws {
        let json = "[" + [pr("a", "DRAFT", "1"), pr("b", "OPEN", "2")].joined(separator: ",") + "]"
        #expect(
            try parsePRList(Data(json.utf8)) == ["b": PullRequestInfo(state: .open, headOid: "2")])
    }

    @Test func missingIsCrossRepositoryFailsDecoding() {
        let json = #"[{"headRefName":"a","state":"OPEN","headRefOid":"1"}]"#
        #expect(throws: (any Error).self) { try parsePRList(Data(json.utf8)) }
    }

    @Test func malformedJSONThrows() {
        #expect(throws: (any Error).self) { try parsePRList(Data("not json".utf8)) }
        #expect(throws: (any Error).self) { try parsePRList(Data(#"{"a":1}"#.utf8)) }
    }

    @Test func successRunsExactCommandAndReturnsChecked() async {
        let runner = StubRunner(.success(result(0, out: "[" + pr("ft-101", "MERGED", "abc") + "]")))
        let out = await GitHubPRClient(runner: runner, gh: gh).states(repoDir: repo)
        #expect(out.states == ["ft-101": PullRequestInfo(state: .merged, headOid: "abc")])
        #expect(out.status == .checked)
        #expect(
            runner.calls == [
                .init(
                    tool: gh,
                    args: ["pr", "list", "--state", "all", "--limit", "500", "--json",
                           "headRefName,state,headRefOid,isCrossRepository"],
                    cwd: repo, env: GitHubPRClient.environment, unsetting: runner.calls.first?.unsetting ?? [])
            ])
    }

    @Test func ghRunsItsGitHardenedLikeDustpanDoes() async throws {
        setInheritedProbe()
        let runner = StubRunner(.success(result(0, out: "[]")))
        _ = await GitHubPRClient(runner: runner, gh: gh).states(repoDir: repo)

        let call = try #require(runner.calls.first)
        #expect(call.env["GH_PROMPT_DISABLED"] == "1" && call.env["NO_COLOR"] == "1")
        for (key, value) in GitClient.hardeningEnv { #expect(call.env[key] == value) }
        // Every fixed `-c key=value`, in order, as GIT_CONFIG_KEY_n / GIT_CONFIG_VALUE_n.
        let count = try #require(call.env["GIT_CONFIG_COUNT"].flatMap { Int($0) })
        let passed = (0..<count).map {
            "\(call.env["GIT_CONFIG_KEY_\($0)"] ?? "?")=\(call.env["GIT_CONFIG_VALUE_\($0)"] ?? "?")"
        }
        let options = GitClient.hardeningOptions
        let fixed = zip(options, options.dropFirst()).filter { $0.0 == "-c" }.map(\.1)
        #expect(passed == fixed)
        #expect(passed.contains("core.fsmonitor=false") && passed.contains("protocol.allow=never"))
        #expect(call.unsetting.contains(inheritedProbe))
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
        #expect(out.status == .failed("gh returned unexpected output"))
        #expect(out.states.isEmpty)
    }
}
