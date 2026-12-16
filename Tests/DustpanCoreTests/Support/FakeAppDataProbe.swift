import Foundation

@testable import DustpanCore

/// Answers the app-data check without opening anything: `pending` folders (by name) are pending, the rest readable.
/// Records which folders were asked about.
final class FakeAppDataProbe: AppDataProbing, @unchecked Sendable {
    private let pending: Set<String>
    private let lock = NSLock()
    private var asked: [String] = []

    init(pending: Set<String> = []) { self.pending = pending }

    /// Names of the folders asked about, sorted.
    var askedFolders: [String] { lock.withLock { asked.sorted() } }

    func access(_ folder: URL) async -> AppDataAccess {
        lock.withLock { asked.append(folder.lastPathComponent) }
        return pending.contains(folder.lastPathComponent) ? .pending : .readable
    }
}
