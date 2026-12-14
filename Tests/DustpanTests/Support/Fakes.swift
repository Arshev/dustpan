import Foundation
import Testing

@testable import Dustpan
@testable import DustpanCore

/// Answers each scan with the next queued report (the last one repeats). Can hold a scan until released, to
/// observe the model while it is busy.
actor FakeScanner: WorktreeScanning {
    private var reports: [WorktreeScanReport]
    private(set) var calls: [[URL]] = []
    private var holdNext = false
    private var gate: CheckedContinuation<Void, Never>?

    init(_ reports: WorktreeScanReport...) { self.reports = reports }

    var callCount: Int { calls.count }
    var isHeld: Bool { gate != nil }

    func holdNextScan() { holdNext = true }
    func release() {
        gate?.resume()
        gate = nil
    }
    func enqueue(_ report: WorktreeScanReport) { reports.append(report) }

    func scan(roots: [URL]) async -> WorktreeScanReport {
        calls.append(roots)
        if holdNext {
            holdNext = false
            await withCheckedContinuation { gate = $0 }
        }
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
    private var answer: (@Sendable ([WorktreeItem]) -> CleanupReport)?
    private var holdNext = false
    private var gate: CheckedContinuation<Void, Never>?

    init(answer: (@Sendable ([WorktreeItem]) -> CleanupReport)? = nil) { self.answer = answer }

    var isHeld: Bool { gate != nil }

    func holdNextClean() { holdNext = true }
    func release() {
        gate?.resume()
        gate = nil
    }

    func clean(_ items: [WorktreeItem], confirmed: Set<URL>, freeBytes: Int64) async -> CleanupReport {
        calls.append(Call(items: items, confirmed: confirmed, freeBytes: freeBytes))
        if holdNext {
            holdNext = false
            await withCheckedContinuation { gate = $0 }
        }
        return answer?(items) ?? Fixture.removedAll(items)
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

/// Polls until `condition` holds; records an issue after `seconds`.
@MainActor func waitUntil(
    _ what: String, seconds: Double = 5, sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async -> Bool
) async {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("timed out waiting until \(what)", sourceLocation: sourceLocation)
}
