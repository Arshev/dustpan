import Foundation
import Testing

@testable import DustpanCore

private struct FakeTmutil: CommandRunning {
    var status: Int32 = 0
    var stdout = ""
    var delay: Duration = .zero
    var recordedArgs: ArgsBox? = nil

    final class ArgsBox: @unchecked Sendable {
        var args: [String] = []
    }

    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        recordedArgs?.args = args
        if delay > .zero { try await Task.sleep(for: delay) }
        return ProcessResult(status: status, stdout: Data(stdout.utf8), stderr: Data())
    }
}

private let tmutilURL = URL(filePath: "/usr/bin/tmutil")
private let miB: Int64 = 1_048_576

@Suite struct SnapshotTests {
    @Test func parsesTimeMachineLines() {
        let output = """
            Snapshots for disk /:
            com.apple.TimeMachine.2026-12-16-115742.local
            com.apple.os.update-ABC
            """
        #expect(parseLocalSnapshots(output) == ["com.apple.TimeMachine.2026-12-16-115742.local"])
    }

    @Test func datalessLinesIgnored() {
        let output = """
            com.apple.TimeMachine.2026-12-16-120000.local (dataless)
            com.apple.TimeMachine.2026-12-16-121000.local (DataLess)
            com.apple.TimeMachine.2026-12-16-122000.local
            """
        #expect(parseLocalSnapshots(output) == ["com.apple.TimeMachine.2026-12-16-122000.local"])
    }

    @Test func holdsSpaceRule() {
        #expect(snapshotsMayHoldSpace(freed: 0, expected: 2 * miB, snapshots: ["s"]))
        #expect(!snapshotsMayHoldSpace(freed: 3 * miB / 2, expected: 2 * miB, snapshots: ["s"]))
        #expect(!snapshotsMayHoldSpace(freed: 0, expected: 512 * 1024, snapshots: ["s"]))
        #expect(!snapshotsMayHoldSpace(freed: 0, expected: 2 * miB, snapshots: []))
        #expect(!snapshotsMayHoldSpace(freed: 0, expected: 2 * miB, snapshots: nil))
    }

    @Test func listsSnapshotsWithExpectedArguments() async {
        let box = FakeTmutil.ArgsBox()
        let runner = FakeTmutil(
            stdout: "Snapshots for disk /:\ncom.apple.TimeMachine.2026-12-16-115742.local\n", recordedArgs: box)
        let result = await TmutilSnapshots(runner: runner, tmutil: tmutilURL).timeMachineSnapshots()
        #expect(result == ["com.apple.TimeMachine.2026-12-16-115742.local"])
        #expect(box.args == ["listlocalsnapshots", "/"])
    }

    @Test func failingRunnerGivesNil() async {
        let runner = FakeTmutil(status: 1)
        #expect(await TmutilSnapshots(runner: runner, tmutil: tmutilURL).timeMachineSnapshots() == nil)
    }

    @Test func timeoutGivesNil() async {
        let runner = FakeTmutil(delay: .seconds(5))
        let probe = TmutilSnapshots(runner: runner, tmutil: tmutilURL, timeout: .milliseconds(50))
        #expect(await probe.timeMachineSnapshots() == nil)
    }
}
