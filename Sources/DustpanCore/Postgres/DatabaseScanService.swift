import Foundation

public struct DatabaseItem: Identifiable, Equatable, Sendable {
    public struct ID: Hashable, Sendable {
        public var server: PostgresServer
        public var oid: UInt32
        public init(server: PostgresServer, oid: UInt32) {
            self.server = server
            self.oid = oid
        }
    }

    public var id: ID
    public var name: String
    public var serverMajor: Int
    /// 0 when unknown.
    public var size: Int64
    public var row: DatabaseRow
    public var status: DatabaseLinkStatus
    public var verdict: DatabaseVerdict

    public init(
        id: ID, name: String, serverMajor: Int, size: Int64, row: DatabaseRow, status: DatabaseLinkStatus,
        verdict: DatabaseVerdict
    ) {
        self.id = id
        self.name = name
        self.serverMajor = serverMajor
        self.size = size
        self.row = row
        self.status = status
        self.verdict = verdict
    }
}

public enum ServerState: Equatable, Sendable {
    case ok(major: Int)
    case needsPassword
    /// The first line of the error.
    case failed(String)
}

public struct DatabaseScanReport: Equatable, Sendable {
    /// Without system databases; by server, then by name.
    public var items: [DatabaseItem]
    public var servers: [PostgresServer: ServerState]
    /// "psql" when it was not found; then `servers` and `items` are empty.
    public var missingTool: String?
    /// What of the worktrees and branches could not be read; the interface names it (ruling R17).
    public var inventoryGaps: InventoryGaps
    /// False: the interface says the link between databases and trees was not checked (nothing was, without psql).
    public var inventoryComplete: Bool { missingTool == nil && inventoryGaps.isEmpty }
    public var skippedNonUTF8: Int

    public init(
        items: [DatabaseItem], servers: [PostgresServer: ServerState], missingTool: String?,
        inventoryGaps: InventoryGaps = InventoryGaps(), skippedNonUTF8: Int
    ) {
        self.items = items
        self.servers = servers
        self.missingTool = missingTool
        self.inventoryGaps = inventoryGaps
        self.skippedNonUTF8 = skippedNonUTF8
    }
}

public struct DatabaseScanService: Sendable {
    private static let maxConcurrentServers = 4

    private struct ServerScan: Sendable {
        var server: PostgresServer
        var state: ServerState
        var rows: [DatabaseRow] = []
        var skippedNonUTF8 = 0
    }

    private let discovery: PostgresServerDiscovery
    private let tools: PostgresTools
    private let runner: CommandRunning
    private let inventory: @Sendable () async -> RepoInventoryResult

    public init(
        discovery: PostgresServerDiscovery, tools: PostgresTools, runner: CommandRunning,
        inventory: @escaping @Sendable () async -> RepoInventoryResult
    ) {
        self.discovery = discovery
        self.tools = tools
        self.runner = runner
        self.inventory = inventory
    }

    /// Finds `psql` and the servers, lists every server's databases (at most four servers at once) while the
    /// repositories are read, then classifies each database with one matcher: a name prefix is a project's habit,
    /// not a server's. With an incomplete inventory nothing is selectable (ruling R14).
    public func scan() async -> DatabaseScanReport {
        guard let psql = await tools.psql() else {
            return DatabaseScanReport(
                items: [], servers: [:], missingTool: "psql", skippedNonUTF8: 0)
        }
        let client = PostgresClient(runner: runner, psql: psql.url)
        let servers = discovery.servers()
        let inventory = inventory

        async let repos = inventory()
        let scans = await Self.scanServers(servers, client: client)
        let result = await repos

        let names = scans.flatMap { $0.rows.map(\.name) }
        let matcher = DatabaseNameMatcher(
            inventories: result.inventories, databaseNames: names, gaps: result.gaps)
        var report = DatabaseScanReport(
            items: [], servers: [:], missingTool: nil, inventoryGaps: result.gaps, skippedNonUTF8: 0)
        for scan in scans.sorted(by: { $0.server < $1.server }) {
            report.servers[scan.server] = scan.state
            report.skippedNonUTF8 += scan.skippedNonUTF8
            guard case .ok(let major) = scan.state else { continue }
            let items = scan.rows.compactMap { row -> DatabaseItem? in
                let status = matcher.status(
                    of: row.name, isTemplate: row.isTemplate, allowsConnections: row.allowsConnections)
                if status == .system { return nil }
                var verdict = evaluateDatabase(row, status: status)
                if !result.isComplete {
                    // Ruling R14: an owner may hide in what was not read, and the drop would be refused (R12).
                    verdict.selectable = false
                    verdict.preselected = false
                }
                return DatabaseItem(
                    id: DatabaseItem.ID(server: scan.server, oid: row.oid), name: row.name, serverMajor: major,
                    size: row.size ?? 0, row: row, status: status, verdict: verdict)
            }
            report.items += items.sorted { $0.name < $1.name }
        }
        return report
    }

    private static func scanServers(_ servers: [PostgresServer], client: PostgresClient) async -> [ServerScan] {
        await withTaskGroup(of: ServerScan.self) { group in
            var next = 0
            func startNext() {
                guard next < servers.count else { return }
                let server = servers[next]
                next += 1
                group.addTask { await scan(server, client: client) }
            }
            for _ in 0..<maxConcurrentServers { startNext() }
            var all: [ServerScan] = []
            while let one = await group.next() {
                all.append(one)
                startNext()
            }
            return all
        }
    }

    private static func scan(_ server: PostgresServer, client: PostgresClient) async -> ServerScan {
        do {
            let major = try await client.serverMajor(server)
            let listed = try await client.databases(server)
            return ServerScan(
                server: server, state: .ok(major: major), rows: listed.rows, skippedNonUTF8: listed.skippedNonUTF8)
        } catch PostgresError.needsPassword {
            return ServerScan(server: server, state: .needsPassword)
        } catch {
            return ServerScan(server: server, state: .failed(firstLine(of: error)))
        }
    }

    private static func firstLine(of error: Error) -> String {
        let text: String
        switch error {
        case PostgresError.connectionFailed(let message): text = message
        case PostgresError.sql(_, let message): text = message
        case PostgresError.unparsable: text = "unexpected output"
        case PostgresError.nameTooLong: text = "name too long"
        default: text = error.localizedDescription
        }
        return text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
    }
}
