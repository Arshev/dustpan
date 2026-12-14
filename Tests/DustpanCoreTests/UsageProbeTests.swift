import Foundation
import Testing

@testable import DustpanCore

struct UsageProbeTests {
    @Test func parsesLsofCwd() {
        let data = Data("p123\0\nfcwd\0n/Users/x/dev/a b\0\np124\0\nfcwd\0n/\0\n".utf8)
        #expect(parseLsofCwd(data) == ["/Users/x/dev/a b", "/"])
    }

    @Test func pathWithNewlineStaysOneEntry() {
        let data = Data("p1\0\nfcwd\0n/x/a\nn/evil\0\np2\0\nfcwd\0nrelative\0\n".utf8)
        #expect(parseLsofCwd(data) == ["/x/a\nn/evil"])
    }

    @Test func inUseBoundary() {
        #expect(isInUse(URL(filePath: "/a/b"), inUse: ["/a/b/c"]))
        #expect(isInUse(URL(filePath: "/a/b"), inUse: ["/a/b"]))
        #expect(!isInUse(URL(filePath: "/a/b"), inUse: ["/a/bc"]))
        #expect(!isInUse(URL(filePath: "/a/b"), inUse: ["/a"]))
    }

    @Test func inUseCanonicalizesSymlinkedPath() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let real = try #require(canonicalURL(tmp))
        #expect(isInUse(tmp, inUse: [real.path(percentEncoded: false) + "/sub"]))
        #expect(isInUse(tmp, inUse: [real.path(percentEncoded: false) + "/"]))
    }

    private struct StubRunner: CommandRunning {
        let result: ProcessResult
        func run(
            _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
        ) async throws -> ProcessResult {
            result
        }
    }

    @Test func nonZeroWithOutputStillParsed() async throws {
        let stub = StubRunner(result: ProcessResult(status: 1, stdout: Data("n/x/y\0\n".utf8), stderr: Data()))
        let probe = LsofUsageProbe(runner: stub, lsof: URL(filePath: "/usr/sbin/lsof"))
        #expect(try await probe.pathsInUse() == ["/x/y"])
    }

    @Test func nonZeroWithoutOutputThrows() async {
        let stub = StubRunner(result: ProcessResult(status: 1, stdout: Data(), stderr: Data("boom".utf8)))
        let probe = LsofUsageProbe(runner: stub, lsof: URL(filePath: "/usr/sbin/lsof"))
        await #expect(throws: ProcessError.self) { try await probe.pathsInUse() }
    }

    /// Records the arguments; never returns, whatever happens.
    private final class HangingRunner: CommandRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        var args: [String] { lock.withLock { seen } }
        func run(
            _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
        ) async throws -> ProcessResult {
            lock.withLock { seen = args }
            while true { try? await Task.sleep(for: .seconds(60)) }
        }
    }

    // No wall-clock bound: CI runners are slow under parallel load. The time limit
    // still fails the test if the probe hangs instead of timing out.
    @Test(.timeLimit(.minutes(1))) func hangingLsofTimesOutAndThrows() async {
        let runner = HangingRunner()
        let probe = LsofUsageProbe(runner: runner, lsof: URL(filePath: "/usr/sbin/lsof"), timeout: .milliseconds(200))
        await #expect(throws: UsageProbeError.timedOut) { try await probe.pathsInUse() }
        #expect(runner.args.contains("-b"))
        #expect(LsofUsageProbe.defaultTimeout == .seconds(10))
    }

    @Test func realLsofSeesOwnCwd() async throws {
        let probe = LsofUsageProbe(runner: ProcessRunner(), lsof: URL(filePath: "/usr/sbin/lsof"))
        let paths = try await probe.pathsInUse()
        #expect(!paths.isEmpty)
        let cwd = try #require(canonicalURL(URL(filePath: FileManager.default.currentDirectoryPath)))
        #expect(paths.contains(cwd.path(percentEncoded: false)))
    }
}
