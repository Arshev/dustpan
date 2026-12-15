import Foundation

public enum DatabaseBadge: Hashable, Sendable {
    case orphan, linked, ambiguous, projectBase, unlinked, inUse, noPermission, sizeUnknown
    /// The name has no test token (`needsDump`): a `pg_dump` goes to the Trash before the `DROP`.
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

/// Ruling R15: a database is dumped before it is dropped unless its name, lowercased in ASCII and split at every
/// character other than `a`-`z` and `0`-`9`, has a token `test`, `tests`, `testing`, or `test` followed only by
/// digits (`test2`). "test" inside a word (`latest`, `contest`) or spelled with non-ASCII letters (`teſt`) does not
/// count: when in doubt, the dump is made.
public func needsDump(_ name: String) -> Bool {
    var tokens: [String] = []
    var current = ""
    for scalar in name.unicodeScalars {
        switch scalar {
        case "a"..."z", "0"..."9": current.unicodeScalars.append(scalar)
        case "A"..."Z": current.unicodeScalars.append(Unicode.Scalar(scalar.value + 32)!)
        default:
            if !current.isEmpty { tokens.append(current) }
            current = ""
        }
    }
    if !current.isEmpty { tokens.append(current) }
    return !tokens.contains(where: isTestToken)
}

private func isTestToken(_ token: String) -> Bool {
    if token == "tests" || token == "testing" { return true }
    guard token.hasPrefix("test") else { return false }
    return token.dropFirst(4).allSatisfy { ("0"..."9").contains($0) }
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
