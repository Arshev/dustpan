import Foundation

public enum DatabaseBadge: Hashable, Sendable {
    case orphan, linked, ambiguous, projectBase, unlinked, inUse, noPermission, sizeUnknown
    /// The name has no "test": a `pg_dump` goes to the Trash before the `DROP`.
    case dumpFirst
}

public struct DatabaseVerdict: Equatable, Sendable {
    public var badges: Set<DatabaseBadge>
    public var selectable: Bool
    public var preselected: Bool

    public init(badges: Set<DatabaseBadge> = [], selectable: Bool = false, preselected: Bool = false) {
        self.badges = badges
        self.selectable = selectable
        self.preselected = preselected
    }
}

/// A database without "test" in its name (any case) is dumped before it is dropped.
public func needsDump(_ name: String) -> Bool {
    name.range(of: "test", options: .caseInsensitive) == nil
}

/// Badges, selectability and preselection of one database. Pure. Only an orphan is ever preselected: a `DROP` cannot
/// be undone. System databases get no badge (the UI hides them) and are never selectable.
public func evaluateDatabase(_ row: DatabaseRow, status: DatabaseLinkStatus) -> DatabaseVerdict {
    if status == .system { return DatabaseVerdict() }

    var badges: Set<DatabaseBadge> = []
    var blockedByStatus = false
    switch status {
    case .system: break
    case .projectBase:
        badges.insert(.projectBase)
        blockedByStatus = true
    case .linked(let owners):
        badges.insert(.linked)
        if owners.count > 1 { badges.insert(.ambiguous) }
    case .orphan: badges.insert(.orphan)
    case .unlinked: badges.insert(.unlinked)
    }
    if row.connections > 0 { badges.insert(.inUse) }
    if !row.canDrop { badges.insert(.noPermission) }
    if row.size == nil { badges.insert(.sizeUnknown) }
    if needsDump(row.name) { badges.insert(.dumpFirst) }

    let selectable = !blockedByStatus && row.connections == 0 && row.canDrop
    return DatabaseVerdict(badges: badges, selectable: selectable, preselected: selectable && status == .orphan)
}
