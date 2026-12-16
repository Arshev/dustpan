import Foundation

/// A process of a running application.
public struct RunningApp: Equatable, Sendable {
    public var bundleURL: URL?
    public var bundleID: String?
    public var processID: Int32

    public init(bundleURL: URL?, bundleID: String?, processID: Int32) {
        self.bundleURL = bundleURL
        self.bundleID = bundleID
        self.processID = processID
    }
}

public protocol RunningAppsListing: Sendable { func running() async -> [RunningApp] }

public protocol LastUsedReading: Sendable { func lastUsed(_ app: URL) -> Date? }

/// Lists the installed applications of the given folders with their leftovers in `~/Library` (rulings 1, 2, 9, 14,
/// 16, 17). Only the top level of a root is read; a symlink between the root and a package, or in place of it, drops
/// the package. Nothing is chosen when the in-use snapshot failed.
public struct AppScanner: Sendable {
    /// Packages sized and matched at the same time.
    static let parallelBundles = 4

    private let roots: [URL]
    private let otherAppRoots: [URL]
    private let library: URL
    private let excludedBundleIDs: Set<String>
    private let excludedPaths: Set<URL>
    private let isReadOnlyVolume: @Sendable (URL) -> Bool
    private let running: any RunningAppsListing
    private let lastUsed: any LastUsedReading
    private let appData: any AppDataProbing
    private let sizer: SizeCalculator

    /// The `~/Library` folders of other apps' data: asked about before they are read (ruling 5).
    static let appDataFolders = ["Containers", "Group Containers"]

    /// `otherAppRoots` (for example `/System/Applications`) are read only for names and identifiers: an application
    /// there is "another application" for the leftovers of the listed ones, never listed itself.
    public init(
        roots: [URL], otherAppRoots: [URL], library: URL, excludedBundleIDs: Set<String>, excludedPaths: Set<URL>,
        isReadOnlyVolume: @escaping @Sendable (URL) -> Bool, running: any RunningAppsListing,
        lastUsed: any LastUsedReading, appData: any AppDataProbing, sizer: SizeCalculator = SizeCalculator()
    ) {
        self.roots = roots
        self.otherAppRoots = otherAppRoots
        self.library = library
        self.excludedBundleIDs = excludedBundleIDs
        self.excludedPaths = excludedPaths
        self.isReadOnlyVolume = isReadOnlyVolume
        self.running = running
        self.lastUsed = lastUsed
        self.appData = appData
        self.sizer = sizer
    }

    // MARK: - Scan

    /// One top-level `.app` folder found in a root.
    private struct Found {
        /// Canonical path of the package.
        var id: URL
        /// Where it was found, as given.
        var lexical: URL
        /// Canonical root; nil for a root that is not listed.
        var root: URL?
        var info: AppBundleInfo?
        var listed: Bool
    }

    /// What the parallel part needs for one package.
    private struct Job: Sendable {
        var id: URL
        var root: URL
        var info: AppBundleInfo
        var otherNames: Set<String>
        var otherIDs: Set<String>
    }

    public func scan(usage: UsageSnapshot) async -> AppScanReport {
        let libraryRoot = trustedLibrary()
        // Asked while the packages are read: a pending answer costs the deadline once, alongside that work.
        async let pendingProbe = pendingAppDataFolders(in: libraryRoot)
        var skipped: [URL] = []
        var found: [Found] = []

        for root in roots { collect(root, listed: true, into: &found, skipped: &skipped) }
        for root in otherAppRoots { collect(root, listed: false, into: &found, skipped: &skipped) }

        let excluded = excludedCanonicalPaths()
        var listed: [Found] = []
        for var app in found where app.listed {
            guard let info = app.info else {
                skipped.append(app.lexical)
                continue
            }
            if let bundleID = info.bundleID, excludedBundleIDs.contains(bundleID) { app.listed = false }
            if excluded.contains(app.id) || isReadOnlyVolume(app.id) { app.listed = false }
            if app.listed { listed.append(app) }
        }

        let pendingFolders = await pendingProbe
        let listing = libraryRoot.map { listLibrary($0, skipping: pendingFolders) }
        let runningApps = await running.running()
        let runningURLs = Set(runningApps.compactMap { $0.bundleURL.flatMap(canonicalURL) })
        let runningIDs = Set(runningApps.compactMap(\.bundleID))

        let jobs: [Job] = listed.compactMap { app in
            guard let info = app.info, let root = app.root else { return nil }
            // "Other" is decided by path, never by identifier: a second copy of one application claims its names.
            var names = Set<String>(), ids = Set<String>()
            for other in found where other.id != app.id {
                // The folder name is known from the path even when the Info.plist cannot be read.
                names.insert(String(other.lexical.lastPathComponent.dropLast(".app".count)))
                guard let otherInfo = other.info else { continue }
                names.insert(otherInfo.fileName)
                if let bundleName = otherInfo.bundleName { names.insert(bundleName) }
                if let bundleID = otherInfo.bundleID { ids.insert(bundleID) }
                ids.formUnion(otherInfo.embeddedIDs)
            }
            return Job(id: app.id, root: root, info: info, otherNames: names, otherIDs: ids)
        }

        let context = Context(
            usage: usage, library: libraryRoot, listing: listing, runningURLs: runningURLs, runningIDs: runningIDs)
        var items: [AppItem] = []
        await withTaskGroup(of: AppItem.self) { group in
            var next = 0
            func start() {
                guard next < jobs.count else { return }
                let job = jobs[next]
                next += 1
                group.addTask { self.item(for: job, context) }
            }
            for _ in 0..<Self.parallelBundles { start() }
            for await item in group {
                items.append(item)
                start()
            }
        }
        items.sort {
            if $0.totalSize != $1.totalSize { return $0.totalSize > $1.totalSize }
            let order = $0.info.name.localizedStandardCompare($1.info.name)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.id.path(percentEncoded: false) < $1.id.path(percentEncoded: false)
        }
        return AppScanReport(
            items: items, skipped: skipped, probeFailed: usage.probeFailed, appDataPending: !pendingFolders.isEmpty)
    }

    // MARK: - Roots

    private func collect(
        _ root: URL, listed: Bool, into found: inout [Found], skipped: inout [URL]
    ) {
        let rootPath = root.path(percentEncoded: false)
        guard lmode(rootPath) != nil else { return }  // missing: not a skip
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: rootPath) } catch {
            if listed { skipped.append(root) }
            return
        }
        let canonicalRoot = canonicalURL(root)
        // A root behind a symlink lists nothing, though its packages still count as "other" applications.
        let trusted = canonicalRoot.map { $0 == normalizedPath(rootPath) } ?? false
        for name in names.sorted() where name.lowercased().hasSuffix(".app") {
            let lexical = root.appending(path: name, directoryHint: .isDirectory)
            let path = lexical.path(percentEncoded: false)
            guard let kind = lmode(path), kind == S_IFDIR || kind == S_IFLNK, let id = canonicalURL(lexical),
                lmode(id.path(percentEncoded: false)) == S_IFDIR
            else { continue }
            // No symlink in place of the package or between it and the root: its realpath is the lexical path.
            let eligible =
                listed && trusted && kind == S_IFDIR
                && canonicalRoot.map { id == normalizedPath($0.path(percentEncoded: false) + "/" + name) } == true
            if let index = found.firstIndex(where: { $0.id == id }) {
                // The same package seen again (a symlink to it, or a second root): the listed sighting wins.
                if eligible && !found[index].listed {
                    found[index].listed = true
                    found[index].root = canonicalRoot
                    found[index].lexical = lexical
                }
                continue
            }
            found.append(
                Found(
                    id: id, lexical: lexical, root: eligible ? canonicalRoot : nil,
                    info: AppBundleReader.read(lexical), listed: eligible))
        }
    }

    private func excludedCanonicalPaths() -> Set<URL> {
        Set(excludedPaths.map { canonicalURL($0) ?? normalizedPath($0.path(percentEncoded: false)) })
    }

    // MARK: - Library

    /// The canonical `~/Library`, or nil when a symlink lies on the way to it (no leftovers at all then).
    private func trustedLibrary() -> URL? {
        guard let canonical = canonicalURL(library),
            canonical == normalizedPath(library.path(percentEncoded: false))
        else { return nil }
        return canonical
    }

    /// The folders of other apps' data macOS is still asking about, by name: both are asked at once.
    private func pendingAppDataFolders(in library: URL?) async -> Set<String> {
        guard let library else { return [] }
        let appData = appData
        return await withTaskGroup(of: (String, AppDataAccess).self) { group in
            for folder in Self.appDataFolders {
                group.addTask {
                    (folder, await appData.access(library.appending(path: folder, directoryHint: .isDirectory)))
                }
            }
            var pending = Set<String>()
            for await (folder, access) in group where access == .pending { pending.insert(folder) }
            return pending
        }
    }

    /// `skipping`: folders not read at all, as if empty: no leftover is offered from them.
    private func listLibrary(_ root: URL, skipping: Set<String>) -> LibraryListing {
        var entries: [String: [String]] = [:]
        for folder in LeftoverMatcher.folders {
            guard !skipping.contains(folder) else {
                entries[folder] = []
                continue
            }
            let path = root.appending(path: folder, directoryHint: .isDirectory).path(percentEncoded: false)
            entries[folder] = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        }
        return LibraryListing(entries: entries)
    }

    // MARK: - One package

    private struct Context: Sendable {
        var usage: UsageSnapshot
        var library: URL?
        var listing: LibraryListing?
        var runningURLs: Set<URL>
        var runningIDs: Set<String>
    }

    private func item(for job: Job, _ context: Context) -> AppItem {
        let usage = context.usage
        let size = (try? sizer.measure(job.id)) ?? TreeSize(bytes: 0, isUpperBound: false)
        let isRunning =
            context.runningURLs.contains(job.id) || job.info.bundleID.map(context.runningIDs.contains) == true
        // `isInUse` treats a used path inside the package as use of the package.
        let isBusy = !usage.probeFailed && usage.isInUse(job.id)
        var badges = Set<AppBadge>()
        if isRunning { badges.insert(.running) }
        if isBusy { badges.insert(.inUse) }
        // Moving the package needs write access to its folder and to the package itself (its own name entry).
        if access(job.root.path(percentEncoded: false), W_OK) != 0 || access(job.id.path(percentEncoded: false), W_OK) != 0 {
            badges.insert(.needsAdmin)
        }
        return AppItem(
            id: job.id, root: job.root, info: job.info, bundleSize: size.bytes, leftovers: leftovers(for: job, context),
            lastUsed: lastUsed.lastUsed(job.id), badges: badges,
            selectable: !isRunning && !isBusy && !usage.probeFailed, bundleSizeIsUpperBound: size.isUpperBound)
    }

    private func leftovers(for job: Job, _ context: Context) -> [AppLeftover] {
        guard let library = context.library, let listing = context.listing else { return [] }
        let usage = context.usage
        var result: [AppLeftover] = []
        for candidate in LeftoverMatcher.candidates(
            for: job.info, in: listing, otherNames: job.otherNames, otherIDs: job.otherIDs)
        {
            let lexical = library.appending(path: candidate.relativePath, directoryHint: .notDirectory)
            let path = lexical.path(percentEncoded: false)
            guard let kind = lmode(path), kind != S_IFLNK, let real = canonicalURL(lexical), real == lexical,
                isStrictlyInside(real, library)
            else { continue }
            let busy = !usage.probeFailed && usage.isInUse(real)
            let selectable = !busy && !usage.probeFailed
            let size = (try? sizer.measure(real)) ?? TreeSize(bytes: 0, isUpperBound: false)
            result.append(
                AppLeftover(
                    item: FileItem(
                        id: real, group: .appLeftovers, title: candidate.relativePath,
                        size: size.bytes, action: .trash, allowedRoot: library,
                        badges: busy ? [.inUse] : [], selectable: selectable,
                        preselected: candidate.preselected && selectable, sizeIsUpperBound: size.isUpperBound),
                    badges: candidate.badges, preselected: candidate.preselected && selectable))
        }
        return result
    }

    private func lmode(_ path: String) -> mode_t? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }
}
