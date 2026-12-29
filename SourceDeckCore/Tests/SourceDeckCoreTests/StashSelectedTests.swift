import Foundation
import Testing
@testable import SourceDeckCore

/// Stashing chosen files and undoing it, in the repositories git treats in
/// a special way.
struct StashSelectedTests {
    /// Stashes `chosen`, checks that nothing else moved, undoes it and checks
    /// that everything is back.
    private func roundTrip(_ repo: TempRepository, _ chosen: String..., sourceLocation: SourceLocation = #_sourceLocation) async throws {
        defer { repo.removeJournal() }
        let before = try await repo.snapshot()
        let stash = try await repo.repository.stashSelected(Set(chosen), journal: repo.journal)
        let after = try await repo.snapshot()
        let rows = before.statusRows.filter { !stash.plan.files.contains($0.path) }.map(\.row)
        #expect(after.statusRows.map(\.row).sorted() == rows.sorted(), sourceLocation: sourceLocation)
        #expect(try await repo.stashedPaths(stash.oid) == Set(stash.plan.paths), sourceLocation: sourceLocation)
        #expect(after.files.filter { !stash.plan.paths.contains($0.key) } == before.files.filter { !stash.plan.paths.contains($0.key) }, sourceLocation: sourceLocation)
        try await repo.repository.undoStash(stash, journal: repo.journal)
        #expect(try await repo.snapshot() == before, sourceLocation: sourceLocation)
        #expect(try await repo.repository.stashes().isEmpty, sourceLocation: sourceLocation)
    }

    /// Nothing at all may have changed.
    private func refused<E: Error & Equatable>(_ repo: TempRepository, _ chosen: String..., as error: E, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let before = try await repo.snapshot()
        await #expect(throws: error, sourceLocation: sourceLocation) {
            try await repo.repository.stashSelected(Set(chosen), journal: repo.journal)
        }
        #expect(try await repo.snapshot() == before, sourceLocation: sourceLocation)
        #expect(try await repo.repository.stashes().isEmpty, sourceLocation: sourceLocation)
        #expect(!FileManager.default.fileExists(atPath: repo.journal.path), sourceLocation: sourceLocation)
    }

    @Test func oneFileGoesAndPartlyStagedOthersStay() async throws {
        let repo = try await TempRepository.withFiles()
        try await repo.mixChanges()
        try repo.write("new.txt", "new\n")
        try repo.write("other new.txt", "stays\n")
        let staged = try await repo.stagedDiff()

        let stash = try await repo.stash("f0.txt", "new.txt")
        #expect(try await repo.porcelain() == "MM f1.txt\nM  f2.txt\n?? \"other new.txt\"\n")
        #expect(try await repo.stagedDiff() != staged)
        #expect(try await repo.repository.stashes().map(\.message) == ["On main: f0.txt, new.txt"])
        #expect(stash.name == "f0.txt, new.txt")

        try await repo.repository.undoStash(stash, journal: repo.journal)
        #expect(try await repo.stagedDiff() == staged)
        #expect(try await repo.porcelain() == "MM f0.txt\nMM f1.txt\nM  f2.txt\n?? new.txt\n?? \"other new.txt\"\n")
        repo.removeJournal()
    }

    @Test func aStashKeepsTheNameItIsGiven() async throws {
        let repo = try await TempRepository.withFiles()
        try repo.edit("f0.txt", line: 1)
        _ = try await repo.stash("f0.txt", message: "--half done")
        #expect(try await repo.repository.stashes().map(\.message) == ["On main: --half done"])
    }

    @Test func sparseCheckouts() async throws {
        for arguments in [["set", "--cone", "sub0"], ["set", "--cone", "--sparse-index", "sub0"], ["set", "--no-cone", "/f0.txt", "/f1.txt", "/f2.txt", "/sub0/"]] {
            let repo = try await TempRepository.withFiles()
            try await repo.run(["sparse-checkout"] + arguments)
            try await repo.mixChanges()
            try repo.write("sub0/new.txt", "new\n")
            try await roundTrip(repo, "f0.txt", "sub0/new.txt")
        }
    }

    @Test func filesHiddenFromTheStatusAreRefused() async throws {
        for mark in ["--skip-worktree", "--assume-unchanged"] {
            for path in ["f0.txt", "f2.txt"] {
                let repo = try await TempRepository.withFiles()
                try await repo.mixChanges()
                // The rest of f0 differs from the index; hidden or not, it
                // is still listed for its staged change.
                try await repo.run("update-index", mark, path)
                try await refused(repo, "f0.txt", as: StashPlan.Block.hiddenFromStatus(path))
            }
            let repo = try await TempRepository.withFiles()
            try repo.edit("f3.txt", line: 2)
            try await repo.run("update-index", mark, "f3.txt")
            try await repo.mixChanges()
            try await roundTrip(repo, "f0.txt")
            #expect(try await repo.run("ls-files", "-v", "f3.txt") == (mark == "--skip-worktree" ? "S f3.txt\n" : "h f3.txt\n"))
        }
    }

    @Test func aLinkedWorkTree() async throws {
        let repo = try await TempRepository.withFiles()
        let linked = TempRepository.tempRoot.appendingPathComponent("dkbsc-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: linked) }
        try await repo.run("worktree", "add", "-q", "-b", "side", linked.path)
        let other = GitRepository(root: linked, git: repo.git)
        try Data("changed\n".utf8).write(to: linked.appendingPathComponent("f0.txt"))
        try Data("staged\n".utf8).write(to: linked.appendingPathComponent("f1.txt"))
        _ = try await repo.git.run(["add", "f1.txt"], in: linked)
        let stash = try await other.stashSelected(["f0.txt"], journal: repo.journal)
        #expect(try await other.status().entries.map(\.path) == ["f1.txt"])
        try await other.undoStash(stash, journal: repo.journal)
        #expect(try await other.status().entries.map(\.path) == ["f0.txt", "f1.txt"])
        #expect(try await repo.porcelain().isEmpty)
        repo.removeJournal()
    }

    @Test(arguments: ["*.txt text eol=crlf\n", "*.txt filter=turn\n", "f0.txt working-tree-encoding=UTF-16LE-BOM text\n"])
    func lineEndingsFiltersAndEncodings(attributes: String) async throws {
        let repo = try await TempRepository.withFiles(config: ["filter.turn.clean": "tr a-z n-za-m", "filter.turn.smudge": "tr a-z n-za-m", "filter.turn.required": "true"])
        try repo.write(".gitattributes", attributes)
        if attributes.contains("UTF-16") { try repo.write("f0.txt", Data([0xFF, 0xFE]) + numbered(20).data(using: .utf16LittleEndian)!) }
        try await repo.commitAll("attributes")
        try await repo.run("rm", "-rq", "--cached", ".")
        try await repo.run("reset", "-q", "--hard")
        for path in ["f1.txt", "f2.txt"] { try repo.write(path, try repo.read(path).replacingOccurrences(of: "line 3", with: "staged")) }
        try await repo.run("add", "f1.txt", "f2.txt")
        try repo.write("f1.txt", try repo.read("f1.txt").replacingOccurrences(of: "line 9", with: "edited"))
        try repo.write("f0.txt", try repo.data("f0.txt") + (attributes.contains("UTF-16") ? "x\n".data(using: .utf16LittleEndian)! : Data("x\r\n".utf8)))
        if !attributes.contains("eol") { try repo.write("f0.txt", Data(try repo.data("f0.txt").filter { $0 != 13 })) }
        try await roundTrip(repo, "f0.txt")
    }

    @Test func otherIndexFormatsAndObjectNames() async throws {
        let repo = try await TempRepository.withFiles(config: ["core.untrackedCache": "true", "core.splitIndex": "true", "index.version": "4"])
        try await repo.mixChanges()
        try await roundTrip(repo, "f0.txt")

        let sha256 = try await TempRepository()
        try FileManager.default.removeItem(at: sha256.url.appendingPathComponent(".git"))
        try await sha256.run("init", "-q", "-b", "main", "--object-format=sha256")
        try await sha256.run("config", "user.name", "Test")
        try await sha256.run("config", "user.email", "test@example.com")
        for i in 0..<4 { try sha256.write("f\(i).txt", numbered(20)) }
        try await sha256.commitAll("base")
        try await sha256.mixChanges()
        try await sha256.run("rm", "-q", "f3.txt")
        try await roundTrip(sha256, "f0.txt")
    }

    @Test func submodulesAndNestedRepositoriesStay() async throws {
        let library = try await TempRepository.withFiles(1)
        let repo = try await TempRepository.withFiles()
        try await repo.run("-c", "protocol.file.allow=always", "submodule", "add", "-q", library.url.path, "lib")
        try await repo.run("commit", "-q", "-m", "library")
        try repo.write("lib/f0.txt", "changed\n")
        try repo.write("inner/file.txt", "inside\n")
        _ = try await repo.git.run(["init", "-q"], in: repo.url.appendingPathComponent("inner"))
        try await repo.mixChanges()
        try await roundTrip(repo, "f0.txt", "lib", "inner/")
        try await refused(repo, "lib", as: StashPlan.Block.nothingToStash(.init(path: "lib", reason: .submodule)))
    }

    @Test func aRenameOfOnlyTheCaseStays() async throws {
        let repo = try await TempRepository.withFiles()
        try await repo.run("mv", "f3.txt", "F3.txt")
        try await repo.mixChanges()
        try await roundTrip(repo, "f0.txt", "F3.txt")
    }

    @Test func aMergeNotCommittedYetGoesOn() async throws {
        let repo = try await TempRepository.withFiles()
        try await repo.run("switch", "-q", "-c", "side")
        try repo.edit("f4.txt", line: 2)
        try await repo.commitAll("side")
        try await repo.run("switch", "-q", "main")
        try repo.edit("f5.txt", line: 2)
        try await repo.commitAll("main")
        try await repo.run("merge", "-q", "--no-commit", "--no-ff", "side")
        try await repo.mixChanges()
        try await roundTrip(repo, "f0.txt")
        #expect(try await repo.repository.status().state == .merging)
    }

    @Test func whatGitWouldRefuseIsRefusedFirst() async throws {
        let unborn = try await TempRepository()
        try unborn.write("a.txt", "a\n")
        #expect(try await unborn.repository.status().head.isUnborn)
        await #expect(throws: StashPlan.Block.noCommit) { try await unborn.stash("a.txt") }

        let repo = try await TempRepository.withFiles()
        try await repo.mixChanges()
        try repo.write("later.txt", "x\n")
        try await repo.run("add", "-N", "later.txt")
        try await refused(repo, "f0.txt", as: StashPlan.Block.intentToAdd("later.txt"))
        try await refused(repo, "f4.txt", as: StashPlan.Block.intentToAdd("later.txt"))
    }

    // MARK: - When something fails

    @Test func aLockedIndexChangesNothing() async throws {
        let repo = try await TempRepository.withFiles()
        try await repo.mixChanges()
        let before = try await repo.snapshot(), lock = repo.url.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        await #expect(throws: GitCommandError.self) { try await repo.stash("f0.txt") }
        try FileManager.default.removeItem(at: lock)
        #expect(try await repo.snapshot() == before)
        #expect(try await repo.repository.stashes().isEmpty)
        // Whatever the journal still held fits what is there now.
        _ = try await repo.stash("f0.txt")
        #expect(try await repo.porcelain() == "MM f1.txt\nM  f2.txt\n")
        repo.removeJournal()
    }

    /// Another tool takes the index right after git has saved the stash, for
    /// as long as that git runs.
    @Test func aStashThatWasSavedIsNotSavedAgain() async throws {
        let repo = try await TempRepository.withFiles()
        try await repo.mixChanges()
        let hook = repo.url.appendingPathComponent(".git/hooks/reference-transaction")
        try repo.write(".git/hooks/reference-transaction", "#!/bin/sh\n[ \"$1\" = committed ] && grep -q refs/stash && { touch .git/index.lock; (while kill -0 $PPID; do sleep 0.02; done; rm .git/index.lock) >/dev/null 2>&1 & }\nexit 0\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        await #expect { try await repo.stash("f0.txt") } throws: { error in
            guard case StashError.stillInWorkingCopy(let stash, let files, let output) = error else { return false }
            return stash == "f0.txt" && files == ["f0.txt"] && output.contains("index.lock")
        }
        #expect(try await repo.repository.stashes().count == 1)
        #expect(try await repo.porcelain() == "MM f0.txt\nMM f1.txt\nM  f2.txt\n")

        // "Stash Changes…" runs through the same queue.
        _ = try? await repo.repository.stashPush(message: "all")
        #expect(try await repo.repository.stashes().count == 2)
        repo.removeJournal()
    }

    @Test func aFolderThatCannotBeWrittenKeepsEverything() async throws {
        let repo = try await TempRepository.withFiles()
        try repo.edit("sub0/g0.txt", line: 3)
        try await repo.run("mv", "f4.txt", "f9.txt")
        try await repo.mixChanges()
        let before = try await repo.snapshot(), folder = repo.url.appendingPathComponent("sub0").path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        await #expect(throws: (any Error).self) { try await repo.stash("sub0/g0.txt", "f9.txt") }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        let after = try await repo.snapshot()
        #expect(after.files["sub0/g0.txt"] == before.files["sub0/g0.txt"])
        #expect(after.statusRows.map(\.row).filter { $0.contains("f1.txt") || $0.contains("f2.txt") }
            == before.statusRows.map(\.row).filter { $0.contains("f1.txt") || $0.contains("f2.txt") })
        repo.removeJournal()
    }

    // MARK: - Undo

    @Test func undoFindsItsStashBelowNewerOnes() async throws {
        let repo = try await TempRepository.withFiles()
        try await repo.mixChanges()
        let before = try await repo.snapshot()
        let stash = try await repo.stash("f0.txt")
        try repo.edit("f5.txt", line: 7)
        _ = try await repo.stash("f5.txt")
        try await repo.repository.undoStash(stash, journal: repo.journal)
        #expect(try await repo.snapshot() == before)
        #expect(try await repo.repository.stashes().map(\.message) == ["On main: f5.txt"])
        await #expect(throws: StashError.stashNotFound) { try await repo.repository.undoStash(stash, journal: repo.journal) }
        repo.removeJournal()
    }

    @Test func undoOverNewerEditsIsRefusedAndKeepsTheStash() async throws {
        let repo = try await TempRepository.withFiles()
        try await repo.mixChanges()
        let stash = try await repo.stash("f0.txt")
        try repo.edit("f0.txt", line: 9, "newer")
        let before = try await repo.snapshot()
        await #expect(throws: GitCommandError.self) { try await repo.repository.undoStash(stash, journal: repo.journal) }
        #expect(try await repo.snapshot() == before)
        #expect(try await repo.repository.stashes().count == 1)
        repo.removeJournal()
    }

    @Test func undoAfterACommitGivesTheChangesBackUnstaged() async throws {
        let repo = try await TempRepository.withFiles()
        try await repo.mixChanges()
        let contents = try repo.read("f0.txt")
        let stash = try await repo.stash("f0.txt")
        try await repo.run("commit", "-q", "-m", "f1 and f2")
        try await repo.repository.undoStash(stash, journal: repo.journal)
        #expect(try repo.read("f0.txt") == contents)
        #expect(try await repo.porcelain() == " M f0.txt\n M f1.txt\n")
        repo.removeJournal()
    }

    /// Staged, then the same change committed another way and taken back:
    /// the file is clean while the stash comes in, and conflicts.
    @Test func aConflictWhileUndoingStaysAConflict() async throws {
        let repo = try await TempRepository.withFiles()
        try await repo.mixChanges()
        let stash = try await repo.stash("f0.txt")
        try repo.edit("f0.txt", line: 3, "committed")
        try await repo.run("commit", "-q", "-m", "f0", "--", "f0.txt")
        let committed = try repo.read("f0.txt")
        try repo.edit("f0.txt", line: 12, "staged")
        try await repo.run("add", "f0.txt")
        try repo.write("f0.txt", committed)
        await #expect(throws: GitCommandError.self) { try await repo.repository.undoStash(stash, journal: repo.journal) }
        #expect(try await repo.porcelain() == "UU f0.txt\nMM f1.txt\nM  f2.txt\n")
        #expect(try await repo.repository.stashes().count == 1)
        repo.removeJournal()
    }
}
