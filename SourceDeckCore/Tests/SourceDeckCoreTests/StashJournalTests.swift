import Foundation
import Testing
@testable import SourceDeckCore

/// The app ends while other files' staged changes are set aside: opening the
/// repository again puts them back.
struct StashJournalTests {
    /// As after `git restore --staged`, before `git stash push`.
    private func interrupted() async throws -> (TempRepository, before: RepositorySnapshot) {
        let repo = try await TempRepository.withFiles()
        try await repo.mixChanges()
        try await repo.run("rm", "-q", "f5.txt")
        try await repo.run("mv", "f4.txt", "moved.txt")
        try repo.edit("moved.txt", line: 1)
        let before = try await repo.snapshot()
        let head = try await repo.run("rev-parse", "HEAD").trimmingCharacters(in: .newlines)
        func entries(_ paths: [String]) async throws -> [IndexEntry] {
            var entries: [IndexEntry] = []
            for path in paths {
                let line = try await repo.run("ls-files", "--stage", "--", path)
                entries.append(IndexEntry(path: path, info: line.isEmpty ? "0 \(String(repeating: "0", count: 40))" : String(line.prefix(while: { $0 != "\t" }))))
            }
            return entries
        }
        try StashJournal(head: head, others: try await entries(["f1.txt", "f2.txt", "f5.txt"]),
                         chosen: try await entries(["f0.txt", "moved.txt", "f4.txt"])).write(to: repo.journal)
        try await repo.run("restore", "--staged", "f1.txt", "f2.txt", "f5.txt", "moved.txt", "f4.txt")
        #expect(try await repo.snapshot() != before)
        return (repo, before)
    }

    @Test func openingTheRepositoryPutsTheStagedChangesBack() async throws {
        let (repo, before) = try await interrupted()
        #expect(try FileManager.default.attributesOfItem(atPath: repo.journal.path)[.posixPermissions] as? Int == 0o600)
        try await repo.repository.restoreInterruptedStash(journal: repo.journal)
        #expect(try await repo.snapshot() == before)
        #expect(!FileManager.default.fileExists(atPath: repo.journal.path))
        // Nothing left to do.
        try await repo.repository.restoreInterruptedStash(journal: repo.journal)
        repo.removeJournal()
    }

    /// git was stopped as it made its lock file, and left it there.
    @Test func theyComeBackOnceTheIndexIsFree() async throws {
        let (repo, before) = try await interrupted()
        let halfway = try await repo.snapshot(), lock = repo.url.appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        #expect(try await !repo.repository.restoreInterruptedStash(journal: repo.journal))
        #expect(try await repo.snapshot() == halfway && FileManager.default.fileExists(atPath: repo.journal.path))
        try FileManager.default.removeItem(at: lock)
        #expect(try await repo.repository.restoreInterruptedStash(journal: repo.journal))
        #expect(try await repo.snapshot() == before)
        repo.removeJournal()
    }

    @Test func aNewStashPutsThemBackFirst() async throws {
        let (repo, before) = try await interrupted()
        let stash = try await repo.stash("f0.txt")
        #expect(try await repo.snapshot().index.count == before.index.count)
        try await repo.repository.undoStash(stash, journal: repo.journal)
        #expect(try await repo.snapshot() == before)
        repo.removeJournal()
    }

    /// It ended after git had stashed them: they must not come back staged
    /// over a file that is as in HEAD.
    @Test func filesAlreadyStashedStayStashed() async throws {
        let (repo, _) = try await interrupted()
        try await repo.run("stash", "push", "-q", "-u", "--", "f0.txt", "f4.txt", "moved.txt")
        try await repo.repository.restoreInterruptedStash(journal: repo.journal)
        #expect(try await repo.porcelain() == "MM f1.txt\nM  f2.txt\nD  f5.txt\n")
        repo.removeJournal()
    }

    @Test func whatWasStagedSinceThenIsKept() async throws {
        let (repo, _) = try await interrupted()
        try repo.edit("f1.txt", line: 9, "newer")
        try await repo.run("add", "f1.txt")
        try await repo.repository.restoreInterruptedStash(journal: repo.journal)
        #expect(try await repo.porcelain().hasPrefix("MM f0.txt\nM  f1.txt\nM  f2.txt\n"))
        repo.removeJournal()
    }

    @Test func afterACommitOrWithADamagedFileNothingIsStaged() async throws {
        let (repo, _) = try await interrupted()
        try await repo.run("commit", "-q", "-m", "another", "--", "f3.txt", "f0.txt")
        let before = try await repo.snapshot()
        try await repo.repository.restoreInterruptedStash(journal: repo.journal)
        #expect(try await repo.snapshot() == before)
        #expect(!FileManager.default.fileExists(atPath: repo.journal.path))

        try Data("{\"head\":\"1c".utf8).write(to: repo.journal)
        try await repo.repository.restoreInterruptedStash(journal: repo.journal)
        #expect(try await repo.snapshot() == before)
        #expect(!FileManager.default.fileExists(atPath: repo.journal.path))
        repo.removeJournal()
    }

    /// Stopped at any moment, as when it takes too long: the other files stay
    /// as they were, and no content is lost.
    @Test(arguments: [0, 8, 16, 24, 32, 40, 50, 60, 80])
    func gitStoppedHalfway(milliseconds: Int) async throws {
        let repo = try await TempRepository.withFiles()
        try await repo.mixChanges()
        try await repo.run("mv", "f4.txt", "moved.txt")
        try repo.write("new.txt", "new\n")
        let chosen: Set = ["f0.txt", "moved.txt", "new.txt"]
        let before = try await repo.snapshot()

        let git = repo.journal.deletingLastPathComponent().appendingPathComponent("git")
        try FileManager.default.createDirectory(at: git.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        #!/bin/sh
        case " $* " in *" stash push "*) ;; *) exec /usr/bin/git "$@" ;; esac
        exec 3<&0
        /usr/bin/git "$@" <&3 &
        sleep \(Double(milliseconds) / 1000)
        kill $! 2>/dev/null
        wait $!
        code=$?
        sleep 0.2
        exit $code

        """.utf8).write(to: git)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: git.path)
        let stopped = GitRepository(root: repo.url, git: GitProcess(environment: GitEnvironment(gitPath: git.path)))
        let stash = try? await stopped.stashSelected(chosen, journal: repo.journal)

        // Stopped as it made its lock file, git leaves it: they come back once it is gone.
        let lock = repo.url.appendingPathComponent(".git/index.lock")
        if FileManager.default.fileExists(atPath: lock.path) {
            try FileManager.default.removeItem(at: lock)
            try await repo.repository.restoreInterruptedStash(journal: repo.journal)
        }

        let after = try await repo.snapshot()
        func others(_ snapshot: RepositorySnapshot) -> [String] { snapshot.statusRows.filter { !chosen.contains($0.path) && $0.path != "f4.txt" }.map(\.row).sorted() }
        #expect(others(after) == others(before))
        #expect(!FileManager.default.fileExists(atPath: repo.journal.path))
        let saved = try await !repo.repository.stashes().isEmpty
        #expect(saved || stash == nil)
        if saved {
            // In the stash, whatever git still got to do.
            #expect(try await repo.run("show", "stash@{0}:f0.txt") == String(decoding: Data(base64Encoded: String(before.files["f0.txt"]!.dropFirst(2)))!, as: UTF8.self))
            #expect(try await repo.run("show", "stash@{0}^3:new.txt") == "new\n")
        } else {
            #expect(after.files == before.files)
            #expect(after.index == before.index)
        }
        repo.removeJournal()
    }
}
