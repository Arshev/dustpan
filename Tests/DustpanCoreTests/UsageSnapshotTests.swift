import Foundation
import Testing

@testable import DustpanCore

struct UsageSnapshotTests {
    @Test func lsofNamesIncludeFilesAndCwd() {
        let data = Data(
            ("p1\0\nfcwd\0n/a/b\0\nftxt\0n/x/y.node\0\nf3\0nrelative\0\nf4\0n/p/with\nnewline\0\nf5\0n/trail/\0\n").utf8)
        #expect(parseLsofNames(data) == ["/a/b", "/x/y.node", "/p/with\nnewline", "/trail"])
    }

    @Test func psArgumentPaths() {
        let data = Data(
            """
            node /Users/u/.npm/_npx/abc/node_modules/.bin/srv --flag --root=/tmp
            /Applications/X.app/Contents/MacOS/X -psn_0_1
            -/bin/zsh
            sleep 5

            """.utf8)
        #expect(
            parsePsArgumentPaths(data) == ["/Users/u/.npm/_npx/abc/node_modules/.bin/srv", "/Applications/X.app/Contents/MacOS/X"])
    }

    // The brief's example (paths = ["/a/bc"], "/a/bc/d" busy) contradicts its own rule "the used path equals the
    // target or lies inside it": a process sitting in a parent does not use its child. The rule wins.
    @Test func isInUseByBoundary() {
        let snapshot = UsageSnapshot(paths: ["/a/bc/d"])
        #expect(!snapshot.isInUse(URL(filePath: "/a/b")))
        #expect(snapshot.isInUse(URL(filePath: "/a/bc")))
        #expect(snapshot.isInUse(URL(filePath: "/a/bc/d")))
        #expect(!snapshot.isInUse(URL(filePath: "/a/bc/d/e")))
        #expect(!snapshot.isInUse(URL(filePath: "/a/bc/dd")))
    }

    @Test func pathInsideCheckedFolderIsInUse() {
        // A process holds a file inside the folder: the folder is in use.
        #expect(UsageSnapshot(paths: ["/a/b/c/d.txt"]).isInUse(URL(filePath: "/a/b")))
    }

    @Test func argumentLineWithSpaceInPath() {
        let snapshot = UsageSnapshot(paths: [], argumentLines: ["node /tmp/x/My Cache/a.js --flag"])
        #expect(snapshot.isInUse(URL(filePath: "/tmp/x/My Cache")))
        #expect(snapshot.isInUse(URL(filePath: "/tmp/x/My Cache/a.js")))
        // Known false positive, accepted as the safe direction: "/tmp/x/My" is followed by " " in the line, which
        // could be the end of an argument.
        #expect(snapshot.isInUse(URL(filePath: "/tmp/x/My")))
        // A longer name is a different component: "/tmp/x/M" is followed by "y", not "/", " " or end of line.
        #expect(!snapshot.isInUse(URL(filePath: "/tmp/x/M")))
        #expect(!snapshot.isInUse(URL(filePath: "/tmp/x/Other")))
    }

    @Test func argumentLineEndingAtPath() {
        let snapshot = UsageSnapshot(paths: [], argumentLines: ["tail -f /tmp/x/app.log"])
        #expect(snapshot.isInUse(URL(filePath: "/tmp/x/app.log")))
        #expect(!snapshot.isInUse(URL(filePath: "/tmp/x/app.lo")))
    }

    @Test func argumentLineThroughSymlinkedPrefix() throws {
        let name = "dustpan-sym-\(UUID().uuidString)"
        let dir = URL(filePath: "/tmp/\(name)/My Cache", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: URL(filePath: "/tmp/\(name)")) }
        let viaTmp = UsageSnapshot(paths: [], argumentLines: ["node /tmp/\(name)/My Cache/a.js"])
        #expect(viaTmp.isInUse(URL(filePath: "/private/tmp/\(name)/My Cache")))
        let viaPrivate = UsageSnapshot(paths: [], argumentLines: ["node /private/tmp/\(name)/My Cache/a.js"])
        #expect(viaPrivate.isInUse(URL(filePath: "/tmp/\(name)/My Cache")))
    }

    @Test func argumentLineSeparatorsAfterPath() {
        let snapshot = UsageSnapshot(
            paths: [], argumentLines: ["node --require=/x/a.js:/x/b.js", "run \"/y/c\"", "p /z/d,/z/e;"])
        for path in ["/x/a.js", "/x/b.js", "/y/c", "/z/d", "/z/e"] {
            #expect(snapshot.isInUse(URL(filePath: path)), "\(path)")
        }
        #expect(!snapshot.isInUse(URL(filePath: "/x/a")))
    }

    @Test func exitZeroWithEmptyOutputMeansEverythingInUse() async {
        let lsof = URL(filePath: "/usr/sbin/lsof"), ps = URL(filePath: "/bin/ps")
        let emptyLsof = InUseProbe(runner: NamedRunner(lsof: .empty, ps: .result(ok("x"))), lsof: lsof, ps: ps)
        #expect(await emptyLsof.snapshot().probeFailed)
        let emptyPs = InUseProbe(runner: NamedRunner(lsof: .result(ok("fcwd\0n/q\0")), ps: .empty), lsof: lsof, ps: ps)
        #expect(await emptyPs.snapshot().probeFailed)
    }

    @Test func failedProbeMeansEverythingInUse() async {
        let probe = InUseProbe(runner: NamedRunner(lsof: .empty, ps: .empty), lsof: nil, ps: URL(filePath: "/bin/ps"))
        let snapshot = await probe.snapshot()
        #expect(snapshot.probeFailed)
        #expect(snapshot.isInUse(URL(filePath: "/anything/at/all")))
        #expect(UsageSnapshot.everythingInUse.probeFailed)

        let noPs = InUseProbe(runner: NamedRunner(lsof: .empty, ps: .empty), lsof: URL(filePath: "/usr/sbin/lsof"), ps: nil)
        #expect(await noPs.snapshot().probeFailed)
    }

    @Test func nonZeroWithoutOutputMeansEverythingInUse() async {
        let failing = ProcessResult(status: 1, stdout: Data(), stderr: Data("boom".utf8))
        let probe = InUseProbe(
            runner: NamedRunner(lsof: .result(failing), ps: .result(ok("x"))),
            lsof: URL(filePath: "/usr/sbin/lsof"), ps: URL(filePath: "/bin/ps"))
        #expect(await probe.snapshot().probeFailed)
    }

    @Test func snapshotCombinesLsofAndPs() async {
        let lsofOut = ProcessResult(status: 1, stdout: Data("fcwd\0n/w/dir\0\n".utf8), stderr: Data())
        let probe = InUseProbe(
            runner: NamedRunner(lsof: .result(lsofOut), ps: .result(ok("node /n/m/srv.js\n"))),
            lsof: URL(filePath: "/usr/sbin/lsof"), ps: URL(filePath: "/bin/ps"))
        let snapshot = await probe.snapshot()
        #expect(!snapshot.probeFailed)
        #expect(snapshot.isInUse(URL(filePath: "/w")))
        #expect(snapshot.isInUse(URL(filePath: "/n/m")))
        #expect(!snapshot.isInUse(URL(filePath: "/z")))
    }

    // No wall-clock bound: the time limit still fails the test if the probe hangs instead of timing out.
    @Test(.timeLimit(.minutes(1))) func timeoutMeansEverythingInUse() async {
        let probe = InUseProbe(
            runner: NamedRunner(lsof: .hang, ps: .result(ok("x"))),
            lsof: URL(filePath: "/usr/sbin/lsof"), ps: URL(filePath: "/bin/ps"), timeout: .milliseconds(200))
        #expect(await probe.snapshot().probeFailed)
        #expect(InUseProbe.defaultTimeout == .seconds(20))
    }

    @Test func callsUseExpectedArguments() async {
        let runner = NamedRunner(lsof: .result(ok("fcwd\0n/q\0")), ps: .result(ok("x")))
        _ = await InUseProbe(runner: runner, lsof: URL(filePath: "/usr/sbin/lsof"), ps: URL(filePath: "/bin/ps")).snapshot()
        #expect(runner.calls.contains(["-b", "-n", "-P", "-F", "n0"]))
        #expect(runner.calls.contains(["-axww", "-o", "args="]))
    }

    @Test(.timeLimit(.minutes(1))) func realProbeSeesOwnOpenFile() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-usage-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "held.txt")
        try Data("x".utf8).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }

        let probe = InUseProbe(
            runner: ProcessRunner(), lsof: URL(filePath: "/usr/sbin/lsof"), ps: URL(filePath: "/bin/ps"))
        let snapshot = await probe.snapshot()
        #expect(!snapshot.probeFailed)
        #expect(snapshot.isInUse(dir))
        let other = dir.deletingLastPathComponent().appending(path: "dustpan-unused-\(UUID().uuidString)")
        #expect(!snapshot.isInUse(other))
    }

    // MARK: helpers

    private func ok(_ text: String) -> ProcessResult { ProcessResult(status: 0, stdout: Data(text.utf8), stderr: Data()) }

    private enum Behavior: Sendable {
        case empty, hang
        case result(ProcessResult)
    }

    /// Answers by tool name (`lsof` or `ps`), records the arguments of every call.
    private final class NamedRunner: CommandRunning, @unchecked Sendable {
        private let lsof: Behavior
        private let ps: Behavior
        private let lock = NSLock()
        private var seen: [[String]] = []
        var calls: [[String]] { lock.withLock { seen } }

        init(lsof: Behavior, ps: Behavior) {
            self.lsof = lsof
            self.ps = ps
        }

        func run(
            _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
        ) async throws -> ProcessResult {
            lock.withLock { seen.append(args) }
            switch tool.lastPathComponent == "lsof" ? lsof : ps {
            case .empty: return ProcessResult(status: 0, stdout: Data(), stderr: Data())
            case .hang: while true { try? await Task.sleep(for: .seconds(60)) }
            case .result(let result): return result
            }
        }
    }
}
