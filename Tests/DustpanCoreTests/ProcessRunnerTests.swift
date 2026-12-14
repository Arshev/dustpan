import Foundation
import Testing
@testable import DustpanCore

private func realpath(_ s: String) -> String {
    URL(filePath: s).resolvingSymlinksInPath().path(percentEncoded: false)
        .trimmingSuffix("/")
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) && count > suffix.count ? String(dropLast(suffix.count)) : self
    }
}

@Suite struct ProcessRunnerTests {
    @Test func emptyArgumentIsRejected() async {
        await #expect(throws: ProcessError.emptyArgument(index: 1)) {
            try await ProcessRunner().run(URL(filePath: "/bin/echo"), ["a", "", "b"])
        }
    }

    @Test func argumentWithSpacesIsPassedVerbatim() async throws {
        let r = try await ProcessRunner().run(URL(filePath: "/bin/echo"), ["a b  c"])
        #expect(r.status == 0)
        #expect(r.stdoutString == "a b  c\n")
    }

    @Test func nonZeroExitIsReturnedNotThrown() async throws {
        let r = try await ProcessRunner().run(URL(filePath: "/usr/bin/false"), [])
        #expect(r.status == 1)
    }

    @Test func envIsMergedIntoInheritedEnvironment() async throws {
        let r = try await ProcessRunner().run(
            URL(filePath: "/usr/bin/env"), [], cwd: nil, env: ["DUSTPAN_T": "1"])
        #expect(r.stdoutString.contains("DUSTPAN_T=1"))
        #expect(r.stdoutString.contains("HOME="))
    }

    @Test func cwdIsApplied() async throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let r = try await ProcessRunner().run(URL(filePath: "/bin/pwd"), [], cwd: dir)
        let printed = r.stdoutString.trimmingCharacters(in: .newlines)
        #expect(realpath(printed) == realpath(dir.path(percentEncoded: false)))
    }

    @Test func largeOutputDoesNotDeadlock() async throws {
        let r = try await ProcessRunner().run(
            URL(filePath: "/usr/bin/head"), ["-c", "1000000", "/dev/zero"])
        #expect(r.stdout.count == 1_000_000)
    }

    @Test func largeStderrAndStdoutTogetherDoNotDeadlock() async throws {
        let r = try await ProcessRunner().run(
            URL(filePath: "/bin/sh"),
            ["-c", "head -c 1000000 /dev/zero >&2; head -c 1000000 /dev/zero"])
        #expect(r.stdout.count == 1_000_000)
        #expect(r.stderr.count == 1_000_000)
    }

    @Test func fiftyConcurrentProcessesComplete() async throws {
        let runner = ProcessRunner()
        let outputs = try await withThrowingTaskGroup(of: String.self) { group in
            for i in 0..<50 {
                group.addTask {
                    try await runner.run(URL(filePath: "/bin/echo"), ["n\(i)"]).stdoutString
                }
            }
            var all: [String] = []
            for try await o in group { all.append(o) }
            return all
        }
        #expect(outputs.count == 50)
    }

    @Test func missingToolThrowsToolNotFound() async {
        await #expect(throws: ProcessError.toolNotFound("/nonexistent/dustpan-tool")) {
            try await ProcessRunner().run(URL(filePath: "/nonexistent/dustpan-tool"), [])
        }
    }

    @Test func launchFailureIsThrownNotHung() async {
        let missing = FileManager.default.temporaryDirectory.appending(path: "dustpan-no-such-dir-\(UUID().uuidString)")
        await #expect(throws: (any Error).self) {
            try await ProcessRunner().run(URL(filePath: "/bin/echo"), ["x"], cwd: missing)
        }
    }

    @Test func unsettingRemovesInheritedVariablesAndEnvCanSetThemAgain() async throws {
        let r = try await ProcessRunner().run(
            URL(filePath: "/usr/bin/env"), [], cwd: nil, env: ["USER": "synthetic"], unsetting: ["HOME", "USER"])
        let lines = r.stdoutString.split(separator: "\n")
        #expect(!lines.contains { $0.hasPrefix("HOME=") })
        #expect(lines.contains("USER=synthetic"))
        #expect(lines.contains { $0.hasPrefix("PATH=") })
    }
}
