import Foundation
import Testing

@testable import DustpanCore

/// Speed of the `getattrlistbulk` walk against the FileManager walk it replaced. Not part of CI: run with
/// `DUSTPAN_BENCH=1 swift test -c release --filter SizeCalculatorBenchTests`.
struct SizeCalculatorBenchTests {
    private static let folders = 400
    private static let filesPerFolder = 50

    private func median(_ runs: Int, _ body: () throws -> Void) rethrows -> Duration {
        let clock = ContinuousClock()
        var times: [Duration] = []
        for _ in 0..<runs { times.append(try clock.measure(body)) }
        return times.sorted()[runs / 2]
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DUSTPAN_BENCH"] == "1"))
    func bulkIsFasterThanOracle() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-size-bench-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data(repeating: 0x42, count: 1500)
        for folder in 0..<Self.folders {
            let dir = root.appending(path: "folder-\(folder)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for file in 0..<Self.filesPerFolder {
                try payload.write(to: dir.appending(path: "file-\(file).bin"))
            }
        }

        let sizer = SizeCalculator()
        var bulkBytes: Int64 = 0
        var oracleBytes: Int64 = 0
        let bulk = try median(3) { bulkBytes = try sizer.measure(root).bytes }
        let oracle = try median(3) { oracleBytes = try FoundationSizeOracle.allocatedSize(of: root) }
        print("SizeCalculator bench, 20000 files in 400 folders:")
        print("  getattrlistbulk median \(bulk), FileManager median \(oracle)")

        #expect(bulkBytes == oracleBytes)
        #expect(bulk * 2 <= oracle)
    }
}
