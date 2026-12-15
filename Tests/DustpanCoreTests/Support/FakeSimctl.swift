import Foundation

@testable import DustpanCore

/// Never runs a real `simctl`: answers the three listings with fixtures, records every call, and fails `delete`
/// (and any listing given a non-zero status) with a fixed stderr.
final class FakeSimctl: CommandRunning, @unchecked Sendable {
    static let noRuntimes = Data(#"{ "runtimes" : [ ] }"#.utf8)
    static let noImages = Data("{ }".utf8)

    private let lock = NSLock()
    private var recorded: [[String]] = []
    let listJSON: Data
    let runtimesJSON: Data
    let imagesJSON: Data
    let exitStatus: Int32
    let runtimesStatus: Int32
    let imagesStatus: Int32

    init(
        listJSON: Data = Data(), runtimesJSON: Data = noRuntimes, imagesJSON: Data = noImages,
        exitStatus: Int32 = 0, runtimesStatus: Int32 = 0, imagesStatus: Int32 = 0
    ) {
        self.listJSON = listJSON
        self.runtimesJSON = runtimesJSON
        self.imagesJSON = imagesJSON
        self.exitStatus = exitStatus
        self.runtimesStatus = runtimesStatus
        self.imagesStatus = imagesStatus
    }

    var calls: [[String]] { lock.withLock { recorded } }

    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        lock.withLock { recorded.append(args) }
        let failure = Data("boom: nope\nmore\n".utf8)
        func answer(_ status: Int32, _ data: Data) -> ProcessResult {
            ProcessResult(status: status, stdout: status == 0 ? data : Data(), stderr: status == 0 ? Data() : failure)
        }
        switch args {
        case ["simctl", "list", "devices", "-j"]: return answer(exitStatus, listJSON)
        case ["simctl", "list", "runtimes", "-j"]: return answer(runtimesStatus, runtimesJSON)
        case ["simctl", "runtime", "list", "-j"]: return answer(imagesStatus, imagesJSON)
        default: return ProcessResult(status: exitStatus, stdout: Data(), stderr: failure)
        }
    }
}
