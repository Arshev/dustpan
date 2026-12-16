import Foundation
import Testing

@testable import DustpanCore

/// The probe with fake openers: nothing here opens the real `~/Library/Containers`.
struct AppDataProbeTests {
    /// Never opened: every opener below is a fake.
    private let folder = URL(filePath: "/nonexistent-dustpan-home/Library/Containers", directoryHint: .isDirectory)

    /// The opener stays blocked until the test is done, as `opendir` does while the prompt is open: a probe that
    /// waited for it would never answer, and the time limit would fail the test.
    ///
    /// No wall-clock bound: under the full suite's parallel load the cooperative pool is starved for seconds (measured:
    /// the deadline task started 7–8 s late), which delays any task, the test's own included. Alone it takes ~0.2 s.
    @Test(.timeLimit(.minutes(1))) func hangingOpenIsPending() async {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = AppDataProbe(deadline: .milliseconds(200)) { _ in
            release.wait()
            return 0
        }
        #expect(await probe.access(folder) == .pending)
    }

    @Test func permissionErrorIsDenied() async {
        #expect(await AppDataProbe { _ in EPERM }.access(folder) == .denied)
        #expect(await AppDataProbe { _ in EACCES }.access(folder) == .denied)
    }

    @Test func missingFolderIsReadable() async {
        #expect(await AppDataProbe { _ in ENOENT }.access(folder) == .readable)
    }

    @Test func quickOpenIsReadable() async {
        let seen = Box()
        let probe = AppDataProbe { path in
            seen.set(path)
            return 0
        }
        #expect(await probe.access(folder) == .readable)
        #expect(seen.value == folder.path(percentEncoded: false))
    }

    /// A blocking call on the cooperative pool would hold its thread for as long as the prompt stays open.
    @Test func openerRunsOnItsOwnThread() async {
        let seen = Box()
        let probe = AppDataProbe { _ in
            seen.set(Thread.current.name ?? "")
            return 0
        }
        _ = await probe.access(folder)
        #expect(seen.value == AppDataProbe.threadName)
    }

    /// A long injected deadline is waited out by a quick opener: the deadline bounds the wait, it is not a delay.
    @Test func longDeadlineWithQuickOpenIsReadable() async {
        #expect(await AppDataProbe(deadline: .seconds(30)) { _ in 0 }.access(folder) == .readable)
    }

    /// The live opener in a temporary home only: the folder, then one level deeper, where macOS's prompt blocks.
    @Test func liveOpenerReadsAFolder() throws {
        let home = try TempHome()
        func probe(_ relative: String) -> Int32 {
            AppDataProbe.openAndReadOne(home.path(relative).path(percentEncoded: false))
        }

        // The first child's Data folder is read.
        try home.make("WithData/.hidden/file")
        try home.make("WithData/x.y.z/Data/file")
        #expect(probe("WithData") == 0)
        // A child without Data is read itself.
        try home.make("NoData/group.x.y.z/file")
        #expect(probe("NoData") == 0)
        // Only dot entries: nothing to look into.
        try home.make("DotsOnly/.hidden")
        #expect(probe("DotsOnly") == 0)
        // Absent: readable.
        #expect(probe("Missing") == 0)
        // A plain file as the first child: not a folder, nothing to read.
        try home.make("FileChild/a.file")
        #expect(probe("FileChild") == 0)
    }

    /// An unreadable container's Data is what macOS's refusal looks like one level down.
    @Test func liveOpenerReportsAnUnreadableChild() throws {
        try #require(getuid() != 0)
        let home = try TempHome()
        try home.make("Locked/x.y.z/Data/file")
        let data = home.path("Locked/x.y.z/Data").path(percentEncoded: false)
        chmod(data, 0o000)
        defer { chmod(data, 0o755) }
        #expect(AppDataProbe.openAndReadOne(home.path("Locked").path(percentEncoded: false)) == EACCES)
        // A symlink in place of the child is never followed.
        let outside = try TempHome()
        try outside.make("target/Data/file")
        chmod(outside.path("target/Data").path(percentEncoded: false), 0o000)
        defer { chmod(outside.path("target/Data").path(percentEncoded: false), 0o755) }
        try home.symlink("Linked/x.y.z", to: outside.path("target"))
        let linked = AppDataProbe.openAndReadOne(home.path("Linked").path(percentEncoded: false))
        #expect(AppDataProbe.access(errorCode: linked) == .readable)
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var value: String? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func set(_ value: String) {
        lock.lock()
        stored = value
        lock.unlock()
    }
}
