import Foundation

public enum DatabaseLinkStatus: Equatable, Sendable {
    case system
    /// The project's own database without a suffix (`api_test`, `api_test2`).
    case projectBase
    /// Ascending; more than one owner means the link is ambiguous.
    case linked([DatabaseOwner])
    /// A known prefix, a suffix with a digit, and no reading of the suffix matched a live owner.
    case orphan
    /// No naming convention found, or the list of worktrees is incomplete.
    case unlinked
}

public enum NameTokens {
    /// Lowercased pieces split at `-`, `/`, `_` and `.`; empty pieces are dropped.
    public static func tokens(_ s: String) -> [String] {
        s.lowercased().split(whereSeparator: { "-/_.".contains($0) }).map(String.init)
    }
}

/// Decides, from a database name alone, which worktree or branch it belongs to (ruling R7). Pure.
///
/// A name D (tokens) has `bases(D)`: D itself, D with a glued `parallel_tests` worker cut from its last token
/// (`test2` -> `test`), and D without a separated Rails `parallelize` worker token (`-0`, `_12`). A database is
/// linked to an owner when any contiguous window of any base joins to one of the owner's keys. The rule errs toward
/// `linked`/`unlinked`, never toward `orphan`: an orphan needs a complete inventory, a known prefix, no link, and a
/// digit in every base of the remainder after the longest known prefix, and a run of three digits inside one piece
/// of that remainder (rulings R8, R16).
public struct DatabaseNameMatcher: Sendable {
    private let owners: [(owner: DatabaseOwner, keys: Set<String>)]
    /// What of the worktrees and branches could not be read. Not empty: no orphans, and no drop (ruling R12).
    public let gaps: InventoryGaps
    public var inventoryComplete: Bool { gaps.isEmpty }
    public let knownPrefixes: [[String]]

    public init(inventories: [RepoInventory], databaseNames: [String], gaps: InventoryGaps) {
        let owners = Set(inventories.flatMap(\.owners)).sorted().map { (owner: $0, keys: Self.keys(of: $0)) }
        self.owners = owners
        self.gaps = gaps
        var prefixes = Set<[String]>()
        for name in databaseNames {
            for base in Self.bases(NameTokens.tokens(name)) where base.count >= 2 {
                for i in 1..<base.count where owners.contains(where: { $0.keys.contains(base[i...].joined()) }) {
                    prefixes.insert(Array(base[0..<i]))
                }
            }
        }
        knownPrefixes = prefixes.sorted { $0.joined(separator: "\u{0}") < $1.joined(separator: "\u{0}") }
    }

    public func status(of name: String, isTemplate: Bool, allowsConnections: Bool) -> DatabaseLinkStatus {
        if isTemplate || !allowsConnections || ["postgres", "template0", "template1"].contains(name) {
            return .system
        }
        let tokens = NameTokens.tokens(name)
        let bases = Self.bases(tokens)
        if bases.contains(where: { base in knownPrefixes.contains(base) }) { return .projectBase }
        var linked = Set<DatabaseOwner>()
        for base in bases {
            for a in base.indices {
                var joined = ""
                for e in a..<base.count {
                    joined += base[e]
                    for entry in owners where entry.keys.contains(joined) { linked.insert(entry.owner) }
                }
            }
        }
        if !linked.isEmpty { return .linked(linked.sorted()) }
        guard inventoryComplete,
            let prefix = knownPrefixes.filter({ $0.count < tokens.count && Array(tokens[0..<$0.count]) == $0 })
                .max(by: { $0.count < $1.count })
        else { return .unlinked }
        let remainder = Array(tokens[prefix.count...])
        // Ruling R16: the run lies inside one piece; joined pieces (`oauth2-10`, `s3_12`) would fake one.
        guard remainder.contains(where: { Self.hasDigitRun($0, length: 3) }) else { return .unlinked }
        let allWithDigit = Self.bases(remainder).allSatisfy { $0.joined().contains(where: \.isASCIIDigit) }
        return allWithDigit ? .orphan : .unlinked
    }

    /// The token list itself, with a glued worker cut from the last token, and without a separated worker token.
    private static func bases(_ tokens: [String]) -> [[String]] {
        guard let last = tokens.last else { return [tokens] }
        var bases = [tokens]
        for k in 1...2 where last.count > k {
            if isWorker(String(last.suffix(k)), allowing: 2...99) {
                bases.append(Array(tokens.dropLast()) + [String(last.dropLast(k))])
            }
        }
        if tokens.count > 1, isWorker(last, allowing: 0...99) { bases.append(Array(tokens.dropLast())) }
        return bases
    }

    /// Whether `s` has `length` consecutive ASCII digits. Environment names like `e2e` must never look like features.
    private static func hasDigitRun(_ s: String, length: Int) -> Bool {
        var run = 0
        for c in s {
            run = c.isASCIIDigit ? run + 1 : 0
            if run >= length { return true }
        }
        return false
    }

    /// 1-2 ASCII digits, no leading zero (except "0" itself), value within `range`.
    private static func isWorker(_ s: String, allowing range: ClosedRange<Int>) -> Bool {
        guard (1...2).contains(s.count), s.allSatisfy(\.isASCIIDigit), s == "0" || s.first != "0",
            let value = Int(s)
        else { return false }
        return range.contains(value)
    }

    /// Joins of consecutive pieces of the branch name and of the worktree directory name that contain a digit.
    private static func keys(of owner: DatabaseOwner) -> Set<String> {
        var sources: [String] = []
        if let branch = owner.branch { sources.append(branch) }
        if let last = owner.worktreePath?.lastPathComponent { sources.append(last) }
        var keys = Set<String>()
        for source in sources {
            let tokens = NameTokens.tokens(source)
            for a in tokens.indices {
                var joined = ""
                for b in a..<tokens.count {
                    joined += tokens[b]
                    if joined.contains(where: \.isASCIIDigit) { keys.insert(joined) }
                }
            }
        }
        return keys
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
