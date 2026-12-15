import Foundation

public struct DatabaseCleanupResult: Equatable, Sendable {
    public var id: DatabaseItem.ID
    public var name: String
    /// Set when the database was dropped, and also when only its dump went to the Trash before the `DROP` failed
    /// (then `error` is set too).
    public var outcome: DatabaseRemovalOutcome?
    public var error: DatabaseFailure?

    public init(
        id: DatabaseItem.ID, name: String, outcome: DatabaseRemovalOutcome? = nil, error: DatabaseFailure? = nil
    ) {
        self.id = id
        self.name = name
        self.outcome = outcome
        self.error = error
    }
}

public struct DatabaseCleanupReport: Equatable, Sendable {
    public var results: [DatabaseCleanupResult]
    public var freeBefore: Int64
    public var freeAfter: Int64
    /// Bytes of the dumps that went to the Trash; they take space until the Trash is emptied.
    public var dumpsTrashedBytes: Int64

    public var freedBytes: Int64 { max(0, freeAfter - freeBefore) }

    public init(results: [DatabaseCleanupResult], freeBefore: Int64, freeAfter: Int64, dumpsTrashedBytes: Int64) {
        self.results = results
        self.freeBefore = freeBefore
        self.freeAfter = freeAfter
        self.dumpsTrashedBytes = dumpsTrashedBytes
    }
}

public struct DatabaseCleanupExecutor: Sendable {
    private let remover: DatabaseRemover
    private let client: PostgresClient
    private let discovery: PostgresServerDiscovery
    private let inventory: @Sendable () async -> RepoInventoryResult
    private let freeSpaceAt: URL

    public init(
        remover: DatabaseRemover, client: PostgresClient, discovery: PostgresServerDiscovery,
        inventory: @escaping @Sendable () async -> RepoInventoryResult, freeSpaceAt: URL
    ) {
        self.remover = remover
        self.client = client
        self.discovery = discovery
        self.inventory = inventory
        self.freeSpaceAt = freeSpaceAt
    }

    /// Drops `items` one by one in the given order; a failing one does not stop the others. The repositories and the
    /// database names of every server are read once, before the first `DROP`, the way the scan reads them; each
    /// database is then checked again by the remover against that fresh view.
    /// When that inventory is incomplete, every database is refused with `ownersNotVerified` and what was not read
    /// (rulings R12, R17). A server
    /// that does not list its names does not count: one that wants a password would block every cleanup.
    public func clean(_ items: [DatabaseItem]) async -> DatabaseCleanupReport {
        let before = try? FreeSpace.available(at: freeSpaceAt)
        let fresh = await freshMatcher()
        var results: [DatabaseCleanupResult] = []
        for item in items {
            do {
                let outcome = try await remover.remove(item, fresh: fresh)
                results.append(DatabaseCleanupResult(id: item.id, name: item.name, outcome: outcome))
            } catch let error as DatabaseRemovalError {
                results.append(
                    DatabaseCleanupResult(id: item.id, name: item.name, outcome: error.dumped, error: error.failure))
            } catch {
                results.append(
                    DatabaseCleanupResult(
                        id: item.id, name: item.name, error: .failed(DatabaseRemover.message(of: error))))
            }
        }
        let after = try? FreeSpace.available(at: freeSpaceAt)
        // An unmeasured side counts as unchanged: better "0 freed" than a made-up number.
        let freeBefore = before ?? after ?? 0
        let dumps = results.compactMap(\.outcome).reduce(0) { $0 + $1.dumpBytes }
        return DatabaseCleanupReport(
            results: results, freeBefore: freeBefore, freeAfter: after ?? freeBefore, dumpsTrashedBytes: dumps)
    }

    /// The matcher of ruling 7: a fresh inventory, and the names of every server that answers (known prefixes come
    /// from the names, as in the scan).
    private func freshMatcher() async -> DatabaseNameMatcher {
        let inventory = inventory
        async let repos = inventory()
        var names: [String] = []
        for server in discovery.servers() {
            if let listed = try? await client.databases(server) { names += listed.rows.map(\.name) }
        }
        let result = await repos
        return DatabaseNameMatcher(
            inventories: result.inventories, databaseNames: names, gaps: result.gaps)
    }
}
