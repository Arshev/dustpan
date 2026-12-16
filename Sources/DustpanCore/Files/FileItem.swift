import Foundation

public enum FileSection: String, Sendable, CaseIterable {
    case junk, developer, apps
}

public enum FileGroup: String, Sendable, CaseIterable {
    // junk
    case appCaches, containerCaches, userCaches, logs, installers
    // developer
    case xcodeDerivedData, xcodeArchives, xcodeDeviceSupport, simulators, packageCaches, projectDependencies
    case projectJunk, projectLogs, docker
    // apps: never produced by `FileScanService`
    case appLeftovers

    public var section: FileSection {
        switch self {
        case .appCaches, .containerCaches, .userCaches, .logs, .installers: .junk
        case .xcodeDerivedData, .xcodeArchives, .xcodeDeviceSupport, .simulators, .packageCaches,
            .projectDependencies, .projectJunk, .projectLogs, .docker:
            .developer
        case .appLeftovers: .apps
        }
    }
}

/// What cleaning an item does. Files and folders go to the Trash; a simulator is deleted with `simctl`; a big
/// project log is truncated to zero.
public enum FileAction: Equatable, Sendable {
    case trash, truncate, simctlDelete(udid: String), none
}

public enum FileBadge: Hashable, Sendable {
    case inUse, recent(days: Int), keepsAppsWorking, system, irreversible, truncates
    /// An unavailable simulator whose runtime is installed but not mounted: it may come back when it mounts.
    case runtimeNotMounted
}

public struct FileItem: Identifiable, Equatable, Sendable {
    /// The `realpath` of the item.
    public var id: URL
    public var group: FileGroup
    /// Row name: the last path component, a simulator name, or "repo / node_modules".
    public var title: String
    public var size: Int64
    public var action: FileAction
    /// The path to remove must lie strictly inside this root (compared by path components).
    public var allowedRoot: URL
    public var badges: Set<FileBadge>
    public var selectable: Bool
    public var preselected: Bool
    /// The size may be too high (APFS clones that could not be told apart): shown as "up to N".
    public var sizeIsUpperBound: Bool

    public init(
        id: URL, group: FileGroup, title: String, size: Int64, action: FileAction, allowedRoot: URL,
        badges: Set<FileBadge> = [], selectable: Bool = true, preselected: Bool = false,
        sizeIsUpperBound: Bool = false
    ) {
        self.id = id
        self.group = group
        self.title = title
        self.size = size
        self.action = action
        self.allowedRoot = allowedRoot
        self.badges = badges
        self.selectable = selectable
        self.preselected = preselected
        self.sizeIsUpperBound = sizeIsUpperBound
    }
}

public struct DockerInfo: Equatable, Sendable {
    public var path: URL
    public var allocatedBytes: Int64

    public init(path: URL, allocatedBytes: Int64) {
        self.path = path
        self.allocatedBytes = allocatedBytes
    }
}

public struct FileScanReport: Equatable, Sendable {
    public var items: [FileItem]
    public var needsFullDiskAccess: Bool
    /// Paths that could not be read.
    public var skipped: [URL]
    public var docker: DockerInfo?
    /// Tools that were not found: "lsof", "xcrun"…
    public var missingTools: [String]
    /// macOS was still asking whether other apps' data may be read: the container caches and Docker were left out.
    public var appDataPending: Bool

    public init(
        items: [FileItem] = [], needsFullDiskAccess: Bool = false, skipped: [URL] = [], docker: DockerInfo? = nil,
        missingTools: [String] = [], appDataPending: Bool = false
    ) {
        self.items = items
        self.needsFullDiskAccess = needsFullDiskAccess
        self.skipped = skipped
        self.docker = docker
        self.missingTools = missingTools
        self.appDataPending = appDataPending
    }
}
