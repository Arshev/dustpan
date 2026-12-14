import Foundation

@testable import Dustpan
@testable import DustpanCore

/// Answers each scan with the next queued report (the last one repeats). Can hold a scan until released, to
/// observe the model while it is busy.
actor FakeScanner: WorktreeScanning {
    private var reports: [WorktreeScanReport]
    private(set) var calls: [[URL]] = []
    private let hold = Hold()

    init(_ reports: WorktreeScanReport...) { self.reports = reports }

    var callCount: Int { calls.count }

    func holdNextScan() async { await hold.arm() }
    /// Returns once a scan is waiting in the held state.
    func waitUntilHeld() async { await hold.waitUntilHeld() }
    func release() async { await hold.release() }
    func enqueue(_ report: WorktreeScanReport) { reports.append(report) }

    func scan(roots: [URL]) async -> WorktreeScanReport {
        calls.append(roots)
        await hold.passOrWait()
        return reports.count > 1 ? reports.removeFirst() : reports[0]
    }
}

/// Records what the model asked to clean and answers with `answer` (every item removed by default).
actor FakeCleaner: WorktreeCleaning {
    struct Call: Equatable {
        var items: [WorktreeItem]
        var confirmed: Set<URL>
        var freeBytes: Int64
    }

    private(set) var calls: [Call] = []
    private let answer: (@Sendable ([WorktreeItem]) -> CleanupReport)?
    private let hold = Hold()

    init(answer: (@Sendable ([WorktreeItem]) -> CleanupReport)? = nil) { self.answer = answer }

    func holdNextClean() async { await hold.arm() }
    /// Returns once a cleanup is waiting in the held state.
    func waitUntilHeld() async { await hold.waitUntilHeld() }
    func release() async { await hold.release() }

    func clean(_ items: [WorktreeItem], confirmed: Set<URL>, freeBytes: Int64) async -> CleanupReport {
        calls.append(Call(items: items, confirmed: confirmed, freeBytes: freeBytes))
        await hold.passOrWait()
        return answer?(items) ?? Fixture.removedAll(items)
    }
}

/// Holds the next call until released, and tells a waiting test when that call has arrived. Event-driven: no
/// polling and no wall-clock bound (the suites carry a time limit in case a call never comes).
actor Hold {
    private var armed = false
    private var held: CheckedContinuation<Void, Never>?
    private var watchers: [CheckedContinuation<Void, Never>] = []

    func arm() { armed = true }

    func passOrWait() async {
        guard armed else { return }
        armed = false
        await withCheckedContinuation { continuation in
            held = continuation
            watchers.forEach { $0.resume() }
            watchers = []
        }
    }

    func waitUntilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { watchers.append($0) }
    }

    func release() {
        held?.resume()
        held = nil
    }
}

/// Free space readings in order; the last one repeats.
@MainActor final class FakeFreeSpace {
    private var readings: [Int64?]
    private(set) var reads = 0

    init(_ readings: Int64?...) { self.readings = readings }

    func read() -> Int64? {
        reads += 1
        return readings.count > 1 ? readings.removeFirst() : readings[0]
    }
}
