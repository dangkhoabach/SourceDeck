@testable import SourceDeckCore
import Foundation
import Testing
@testable import SourceDeck

/// Stashing chosen files from the change list, taking it back, dropping a
/// stash and putting it back, and applying one file of a stash.
@MainActor
@Suite struct StashFlowTests {
    private let git = GitProcess(environment: GitEnvironment())

    /// The repository and the app's own files, removed with the value.
    private final class Sandbox {
        let folder: URL
        var url: URL { folder.appendingPathComponent("repo", isDirectory: true) }

        init() throws {
            let root = URL(fileURLWithPath: realpath(NSTemporaryDirectory(), nil).map { String(cString: $0) } ?? NSTemporaryDirectory())
            folder = root.appendingPathComponent("dkbsc-app-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("repo"), withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func write(_ text: String, to path: String) throws {
            let file = url.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }

        func read(_ path: String) -> String? { try? String(contentsOf: url.appendingPathComponent(path), encoding: .utf8) }
    }

    private func text(_ edits: [Int: String] = [:]) -> String { (1...20).map { (edits[$0] ?? "line \($0)") + "\n" }.joined() }

    /// a: staged and edited again; b: staged; c: edited; new.txt: untracked.
    private func changed() async throws -> (RepositoryModel, Sandbox) {
        let sandbox = try Sandbox()
        for arguments in [["init", "-q", "-b", "main"], ["config", "user.name", "Test"], ["config", "user.email", "test@example.com"],
                          ["config", "commit.gpgsign", "false"]] { _ = try await git.run(arguments, in: sandbox.url) }
        for path in ["a.txt", "b.txt", "c.txt"] { try sandbox.write(text(), to: path) }
        _ = try await git.run(["add", "-A"], in: sandbox.url)
        _ = try await git.run(["commit", "-q", "-m", "init"], in: sandbox.url)
        try sandbox.write(text([3: "staged"]), to: "a.txt")
        try sandbox.write(text([3: "staged"]), to: "b.txt")
        _ = try await git.run(["add", "-A"], in: sandbox.url)
        try sandbox.write(text([3: "staged", 15: "edited"]), to: "a.txt")
        try sandbox.write(text([9: "edited"]), to: "c.txt")
        try sandbox.write("new\n", to: "new.txt")
        return (try await model(sandbox), sandbox)
    }

    private func model(_ sandbox: Sandbox, record: RepositoryRecord? = nil) async throws -> RepositoryModel {
        let database = try AppDatabase.inMemory()
        let record = try record ?? RepositoryStore(dbQueue: database.dbQueue).add(path: sandbox.url.path)
        let model = RepositoryModel(record: record, git: git, log: OperationLog(), drafts: CommitDraftStore(dbQueue: database.dbQueue),
                                    conflictStore: ConflictStore(directory: sandbox.folder.appendingPathComponent("store", isDirectory: true)))
        await model.refresh()
        return model
    }

    private func porcelain(_ sandbox: Sandbox) async throws -> String { try await git.run(["status", "--porcelain"], in: sandbox.url).stdoutText }

    /// The menu item, Return in the question for a name, then Undo.
    @Test func chosenFilesAreStashedAndUndone() async throws {
        let (model, sandbox) = try await changed()
        let before = try await porcelain(sandbox)
        #expect(before == "MM a.txt\nM  b.txt\n M c.txt\n?? new.txt\n")
        let workingCopy = model.workingCopy
        // Either row of a partly staged file means the whole file.
        workingCopy.selection = [.init(area: .unstaged, path: "a.txt"), .init(area: .unstaged, path: "new.txt")]
        let request = try workingCopy.stashRequest(workingCopy.selection).get()
        #expect(request.hasBothParts && !request.hasStagedRename)
        await workingCopy.stash(request, name: "  ")

        #expect(try await porcelain(sandbox) == "M  b.txt\n M c.txt\n")
        #expect(model.status?.entries.map(\.path) == ["b.txt", "c.txt"] && workingCopy.selection.isEmpty)
        guard case .stashed(let stash) = model.notice else { Issue.record("no notice"); return }
        #expect(stash.name == "a.txt, new.txt" && stash.plan.files.count == 2)

        // A fetch by itself leaves the way back open.
        await model.run(.fetch, interactive: false)
        #expect(model.notice != nil)
        model.dismissOperationError()
        await model.undoNotice()
        #expect(model.operationError == nil && model.notice == nil)
        #expect(try await porcelain(sandbox) == before)
        #expect(try await model.repository.stashes().isEmpty)
    }

    /// The two buttons of a hunk's header, Return in the question for a
    /// name, then Undo.
    @Test func aHunkAndSomeLinesAreStashedAndUndone() async throws {
        let (model, sandbox) = try await changed()
        let workingCopy = model.workingCopy, before = try await porcelain(sandbox)
        workingCopy.selection = [.init(area: .unstaged, path: "a.txt")]
        await workingCopy.loadDiff()
        guard case .file(let file, _, _) = workingCopy.diff else { Issue.record("no diff"); return }
        await workingCopy.stash(lines: nil, hunk: 0, of: file, name: " ")
        #expect(try await porcelain(sandbox) == "M  a.txt\nM  b.txt\n M c.txt\n?? new.txt\n")
        guard case .stashedLines(let stash) = model.notice else { Issue.record("no notice"); return }
        #expect(stash.name == "a.txt:15")
        await model.undoNotice()
        #expect(try await porcelain(sandbox) == before)
        #expect(sandbox.read("a.txt") == text([3: "staged", 15: "edited"]))
        #expect(model.notice == nil && model.operationError == nil)

        // Only the line taken out; what took its place stays.
        let removed = try #require(file.hunks[0].lines.firstIndex { $0.kind == .removed })
        await workingCopy.stash(lines: [removed], hunk: 0, of: file, name: "later")
        #expect(sandbox.read("a.txt") == text([3: "staged", 15: "line 15\nedited"]))
        // git takes it back only onto a clean file, and the app says how else.
        await model.branches.load()
        await model.branches.pop(try #require(model.branches.stashes.first))
        guard case .overLocalChanges? = model.operationError as? StashError else { Issue.record("\(String(describing: model.operationError))"); return }
        #expect(sandbox.read("a.txt") == text([3: "staged", 15: "line 15\nedited"]) && model.branches.stashes.count == 1)
    }

    @Test func theNoticeGoesWithTheNextWriteAndStaysWhenUndoFails() async throws {
        let (model, sandbox) = try await changed()
        await model.stash(["c.txt"], message: "later")
        #expect(model.notice != nil)
        // Edited since: git won't overwrite it, and says so.
        try sandbox.write(text([9: "newer"]), to: "c.txt")
        await model.undoNotice()
        #expect(model.operationError != nil && model.notice != nil)
        #expect(sandbox.read("c.txt") == text([9: "newer"]))
        #expect(try await model.repository.stashes().map(\.message) == ["On main: later"])

        _ = try await git.run(["restore", "c.txt"], in: sandbox.url)
        await model.undoNotice()
        #expect(model.operationError == nil && model.notice == nil && sandbox.read("c.txt") == text([9: "edited"]))

        await model.stash(["c.txt"], message: "")
        await model.workingCopy.unstage(model.workingCopy.entries(.staged))
        #expect(model.notice == nil)
    }

    /// Every case that is refused or left out says why, each in its own words.
    @Test func everyRefusalHasItsReason() async throws {
        let (model, sandbox) = try await changed()
        let rows: Set<WorkingCopyModel.Row> = [.init(area: .unstaged, path: "c.txt")]
        try sandbox.write("x\n", to: "later.txt")
        _ = try await git.run(["add", "-N", "later.txt"], in: sandbox.url)
        await model.refresh()
        #expect(throws: StashPlan.Block.intentToAdd("later.txt")) { try model.workingCopy.stashRequest(rows).get() }

        let excluded: [StashPlan.Reason] = [.submodule, .nestedRepository, .stillOnDisk, .deletedAfterStaging]
        let blocks: [StashPlan.Block] = [.conflicts, .noCommit, .intentToAdd("dir/x.txt"), .fileAndFolder("dir/x.txt"), .nothingToStash(nil)]
            + excluded.map { .nothingToStash(.init(path: "dir/x.txt", reason: $0)) }
        let english = Set(blocks.map(StashText.reason))
        #expect(english.count == blocks.count)
        #expect(english.filter { $0.contains("x.txt") }.count == 6)
    }

    @Test func aDroppedStashIsPutBack() async throws {
        let (model, sandbox) = try await changed()
        await model.stash(["c.txt"], message: "one")
        await model.stash(["b.txt"], message: "two")
        await model.branches.load()
        let one = try #require(model.branches.stashes.last)
        await model.drop(one)
        #expect(try await model.repository.stashes().map(\.message) == ["On main: two"])
        guard case .dropped(let dropped) = model.notice else { Issue.record("no notice"); return }
        #expect(dropped == one)
        await model.undoNotice()
        #expect(model.notice == nil)
        #expect(try await model.repository.stashes().map(\.message) == ["On main: one", "On main: two"])
        #expect(try await porcelain(sandbox) == "MM a.txt\n?? new.txt\n")
    }

    @Test func oneFileOfAStashIsAppliedAndUndone() async throws {
        let (model, sandbox) = try await changed()
        await model.stash(["a.txt", "c.txt"], message: "")
        await model.branches.load()
        let stash = try #require(model.branches.stashes.first)
        let file = try #require(try await model.repository.stashFiles(stash).tracked.first { $0.path == "c.txt" })
        guard case .applied(let patch) = await model.branches.applyFile(file, from: stash.oid) else { Issue.record("not applied"); return }
        #expect(try await porcelain(sandbox) == "M  b.txt\n M c.txt\n?? new.txt\n")
        #expect(await model.branches.undoFile(file, patch: patch) == nil)
        #expect(sandbox.read("c.txt") == text())

        // Edited here on the same line: no merge is offered over it.
        try sandbox.write(text([9: "mine"]), to: "c.txt")
        await model.refresh()
        guard case .failed(let error, merge: .afterCommit) = await model.branches.applyFile(file, from: stash.oid) else { Issue.record("offered"); return }
        #expect(error as? StashError == .otherChanges && model.operationError == nil)
        #expect(sandbox.read("c.txt") == text([9: "mine"]))
        #expect(model.branches.stashes.count == 1)
    }

    /// Committed on the same line: the merge ends as a conflict the app opens.
    @Test func aFileThatDoesNotFitIsMergedAsAConflict() async throws {
        let (model, sandbox) = try await changed()
        await model.stash(["c.txt"], message: "")
        await model.branches.load()
        let stash = try #require(model.branches.stashes.first)
        try sandbox.write(text([9: "committed"]), to: "c.txt")
        _ = try await git.run(["commit", "-q", "-m", "c", "--", "c.txt"], in: sandbox.url)
        await model.refresh()
        let file = try #require(try await model.repository.stashFiles(stash).tracked.first)
        model.tab = .branches
        model.inspection = .stash(stash)
        guard case .failed(_, merge: .now) = await model.branches.applyFile(file, from: stash.oid) else { Issue.record("not offered"); return }
        guard case .merged = await model.branches.mergeFile(file, from: stash.oid) else { Issue.record("not merged"); return }
        #expect(model.inspection == nil && model.tab == .workingCopy)
        await model.workingCopy.loadDiff()
        let conflict = try #require(model.workingCopy.openConflict)
        #expect(conflict.path == "c.txt" && conflict.text?.regions.count == 1)
        // What the stash held and what was staged is all still there.
        #expect(try await porcelain(sandbox) == "MM a.txt\nM  b.txt\nUU c.txt\n?? new.txt\n")
        #expect(try await model.repository.stashes().count == 1)
    }

    /// Reads while files are set aside never reach the screen, and what an
    /// app that ended left behind is staged again when it opens.
    @Test func noHalfwayStatusIsShown() async throws {
        let (model, sandbox) = try await changed()
        let staged = Set(model.workingCopy.entries(.staged).map(\.path))
        #expect(staged == ["a.txt", "b.txt"])
        var seen: Set<[String]> = []
        let stashing = Task { await model.stash(["c.txt"], message: "") }
        while model.notice == nil {
            await model.refresh()
            seen.insert(model.workingCopy.entries(.staged).map(\.path))
        }
        await stashing.value
        #expect(seen == [["a.txt", "b.txt"]])

        let journal = model.conflictStore.stagingJournal(repository: model.id)
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        let head = try await git.run(["rev-parse", "HEAD"], in: sandbox.url).stdoutText.trimmingCharacters(in: .newlines)
        let blob = try await git.run(["rev-parse", ":b.txt"], in: sandbox.url).stdoutText.trimmingCharacters(in: .newlines)
        try StashJournal(head: head, others: [IndexEntry(path: "b.txt", info: "100644 \(blob) 0")], chosen: []).write(to: journal)
        _ = try await git.run(["restore", "--staged", "b.txt"], in: sandbox.url)
        // Not while git's lock file is there; then without opening it again.
        let lock = sandbox.url.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        let reopened = try await self.model(sandbox, record: model.record)
        #expect(reopened.workingCopy.entries(.staged).map(\.path) == ["a.txt"])
        try FileManager.default.removeItem(at: lock)
        await reopened.refresh()
        #expect(Set(reopened.workingCopy.entries(.staged).map(\.path)) == staged)
        #expect(!FileManager.default.fileExists(atPath: journal.path))
    }
}
