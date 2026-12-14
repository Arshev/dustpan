import Foundation

@testable import DustpanCore

/// A stand-in for the Trash: moves items into its own temp folder and remembers what it moved.
/// Never touches the real Trash.
final class TestTrash: Trashing, @unchecked Sendable {
    let folder: URL
    private let lock = NSLock()
    private var moved: [URL] = []
    private let failure: Error?

    /// - Parameter failure: when set, `trash` throws it and moves nothing.
    init(failure: Error? = nil) throws {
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
        if let failure { throw failure }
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
}
