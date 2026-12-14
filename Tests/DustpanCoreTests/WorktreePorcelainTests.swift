import Foundation
import Testing

@testable import DustpanCore

struct WorktreePorcelainTests {
    @Test func parsesMainBranchDetachedLockedPrunable() {
        let raw =
            "worktree /r\0HEAD aaa\0branch refs/heads/main\0\0"
            + "worktree /r-wt/feature x\0HEAD bbb\0branch refs/heads/feature/x\0locked\0\0"
            + "worktree /r-wt/review\0HEAD ccc\0detached\0\0"
            + "worktree /r-wt/gone\0HEAD ddd\0branch refs/heads/gone\0prunable gitdir file points to non-existent location\0\0"
        let e = parseWorktreePorcelain(Data(raw.utf8))
        #expect(e.count == 4)
        #expect(e.map(\.isMain) == [true, false, false, false])
        #expect(e[0].branch == "main")
        #expect(e[0].head == "aaa")
        #expect(e[1].branch == "feature/x")
        #expect(e[1].path.path(percentEncoded: false) == "/r-wt/feature x")
        #expect(e[1].isLocked)
        #expect(e[2].isDetached && e[2].branch == nil)
        #expect(e[3].isPrunable)
        #expect(!e[0].isLocked && !e[0].isPrunable && !e[0].isDetached)
    }

    @Test func parsesBareMainEntry() {
        let raw = "worktree /r.git\0bare\0\0worktree /r-wt/a\0HEAD aaa\0branch refs/heads/a\0\0"
        let e = parseWorktreePorcelain(Data(raw.utf8))
        #expect(e.count == 2)
        #expect(e[0].isBare && e[0].isMain)
        #expect(!e[1].isBare && !e[1].isMain)
    }

    @Test func emptyInputGivesNoEntries() {
        #expect(parseWorktreePorcelain(Data()).isEmpty)
    }
}
