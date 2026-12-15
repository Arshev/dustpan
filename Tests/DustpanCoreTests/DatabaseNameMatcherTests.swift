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
    DatabaseNameMatcher(
        inventories: [inventory(owners)], databaseNames: databases,
        gaps: complete ? InventoryGaps() : InventoryGaps(gitMissing: true))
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
        let a = DatabaseOwner(repoName: "shop", branch: "ft-0", worktreePath: nil)
        let live = DatabaseOwner(repoName: "shop", branch: "ft-5", worktreePath: nil)
        let m = matcher([a, live], databases: ["shop_test_ft5", "shop_test_ft07", "shop_test_ft51", "shop_test_ft101"])
        // "07" has a leading zero; the trailing "7" is worker 7 and leaves "ft0".
        #expect(status(m, "shop_test_ft07") == .linked([a]))
        // "51" is worker 51 and leaves "ft", which has no digit: the name is not proven to be an orphan.
        #expect(status(m, "shop_test_ft51") == .unlinked)
        // The trailing "1" is not a glued worker number (2...99): the suffix stays "ft101".
        #expect(status(m, "shop_test_ft101") == .orphan)
    }

    @Test func leadingZeroIsNotAWorker() {
        let live = DatabaseOwner(repoName: "shop", branch: "ft-4", worktreePath: nil)
        let m = matcher([live], databases: ["shop_test", "shop_test_ft4", "shop_test_ft404", "shop_test02"])
        #expect(status(m, "shop_test_ft404") == .orphan)
        #expect(status(m, "shop_test02") != .projectBase)
    }

    private let live212 = DatabaseOwner(repoName: "shop", branch: "ft-212", worktreePath: nil)

    @Test func digitlessBranchWithGluedWorkerIsNotOrphan() {
        let cart = DatabaseOwner(repoName: "shop", branch: "cart-redesign", worktreePath: nil)
        let m = matcher(
            [live212, cart],
            databases: [
                "shop_test", "shop_test_ft212", "shop_test_cart_redesign2", "shop_test_cart-redesign3",
                "shop_test_staging2",
            ])
        for name in ["shop_test_cart_redesign2", "shop_test_cart-redesign3", "shop_test_staging2"] {
            #expect(status(m, name) == .unlinked)
        }
    }

    @Test func keyInTheMiddleOfTheName() {
        let names = ["shop_ft212", "shop_ft212_test", "shop_ft212_test2", "shop_ft212_development"]
        let m = matcher([live212], databases: names)
        #expect(m.knownPrefixes == [["shop"]])
        for name in names { #expect(status(m, name) == .linked([live212])) }
    }

    @Test func railsParallelizeWorkersStayLinked() {
        let names = ["shop_test", "shop_test_ft212"]
        let m = matcher([live212], databases: names)
        for suffix in ["-0", "-1", "-2", "-10", "_3"] {
            #expect(status(m, "shop_test_ft212" + suffix) == .linked([live212]))
        }
    }

    @Test func projectBaseUnderAShorterKnownPrefixIsNotOrphan() {
        let m = matcher([live212], databases: ["shop_ft212", "shop_test", "shop_test2"])
        #expect(m.knownPrefixes == [["shop"]])
        for name in ["shop_test2", "shop_test3", "shop_development2"] { #expect(status(m, name) == .unlinked) }
    }

    @Test func separatedWorkerOfProjectBase() {
        let m = matcher([live212], databases: ["shop_test", "shop_test_ft212"])
        for name in ["shop_test_2", "shop_test-0", "shop_test-1", "shop_test2", "shop_test_10", "shop_test-12"] {
            #expect(status(m, name) == .projectBase)
        }
    }

    @Test func projectBaseWinsOverLinked() {
        let two = DatabaseOwner(repoName: "shop", branch: "test-2", worktreePath: nil)
        let m = matcher([live212, two], databases: ["shop_test_ft212", "shop_test2"])
        #expect(status(m, "shop_test2") == .projectBase)
    }

    @Test func longestKnownPrefixDecidesOrphan() {
        // Known: [shop] (from shop_ft212) and [shop, t1] (from shop_t1_ft212).
        let m = matcher([live212], databases: ["shop_ft212", "shop_t1_ft212"])
        #expect(m.knownPrefixes == [["shop"], ["shop", "t1"]])
        // Under [shop, t1] the remainder "staging" has no digit; under [shop] it would look like an orphan.
        #expect(status(m, "shop_t1_staging") == .unlinked)
        #expect(status(m, "shop_t200_staging") == .orphan)
    }

    @Test func worksAcrossInventories() {
        let blog = DatabaseOwner(repoName: "blog", branch: "ft-9", worktreePath: nil)
        let a = RepoInventory(repoName: "shop", commonGitDir: URL(filePath: "/tmp/a/.git"), owners: [live212, blog])
        let b = RepoInventory(repoName: "blog", commonGitDir: URL(filePath: "/tmp/b/.git"), owners: [blog])
        let m = DatabaseNameMatcher(
            inventories: [a, b], databaseNames: ["shop_test_ft212", "blog_test_ft9", "blog_test_ft101"],
            gaps: InventoryGaps())
        #expect(m.knownPrefixes == [["blog", "test"], ["shop", "test"]])
        #expect(status(m, "blog_test_ft9") == .linked([blog]))
        #expect(status(m, "shop_test_ft9") == .linked([blog]))
        #expect(status(m, "blog_test_ft101") == .orphan)
    }

    @Test func featureLikeNumberReadings() {
        #expect(status(matcher(), "shop_test_ft404_2") == .orphan)
        let none = matcher([shopMain])
        #expect(status(none, "shop_test_ft2") == .unlinked)
    }

    @Test func orphanNeedsAThreeDigitRun() {
        let m = matcher(databases: allDatabases + ["shop_test_e2e", "shop_test_oauth2", "shop_e2e"])
        #expect(m.knownPrefixes.contains(["shop", "test"]))
        #expect(status(m, "shop_test_e2e") == .unlinked)
        #expect(status(m, "shop_test_oauth2") == .unlinked)
        #expect(status(m, "shop_test_ft404") == .orphan)
        let shopOnly = matcher([live212], databases: ["shop_ft212", "shop_e2e"])
        #expect(shopOnly.knownPrefixes == [["shop"]])
        #expect(status(shopOnly, "shop_e2e") == .unlinked)
    }

    /// Ruling R16: the run of three digits lies inside one piece of the remainder, never across pieces.
    @Test(arguments: [
        ("shop_test_oauth2-10", DatabaseLinkStatus.unlinked),
        ("shop_test_s3_12", .unlinked),
        ("shop_test_ft12x", .unlinked),
        ("shop_test_ft404", .orphan),
        ("shop_test_ft404_12", .orphan),
    ])
    func digitRunInsideOnePiece(name: String, expected: DatabaseLinkStatus) {
        let m = matcher()
        try? #require(m.knownPrefixes.contains(["shop", "test"]))
        #expect(status(m, name) == expected)
    }

    /// The accepted cost of ruling R16: a glued worker 10...99 on an environment name reads like a feature number
    /// (`oauth2` + worker 10 cannot be told from `ft2` + worker 55 in `ft255`), so the name may become an orphan.
    @Test func gluedTwoDigitWorkerOnAnEnvironmentNameIsAnAcceptedOrphan() {
        #expect(status(matcher(), "shop_test_oauth210") == .orphan)
    }

    /// Ruling R15 together with the matcher: "latest" is no test token, so this orphan is dumped before the DROP.
    @Test func developmentOrphanWithLatestNeedsADump() {
        let m = matcher()
        try? #require(m.knownPrefixes.contains(["shop", "development"]))
        let name = "shop_development_latest_20241201"
        let status = status(m, name)
        #expect(status == .orphan)
        let row = DatabaseRow(
            oid: 1, name: name, isTemplate: false, allowsConnections: true, size: 1_000, connections: 0,
            canDrop: true)
        let verdict = evaluateDatabase(row, status: status)
        #expect(verdict.badges == [.orphan, .dumpFirst])
        #expect(verdict.preselected)
    }

    @Test func ownerOrderIsConsistentWithEquality() {
        let dir = URL(filePath: "/tmp/dustpan-names/x", directoryHint: .isDirectory)
        let file = URL(filePath: "/tmp/dustpan-names/x", directoryHint: .notDirectory)
        let a = DatabaseOwner(repoName: "r", branch: nil, worktreePath: dir)
        let b = DatabaseOwner(repoName: "r", branch: nil, worktreePath: file)
        #expect(a == b || a < b || b < a)
        #expect(!(a == b && (a < b || b < a)))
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
