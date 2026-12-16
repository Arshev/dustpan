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

    @Test func liveOpenerReadsAFolder() throws {
        let home = try TempHome()
        try home.make("Library/Containers/x.y.z/file")
        #expect(AppDataProbe.openAndReadOne(home.path("Library/Containers").path(percentEncoded: false)) == 0)
        #expect(AppDataProbe.openAndReadOne(home.path("Library/Missing").path(percentEncoded: false)) == ENOENT)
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
