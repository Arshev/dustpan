import Foundation

/// Moves an application package to the Trash. The real one lives in the app target (`NSWorkspace.recycle`).
public protocol AppRecycling: Sendable {
    /// Moves the bundle to the Trash (Finder asks for an admin password when needed). Returns where it went.
    func recycle(_ app: URL) async throws -> URL?
}

/// Why an application package was not removed. Every failure leaves it untouched.
public enum AppFailure: Error, Equatable, Sendable {
    /// The application is running (it was launched after the scan).
    case running
    /// A running program uses the package (or the usage probe failed).
    case inUse
    case gone
    /// The package is not what the scan showed: a symlink, another path, another identifier.
    case changed
    /// The package is not directly inside the root it was found in.
    case outsideRoot
    case notAllowed
    case recycleFailed(String)
    /// Finder answered, yet the package is still where it was (a cancelled password prompt may do this).
    case notMoved
}

/// Removes one application package after checking, right before acting, that it is still what the scan showed
/// (ruling 12). Leftovers are not its business.
public struct AppRemover: Sendable {
    private let recycler: any AppRecycling
    private let running: any RunningAppsListing

    public init(recycler: any AppRecycling, running: any RunningAppsListing) {
        self.recycler = recycler
        self.running = running
    }

    /// Throws an `AppFailure`; on any failure but `notMoved` the package was not touched, and with `notMoved` it is
    /// still in place. The first failing check wins, in the order below.
    public func removeBundle(_ app: AppItem, usage: UsageSnapshot) async throws -> URL? {
        guard app.selectable else { throw AppFailure.notAllowed }
        // Asked first and judged last: only synchronous checks sit between the last check and `recycle`.
        let processes = await running.running()
        let id = normalizedPath(app.id.path(percentEncoded: false))
        let path = id.path(percentEncoded: false)
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw errno == ENOENT ? AppFailure.gone : AppFailure.changed
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw AppFailure.changed }
        // A symlink anywhere above (the root included) moves the realpath away from the shown one.
        guard let real = canonicalURL(id), real == id else { throw AppFailure.changed }
        let root = normalizedPath(app.root.path(percentEncoded: false))
        let parent = normalizedPath(id.deletingLastPathComponent().path(percentEncoded: false))
        guard parent == root, canonicalURL(root) == root else { throw AppFailure.outsideRoot }
        guard let current = AppBundleReader.read(id), current.bundleID == app.info.bundleID else {
            throw AppFailure.changed
        }
        if usage.probeFailed || usage.isInUse(id) { throw AppFailure.inUse }
        let bundleID = app.info.bundleID
        let launched = processes.contains { process in
            if let url = process.bundleURL, canonicalURL(url) == id || normalizedPath(url.path(percentEncoded: false)) == id {
                return true
            }
            if let bundleID, process.bundleID == bundleID { return true }
            return false
        }
        if launched { throw AppFailure.running }
        let trashedTo: URL?
        do {
            trashedTo = try await recycler.recycle(id)
        } catch {
            throw AppFailure.recycleFailed(error.localizedDescription)
        }
        // The executor takes "did not throw" for "the package is gone" and only then touches the leftovers (ruling
        // 11). Only a path that no longer exists counts as gone: any other answer keeps the leftovers.
        var after = stat()
        guard lstat(path, &after) != 0, errno == ENOENT else { throw AppFailure.notMoved }
        return trashedTo
    }
}
