import Foundation

@testable import DustpanCore

/// A temporary stand-in for the home folder. Tests never read the real home.
final class TempHome: @unchecked Sendable {
    /// Canonical (realpath) folder, so `/var` and `/private/var` spellings never disagree.
    let url: URL
    private var restored: [URL] = []

    init() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-test-home-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        url = canonicalURL(tmp) ?? tmp
    }

    deinit {
        for folder in restored { chmod(folder.path(percentEncoded: false), 0o755) }
        try? FileManager.default.removeItem(at: url)
    }

    func path(_ relative: String) -> URL { url.appending(path: relative, directoryHint: .notDirectory) }

    @discardableResult
    func folder(_ relative: String) throws -> URL {
        let target = url.appending(path: relative, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        return target
    }

    /// A file of `size` bytes (of non-zero data, so it is allocated); parents are created. `modified` sets the
    /// modification date, `added` the date added to its folder (what Finder shows for Downloads).
    @discardableResult
    func make(_ relative: String, size: Int = 4096, modified: Date? = nil, added: Date? = nil) throws -> URL {
        let target = path(relative)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: size).write(to: target)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: target.path)
        }
        if let added { try setAddedDate(added, of: target) }
        return target
    }

    func symlink(_ relative: String, to destination: URL) throws {
        let target = path(relative)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: destination)
    }

    /// Makes a folder unreadable; restored at teardown so the temp tree can be removed.
    func makeUnreadable(_ relative: String) {
        let target = url.appending(path: relative, directoryHint: .isDirectory)
        restored.append(target)
        chmod(target.path(percentEncoded: false), 0o000)
    }

    private func setAddedDate(_ date: Date, of file: URL) throws {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_ADDEDTIME)
        var time = timespec(tv_sec: Int(date.timeIntervalSince1970), tv_nsec: 0)
        let status = setattrlist(file.path(percentEncoded: false), &list, &time, MemoryLayout<timespec>.size, 0)
        if status != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
