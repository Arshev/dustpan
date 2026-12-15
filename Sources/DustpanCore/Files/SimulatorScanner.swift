import Foundation

public struct SimulatorDevice: Equatable, Sendable {
    public var udid: String
    public var name: String
    /// Short runtime name, e.g. "iOS 18.2".
    public var runtime: String
    public var dataPath: URL
    public var isAvailable: Bool

    public init(udid: String, name: String, runtime: String, dataPath: URL, isAvailable: Bool) {
        self.udid = udid
        self.name = name
        self.runtime = runtime
        self.dataPath = dataPath
        self.isAvailable = isAvailable
    }
}

public enum SimulatorError: Error, Equatable, Sendable {
    case invalidUdid
    case toolMissing
    /// First line of stderr (or the exit status when stderr is empty).
    case failed(String)
}

/// True only for `8-4-4-4-12` uppercase hexadecimal groups joined by "-": 36 bytes, nothing else. Only such a
/// value may ever reach `simctl delete`.
func isValidSimulatorUdid(_ udid: String) -> Bool {
    let bytes = Array(udid.utf8)
    guard bytes.count == 36 else { return false }
    for (index, byte) in bytes.enumerated() {
        if [8, 13, 18, 23].contains(index) {
            if byte != UInt8(ascii: "-") { return false }
        } else if !((UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(byte))
        {
            return false
        }
    }
    return true
}

/// `com.apple.CoreSimulator.SimRuntime.iOS-18-2` -> `iOS 18.2`; any other shape -> the key's last component.
func shortRuntimeName(_ key: String) -> String {
    let last = key.split(separator: ".").last.map(String.init) ?? key
    let parts = last.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
    guard key.contains("SimRuntime."), parts.count >= 2,
        let platform = parts.first, !platform.isEmpty, platform.allSatisfy(\.isLetter),
        parts.dropFirst().allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) })
    else { return last }
    return "\(platform) \(parts.dropFirst().joined(separator: "."))"
}

private struct SimctlList: Decodable {
    struct Entry: Decodable {
        var udid: String?
        var name: String?
        var dataPath: String?
        var isAvailable: Bool?
    }
    var devices: [String: [Entry]]
}

/// Parses `simctl list devices -j`. An entry without a valid udid, a name or a data path is dropped; a missing
/// `isAvailable` counts as available (never offered). The result is sorted for a stable order.
func parseSimctlDevices(_ data: Data) throws -> [SimulatorDevice] {
    let list = try JSONDecoder().decode(SimctlList.self, from: data)
    var result: [SimulatorDevice] = []
    for (key, entries) in list.devices {
        let runtime = shortRuntimeName(key)
        for entry in entries {
            guard let udid = entry.udid, isValidSimulatorUdid(udid), let name = entry.name,
                let path = entry.dataPath, path.hasPrefix("/")
            else { continue }
            result.append(
                SimulatorDevice(
                    udid: udid, name: name, runtime: runtime, dataPath: normalizedPath(path),
                    isAvailable: entry.isAvailable ?? true))
        }
    }
    return result.sorted { ($0.runtime, $0.name, $0.udid) < ($1.runtime, $1.name, $1.udid) }
}

/// Runs the two fixed `simctl` commands. No shell; the only variable argument is a validated udid.
public struct SimulatorClient: Sendable {
    private let runner: CommandRunning
    private let xcrun: URL?

    public init(runner: CommandRunning, xcrun: URL?) {
        self.runner = runner
        self.xcrun = xcrun
    }

    public func devices() async throws -> [SimulatorDevice] {
        guard let xcrun else { throw SimulatorError.toolMissing }
        let result = try await runner.run(xcrun, ["simctl", "list", "devices", "-j"])
        guard result.status == 0 else { throw SimulatorError.failed(Self.firstLine(result)) }
        return try parseSimctlDevices(result.stdout)
    }

    /// `xcrun simctl delete <udid>`: one device, irreversible. Throws before running anything when the udid is not
    /// exactly `[0-9A-F]{8}-…` (so `"--all"`, `"unavailable"` and the empty string never reach `simctl`).
    public func delete(udid: String) async throws {
        guard isValidSimulatorUdid(udid) else { throw SimulatorError.invalidUdid }
        guard let xcrun else { throw SimulatorError.toolMissing }
        let result = try await runner.run(xcrun, ["simctl", "delete", udid])
        guard result.status == 0 else { throw SimulatorError.failed(Self.firstLine(result)) }
    }

    private static func firstLine(_ result: ProcessResult) -> String {
        let line = String(decoding: result.stderr, as: UTF8.self).split(whereSeparator: \.isNewline).first
        return line.map(String.init) ?? "exit status \(result.status)"
    }
}

/// Offers unavailable simulator devices (their runtime is gone) for deletion by udid.
public struct SimulatorScanner: Sendable {
    public static var defaultDevicesRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Developer/CoreSimulator/Devices", directoryHint: .isDirectory)
    }

    private let client: SimulatorClient
    private let sizer: SizeCalculator
    private let devicesRoot: URL

    public init(
        client: SimulatorClient, sizer: SizeCalculator = SizeCalculator(), devicesRoot: URL = defaultDevicesRoot
    ) {
        self.client = client
        self.sizer = sizer
        self.devicesRoot = devicesRoot
    }

    /// A missing `xcrun`, a failing command or unreadable output gives `missingTool` and no items.
    public func scan(usage: UsageSnapshot) async -> (items: [FileItem], missingTool: Bool) {
        let devices: [SimulatorDevice]
        do { devices = try await client.devices() } catch { return ([], true) }
        guard let root = canonicalURL(devicesRoot) else { return ([], false) }

        var items: [FileItem] = []
        for device in devices where !device.isAvailable && isValidSimulatorUdid(device.udid) {
            guard let id = Self.offeredPath(of: device.dataPath, inside: root),
                let size = try? sizer.allocatedSize(of: id)
            else { continue }
            let busy = usage.isInUse(id)
            items.append(
                FileItem(
                    id: id, group: .simulators, title: "\(device.name) · \(device.runtime)", size: size,
                    action: .simctlDelete(udid: device.udid), allowedRoot: root,
                    badges: busy ? [.irreversible, .inUse] : [.irreversible], selectable: !busy, preselected: !busy))
        }
        return (items, false)
    }

    /// The canonical path of `dataPath` when it exists, lies strictly inside `root` by path components, and no
    /// symlink (or `..`) is involved: the canonical form equals the lexical one.
    private static func offeredPath(of dataPath: URL, inside root: URL) -> URL? {
        let lexical = normalizedPath(dataPath.path(percentEncoded: false))
        guard let canonical = canonicalURL(lexical), canonical == lexical else { return nil }
        let rootParts = root.pathComponents, parts = canonical.pathComponents
        guard parts.count > rootParts.count, Array(parts.prefix(rootParts.count)) == rootParts else { return nil }
        return canonical
    }
}
