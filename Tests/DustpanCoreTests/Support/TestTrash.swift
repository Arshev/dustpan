import Foundation

@testable import DustpanCore

/// A stand-in for the Trash: moves items into its own temp folder and remembers what it moved.
/// Never touches the real Trash.
final class TestTrash: Trashing, @unchecked Sendable {
    let folder: URL
    private let lock = NSLock()
    private var moved: [URL] = []
    private let failure: Error?
    private let succeedFirst: Int
    private var calls = 0

    /// - Parameter failure: when set, `trash` throws it and moves nothing, after `succeedFirst` good calls.
    init(failure: Error? = nil, succeedFirst: Int = 0) throws {
        self.succeedFirst = succeedFirst
        let tmp = FileManager.default.temporaryDirectory.path(percentEncoded: false)
        folder = URL(filePath: tmp, directoryHint: .isDirectory)
            .appending(path: "dustpan-test-trash-\(UUID().uuidString)", directoryHint: .isDirectory)
        self.failure = failure
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// Original paths of everything moved so far.
    var trashedOriginals: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return moved
    }

    func trash(_ url: URL) throws -> URL? {
        lock.lock()
        calls += 1
        let failNow = failure != nil && calls > succeedFirst
        lock.unlock()
        if failNow, let failure { throw failure }
        let target = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            .appending(path: url.lastPathComponent, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: target)
        lock.lock()
        moved.append(url)
        lock.unlock()
        return target
    }

    func cleanup() { try? FileManager.default.removeItem(at: folder) }

    deinit { cleanup() }
}
