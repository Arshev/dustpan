import Foundation
import Testing

@testable import DustpanCore

/// Never runs a real `simctl`: records every call and, when `removes` is set, deletes that folder on `delete`
/// the way a real deletion would.
final class FakeSimctlDelete: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    private let removes: URL?
    private let status: Int32

    init(removes: URL? = nil, status: Int32 = 0) {
        self.removes = removes
        self.status = status
    }

    var calls: [[String]] { lock.withLock { recorded } }

    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        lock.withLock { recorded.append(args) }
        if status != 0 { return ProcessResult(status: status, stdout: Data(), stderr: Data("simctl: busy\n".utf8)) }
        if let removes { try? FileManager.default.removeItem(at: removes) }
        return ProcessResult(status: 0, stdout: Data(), stderr: Data())
    }
}

/// A checkout-like tree under a temp home: `root` is the allowed root of every item.
struct RemoverBench {
    let home: TempHome
    let trash: TestTrash
    let root: URL
    static let xcrun = URL(filePath: "/usr/bin/xcrun")

    init() throws {
        home = try TempHome()
        trash = try TestTrash()
        root = try home.folder("proj")
    }

    func remover(simctl: FakeSimctlDelete = FakeSimctlDelete(), trash: Trashing? = nil) -> FileRemover {
        FileRemover(trash: trash ?? self.trash, simulators: SimulatorClient(runner: simctl, xcrun: Self.xcrun))
    }

    func item(
        _ relative: String, action: FileAction = .trash, size: Int64 = 4096, root: URL? = nil,
        selectable: Bool = true, group: FileGroup = .projectJunk
    ) -> FileItem {
        FileItem(
            id: home.path(relative), group: group, title: relative, size: size, action: action,
            allowedRoot: root ?? self.root, selectable: selectable, preselected: selectable)
    }
}

private func fileSize(_ url: URL) -> Int64? {
    var info = stat()
    guard lstat(url.path(percentEncoded: false), &info) == 0 else { return nil }
    return Int64(info.st_size)
}

private func exists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path(percentEncoded: false), &info) == 0
}

private func expectFailure(
    _ expected: FileFailure, _ body: () async throws -> FileOutcome, sourceLocation: SourceLocation = #_sourceLocation
) async {
    do {
        let outcome = try await body()
        Issue.record("expected \(expected), got \(outcome)", sourceLocation: sourceLocation)
    } catch let failure as FileFailure {
        #expect(failure == expected, sourceLocation: sourceLocation)
    } catch {
        Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
    }
}

struct FileRemoverTests {
    private let udid = "AAAAAAAA-1111-2222-3333-444444444444"
    private let free = UsageSnapshot(paths: [])

    @Test func trashesSelectedFolder() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/node_modules/pkg/index.js")
        let item = bench.item("proj/node_modules")
        let outcome = try await bench.remover().remove(item, usage: free)
        #expect(outcome.trashedTo != nil && outcome.freedByTruncate == 0)
        #expect(!exists(item.id))
        #expect(bench.trash.trashedOriginals == [item.id])
    }

    @Test func trashesSelectedFile() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/old.dmg")
        let item = bench.item("proj/old.dmg")
        let outcome = try await bench.remover().remove(item, usage: free)
        #expect(outcome.trashedTo != nil)
        #expect(bench.trash.trashedOriginals == [item.id])
    }

    @Test func truncatesBigLogKeepsFile() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/log/development.log", size: 100_000)
        let item = bench.item("proj/log/development.log", action: .truncate)
        let outcome = try await bench.remover().remove(item, usage: free)
        #expect(outcome.freedByTruncate == 100_000 && outcome.trashedTo == nil)
        #expect(fileSize(item.id) == 0)
        #expect(bench.trash.trashedOriginals.isEmpty)
    }

    @Test func truncateRefusesSymlink() async throws {
        let bench = try RemoverBench()
        let outside = try TempHome()
        let target = try outside.make("precious.log", size: 50_000)
        try bench.home.symlink("proj/log/x.log", to: target)
        let item = bench.item("proj/log/x.log", action: .truncate)
        await expectFailure(.changed) { try await bench.remover().remove(item, usage: free) }
        #expect(fileSize(target) == 50_000)
    }

    @Test func truncateRefusesHardLink() async throws {
        let bench = try RemoverBench()
        let log = try bench.home.make("proj/log/x.log", size: 30_000)
        // Linked after the scan: truncating would empty the other name too.
        let other = bench.home.path("proj/keep.log")
        try FileManager.default.linkItem(at: log, to: other)
        let item = bench.item("proj/log/x.log", action: .truncate)
        await expectFailure(.hasOtherLinks) { try await bench.remover().remove(item, usage: free) }
        #expect(fileSize(log) == 30_000 && fileSize(other) == 30_000)
    }

    /// A folder above the log swapped for a symlink after the checks: `lstat` and a plain `O_NOFOLLOW` open both
    /// follow the parent and agree on the foreign file, so only refusing a symlink anywhere in the path stops it.
    @Test func truncateRefusesSymlinkedParentAtOpen() throws {
        let bench = try RemoverBench()
        let outside = try TempHome()
        let target = try outside.make("logs/x.log", size: 40_000)
        try bench.home.symlink("proj/log", to: outside.path("logs"))
        let path = bench.home.path("proj/log/x.log").path(percentEncoded: false)
        var seen = stat()
        #expect(lstat(path, &seen) == 0)
        #expect(throws: FileFailure.changed) { try FileRemover.truncateLog(at: path, checked: seen) }
        #expect(fileSize(target) == 40_000)

        // The last component swapped for a symlink is refused by the same flag.
        let other = try outside.make("y.log", size: 20_000)
        try bench.home.symlink("proj/z.log", to: other)
        let link = bench.home.path("proj/z.log").path(percentEncoded: false)
        var followed = stat()
        #expect(stat(link, &followed) == 0)
        #expect(throws: FileFailure.changed) { try FileRemover.truncateLog(at: link, checked: followed) }
        #expect(fileSize(other) == 20_000)
    }

    /// The open file must be the very file the check saw: a file put in its place under the same name is refused.
    @Test func truncateRefusesAnotherFileUnderTheSameName() throws {
        let bench = try RemoverBench()
        let log = try bench.home.make("proj/log/x.log", size: 30_000)
        let path = log.path(percentEncoded: false)
        var checked = stat()
        #expect(lstat(path, &checked) == 0)
        // Replaced after the check: same path, another inode.
        let keep = try bench.home.make("proj/log/keep.log", size: 25_000)
        try FileManager.default.removeItem(at: log)
        #expect(rename(keep.path(percentEncoded: false), path) == 0)
        var now = stat()
        #expect(lstat(path, &now) == 0 && now.st_ino != checked.st_ino)
        #expect(throws: FileFailure.changed) { try FileRemover.truncateLog(at: path, checked: checked) }
        #expect(fileSize(log) == 25_000)

        // The same file passes.
        #expect(try FileRemover.truncateLog(at: path, checked: now) == 25_000)
        #expect(fileSize(log) == 0)
    }

    /// The Trash takes regular files and folders only: never a FIFO or a socket.
    @Test func trashRefusesFifoAndSocket() async throws {
        let bench = try RemoverBench()
        try bench.home.folder("proj")
        let fifo = bench.home.path("proj/pipe")
        #expect(mkfifo(fifo.path(percentEncoded: false), 0o600) == 0)
        await expectFailure(.changed) { try await bench.remover().remove(bench.item("proj/pipe"), usage: free) }
        #expect(exists(fifo))

        // A socket path must fit in sun_path (104 bytes): a short folder of its own.
        var template = Array("/private/tmp/dustpan-sock-XXXXXX".utf8CString)
        let folder = try #require(template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) }.map { String(cString: $0) })
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let socketPath = folder + "/s"
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in socketPath.utf8.enumerated() { buffer[index] = byte }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0)
        let item = FileItem(
            id: URL(filePath: socketPath), group: .projectJunk, title: "s", size: 1, action: .trash,
            allowedRoot: URL(filePath: folder, directoryHint: .isDirectory), selectable: true, preselected: true)
        await expectFailure(.changed) { try await bench.remover().remove(item, usage: free) }
        #expect(exists(item.id))
        #expect(bench.trash.trashedOriginals.isEmpty)
    }

    @Test func truncateRefusesFolder() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/log/x.log/inner", size: 100)
        let item = bench.item("proj/log/x.log", action: .truncate)
        await expectFailure(.changed) { try await bench.remover().remove(item, usage: free) }
        #expect(fileSize(bench.home.path("proj/log/x.log/inner")) == 100)
    }

    @Test func replacedBySymlinkIsRefused() async throws {
        let bench = try RemoverBench()
        let outside = try TempHome()
        try outside.make("data/keep.bin")
        try bench.home.symlink("proj/node_modules", to: outside.path("data"))
        let item = bench.item("proj/node_modules")
        await expectFailure(.changed) { try await bench.remover().remove(item, usage: free) }
        #expect(exists(outside.path("data/keep.bin")) && exists(item.id))
        #expect(bench.trash.trashedOriginals.isEmpty)
    }

    @Test func symlinkInsideThePathIsRefused() async throws {
        let bench = try RemoverBench()
        let outside = try TempHome()
        try outside.make("app/node_modules/keep.js")
        // The item itself is a real folder, but a folder above it became a link to elsewhere.
        try bench.home.symlink("proj/app", to: outside.path("app"))
        let item = bench.item("proj/app/node_modules")
        await expectFailure(.changed) { try await bench.remover().remove(item, usage: free) }
        #expect(exists(outside.path("app/node_modules/keep.js")))
        #expect(bench.trash.trashedOriginals.isEmpty)
    }

    @Test func outsideRootRefused() async throws {
        let bench = try RemoverBench()
        try bench.home.make("other/cache/x")
        try bench.home.make("proj-evil/cache/x")
        for relative in ["other/cache", "proj-evil/cache", "proj"] {
            let item = bench.item(relative)
            await expectFailure(.outsideRoot) { try await bench.remover().remove(item, usage: free) }
        }
        #expect(bench.trash.trashedOriginals.isEmpty)
    }

    @Test func inUseAtCleanRefused() async throws {
        let bench = try RemoverBench()
        let open = try bench.home.make("proj/node_modules/pkg/index.js")
        let item = bench.item("proj/node_modules")
        let usage = UsageSnapshot(paths: [open.path(percentEncoded: false)])
        await expectFailure(.inUse) { try await bench.remover().remove(item, usage: usage) }
        await expectFailure(.inUse) { try await bench.remover().remove(item, usage: .everythingInUse) }
        #expect(exists(open))
    }

    /// R8: a project item is refused while a program uses its checkout, even outside the item itself.
    @Test func projectItemRefusedWhenItsCheckoutIsInUse() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/node_modules/pkg/index.js")
        try bench.home.make("proj/coverage/lcov.info")
        try bench.home.make("proj/log/development.log", size: 50_000)
        let source = try bench.home.make("proj/src/main.rb")
        let usage = UsageSnapshot(paths: [source.path(percentEncoded: false)])
        for (relative, group, action) in [
            ("proj/node_modules", FileGroup.projectDependencies, FileAction.trash),
            ("proj/coverage", .projectJunk, .trash), ("proj/log/development.log", .projectLogs, .truncate),
        ] {
            let item = bench.item(relative, action: action, group: group)
            await expectFailure(.inUse) { try await bench.remover().remove(item, usage: usage) }
        }
        #expect(bench.trash.trashedOriginals.isEmpty)
        #expect(fileSize(bench.home.path("proj/log/development.log")) == 50_000)

        // Other groups check the item only: a used sibling does not block a cache.
        let cache = bench.item("proj/coverage", group: .appCaches)
        _ = try await bench.remover().remove(cache, usage: usage)
        #expect(bench.trash.trashedOriginals == [cache.id])
    }

    @Test func goneIsReported() async throws {
        let bench = try RemoverBench()
        let item = bench.item("proj/node_modules")
        await expectFailure(.gone) { try await bench.remover().remove(item, usage: free) }
    }

    @Test func notSelectableOrNoActionRefused() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/cache/x")
        await expectFailure(.notAllowed) {
            try await bench.remover().remove(bench.item("proj/cache", selectable: false), usage: free)
        }
        await expectFailure(.notAllowed) {
            try await bench.remover().remove(bench.item("proj/cache", action: .none), usage: free)
        }
        #expect(exists(bench.home.path("proj/cache/x")))
    }

    @Test func trashFailureReported() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/cache/x")
        let failing = try TestTrash(failure: POSIXError(.EPERM))
        defer { failing.cleanup() }
        do {
            _ = try await bench.remover(trash: failing).remove(bench.item("proj/cache"), usage: free)
            Issue.record("expected trashFailed")
        } catch let failure as FileFailure {
            guard case .trashFailed = failure else { Issue.record("expected trashFailed, got \(failure)"); return }
        }
    }

    // MARK: simulators

    private func simulator(_ bench: RemoverBench) throws -> FileItem {
        try bench.home.make("proj/\(udid)/data/file.bin", size: 8192)
        return bench.item("proj/\(udid)/data", action: .simctlDelete(udid: udid))
    }

    @Test func simulatorDeletedAndVerified() async throws {
        let bench = try RemoverBench()
        let item = try simulator(bench)
        let simctl = FakeSimctlDelete(removes: item.id)
        let outcome = try await bench.remover(simctl: simctl).remove(item, usage: free)
        #expect(outcome == FileOutcome())
        #expect(simctl.calls == [["simctl", "delete", udid]])
        #expect(bench.trash.trashedOriginals.isEmpty)
    }

    @Test func simulatorStillPresentIsNotFreed() async throws {
        let bench = try RemoverBench()
        let item = try simulator(bench)
        let simctl = FakeSimctlDelete()
        await expectFailure(.simulatorNotFreed) { try await bench.remover(simctl: simctl).remove(item, usage: free) }
        #expect(simctl.calls == [["simctl", "delete", udid]])
    }

    @Test func simulatorCommandFailureReported() async throws {
        let bench = try RemoverBench()
        let item = try simulator(bench)
        let simctl = FakeSimctlDelete(status: 1)
        await expectFailure(.simulatorFailed("simctl: busy")) {
            try await bench.remover(simctl: simctl).remove(item, usage: free)
        }
    }

    @Test func simulatorWithBadUdidNeverRuns() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/sim/data/file.bin")
        let simctl = FakeSimctlDelete()
        await expectFailure(.notAllowed) {
            try await bench.remover(simctl: simctl)
                .remove(bench.item("proj/sim/data", action: .simctlDelete(udid: "--all")), usage: free)
        }
        #expect(simctl.calls.isEmpty)
    }

    @Test func simulatorUdidMustNameItsDataFolder() async throws {
        let bench = try RemoverBench()
        let other = "BBBBBBBB-1111-2222-3333-444444444444"
        try bench.home.make("proj/\(other)/data/file.bin")
        let simctl = FakeSimctlDelete()
        let item = bench.item("proj/\(other)/data", action: .simctlDelete(udid: udid))
        await expectFailure(.notAllowed) { try await bench.remover(simctl: simctl).remove(item, usage: free) }
        #expect(simctl.calls.isEmpty && exists(item.id))
    }

    @Test func simulatorDataReplacedBySymlinkNeverRuns() async throws {
        let bench = try RemoverBench()
        let outside = try TempHome()
        try outside.make("data/keep.bin")
        try bench.home.symlink("proj/\(udid)/data", to: outside.path("data"))
        let simctl = FakeSimctlDelete()
        let item = bench.item("proj/\(udid)/data", action: .simctlDelete(udid: udid))
        await expectFailure(.changed) { try await bench.remover(simctl: simctl).remove(item, usage: free) }
        #expect(simctl.calls.isEmpty && exists(outside.path("data/keep.bin")))
    }
}
