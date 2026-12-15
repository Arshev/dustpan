import Foundation
import Testing

@testable import DustpanCore

private let shopTree = DatabaseOwner(
    repoName: "shop", branch: "feat/ft-212-cart",
    worktreePath: URL(filePath: "/tmp/dustpan-names/shop.ft-212", directoryHint: .isDirectory))
private let shopBranch = DatabaseOwner(repoName: "shop", branch: "fix/ft-300", worktreePath: nil)
private let shopMain = DatabaseOwner(
    repoName: "shop", branch: "main",
    worktreePath: URL(filePath: "/tmp/dustpan-names/shop", directoryHint: .isDirectory))

private let allDatabases = [
    "shop_test", "shop_test2", "shop_test_ft212", "shop_test_ft2122", "shop_test_ft300", "shop_test_ft404",
    "shop_test_ft4043", "shop_test_staging", "shop_development_ft212", "postgres", "template1", "other_db",
    "misc_42",
]

private func inventory(_ owners: [DatabaseOwner]) -> RepoInventory {
    RepoInventory(
        repoName: "shop", commonGitDir: URL(filePath: "/tmp/dustpan-names/shop/.git", directoryHint: .isDirectory),
        owners: owners)
}

private func matcher(
    _ owners: [DatabaseOwner] = [shopTree, shopBranch, shopMain], databases: [String] = allDatabases,
    complete: Bool = true
) -> DatabaseNameMatcher {
    DatabaseNameMatcher(inventories: [inventory(owners)], databaseNames: databases, inventoryComplete: complete)
}

private func status(_ m: DatabaseNameMatcher, _ name: String) -> DatabaseLinkStatus {
    m.status(of: name, isTemplate: false, allowsConnections: true)
}

@Suite struct DatabaseNameMatcherTests {
    @Test(arguments: [
        ("shop_test", DatabaseLinkStatus.projectBase),
        ("shop_test2", .projectBase),
        ("shop_test_ft212", .linked([shopTree])),
        ("shop_test_ft2122", .linked([shopTree])),
        ("shop_test_ft300", .linked([shopBranch])),
        ("shop_test_ft404", .orphan),
        ("shop_test_ft4043", .orphan),
        ("shop_test_staging", .unlinked),
        ("shop_development_ft212", .linked([shopTree])),
        ("postgres", .system),
        ("template1", .system),
        ("other_db", .unlinked),
        ("misc_42", .unlinked),
        ("SHOP-TEST-FT404", .orphan),
    ])
    func table(name: String, expected: DatabaseLinkStatus) {
        #expect(status(matcher(), name) == expected)
    }

    @Test func systemFlags() {
        let m = matcher()
        #expect(m.status(of: "shop_test_ft404", isTemplate: true, allowsConnections: true) == .system)
        #expect(m.status(of: "shop_test_ft404", isTemplate: false, allowsConnections: false) == .system)
    }

    @Test func knownPrefixesAreDerived() {
        #expect(matcher().knownPrefixes == [["shop", "development"], ["shop", "test"]])
    }

    @Test func ambiguousSuffixLinksBoth() {
        let a = DatabaseOwner(repoName: "shop", branch: "ft-267", worktreePath: nil)
        let b = DatabaseOwner(repoName: "shop", branch: "ft-2678", worktreePath: nil)
        let m = matcher([b, a], databases: ["shop_test", "shop_test_ft2678"])
        #expect(status(m, "shop_test_ft2678") == .linked([a, b]))
    }

    @Test func workerReadingKeepsLiveFeature() {
        let a = DatabaseOwner(repoName: "shop", branch: "ft-267", worktreePath: nil)
        let m = matcher([a], databases: ["shop_test", "shop_test_ft267", "shop_test_ft2678"])
        #expect(status(m, "shop_test_ft2678") == .linked([a]))
    }

    @Test func incompleteInventoryHasNoOrphans() {
        #expect(status(matcher(complete: false), "shop_test_ft404") == .unlinked)
    }

    @Test func noLiveLinkNoPrefix() {
        let m = matcher([shopMain])
        #expect(m.knownPrefixes.isEmpty)
        for name in allDatabases where name != "postgres" && name != "template1" {
            #expect(status(m, name) == .unlinked)
        }
    }

    @Test func dottedDirectoryName() {
        let tree = DatabaseOwner(
            repoName: "shop", branch: nil,
            worktreePath: URL(filePath: "/tmp/dustpan-names/shop.ft-77", directoryHint: .isDirectory))
        let m = matcher([tree], databases: ["shop_test_ft77"])
        #expect(status(m, "shop_test_ft77") == .linked([tree]))
    }

    @Test func workerStripRules() {
        // "ft07": trailing "07" has a leading zero, "7" is a worker 7 giving "ft0", which has a digit.
        let a = DatabaseOwner(repoName: "shop", branch: "ft-0", worktreePath: nil)
        let live = DatabaseOwner(repoName: "shop", branch: "ft-5", worktreePath: nil)
        let m = matcher([a, live], databases: ["shop_test_ft5", "shop_test_ft07", "shop_test_ft51", "shop_test_ft1"])
        #expect(status(m, "shop_test_ft07") == .linked([a]))
        // worker 1 is not a worker number: "ft51" does not read as "ft5".
        #expect(status(m, "shop_test_ft51") == .orphan)
        // remainder "ft" has no digit: no reading.
        #expect(status(m, "shop_test_ft1") == .orphan)
    }

    @Test func ownerOrdering() {
        let p1 = URL(filePath: "/a"), p2 = URL(filePath: "/b")
        let sorted = [
            DatabaseOwner(repoName: "b", branch: nil, worktreePath: nil),
            DatabaseOwner(repoName: "a", branch: "z", worktreePath: nil),
            DatabaseOwner(repoName: "a", branch: "y", worktreePath: p2),
            DatabaseOwner(repoName: "a", branch: "y", worktreePath: p1),
            DatabaseOwner(repoName: "a", branch: "y", worktreePath: nil),
            DatabaseOwner(repoName: "a", branch: nil, worktreePath: p1),
        ].sorted()
        #expect(sorted.map { "\($0.repoName)/\($0.branch ?? "-")/\($0.worktreePath?.path ?? "-")" } == [
            "a/-//a", "a/y/-", "a/y//a", "a/y//b", "a/z/-", "b/-/-",
        ])
    }

    @Test func tokens() {
        #expect(NameTokens.tokens("Feat/FT-212_cart.v2--x") == ["feat", "ft", "212", "cart", "v2", "x"])
    }
}
