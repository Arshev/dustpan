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

    @Test func nonZeroExitIsReturnedByRunAndThrownByRunChecked() async throws {
        let r = try await ProcessRunner().run(URL(filePath: "/usr/bin/false"), [])
        #expect(r.status == 1)
        await #expect(throws: ProcessError.self) {
            try await ProcessRunner().runChecked(URL(filePath: "/usr/bin/false"), [])
        }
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
}
