import Foundation
import Testing

@testable import DustpanCore

/// Never runs a real `simctl`: answers `list` with a fixture and records every call.
private final class FakeSimctl: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    let listJSON: Data
    let exitStatus: Int32
    init(listJSON: Data = Data(), exitStatus: Int32 = 0) {
        self.listJSON = listJSON
        self.exitStatus = exitStatus
    }
    var calls: [[String]] { lock.withLock { recorded } }
    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        lock.withLock { recorded.append(args) }
        if args.contains("list") { return ProcessResult(status: exitStatus, stdout: listJSON, stderr: Data()) }
        return ProcessResult(status: exitStatus, stdout: Data(), stderr: Data("boom: nope\nmore\n".utf8))
    }
}

struct SimulatorScannerTests {
    private static let xcrun = URL(filePath: "/usr/bin/xcrun")
    private let udidA = "AAAAAAAA-1111-2222-3333-444444444444"
    private let udidB = "BBBBBBBB-1111-2222-3333-444444444444"
    private let udidC = "CCCCCCCC-1111-2222-3333-444444444444"

    private func device(_ udid: String, _ name: String, _ data: URL, available: Bool, raw: String? = nil) -> String {
        """
        {
          "dataPath" : "\(data.path(percentEncoded: false))",
          "dataPathSize" : 1234567,
          "logPath" : "/nowhere/logs/\(udid)",
          "udid" : "\(raw ?? udid)",
          "isAvailable" : \(available),
          \(available ? "" : "\"availabilityError\" : \"runtime profile not found\",")
          "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
          "state" : "Shutdown",
          "name" : "\(name)"
        }
        """
    }

    private func json(_ devices: [String], runtime: String = "com.apple.CoreSimulator.SimRuntime.iOS-18-2") -> Data {
        Data(
            """
            { "devices" : { "\(runtime)" : [ \(devices.joined(separator: ",")) ], "com.apple.CoreSimulator.SimRuntime.iOS-18-4" : [ ] } }
            """.utf8)
    }

    /// A fake Devices root with `<udid>/data` folders holding some bytes.
    private func makeRoot(_ home: TempHome, udids: [String]) throws -> URL {
        let root = try home.folder("Devices")
        for udid in udids { try home.make("Devices/\(udid)/data/file.bin", size: 8192) }
        return root
    }

    private func scanner(_ runner: FakeSimctl, root: URL, xcrun: URL? = xcrun) -> SimulatorScanner {
        SimulatorScanner(client: SimulatorClient(runner: runner, xcrun: xcrun), devicesRoot: root)
    }

    private func data(_ root: URL, _ udid: String) -> URL { root.appending(path: "\(udid)/data", directoryHint: .isDirectory) }

    @Test func onlyUnavailableOffered() async throws {
        let home = try TempHome()
        let root = try makeRoot(home, udids: [udidA, udidB])
        let runner = FakeSimctl(
            listJSON: json([
                device(udidA, "Old Phone", data(root, udidA), available: false),
                device(udidB, "Live Phone", data(root, udidB), available: true),
            ]))
        let result = await scanner(runner, root: root).scan(usage: UsageSnapshot(paths: []))
        #expect(!result.missingTool)
        let item = try #require(result.items.first)
        #expect(result.items.count == 1)
        #expect(item.id == canonicalURL(data(root, udidA)))
        #expect(item.group == .simulators && item.action == .simctlDelete(udid: udidA))
        #expect(item.badges == [.irreversible] && item.preselected && item.selectable)
        #expect(item.title == "Old Phone · iOS 18.2")
        #expect(item.allowedRoot == canonicalURL(root))
        #expect(item.size > 0)
        #expect(runner.calls == [["simctl", "list", "devices", "-j"]])
    }

    @Test func usedDeviceIsMarkedInUseAndNotPreselected() async throws {
        let home = try TempHome()
        let root = try makeRoot(home, udids: [udidA])
        let runner = FakeSimctl(listJSON: json([device(udidA, "Old Phone", data(root, udidA), available: false)]))
        let used = canonicalURL(data(root, udidA))!.path(percentEncoded: false)
        let result = await scanner(runner, root: root).scan(usage: UsageSnapshot(paths: [used + "/file.bin"]))
        let item = try #require(result.items.first)
        #expect(item.badges.contains(.inUse) && !item.preselected && !item.selectable)
    }

    @Test func badUdidRejected() async throws {
        let runner = FakeSimctl()
        let client = SimulatorClient(runner: runner, xcrun: Self.xcrun)
        let bad = [
            "--all", "", "all", "unavailable", udidA.lowercased(), udidA + "0", String(udidA.dropLast()),
            "AAAAAAAA-1111-2222-3333-44444444444G", "AAAAAAAA_1111_2222_3333_444444444444",
            "AAAAAAAA1111-2222-3333-4444444444444", " " + udidA, udidA + "\n",
        ]
        for udid in bad {
            await #expect(throws: SimulatorError.self) { try await client.delete(udid: udid) }
        }
        #expect(runner.calls.isEmpty)
    }

    @Test func badUdidInListingIsNotOffered() async throws {
        let home = try TempHome()
        let root = try makeRoot(home, udids: [udidA, "--all"])
        let runner = FakeSimctl(
            listJSON: json([
                device(udidA, "Good", data(root, udidA), available: false, raw: "--all"),
                device(udidB, "Lower", data(root, udidA), available: false, raw: udidB.lowercased()),
            ]))
        let result = await scanner(runner, root: root).scan(usage: UsageSnapshot(paths: []))
        #expect(result.items.isEmpty && !result.missingTool)
    }

    @Test func dataPathOutsideRootNotOffered() async throws {
        let home = try TempHome()
        let root = try makeRoot(home, udids: [udidA])
        let outside = try home.folder("Elsewhere/\(udidB)/data")
        try home.make("Elsewhere/\(udidB)/data/x", size: 4096)
        let sibling = try home.folder("Devices-evil/\(udidC)/data")  // shares a string prefix with the root
        try home.make("Devices-evil/\(udidC)/data/x", size: 4096)
        let runner = FakeSimctl(
            listJSON: json([
                device(udidB, "Outside", outside, available: false),
                device(udidC, "Prefix", sibling, available: false),
                device(udidA, "Root itself", root, available: false),
                device(udidA, "Dotdot", root.appending(path: "../Elsewhere/\(udidB)/data"), available: false),
            ]))
        let result = await scanner(runner, root: root).scan(usage: UsageSnapshot(paths: []))
        #expect(result.items.isEmpty)
    }

    @Test func symlinkedDataPathNotOffered() async throws {
        let home = try TempHome()
        let root = try makeRoot(home, udids: [udidA])
        let target = try home.folder("Precious")
        try home.make("Precious/doc.txt", size: 4096)
        // The device folder itself is a symlink out of the root.
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: udidB, directoryHint: .notDirectory), withDestinationURL: target)
        // The data folder is a symlink.
        try FileManager.default.createDirectory(at: root.appending(path: udidC, directoryHint: .isDirectory), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "\(udidC)/data", directoryHint: .notDirectory), withDestinationURL: target)
        let runner = FakeSimctl(
            listJSON: json([
                device(udidB, "Linked device", root.appending(path: "\(udidB)", directoryHint: .isDirectory), available: false),
                device(udidC, "Linked data", data(root, udidC), available: false),
            ]))
        let result = await scanner(runner, root: root).scan(usage: UsageSnapshot(paths: []))
        #expect(result.items.isEmpty)
    }

    @Test func missingDataPathNotOffered() async throws {
        let home = try TempHome()
        let root = try makeRoot(home, udids: [])
        let runner = FakeSimctl(listJSON: json([device(udidA, "Ghost", data(root, udidA), available: false)]))
        let result = await scanner(runner, root: root).scan(usage: UsageSnapshot(paths: []))
        #expect(result.items.isEmpty && !result.missingTool)
    }

    @Test func missingXcrunOrFailureIsMissingTool() async throws {
        let home = try TempHome()
        let root = try makeRoot(home, udids: [])
        let none = await scanner(FakeSimctl(), root: root, xcrun: nil).scan(usage: UsageSnapshot(paths: []))
        #expect(none.items.isEmpty && none.missingTool)
        let failing = await scanner(FakeSimctl(exitStatus: 1), root: root).scan(usage: UsageSnapshot(paths: []))
        #expect(failing.items.isEmpty && failing.missingTool)
        let garbage = await scanner(FakeSimctl(listJSON: Data("not json".utf8)), root: root)
            .scan(usage: UsageSnapshot(paths: []))
        #expect(garbage.items.isEmpty && garbage.missingTool)
    }

    @Test func parseRealShape() throws {
        let raw = """
            {
              "devices" : {
                "com.apple.CoreSimulator.SimRuntime.iOS-18-4" : [ ],
                "com.apple.CoreSimulator.SimRuntime.iOS-27-0" : [
                  {
                    "dataPath" : "\\/Users\\/someone\\/Library\\/Developer\\/CoreSimulator\\/Devices\\/\(udidA)\\/data",
                    "dataPathSize" : 2477666304,
                    "logPath" : "\\/Users\\/someone\\/Library\\/Logs\\/CoreSimulator\\/\(udidA)",
                    "udid" : "\(udidA)",
                    "lastUsedAt" : "2026-12-08T10:49:42Z",
                    "isAvailable" : true,
                    "logPathSize" : 217088,
                    "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
                    "state" : "Shutdown",
                    "name" : "Sample One"
                  },
                  {
                    "dataPath" : "\\/Users\\/someone\\/Library\\/Developer\\/CoreSimulator\\/Devices\\/\(udidB)\\/data",
                    "dataPathSize" : 100,
                    "logPath" : "\\/Users\\/someone\\/Library\\/Logs\\/CoreSimulator\\/\(udidB)",
                    "udid" : "\(udidB)",
                    "isAvailable" : false,
                    "availabilityError" : "runtime profile not found",
                    "state" : "Shutdown",
                    "name" : "Sample Two"
                  }
                ],
                "com.apple.CoreSimulator.SimRuntime.weird" : [
                  { "dataPath" : "\\/x\\/y", "udid" : "\(udidC)", "isAvailable" : false, "name" : "Odd" }
                ]
              }
            }
            """
        let devices = try parseSimctlDevices(Data(raw.utf8)).sorted { $0.udid < $1.udid }
        #expect(devices.count == 3)
        #expect(devices[0].udid == udidA && devices[0].name == "Sample One" && devices[0].isAvailable)
        #expect(devices[0].runtime == "iOS 27.0")
        #expect(
            devices[0].dataPath.path(percentEncoded: false)
                == "/Users/someone/Library/Developer/CoreSimulator/Devices/\(udidA)/data")
        #expect(devices[1].udid == udidB && !devices[1].isAvailable)
        #expect(devices[2].runtime == "weird")
    }

    @Test func deleteRunsExactlyOneUdid() async throws {
        let ok = FakeSimctl()
        try await SimulatorClient(runner: ok, xcrun: Self.xcrun).delete(udid: udidA)
        #expect(ok.calls == [["simctl", "delete", udidA]])
    }

    @Test func deleteFailureThrowsFirstStderrLine() async throws {
        let runner = FakeSimctl(exitStatus: 1)
        do {
            try await SimulatorClient(runner: runner, xcrun: Self.xcrun).delete(udid: udidA)
            Issue.record("expected a throw")
        } catch let error as SimulatorError {
            #expect(error == .failed("boom: nope"))
        }
    }

    @Test func deleteWithoutXcrunThrowsBeforeRunning() async throws {
        let runner = FakeSimctl()
        await #expect(throws: SimulatorError.self) {
            try await SimulatorClient(runner: runner, xcrun: nil).delete(udid: udidA)
        }
        #expect(runner.calls.isEmpty)
    }
}
