import Foundation

/// Why one file item was not cleaned. Every failure leaves the item untouched.
public enum FileFailure: Error, Equatable, Sendable {
    /// A running program uses the item (or the usage probe failed).
    case inUse
    /// The item no longer exists.
    case gone
    /// The item is not what the scan showed: a symlink (itself or a folder above it), or another type.
    case changed
    /// The item does not lie strictly inside the root of its rule.
    case outsideRoot
    /// The item may not be cleaned: not selectable, no action, or a malformed simulator udid.
    case notAllowed
    case trashFailed(String)
    case truncateFailed(String)
    /// The log has another hard link: emptying it would empty that other name too.
    case hasOtherLinks
    /// `simctl delete` failed: its first stderr line, nil when there is none.
    case simulatorFailed(String?)
    /// `simctl delete` reported success, yet the simulator's data folder is still there.
    case simulatorNotFreed
}

public struct FileOutcome: Equatable, Sendable {
    /// Where the item went in the Trash, when known.
    public var trashedTo: URL?
    /// The size of a truncated log before truncation; 0 otherwise.
    public var freedByTruncate: Int64

    public init(trashedTo: URL? = nil, freedByTruncate: Int64 = 0) {
        self.trashedTo = trashedTo
        self.freedByTruncate = freedByTruncate
    }
}

/// Cleans one file item after checking, right before acting, that it is still exactly what the scan showed: it
/// exists, it is not a symlink and has no symlink above it (`realpath` equals the path), it lies strictly inside its
/// allowed root, and no running program uses it (for a project item: nor its checkout).
public struct FileRemover: Sendable {
    private let trash: Trashing
    private let simulators: SimulatorClient

    public init(trash: Trashing, simulators: SimulatorClient) {
        self.trash = trash
        self.simulators = simulators
    }

    /// Throws a `FileFailure`; on any failure nothing was done.
    public func remove(_ item: FileItem, usage: UsageSnapshot) async throws -> FileOutcome {
        guard item.selectable else { throw FileFailure.notAllowed }
        if item.action == .none { throw FileFailure.notAllowed }
        let id = normalizedPath(item.id.path(percentEncoded: false))
        // simctl's data path is `<Devices>/<UDID>/data`: the udid must name this very folder's parent, so a delete
        // can only ever remove the device whose data is checked here.
        if case .simctlDelete(let udid) = item.action,
            !isValidSimulatorUdid(udid) || id.deletingLastPathComponent().lastPathComponent != udid
        {
            throw FileFailure.notAllowed
        }
        let info = try lstatOrFail(id)
        guard Self.typeMatches(info.st_mode, item.action) else { throw FileFailure.changed }
        // `id` was built lexically from canonical parts: any symlink on the way (or `..`) makes realpath differ.
        // lstat just succeeded: a realpath failure now means the path changed under us, not that it is gone.
        guard let real = canonicalURL(id) else { throw FileFailure.changed }
        guard real == id else { throw FileFailure.changed }
        guard isStrictlyInside(id, normalizedPath(item.allowedRoot.path(percentEncoded: false))) else {
            throw FileFailure.outsideRoot
        }
        if usage.isInUse(id) { throw FileFailure.inUse }
        // R8: a project item belongs to a checkout that must still be idle, as at the scan.
        if Self.checksCheckout(item.group), usage.isInUse(item.allowedRoot) { throw FileFailure.inUse }

        switch item.action {
        case .trash:
            // `FileManager.trashItem` resolves the folders above the item, so a parent swapped for a symlink after
            // the checks above could redirect it. Accepted: the Trash is reversible, unlike truncate and simctl.
            do {
                return FileOutcome(trashedTo: try trash.trash(id))
            } catch {
                throw FileFailure.trashFailed(error.localizedDescription)
            }
        case .truncate:
            return FileOutcome(freedByTruncate: try Self.truncateLog(at: id.path(percentEncoded: false), checked: info))
        case .simctlDelete(let udid):
            try await deleteSimulator(udid, dataPath: id)
            return FileOutcome()
        case .none:
            throw FileFailure.notAllowed
        }
    }

    /// Items of a project checkout; their allowed root is that checkout.
    private static func checksCheckout(_ group: FileGroup) -> Bool {
        switch group {
        case .projectDependencies, .projectJunk, .projectLogs: true
        default: false
        }
    }

    /// A truncated log must be a regular file; a simulator's data path a folder; a trashed item either (never a
    /// symlink, socket, device or pipe).
    private static func typeMatches(_ mode: mode_t, _ action: FileAction) -> Bool {
        let type = mode & S_IFMT
        switch action {
        case .truncate: return type == S_IFREG
        case .simctlDelete: return type == S_IFDIR
        case .trash: return type == S_IFREG || type == S_IFDIR
        case .none: return false
        }
    }

    /// Empties the log in place. Opened with no symlink allowed anywhere in the path, the last component included
    /// (`O_NOFOLLOW_ANY`: a folder above swapped for a symlink after the checks gives ELOOP; combining it with
    /// `O_NOFOLLOW` is EINVAL) and without blocking (a FIFO swapped in). The open descriptor must then be the very
    /// regular file `checked` describes, with no other hard link: truncating a file another name points to would
    /// empty that one too. Returns the size before.
    static func truncateLog(at path: String, checked before: stat) throws -> Int64 {
        let fd = open(path, O_WRONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ELOOP { throw FileFailure.changed }
            if code == ENOENT { throw FileFailure.gone }
            throw FileFailure.truncateFailed(String(cString: strerror(code)))
        }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0 else { throw FileFailure.truncateFailed(String(cString: strerror(errno))) }
        guard opened.st_mode & S_IFMT == S_IFREG, opened.st_dev == before.st_dev, opened.st_ino == before.st_ino
        else { throw FileFailure.changed }
        guard opened.st_nlink == 1 else { throw FileFailure.hasOtherLinks }
        // A hard link created between this fstat and ftruncate cannot be prevented: there is no atomic
        // "truncate if the link count is 1". The window is a few instructions long.
        guard ftruncate(fd, 0) == 0 else { throw FileFailure.truncateFailed(String(cString: strerror(errno))) }
        return Int64(opened.st_size)
    }

    /// `simctl delete <udid>`, then the data folder must be gone.
    private func deleteSimulator(_ udid: String, dataPath: URL) async throws {
        do {
            try await simulators.delete(udid: udid)
        } catch SimulatorError.failed(let line) {
            throw FileFailure.simulatorFailed(line)
        } catch SimulatorError.invalidUdid {
            throw FileFailure.notAllowed
        } catch {
            throw FileFailure.simulatorFailed(nil)
        }
        var info = stat()
        guard lstat(dataPath.path(percentEncoded: false), &info) != 0, errno == ENOENT else {
            throw FileFailure.simulatorNotFreed
        }
    }
}

/// `lstat` of `url`: a missing path is `gone`, a symlink or any other error `changed`.
private func lstatOrFail(_ url: URL) throws -> stat {
    var info = stat()
    guard lstat(url.path(percentEncoded: false), &info) == 0 else {
        throw errno == ENOENT ? FileFailure.gone : FileFailure.changed
    }
    if info.st_mode & S_IFMT == S_IFLNK { throw FileFailure.changed }
    return info
}

/// True when `path` lies inside `root` by whole path components and is not `root` itself.
func isStrictlyInside(_ path: URL, _ root: URL) -> Bool {
    let parts = path.pathComponents, rootParts = root.pathComponents
    return parts.count > rootParts.count && Array(parts.prefix(rootParts.count)) == rootParts
}
