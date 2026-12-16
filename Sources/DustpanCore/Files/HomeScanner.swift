import Foundation

public struct HomeScanResult: Equatable, Sendable {
    public var items: [FileItem]
    public var skipped: [URL]
    public var needsFullDiskAccess: Bool

    public init(items: [FileItem] = [], skipped: [URL] = [], needsFullDiskAccess: Bool = false) {
        self.items = items
        self.skipped = skipped
        self.needsFullDiskAccess = needsFullDiskAccess
    }
}

/// Turns the home-folder rules of `CleanupCatalog` into items: sizes them, and decides badges, `selectable` and
/// `preselected`. Symlinks are never followed or listed. When in doubt an item is not preselected.
public struct HomeScanner: Sendable {
    private let home: URL
    private let rules: [HomeRule]
    private let sizer: SizeCalculator
    private let now: @Sendable () -> Date

    public init(
        home: URL, rules: [HomeRule] = CleanupCatalog.homeRules, sizer: SizeCalculator = SizeCalculator(),
        now: @escaping @Sendable () -> Date
    ) {
        self.home = canonicalURL(home) ?? normalizedPath(home.path(percentEncoded: false))
        self.rules = rules
        self.sizer = sizer
        self.now = now
    }

    /// - Parameter appDataPending: macOS is asking whether other apps' data may be read: `~/Library/Containers` is
    ///   not opened at all (every read there would wait for the answer), and that is no gap.
    public func scan(usage: UsageSnapshot, appDataPending: Bool = false) -> HomeScanResult {
        var run = Run(usage: usage, now: now(), exactPaths: exactPaths())
        for rule in rules {
            switch rule.kind {
            case .exact(let relative): scanExact(rule, relative, &run)
            case .children(let relative): scanChildren(rule, relative, &run)
            case .containerCaches: if !appDataPending { scanContainers(rule, &run) }
            case .installers: scanInstallers(rule, &run)
            }
        }
        return HomeScanResult(items: run.items, skipped: run.skipped, needsFullDiskAccess: run.needsFullDiskAccess)
    }

    // MARK: - State

    private struct Run {
        let usage: UsageSnapshot
        let now: Date
        /// Canonical paths claimed by `exact` rules: a general rule skips them and everything under them.
        let exactPaths: [String]
        var items: [FileItem] = []
        var skipped: [URL] = []
        var needsFullDiskAccess = false
        /// An item can appear once: the first rule that produced it wins.
        var seen = Set<URL>()
    }

    private enum Entry {
        case missing, denied, symlink, other
        case file, folder
    }

    private var libraryPrefix: String { home.path(percentEncoded: false) + "/Library/" }

    private func exactPaths() -> [String] {
        rules.compactMap { rule -> String? in
            guard case .exact(let relative) = rule.kind else { return nil }
            return home.appending(path: relative, directoryHint: .notDirectory).path(percentEncoded: false)
        }
    }

    // MARK: - Rules

    private func scanExact(_ rule: HomeRule, _ relative: String, _ run: inout Run) {
        let path = home.appending(path: relative, directoryHint: .notDirectory)
        consider(path, rule: rule, title: nil, allowedFolder: path.deletingLastPathComponent(), &run, claimed: false)
    }

    private func scanChildren(_ rule: HomeRule, _ relative: String, _ run: inout Run) {
        let folder = home.appending(path: relative, directoryHint: .isDirectory)
        guard let names = list(folder, &run) else { return }
        for name in names.sorted() {
            consider(
                folder.appending(path: name, directoryHint: .notDirectory), rule: rule, title: name,
                allowedFolder: folder, &run, claimed: true)
        }
    }

    private func scanContainers(_ rule: HomeRule, _ run: inout Run) {
        let containers = home.appending(path: "Library/Containers", directoryHint: .isDirectory)
        guard let names = list(containers, &run) else { return }
        for name in names.sorted() {
            let library = containers.appending(path: "\(name)/Data/Library", directoryHint: .isDirectory)
            consider(
                library.appending(path: "Caches", directoryHint: .notDirectory), rule: rule, title: name,
                allowedFolder: library, &run, claimed: true)
        }
    }

    private func scanInstallers(_ rule: HomeRule, _ run: inout Run) {
        let folder = home.appending(path: "Downloads", directoryHint: .isDirectory)
        guard let names = list(folder, &run) else { return }
        for name in names.sorted() {
            let ext = (name as NSString).pathExtension.lowercased()
            guard ext == "dmg" || ext == "pkg" else { continue }
            let path = folder.appending(path: name, directoryHint: .notDirectory)
            // Only regular files: a folder named x.dmg or a link is not an installer.
            guard classify(path) == .file else {
                noteIfDenied(path, &run)
                continue
            }
            consider(path, rule: rule, title: name, allowedFolder: folder, &run, claimed: true)
        }
    }

    // MARK: - One item

    /// Builds the item at `path` if it is a real folder or file (not a symlink) that is not empty.
    /// `allowedFolder` is the folder the item must sit in, unlinked.
    private func consider(
        _ path: URL, rule: HomeRule, title: String?, allowedFolder: URL, _ run: inout Run, claimed: Bool
    ) {
        switch classify(path) {
        case .missing, .symlink, .other: return
        case .denied:
            noteDenied(path, &run)
            return
        case .file, .folder: break
        }
        // R3: no symlink anywhere between home and the item. `path` is built lexically from the canonical home,
        // so its realpath must be the very same string; then the id, the lexical path and the root all agree.
        let lexical = normalizedPath(path.path(percentEncoded: false))
        guard let id = canonicalURL(path), id == lexical,
            let folder = canonicalURL(allowedFolder), folder == normalizedPath(allowedFolder.path(percentEncoded: false))
        else { return }
        if classify(path) == .folder, !probeReadable(path, &run) { return }
        // Both sides are in the same form here: lexical == canonical for the item, exact paths are lexical paths
        // under the canonical home, and a claimed child is compared by its canonical id.
        let idPath = id.path(percentEncoded: false)
        if claimed, run.exactPaths.contains(where: { idPath == $0 || idPath.hasPrefix($0 + "/") }) { return }
        guard !run.seen.contains(id) else { return }

        let measured: TreeSize
        do { measured = try sizer.measure(id) } catch {
            if !isMissing(error) { noteDenied(path, &run) }
            return
        }
        let size = measured.bytes
        guard size > 0 else { return }
        run.seen.insert(id)

        let name = title ?? id.lastPathComponent
        var badges = Set<FileBadge>()
        var preselect = false
        switch rule.preselect {
        case .always: preselect = true
        case .never: preselect = false
        case .allowlist(let names): preselect = names.contains(name)
        case .exceptPrefix(let prefix):
            if name.hasPrefix(prefix) { badges.insert(.system) } else { preselect = true }
        case .olderThan(let days):
            let age = ageInDays(of: id, group: rule.group, now: run.now)
            if age >= days { preselect = true } else { badges.insert(.recent(days: age)) }
        }
        if rule.system.contains(name) {
            badges.insert(.system)
            preselect = false
        }
        if rule.keepsAppsWorking.contains(name) {
            badges.insert(.keepsAppsWorking)
            preselect = false
        }
        let busy = run.usage.isInUse(id)
        if busy { badges.insert(.inUse) }
        run.items.append(
            FileItem(
                id: id, group: rule.group, title: name, size: size, action: .trash, allowedRoot: folder,
                badges: badges, selectable: !busy, preselected: preselect && !busy,
                sizeIsUpperBound: measured.isUpperBound))
    }

    // MARK: - Ages

    /// Whole days; an unknown date counts as brand new (never preselects).
    private func ageInDays(of url: URL, group: FileGroup, now: Date) -> Int {
        let date = group == .installers ? installerDate(url) : newestModification(in: url)
        guard let date else { return 0 }
        return max(0, Int(now.timeIntervalSince(date) / 86400))
    }

    private func installerDate(_ url: URL) -> Date? {
        let values = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
        return values?.addedToDirectoryDate ?? values?.creationDate
    }

    /// The latest modification date of any file inside `url` (or of `url` itself when it is a file).
    private func newestModification(in url: URL) -> Date? {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        var newest: Date?
        func consider(_ file: URL) {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                let date = values.contentModificationDate
            else { return }
            if newest == nil || date > newest! { newest = date }
        }
        consider(url)
        if let walker = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true })
        {
            for case let file as URL in walker { consider(file) }
        }
        return newest
    }

    // MARK: - File system

    private func classify(_ url: URL) -> Entry {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0 else {
            switch errno {
            case ENOENT, ENOTDIR: return .missing
            case EACCES, EPERM: return .denied
            default: return .missing
            }
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return .symlink
        case S_IFDIR: return .folder
        case S_IFREG: return .file
        default: return .other
        }
    }

    /// Names in a real (non-symlink) folder. Nil when it is absent, a link, not a folder, or unreadable; an
    /// unreadable folder is recorded as a gap.
    private func list(_ folder: URL, _ run: inout Run) -> [String]? {
        switch classify(folder) {
        case .folder: break
        case .denied:
            noteDenied(folder, &run)
            return nil
        default: return nil
        }
        guard canonicalURL(folder) == normalizedPath(folder.path(percentEncoded: false)) else { return nil }
        guard let dir = opendir(folder.path(percentEncoded: false)) else {
            if errno == EACCES || errno == EPERM { noteDenied(folder, &run) }
            return nil
        }
        defer { closedir(dir) }
        var names: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    /// `SizeCalculator` swallows walker errors, so an unreadable folder would size to 0 and vanish: open it first.
    private func probeReadable(_ folder: URL, _ run: inout Run) -> Bool {
        guard let dir = opendir(folder.path(percentEncoded: false)) else {
            if errno == EACCES || errno == EPERM { noteDenied(folder, &run) }
            return false
        }
        closedir(dir)
        return true
    }

    private func noteIfDenied(_ url: URL, _ run: inout Run) {
        if classify(url) == .denied { noteDenied(url, &run) }
    }

    private func noteDenied(_ url: URL, _ run: inout Run) {
        let path = normalizedPath(url.path(percentEncoded: false))
        if !run.skipped.contains(path) { run.skipped.append(path) }
        if path.path(percentEncoded: false).hasPrefix(libraryPrefix) { run.needsFullDiskAccess = true }
    }

    private func isMissing(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain { return ns.code == NSFileNoSuchFileError || ns.code == NSFileReadNoSuchFileError }
        if ns.domain == NSPOSIXErrorDomain { return ns.code == Int(ENOENT) }
        return false
    }
}
