import Foundation
import Testing

@testable import DustpanCore

private func row(
    _ name: String = "shop_test_ft212", size: Int64? = 1_000, connections: Int = 0, canDrop: Bool = true
) -> DatabaseRow {
    DatabaseRow(
        oid: 1, name: name, isTemplate: false, allowsConnections: true, size: size, connections: connections,
        canDrop: canDrop)
}

private func owner(_ branch: String) -> DatabaseOwner {
    DatabaseOwner(repoName: "shop", branch: branch, worktreePath: URL(filePath: "/tmp/dustpan-rules/\(branch)"))
}

private struct Case: Sendable, CustomTestStringConvertible {
    var name: String
    var row: DatabaseRow
    var status: DatabaseLinkStatus
    var badges: Set<DatabaseBadge>
    var selectable: Bool
    var preselected: Bool
    var testDescription: String { name }
}

private let cases: [Case] = [
    Case(
        name: "free orphan is preselected", row: row(), status: .orphan,
        badges: [.orphan], selectable: true, preselected: true),
    Case(
        name: "orphan with a connection", row: row(connections: 2), status: .orphan,
        badges: [.orphan, .inUse], selectable: false, preselected: false),
    Case(
        name: "orphan without rights", row: row(canDrop: false), status: .orphan,
        badges: [.orphan, .noPermission], selectable: false, preselected: false),
    Case(
        name: "linked is selectable, not preselected", row: row(), status: .linked([owner("a")]),
        badges: [.linked], selectable: true, preselected: false),
    Case(
        name: "ambiguous", row: row(), status: .linked([owner("a"), owner("b")]),
        badges: [.linked, .ambiguous], selectable: true, preselected: false),
    Case(
        name: "project base", row: row(), status: .projectBase,
        badges: [.projectBase], selectable: false, preselected: false),
    Case(
        name: "unlinked", row: row(), status: .unlinked,
        badges: [.unlinked], selectable: true, preselected: false),
    Case(
        name: "unknown size", row: row(size: nil), status: .orphan,
        badges: [.orphan, .sizeUnknown], selectable: true, preselected: true),
    Case(
        name: "development name needs a dump", row: row("shop_development_ft9"), status: .orphan,
        badges: [.orphan, .dumpFirst], selectable: true, preselected: true),
    Case(
        name: "TEST in any case needs no dump", row: row("Shop_TEST_ft9"), status: .orphan,
        badges: [.orphan], selectable: true, preselected: true),
]

@Suite struct DatabaseRulesTests {
    @Test(arguments: cases)
    fileprivate func verdict(_ c: Case) {
        let v = evaluateDatabase(c.row, status: c.status)
        #expect(v.badges == c.badges)
        #expect(v.selectable == c.selectable)
        #expect(v.preselected == c.preselected)
    }

    @Test func systemNeverSelectable() {
        let v = evaluateDatabase(row("postgres"), status: .system)
        #expect(!v.selectable)
        #expect(!v.preselected)
        #expect(!v.badges.contains(.orphan) && !v.badges.contains(.linked) && !v.badges.contains(.unlinked))
    }

    @Test func needsDumpIsCaseInsensitive() {
        #expect(needsDump("shop_development"))
        #expect(!needsDump("shop_test"))
        #expect(!needsDump("SHOP_Test_1"))
    }

    /// Ruling R15: only a whole ASCII token `test`, `tests`, `testing` or `test<digits>` spares the dump. A "test"
    /// inside a word, or one spelled with non-ASCII letters, does not.
    @Test(arguments: [
        "latest", "contest", "attestation", "te\u{017F}t", "te\u{FB06}", "shop_development_latest_20241201",
        "shop_testdata", "shop_retest", "shop_tester", "shop_test2x", "shop_ft404",
    ])
    func dumpUnlessATestToken(name: String) {
        #expect(needsDump(name))
    }

    @Test(arguments: [
        "api_test", "API_TEST2", "shop_testing", "test_db", "shop_tests", "shop.test-7", "TEST", "shop_test_x",
    ])
    func noDumpForATestToken(name: String) {
        #expect(!needsDump(name))
    }
}
