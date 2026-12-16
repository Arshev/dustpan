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

    /// Throws an `AppFailure`; on any failure the package was not touched. The first failing check wins.
    public func removeBundle(_ app: AppItem, usage: UsageSnapshot) async throws -> URL? {
        guard app.selectable else { throw AppFailure.notAllowed }
        let id = normalizedPath(app.id.path(percentEncoded: false))
        var info = stat()
        guard lstat(id.path(percentEncoded: false), &info) == 0 else {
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
        let launched = await running.running().contains { process in
            if let url = process.bundleURL, canonicalURL(url) == id || normalizedPath(url.path(percentEncoded: false)) == id {
                return true
            }
            if let bundleID, process.bundleID == bundleID { return true }
            return false
        }
        if launched { throw AppFailure.running }
        do {
            return try await recycler.recycle(id)
        } catch {
            throw AppFailure.recycleFailed(error.localizedDescription)
        }
    }
}
