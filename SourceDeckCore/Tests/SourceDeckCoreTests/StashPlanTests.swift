import Foundation
import Testing
@testable import SourceDeckCore

/// Which files go, which step aside and what is refused, from the status
/// alone.
struct StashPlanTests {
    /// "MM a.txt", "R. new.txt < old.txt", "?? new.txt"; a "S" after the two
    /// letters for a submodule.
    private func status(_ rows: String..., head: String = "1c66a01") -> RepositoryStatus {
        var text = "# branch.oid \(head)\0# branch.head main\0"
        for row in rows {
            let parts = row.split(separator: " ", maxSplits: 1).map(String.init)
            let sub = parts[0].count == 3 ? "SC.." : "N...", letters = parts[0].prefix(2)
            let names = parts[1].components(separatedBy: " < ")
            if letters == "??" { text += "? \(parts[1])\0" } else if letters == "UU" {
                text += "u UU N... 100644 100644 100644 100644 a b c \(parts[1])\0"
            } else if names.count == 2 {
                text += "2 \(letters) \(sub) 100644 100644 100644 a b R100 \(names[0])\0\(names[1])\0"
            } else { text += "1 \(letters) \(sub) 100644 100644 100644 a b \(parts[1])\0" }
        }
        let parsed = StatusParser.parse(Data(text.utf8))
        return RepositoryStatus(head: parsed.head, entries: parsed.entries, state: .normal)
    }

    private func plan(_ status: RepositoryStatus, _ chosen: String..., onDisk: Set<String> = []) throws -> StashPlan {
        try StashPlan(status, chosen: Set(chosen)) { onDisk.contains($0) }
    }

    @Test func aFileGoesWithBothItsPartsAndStagedOthersStepAside() throws {
        let plan = try plan(status("MM a.txt", ".M b.txt", "M. c.txt", "MM d.txt", "?? e.txt"), "a.txt")
        #expect(plan.files == ["a.txt"] && plan.paths == ["a.txt"])
        #expect(plan.others == ["c.txt", "d.txt"])
        #expect(!plan.includesUntracked && plan.unstagedFirst.isEmpty && plan.excluded.isEmpty)
    }

    @Test func untrackedFilesAreAskedForOnlyWhenOneIsChosen() throws {
        #expect(try plan(status(".M a.txt", "?? b.txt"), "a.txt", "b.txt").includesUntracked)
        #expect(try !plan(status("A. a.txt", "?? b.txt"), "a.txt").includesUntracked)
    }

    @Test func aStagedDeletionAndARenameAreUnstagedFirst() throws {
        let plan = try plan(status("D. gone.txt", "R. new.txt < old.txt", "R. dir/n.txt < dir/o.txt"), "gone.txt", "new.txt")
        #expect(plan.files == ["gone.txt", "new.txt"])
        #expect(plan.paths == ["gone.txt", "new.txt", "old.txt"] && plan.unstagedFirst == plan.paths)
        #expect(plan.includesUntracked)
        #expect(plan.others == ["dir/n.txt", "dir/o.txt"])
    }

    @Test func whatGitCannotStashStaysWithAReason() throws {
        let status = status(".M a.txt", ".MS lib", "?? inner/", "D. kept.txt", "?? kept.txt", "R. Name.txt < name.txt", "AD new.txt", "RD to.txt < from.txt")
        let plan = try StashPlan(status, chosen: Set(status.entries.map(\.path))) { ["kept.txt", "Name.txt", "name.txt"].contains($0) }
        #expect(plan.files == ["a.txt"])
        #expect(plan.excluded.map(\.path) == ["lib", "inner/", "kept.txt", "Name.txt", "new.txt", "to.txt"])
        #expect(plan.excluded.map(\.reason) == [.submodule, .nestedRepository, .stillOnDisk, .stillOnDisk, .deletedAfterStaging, .deletedAfterStaging])
        // They stay staged.
        #expect(plan.others == ["kept.txt", "Name.txt", "name.txt", "new.txt", "to.txt", "from.txt"])
    }

    @Test func theWholeStashIsRefusedWithTheReason() {
        #expect(throws: StashPlan.Block.noCommit) { try plan(status("A. a.txt", head: "(initial)"), "a.txt") }
        #expect(throws: StashPlan.Block.conflicts) { try plan(status(".M a.txt", "UU c.txt"), "a.txt") }
        #expect(throws: StashPlan.Block.intentToAdd("i.txt")) { try plan(status(".M a.txt", ".A i.txt"), "a.txt") }
        #expect(throws: StashPlan.Block.intentToAdd("i.txt")) { try plan(status(".M a.txt", ".R i.txt < o.txt"), "a.txt") }
        #expect(throws: StashPlan.Block.nothingToStash(nil)) { try plan(status(".M a.txt"), "b.txt") }
        #expect(throws: StashPlan.Block.nothingToStash(.init(path: "lib", reason: .submodule))) { try plan(status(".MS lib"), "lib") }
    }

    @Test func aFileThatBecameAFolderIsRefusedOnlyWhenTheStashTouchesIt() throws {
        let swap = status(".M a.txt", ".D x", "?? x/in.txt")
        #expect(throws: StashPlan.Block.fileAndFolder("x")) { try plan(swap, "x") }
        #expect(throws: StashPlan.Block.fileAndFolder("x")) { try plan(swap, "a.txt", "x/in.txt") }
        #expect(try plan(swap, "a.txt").files == ["a.txt"])
        // Staged, it would have to step aside.
        #expect(throws: StashPlan.Block.fileAndFolder("x")) { try plan(status(".M a.txt", "D. x", "A. x/in.txt"), "a.txt") }
        // Beside each other, not inside.
        #expect(try plan(status(".M x.txt", ".M x/in.txt"), "x.txt").files == ["x.txt"])
    }

    @Test func aStashIsNamedByItsFiles() throws {
        let status = status(".M a.txt", ".M dir/d.txt", "R. n.txt < o.txt", "?? z.txt")
        #expect(try plan(status, "a.txt").defaultName == "a.txt")
        #expect(try plan(status, "a.txt", "n.txt").defaultName == "a.txt, n.txt")
        #expect(try plan(status, "a.txt", "dir/d.txt", "n.txt", "z.txt").defaultName == "a.txt, d.txt (+2)")
    }
}
