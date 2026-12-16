import Foundation

public struct TrashRecord: Equatable, Sendable {
    public var path: URL
    public var device: UInt64
    public var inode: UInt64
    public var bytes: Int64
    public var title: String

    public init(path: URL, device: UInt64, inode: UInt64, bytes: Int64, title: String) {
        self.path = path
        self.device = device
        self.inode = inode
        self.bytes = bytes
        self.title = title
    }
}

public protocol TrashLocating: Sendable {
    func trashFolder(for url: URL) -> URL?
}

public struct SystemTrashLocator: TrashLocating {
    public init() {}
    /// The user's Trash folder for the volume holding `url`, in `realpath` form; nil when macOS names none.
    public func trashFolder(for url: URL) -> URL? {
        guard
            let folder = try? FileManager.default.url(
                for: .trashDirectory, in: .userDomainMask, appropriateFor: url, create: false)
        else { return nil }
        return canonicalURL(folder)
    }
}

/// True when `path` is a direct child of the Trash folder `trash` tells for it: the realpath of its parent equals
/// the Trash folder. The item itself is not resolved, so a symlink in the Trash still counts as a child.
private func isDirectChildOfTrash(_ path: URL, trash: any TrashLocating) -> Bool {
    let last = path.path(percentEncoded: false).split(separator: "/", omittingEmptySubsequences: false).last ?? ""
    guard !last.isEmpty, last != ".", last != ".." else { return false }
    guard let folder = trash.trashFolder(for: path).map({ normalizedPath($0.path(percentEncoded: false)) }),
        let parent = canonicalURL(path.deletingLastPathComponent())
    else { return false }
    return parent == folder
}

public enum TrashRecorder {
    public static func capture(_ trashedTo: URL, bytes: Int64, title: String, trash: any TrashLocating) -> TrashRecord? {
        let path = normalizedPath(trashedTo.path(percentEncoded: false))
        guard isDirectChildOfTrash(path, trash: trash) else { return nil }
        var info = stat()
        guard lstat(path.path(percentEncoded: false), &info) == 0, info.st_mode & S_IFMT != S_IFLNK,
            canonicalURL(path) == path
        else { return nil }
        return TrashRecord(
            path: path, device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino), bytes: bytes, title: title)
    }
}

public enum PurgeFailure: Error, Equatable, Sendable {
    case gone, changed, notInTrash, removeFailed(String)
}

public struct PurgeResult: Equatable, Sendable {
    public var record: TrashRecord
    public var error: PurgeFailure?

    public init(record: TrashRecord, error: PurgeFailure? = nil) {
        self.record = record
        self.error = error
    }
}

public struct TrashPurgeReport: Equatable, Sendable {
    public var results: [PurgeResult]
    public var freeBefore: Int64
    public var freeAfter: Int64
    public var purgedBytes: Int64 { results.filter { $0.error == nil }.reduce(0) { $0 + $1.record.bytes } }
    public var freedBytes: Int64 { max(0, freeAfter - freeBefore) }

    public init(results: [PurgeResult], freeBefore: Int64, freeAfter: Int64) {
        self.results = results
        self.freeBefore = freeBefore
        self.freeAfter = freeAfter
    }
}

public protocol TrashPurging: Sendable {
    func purge(_ records: [TrashRecord]) async -> TrashPurgeReport
}

public struct TrashPurger: TrashPurging {
    private let trash: any TrashLocating
    private let freeSpaceAt: URL
    private let remove: @Sendable (URL) throws -> Void

    public init(
        trash: any TrashLocating, freeSpaceAt: URL,
        remove: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    ) {
        self.trash = trash
        self.freeSpaceAt = freeSpaceAt
        self.remove = remove
    }

    /// The checks, `removeItem` and the free-space readings block: they run off the cooperative pool (`offPool`).
    public func purge(_ records: [TrashRecord]) async -> TrashPurgeReport {
        let purger = self
        return await offPool { purger.purgeNow(records) }
    }

    private func purgeNow(_ records: [TrashRecord]) -> TrashPurgeReport {
        let before = try? FreeSpace.available(at: freeSpaceAt)
        let results = records.map { PurgeResult(record: $0, error: purgeOne($0)) }
        let after = try? FreeSpace.available(at: freeSpaceAt)
        // A failed reading takes the other one, so a failure never shows up as freed space.
        let both = before ?? after ?? 0
        return TrashPurgeReport(results: results, freeBefore: before ?? both, freeAfter: after ?? before ?? 0)
    }

    /// Nil when removed. Nothing is deleted unless the path is still a direct child of the Trash, still the very
    /// inode that was recorded, and has no symlink on the way (`realpath` equals the path).
    private func purgeOne(_ record: TrashRecord) -> PurgeFailure? {
        let path = normalizedPath(record.path.path(percentEncoded: false))
        guard isDirectChildOfTrash(path, trash: trash) else { return .notInTrash }
        var info = stat()
        guard lstat(path.path(percentEncoded: false), &info) == 0 else {
            return errno == ENOENT ? .gone : .changed
        }
        guard info.st_mode & S_IFMT != S_IFLNK, UInt64(UInt32(bitPattern: info.st_dev)) == record.device,
            UInt64(info.st_ino) == record.inode, canonicalURL(path) == path
        else { return .changed }
        do {
            try remove(path)
            return nil
        } catch {
            var after = stat()
            if lstat(path.path(percentEncoded: false), &after) != 0, errno == ENOENT { return .gone }
            return .removeFailed(error.localizedDescription)
        }
    }
}
