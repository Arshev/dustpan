import Foundation

/// What `Info.plist` of an application package says, plus the identifiers of the bundles embedded in it.
public struct AppBundleInfo: Equatable, Sendable {
    /// `CFBundleIdentifier`.
    public var bundleID: String?
    /// `CFBundleDisplayName`, else `CFBundleName`, else the file name without `.app`.
    public var name: String
    /// `CFBundleName`.
    public var bundleName: String?
    /// The folder name without `.app`.
    public var fileName: String
    /// `CFBundleShortVersionString`.
    public var version: String?
    /// Identifiers of embedded bundles one level deep, without repeats, in the order of the walk.
    public var embeddedIDs: [String]

    public init(
        bundleID: String? = nil, name: String, bundleName: String? = nil, fileName: String, version: String? = nil,
        embeddedIDs: [String] = []
    ) {
        self.bundleID = bundleID
        self.name = name
        self.bundleName = bundleName
        self.fileName = fileName
        self.version = version
        self.embeddedIDs = embeddedIDs
    }
}

public enum AppBadge: Hashable, Sendable { case running, inUse, needsAdmin }

public enum LeftoverBadge: Hashable, Sendable { case mayBeShared, mayBelongToAnotherApp }

/// A file of an application left in `~/Library`. Removed to the Trash, never before its application.
public struct AppLeftover: Identifiable, Equatable, Sendable {
    /// Group `.appLeftovers`, action `.trash`, allowed root the canonical `~/Library`. Its `preselected` mirrors
    /// `preselected` below.
    public var item: FileItem
    public var badges: Set<LeftoverBadge>
    /// Chosen together with the application. Forwards to `item.preselected`, so the two cannot drift.
    public var preselected: Bool {
        get { item.preselected }
        set { item.preselected = newValue }
    }
    public var id: URL { item.id }

    public init(item: FileItem, badges: Set<LeftoverBadge> = [], preselected: Bool = false) {
        var item = item
        item.preselected = preselected
        self.item = item
        self.badges = badges
    }
}

public struct AppItem: Identifiable, Equatable, Sendable {
    /// The `realpath` of the package.
    public var id: URL
    /// The folder it was found in (canonical).
    public var root: URL
    public var info: AppBundleInfo
    public var bundleSize: Int64
    /// `bundleSize` may be too high: shown as "up to N".
    public var bundleSizeIsUpperBound: Bool
    public var leftovers: [AppLeftover]
    public var lastUsed: Date?
    public var badges: Set<AppBadge>
    /// False when it is running, in use, or the in-use snapshot failed.
    public var selectable: Bool
    /// The package plus the leftovers chosen with it (a leftover that is not preselected is not counted).
    public var totalSize: Int64 { bundleSize + leftovers.filter(\.preselected).reduce(0) { $0 + $1.item.size } }

    public init(
        id: URL, root: URL, info: AppBundleInfo, bundleSize: Int64, leftovers: [AppLeftover] = [],
        lastUsed: Date? = nil, badges: Set<AppBadge> = [], selectable: Bool = true,
        bundleSizeIsUpperBound: Bool = false
    ) {
        self.id = id
        self.root = root
        self.info = info
        self.bundleSize = bundleSize
        self.bundleSizeIsUpperBound = bundleSizeIsUpperBound
        self.leftovers = leftovers
        self.lastUsed = lastUsed
        self.badges = badges
        self.selectable = selectable
    }
}

public struct AppScanReport: Equatable, Sendable {
    public var items: [AppItem]
    /// Roots and packages that could not be read.
    public var skipped: [URL]
    public var probeFailed: Bool
    /// macOS was still asking whether other apps' data may be read: leftovers in the folders it was asked about were
    /// left out.
    public var appDataPending: Bool

    public init(items: [AppItem] = [], skipped: [URL] = [], probeFailed: Bool = false, appDataPending: Bool = false) {
        self.items = items
        self.skipped = skipped
        self.probeFailed = probeFailed
        self.appDataPending = appDataPending
    }
}
