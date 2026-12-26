@testable import SourceDeckCore
import Foundation
import Testing
@testable import SourceDeck

/// Settling conflicts from the Working Copy, on real repositories.
@MainActor
@Suite struct ConflictFlowTests {
    private let git = GitProcess(environment: GitEnvironment())

    /// A folder for the repository and one for the app's own files, both
    /// removed with the value.
    private final class Sandbox {
        let folder: URL
        var url: URL { folder.appendingPathComponent("repo", isDirectory: true) }
        var store: ConflictStore { ConflictStore(directory: folder.appendingPathComponent("store", isDirectory: true)) }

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

        func files(_ kind: String) -> [String] {
            (FileManager.default.enumerator(at: store.directory.appendingPathComponent(kind), includingPropertiesForKeys: [.isRegularFileKey])?
                .compactMap { $0 as? URL } ?? []).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }.map(\.path)
        }
    }

    private func run(_ arguments: String..., in sandbox: Sandbox) async throws -> String {
        try await git.run(arguments, in: sandbox.url).stdoutText
    }

    /// Versions of files by path; nil deletes. The merge is stopped by them.
    private func merging(base: [String: String], ours: [String: String?], theirs: [String: String?]) async throws -> Sandbox {
        let sandbox = try Sandbox()
        for arguments in [["init", "-q", "-b", "main"], ["config", "user.name", "Test"], ["config", "user.email", "test@example.com"],
                          ["config", "commit.gpgsign", "false"]] { _ = try await git.run(arguments, in: sandbox.url) }
        func commit(_ files: [String: String?], _ message: String) async throws {
            for (path, text) in files {
                if let text { try sandbox.write(text, to: path) } else { try FileManager.default.removeItem(at: sandbox.url.appendingPathComponent(path)) }
            }
            _ = try await git.run(["add", "-A"], in: sandbox.url)
            _ = try await git.run(["commit", "-q", "-m", message], in: sandbox.url)
        }
        try await commit(base, "base")
        _ = try await run("switch", "-q", "-c", "topic", in: sandbox)
        try await commit(theirs, "theirs")
        _ = try await run("switch", "-q", "main", in: sandbox)
        try await commit(ours, "ours")
        _ = try await run("merge", "topic", in: sandbox)
        return sandbox
    }

    /// With `record`, as after quitting and opening the app again.
    private func model(_ sandbox: Sandbox, record: RepositoryRecord? = nil) async throws -> RepositoryModel {
        let database = try AppDatabase.inMemory()
        let record = try record ?? RepositoryStore(dbQueue: database.dbQueue).add(path: sandbox.url.path)
        let model = RepositoryModel(record: record, git: git, log: OperationLog(), drafts: CommitDraftStore(dbQueue: database.dbQueue),
                                    conflictStore: sandbox.store)
        await model.refresh()
        return model
    }

    /// The conflict of `path`, opened as a click on its row does.
    private func open(_ path: String, in model: RepositoryModel) async throws -> ConflictModel {
        model.workingCopy.selection = [.init(area: .conflicted, path: path)]
        await model.workingCopy.loadDiff()
        return try #require(model.workingCopy.openConflict)
    }

    private func numbered(_ changes: [Int: String] = [:]) -> String {
        (1...30).map { (changes[$0] ?? "line \($0)") + "\n" }.joined()
    }

    private func twoFiles() async throws -> Sandbox {
        try await merging(base: ["a.txt": numbered(), "b.txt": numbered()],
                          ours: ["a.txt": numbered([2: "let a = 2, b = 1", 15: "o15", 28: "o28"]), "b.txt": numbered([5: "o5", 25: "o25"])],
                          theirs: ["a.txt": numbered([2: "t2", 15: "t15", 22: "clean", 28: "t28"]), "b.txt": numbered([5: "t5", 25: "t25"])])
    }

    // MARK: - The whole way

    /// Two files, five conflicts, only what the keyboard does, to the commit.
    @Test func aMergeFromTheFirstConflictToTheCommit() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        let workingCopy = model.workingCopy
        await workingCopy.loadConflicts()
        #expect(workingCopy.conflicts.values.map(\.unsettled.count).sorted() == [2, 3])
        // Nothing was clicked: the first conflict is open.
        await workingCopy.loadDiff()
        let first = try #require(workingCopy.openConflict)
        #expect(first.path == "a.txt" && first.current == 0 && !first.isSettled)

        let before = sandbox.read("a.txt")
        first.chooseCurrent(.theirs)
        #expect(first.current == 1)
        first.move(1)
        #expect(first.current == 2)
        first.chooseCurrent(.oursThenTheirs)
        #expect(first.current == 1)
        first.chooseCurrent(.ours)
        #expect(first.isSettled)
        // The file on disk waits for Save.
        #expect(sandbox.read("a.txt") == before)
        await first.save()
        #expect(sandbox.read("a.txt") == numbered([2: "t2", 15: "o15", 22: "clean", 28: "o28\nt28"]))
        #expect(model.operationError == nil)

        // On to the next file by itself.
        await workingCopy.loadDiff()
        let second = try #require(workingCopy.openConflict)
        #expect(second.path == "b.txt")
        #expect(model.composer.blockers.contains(.conflicts(1)))
        second.settleRest(.theirs)
        await second.save()
        #expect(workingCopy.selection == [.init(area: .staged, path: "b.txt")])
        await workingCopy.loadDiff()
        guard case .file = workingCopy.diff else { Issue.record("the staged file's diff should show"); return }

        model.composer.draft = CommitDraft(keyword: .update, lines: [.init(text: "Merge topic into main")])
        await model.composer.commit(push: false)
        #expect(model.status?.state == .normal && model.status?.isClean == true)
        #expect(try await run("log", "-1", "--format=%P", in: sandbox).split(separator: " ").count == 2)
        #expect(model.conflicts == nil && sandbox.files("Drafts").isEmpty)
        // Never edited elsewhere, so nothing was worth a copy.
        #expect(sandbox.files("Backups").isEmpty)
    }

    @Test func undoTakesBackAChoiceAndRedoBringsItAgain() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        let conflict = try await open("a.txt", in: model)
        let undo = UndoManager()
        undo.groupsByEvent = false
        conflict.undoManager = undo
        func group(_ body: () -> Void) { undo.beginUndoGrouping(); body(); undo.endUndoGrouping() }
        group { conflict.choose(.ours, for: 0) }
        group { conflict.settleRest(.theirs) }
        #expect(conflict.choices == [0: .ours, 1: .theirs, 2: .theirs])
        undo.undo()
        #expect(conflict.choices == [0: .ours])
        undo.redo()
        #expect(conflict.isSettled)
        undo.undo()
        undo.undo()
        #expect(conflict.choices.isEmpty)
        undo.redo()
        conflict.forgetUndo()
        #expect(!undo.canUndo && !undo.canRedo)
    }

    @Test func linesTypedByHand() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        let conflict = try await open("b.txt", in: model)
        conflict.edit(0)
        #expect(conflict.editing?.text == "o5\nt5\n")
        conflict.editing?.text = "typed"
        conflict.choose(.ours, for: 1)
        // Not while something is still being typed.
        #expect(!conflict.isSettled)
        conflict.finishEditing()
        #expect(conflict.choices[0] == .edited("typed") && conflict.isSettled)
        await conflict.save()
        #expect(sandbox.read("b.txt") == numbered([5: "typed", 25: "o25"]))
    }

    @Test func bothChangesOfALineAreOnlyEverSuggested() async throws {
        let sandbox = try await merging(base: ["a.txt": "x\nlet a = 1, b = 1\ny\ny\ny\ncolor red\n"], ours: ["a.txt": "x\nlet a = 2, b = 1\ny\ny\ny\ncolor blue\n"],
                                        theirs: ["a.txt": "x\nlet a = 1, b = 3\ny\ny\ny\ncolor green\n"])
        let model = try await model(sandbox)
        let conflict = try await open("a.txt", in: model)
        #expect(conflict.simple == [0] && conflict.choices.isEmpty)
        conflict.settleSimple()
        #expect(conflict.choices == [0: .combined])
        // No such suggestion for the other one: the key does nothing.
        conflict.current = 1
        conflict.chooseCurrent(.combined)
        #expect(conflict.unsettled == [1])
        conflict.choose(.ours, for: 1)
        await conflict.save()
        #expect(sandbox.read("a.txt") == "x\nlet a = 2, b = 3\ny\ny\ny\ncolor blue\n")
    }

    // MARK: - Nothing lost

    /// Quitting halfway: the choices are there again, typed lines too.
    @Test func choicesSurviveAQuit() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        let conflict = try await open("a.txt", in: model)
        conflict.choose(.theirs, for: 1)
        conflict.choose(.edited("typed \u{1F600}\n"), for: 2)
        let drafts = sandbox.files("Drafts")
        #expect(drafts.count == 1)
        #expect(try FileManager.default.attributesOfItem(atPath: drafts[0])[.posixPermissions] as? Int == 0o600)
        let relaunched = try await self.model(sandbox, record: model.record)
        let again = try await open("a.txt", in: relaunched)
        #expect(again.choices == [1: .theirs, 2: .edited("typed \u{1F600}\n")] && again.current == 0)
        // Taking them all back leaves nothing behind.
        again.clear(1)
        again.clear(2)
        #expect(sandbox.files("Drafts").isEmpty)
    }

    @Test func abortingDropsTheDrafts() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        try await open("a.txt", in: model).choose(.ours, for: 0)
        #expect(sandbox.files("Drafts").count == 1)
        await model.abortInProgress()
        #expect(model.status?.isClean == true && sandbox.files("Drafts").isEmpty)
    }

    /// The conflict comes back with the choices made for it, and isn't taken
    /// for a file edited elsewhere.
    @Test func aSettledFileReopensWithItsChoices() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        let conflict = try await open("b.txt", in: model)
        conflict.settleRest(.ours)
        await conflict.save()
        #expect(model.conflicts?.settled.keys.sorted() == ["b.txt"])
        await model.reopenConflict("b.txt")
        #expect(model.workingCopy.selection == [.init(area: .conflicted, path: "b.txt")])
        await model.workingCopy.loadDiff()
        let again = try #require(model.workingCopy.openConflict)
        #expect(again !== conflict && again.choices == [0: .ours, 1: .ours] && !again.isEditedOnDisk)
        again.choose(.theirs, for: 0)
        await again.save()
        #expect(sandbox.read("b.txt") == numbered([5: "t5", 25: "o25"]))
        #expect(sandbox.files("Backups").isEmpty)
    }

    @Test func aFileEditedElsewhereIsKeptBeforeItIsReplaced() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        try sandbox.write("half done by hand\n", to: "b.txt")
        let conflict = try await open("b.txt", in: model)
        #expect(conflict.isEditedOnDisk && !conflict.hasMarkersOnDisk)
        conflict.settleRest(.ours)
        await conflict.save()
        #expect(sandbox.read("b.txt") == numbered([5: "o5", 25: "o25"]))
        let copies = sandbox.files("Backups")
        #expect(copies.count == 1 && copies[0].hasSuffix("/b.txt"))
        #expect(try String(contentsOfFile: copies[0], encoding: .utf8) == "half done by hand\n")
    }

    /// Settled in another program: used as it is, but not with markers in it
    /// unless told so.
    @Test func theFileAsItIs() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        let conflict = try await open("b.txt", in: model)
        await conflict.useFileAsItIs()
        #expect(conflict.confirmsFileAsItIs && model.status?.entries.contains { $0.path == "b.txt" && $0.isConflict } == true)
        try sandbox.write("by hand\n", to: "b.txt")
        await conflict.useFileAsItIs()
        #expect(model.status?.entries.first { $0.path == "b.txt" }?.hasStagedChange == true)
        #expect(sandbox.read("b.txt") == "by hand\n")
    }

    /// Terminal aborts and merges something else while a choice is on screen.
    @Test func aConflictThatChangedElsewhereStartsOver() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        let conflict = try await open("b.txt", in: model)
        conflict.settleRest(.ours)
        _ = try await run("merge", "--abort", in: sandbox)
        try sandbox.write(numbered([5: "newer", 25: "o25"]), to: "b.txt")
        _ = try await run("commit", "-qam", "newer", in: sandbox)
        _ = try await run("merge", "topic", in: sandbox)
        // Before the app has noticed: nothing is written.
        await conflict.save()
        #expect((model.operationError as? ConflictError) == .changedMeanwhile("b.txt"))
        #expect(sandbox.read("b.txt")?.contains("<<<<<<<") == true)
        await model.workingCopy.loadDiff()
        let again = try #require(model.workingCopy.openConflict)
        #expect(again !== conflict && again.choices.isEmpty && again.changedOutside)
    }

    /// Settled, then edited further: opening the conflict again replaces the
    /// file, so what was in it is kept.
    @Test func workDoneAfterSettlingIsKeptWhenTheConflictIsReopened() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        let conflict = try await open("b.txt", in: model)
        conflict.settleRest(.ours)
        await conflict.save()
        try sandbox.write("more work\n", to: "b.txt")
        await model.reopenConflict("b.txt")
        #expect(sandbox.read("b.txt")?.contains("<<<<<<<") == true)
        let copies = sandbox.files("Backups")
        #expect(copies.count == 1)
        #expect(try String(contentsOfFile: copies[0], encoding: .utf8) == "more work\n")
    }

    /// Saved in an editor while Save waited for its turn.
    @Test func aFileEditedWhileSaveWaitsIsKept() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        let conflict = try await open("b.txt", in: model)
        conflict.settleRest(.ours)
        let file = sandbox.url.appendingPathComponent("b.txt")
        async let ahead: Void? = try? await model.repository.queued {
            try await Task.sleep(for: .milliseconds(400))
            try Data("late\n".utf8).write(to: file)
        }
        try await Task.sleep(for: .milliseconds(100))
        await conflict.save()
        _ = await ahead
        #expect(sandbox.read("b.txt") == numbered([5: "o5", 25: "o25"]))
        let copies = sandbox.files("Backups")
        #expect(copies.count == 1)
        #expect(try String(contentsOfFile: copies[0], encoding: .utf8) == "late\n")
    }

    @Test func aMissingFileIsNotDeletedWithoutAsking() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        try FileManager.default.removeItem(at: sandbox.url.appendingPathComponent("b.txt"))
        let conflict = try await open("b.txt", in: model)
        #expect(conflict.isMissingOnDisk)
        await conflict.useFileAsItIs()
        #expect(conflict.confirmsDeletion && model.status?.entries.contains { $0.path == "b.txt" && $0.isConflict } == true)
        await conflict.useFileAsItIs(confirmed: true)
        #expect(model.status?.entries.first { $0.path == "b.txt" }?.index == .deleted)
    }

    /// A fetch moves the branch the merge was named after: the same conflict,
    /// with the lines being typed in it.
    @Test func aNewNameForASideKeepsTheConflictOpen() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        let head = try await run("rev-parse", "topic", in: sandbox).trimmingCharacters(in: .newlines)
        _ = try await run("update-ref", "refs/remotes/origin/main", head, in: sandbox)
        try sandbox.write("Merge branch 'main' of /somewhere/else\n", to: ".git/MERGE_MSG")
        await model.refresh()
        let conflict = try await open("b.txt", in: model)
        #expect(conflict.sides.otherName == "origin/main" && conflict.sides.operation == .merge(fromRemote: true))
        conflict.edit(0)
        conflict.editing?.text = "typing"
        _ = try await run("update-ref", "refs/remotes/origin/main", "main", in: sandbox)
        await model.refresh()
        await model.workingCopy.loadDiff()
        #expect(model.workingCopy.openConflict === conflict && conflict.editing?.text == "typing")
        // Still a pull from the remote, by the name in git's message.
        #expect(conflict.sides.otherName == "main" && conflict.sides.operation == .merge(fromRemote: true))
    }

    /// Asked for while another refresh runs, it still returns with the news.
    @Test func aRefreshWaitsForTheOneRunning() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        async let first: Void = model.refresh()
        await Task.yield()
        _ = try await git.run(["checkout", "--ours", "--", "b.txt"], in: sandbox.url)
        _ = try await git.run(["add", "b.txt"], in: sandbox.url)
        await model.refresh()
        #expect(model.status?.entries.contains { $0.path == "b.txt" && $0.isConflict } == false)
        await first
    }

    // MARK: - Whole files

    @Test func aDeletedFileAndACopyOfBoth() async throws {
        let sandbox = try await merging(base: ["gone.txt": numbered(), "image.dat": "a\u{0}base"], ours: ["gone.txt": nil, "image.dat": "a\u{0}ours"],
                                        theirs: ["gone.txt": numbered([3: "changed"]), "image.dat": "a\u{0}theirs"])
        let model = try await model(sandbox)
        let gone = try await open("gone.txt", in: model)
        guard case .whole(let whole) = gone.content else { Issue.record("text"); return }
        #expect(whole.reason == .deleted(.ours) && gone.change?.lineCounts == LineCounts(added: 1, removed: 1))
        await gone.keep(.theirs)
        #expect(sandbox.read("gone.txt") == numbered([3: "changed"]))
        let image = try await open("image.dat", in: model)
        await image.keepBoth()
        #expect(sandbox.read("image.dat") == "a\u{0}ours" && sandbox.read("image (other).dat") == "a\u{0}theirs")
        #expect(model.status?.hasConflicts == false && model.operationError == nil)
    }

    @Test func aFileWithTwoNewNamesIsOneConflict() async throws {
        let sandbox = try await merging(base: ["old.txt": numbered()], ours: ["old.txt": nil, "mine.txt": numbered([3: "o"])],
                                        theirs: ["old.txt": nil, "other.txt": numbered([25: "t"])])
        let model = try await model(sandbox)
        #expect(model.status?.entries.count { $0.isConflict } == 3)
        let conflict = try await open("other.txt", in: model)
        #expect(conflict.rename?.base == "old.txt" && conflict.rename?.ours == "mine.txt" && conflict.rename?.theirs == "other.txt")
        #expect(try await open("old.txt", in: model) === conflict)
        await conflict.keepName(.theirs)
        #expect(sandbox.read("other.txt") == numbered([3: "o", 25: "t"]) && sandbox.read("mine.txt") == nil)
        #expect(model.status?.hasConflicts == false)
    }

    // MARK: - Rebase

    /// Pull with rebase stops at a commit; the next one stops it again.
    @Test func aRebaseGoesOnFromTheBanner() async throws {
        let sandbox = try await twoFiles()
        _ = try await run("merge", "--abort", in: sandbox)
        _ = try await run("reset", "-q", "--hard", "HEAD~1", in: sandbox)
        for (path, line) in [("a.txt", 15), ("b.txt", 5)] {
            try sandbox.write(numbered([line: "mine"]), to: path)
            _ = try await run("commit", "-qam", "change \(path)", in: sandbox)
        }
        _ = try await run("rebase", "topic", in: sandbox)
        let model = try await model(sandbox)
        #expect(model.status?.rebaseProgress?.total == 2 && model.conflicts?.sides.mine == .theirs)
        let first = try await open("a.txt", in: model)
        first.settleRest(.theirs)
        await first.save()
        await model.continueInProgress()
        // The next commit's conflicts, and no error for them.
        #expect(model.operationError == nil && model.status?.state == .rebasing && model.status?.rebaseProgress?.step == 2)
        #expect(model.workingCopy.selection == [.init(area: .conflicted, path: "b.txt")])
        let second = try await open("b.txt", in: model)
        second.settleRest(.oursThenTheirs)
        await second.save()
        await model.continueInProgress()
        #expect(model.status?.state == .normal && model.status?.head.branch == "main" && model.conflicts == nil)
        #expect(sandbox.read("b.txt") == numbered([5: "t5\nmine", 25: "t25"]))
    }

    @Test func oldDraftsAndCopiesGo() async throws {
        let sandbox = try await twoFiles()
        let model = try await model(sandbox)
        let conflict = try await open("a.txt", in: model)
        conflict.choose(.ours, for: 0)
        sandbox.store.removeOld()
        #expect(sandbox.files("Drafts").count == 1)
        sandbox.store.removeOld(now: .now + ConflictStore.kept + 60)
        #expect(sandbox.files("Drafts").isEmpty)
    }
}
