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
    private let journal: CallJournal?
    private let hold = Hold()

    init(answer: (@Sendable ([WorktreeItem]) -> CleanupReport)? = nil, journal: CallJournal? = nil) {
        self.answer = answer
        self.journal = journal
    }

    func holdNextClean() async { await hold.arm() }
    /// Returns once a cleanup is waiting in the held state.
    func waitUntilHeld() async { await hold.waitUntilHeld() }
    func release() async { await hold.release() }

    func clean(_ items: [WorktreeItem], confirmed: Set<URL>, freeBytes: Int64) async -> CleanupReport {
        calls.append(Call(items: items, confirmed: confirmed, freeBytes: freeBytes))
        await journal?.record("worktrees")
        await hold.passOrWait()
        return answer?(items) ?? Fixture.removedAll(items)
    }
}

/// Answers each database scan with the next queued report (the last one repeats).
actor FakeDatabaseScanner: DatabaseScanning {
    private var reports: [DatabaseScanReport]
    private(set) var calls: [[URL]] = []

    init(_ reports: DatabaseScanReport...) { self.reports = reports.isEmpty ? [DatabaseFixture.none] : reports }

    var callCount: Int { calls.count }

    func enqueue(_ report: DatabaseScanReport) { reports.append(report) }

    func scan(roots: [URL]) async -> DatabaseScanReport {
        calls.append(roots)
        return reports.count > 1 ? reports.removeFirst() : reports[0]
    }
}

/// Records what the model asked to drop and answers with `answer` (every database dropped by default).
actor FakeDatabaseCleaner: DatabaseCleaning {
    struct Call: Equatable {
        var items: [DatabaseItem]
        var roots: [URL]
    }

    private(set) var calls: [Call] = []
    private let answer: (@Sendable ([DatabaseItem]) -> DatabaseCleanupReport)?
    private let journal: CallJournal?
    private let hold = Hold()

    init(answer: (@Sendable ([DatabaseItem]) -> DatabaseCleanupReport)? = nil, journal: CallJournal? = nil) {
        self.answer = answer
        self.journal = journal
    }

    func holdNextClean() async { await hold.arm() }
    func waitUntilHeld() async { await hold.waitUntilHeld() }
    func release() async { await hold.release() }

    func clean(_ items: [DatabaseItem], roots: [URL]) async -> DatabaseCleanupReport {
        calls.append(Call(items: items, roots: roots))
        await journal?.record("databases")
        await hold.passOrWait()
        return answer?(items) ?? DatabaseFixture.droppedAll(items)
    }
}

/// The order in which fakes were called, across fakes.
actor CallJournal {
    private(set) var entries: [String] = []
    func record(_ entry: String) { entries.append(entry) }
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

/// Answers each file scan with the next queued report (the last one repeats). Can hold a scan until released.
actor FakeFileScanner: FileScanning {
    private var reports: [FileScanReport]
    private(set) var calls: [[URL]] = []
    private let hold = Hold()

    init(_ reports: FileScanReport...) { self.reports = reports.isEmpty ? [FileScanReport()] : reports }

    var callCount: Int { calls.count }

    func holdNextScan() async { await hold.arm() }
    func waitUntilHeld() async { await hold.waitUntilHeld() }
    func release() async { await hold.release() }
    func enqueue(_ report: FileScanReport) { reports.append(report) }

    func scan(roots: [URL]) async -> FileScanReport {
        calls.append(roots)
        await hold.passOrWait()
        return reports.count > 1 ? reports.removeFirst() : reports[0]
    }
}

/// Records what the model asked to clean and answers with `answer` (every item cleaned by default).
actor FakeFileCleaner: FileCleaning {
    struct Call: Equatable {
        var items: [FileItem]
        var alsoRemoved: [URL]
    }

    private(set) var calls: [Call] = []
    private let answer: (@Sendable ([FileItem]) -> FileCleanupReport)?
    private let journal: CallJournal?
    private let hold = Hold()

    init(answer: (@Sendable ([FileItem]) -> FileCleanupReport)? = nil, journal: CallJournal? = nil) {
        self.answer = answer
        self.journal = journal
    }

    func holdNextClean() async { await hold.arm() }
    func waitUntilHeld() async { await hold.waitUntilHeld() }
    func release() async { await hold.release() }

    func clean(_ items: [FileItem], alsoRemoved: [URL]) async -> FileCleanupReport {
        calls.append(Call(items: items, alsoRemoved: alsoRemoved))
        await journal?.record("files")
        await hold.passOrWait()
        return answer?(items) ?? FileFixture.cleanedAll(items)
    }
}

/// Answers each application scan with the next queued report (the last one repeats). Can hold a scan until released.
actor FakeAppScanner: AppScanning {
    private var reports: [AppScanReport]
    private(set) var callCount = 0
    private let hold = Hold()

    init(_ reports: AppScanReport...) { self.reports = reports.isEmpty ? [AppScanReport()] : reports }

    func holdNextScan() async { await hold.arm() }
    func waitUntilHeld() async { await hold.waitUntilHeld() }
    func release() async { await hold.release() }
    func enqueue(_ report: AppScanReport) { reports.append(report) }

    func scan() async -> AppScanReport {
        callCount += 1
        await hold.passOrWait()
        return reports.count > 1 ? reports.removeFirst() : reports[0]
    }
}

/// Records what the model asked to remove and answers with `answer` (every application and leftover removed by
/// default).
actor FakeAppCleaner: AppCleaning {
    struct Call: Equatable {
        var apps: [AppItem]
        var leftovers: [URL: [AppLeftover]]
        var alsoRemoved: [URL]
    }

    private(set) var calls: [Call] = []
    private let answer: (@Sendable ([AppItem], [URL: [AppLeftover]]) -> AppCleanupReport)?
    private let journal: CallJournal?

    init(
        answer: (@Sendable ([AppItem], [URL: [AppLeftover]]) -> AppCleanupReport)? = nil,
        journal: CallJournal? = nil
    ) {
        self.answer = answer
        self.journal = journal
    }

    func clean(_ apps: [AppItem], leftovers: [URL: [AppLeftover]], alsoRemoved: [URL]) async -> AppCleanupReport {
        calls.append(Call(apps: apps, leftovers: leftovers, alsoRemoved: alsoRemoved))
        await journal?.record("apps")
        return answer?(apps, leftovers) ?? AppFixture.removedAll(apps, leftovers: leftovers)
    }
}

/// Records which applications the model asked to quit. Never touches a real process.
actor FakeAppQuitter: AppQuitting {
    private(set) var calls: [AppItem] = []

    func quit(_ app: AppItem) async { calls.append(app) }
}

// MARK: - Trash and snapshots

/// Names `folder` as the Trash of every path: never the real Trash.
struct FakeTrashLocator: TrashLocating {
    let folder: URL

    /// A `.Trash` inside a temp folder that is never created: nothing the fixtures name lies in it, so a cleanup
    /// with the default fakes records nothing.
    static let nowhere = FakeTrashLocator(
        folder: FileManager.default.temporaryDirectory.appending(
            path: "dustpan-app-no-trash-\(UUID().uuidString)/.Trash", directoryHint: .isDirectory))

    func trashFolder(for url: URL) -> URL? { folder }
}

/// A real `.Trash` folder inside a fresh temp folder, in `realpath` form, as the recorder checks it.
final class TempTrash: Sendable {
    let root: URL
    let folder: URL
    var locator: FakeTrashLocator { FakeTrashLocator(folder: folder) }

    init() throws {
        let made = FileManager.default.temporaryDirectory.appending(
            path: "dustpan-app-trash-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: made.appending(path: ".Trash", directoryHint: .isDirectory), withIntermediateDirectories: true)
        root = canonicalURL(made)!
        folder = root.appending(path: ".Trash", directoryHint: .notDirectory)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// A file at the top of this Trash, as if something had just been moved there.
    func put(_ name: String) throws -> URL {
        let url = folder.appending(path: name, directoryHint: .notDirectory)
        try Data("synthetic".utf8).write(to: url)
        return url
    }

    /// A file next to the Trash, not in it.
    func outside(_ name: String) throws -> URL {
        let url = root.appending(path: name, directoryHint: .notDirectory)
        try Data("synthetic".utf8).write(to: url)
        return url
    }
}

/// Answers with fixed snapshot names (nil: could not be read) and counts the reads. Never runs tmutil.
actor FakeSnapshots: SnapshotListing {
    private let answer: [String]?
    private(set) var callCount = 0

    init(_ answer: [String]? = nil) { self.answer = answer }

    func timeMachineSnapshots() async -> [String]? {
        callCount += 1
        return answer
    }
}

/// Records what the model asked to remove from the Trash and answers with `answer` (every record removed, nothing
/// measured, by default). Never touches the disk. Can hold a purge until released.
actor FakeTrashPurger: TrashPurging {
    private(set) var calls: [[TrashRecord]] = []
    private let answer: (@Sendable ([TrashRecord]) -> TrashPurgeReport)?
    private let hold = Hold()

    init(answer: (@Sendable ([TrashRecord]) -> TrashPurgeReport)? = nil) { self.answer = answer }

    func holdNextPurge() async { await hold.arm() }
    func waitUntilHeld() async { await hold.waitUntilHeld() }
    func release() async { await hold.release() }

    func purge(_ records: [TrashRecord]) async -> TrashPurgeReport {
        calls.append(records)
        await hold.passOrWait()
        return answer?(records)
            ?? TrashPurgeReport(results: records.map { PurgeResult(record: $0) }, freeBefore: 0, freeAfter: 0)
    }
}

/// Answers every update request with one canned answer; can hold a fetch open to observe the model while it waits.
actor FakeUpdateFetcher: UpdateFetching {
    enum Answer: Sendable {
        case answer(status: Int, body: Data)
        case failure(any Error)
    }

    private let answer: Answer
    private(set) var calls = 0
    private(set) var lastRequest: URLRequest?
    private let hold = Hold()

    init(_ answer: Answer) { self.answer = answer }

    /// The latest-release JSON for `tag`, answered with 200.
    static func release(_ tag: String) -> FakeUpdateFetcher {
        let object: [String: Any] = ["tag_name": tag, "prerelease": false, "draft": false, "assets": [Any]()]
        return FakeUpdateFetcher(.answer(status: 200, body: try! JSONSerialization.data(withJSONObject: object)))
    }

    func holdNextFetch() async { await hold.arm() }
    /// Returns once a fetch is waiting in the held state.
    func waitUntilHeld() async { await hold.waitUntilHeld() }
    func releaseHeld() async { await hold.release() }

    func fetch(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        calls += 1
        lastRequest = request
        await hold.passOrWait()
        switch answer {
        case .answer(let status, let body): return (status, body)
        case .failure(let error): throw error
        }
    }
}

/// A launch agent that records what it was asked and answers a settable status.
final class FakeSpaceWatchAgent: SpaceWatchAgent, @unchecked Sendable {
    struct Failure: Error {}
    private let lock = NSLock()
    private var _status: AgentStatus
    private var _registerFails: Bool
    private var _registers = 0, _unregisters = 0, _opened = 0

    init(status: AgentStatus = .notRegistered, registerFails: Bool = false) {
        _status = status
        _registerFails = registerFails
    }

    var currentStatus: AgentStatus {
        get { lock.withLock { _status } }
        set { lock.withLock { _status = newValue } }
    }
    var registers: Int { lock.withLock { _registers } }
    var unregisters: Int { lock.withLock { _unregisters } }
    var opened: Int { lock.withLock { _opened } }

    func status() -> AgentStatus { lock.withLock { _status } }
    func register() throws {
        try lock.withLock {
            _registers += 1
            if _registerFails { throw Failure() }
            if _status == .notRegistered { _status = .enabled }
        }
    }
    func unregister() async throws {
        lock.withLock {
            _unregisters += 1
            _status = .notRegistered
        }
    }
    func openLoginItems() { lock.withLock { _opened += 1 } }
}

/// Notification permission that records requests; `request()` grants it.
final class FakeNotificationPermission: NotificationPermission, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: NotificationAuthorization
    private var _requests = 0, _opened = 0
    /// Runs inside `request()`, before it answers: lets a test look at the model while the prompt is open.
    var onRequest: (@Sendable () async -> Void)?

    init(_ status: NotificationAuthorization = .allowed) { _status = status }

    var requests: Int { lock.withLock { _requests } }
    var opened: Int { lock.withLock { _opened } }

    func status() async -> NotificationAuthorization { lock.withLock { _status } }
    func request() async -> Bool {
        await onRequest?()
        return lock.withLock {
            _requests += 1
            _status = .allowed
            return true
        }
    }
    func openSettings() { lock.withLock { _opened += 1 } }
}
