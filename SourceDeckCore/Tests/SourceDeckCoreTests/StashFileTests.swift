import Foundation
import Testing
@testable import SourceDeckCore

/// One file of a stash applied by itself, and a dropped stash put back.
struct StashFileTests {
    /// Every kind of change in one stash.
    private func stashed() async throws -> (TempRepository, Stash, tracked: [String: CommitFileChange], untracked: [String: CommitFileChange]) {
        let repo = try await TempRepository.withFiles()
        try repo.write("old.bin", Data((0..<400).map { UInt8(truncatingIfNeeded: $0 * 7) }))
        try repo.write("latin1.txt", Data([0x63, 0x61, 0x66, 0xE9, 0x0A]))
        // Unlike the others, or git takes another one for the renamed file.
        try repo.write("f2.txt", numbered(20, [1: "second", 2: "file"]))
        try await repo.commitAll("more")
        let fm = FileManager.default
        try repo.edit("f0.txt", line: 5)
        try fm.removeItem(at: repo.url.appendingPathComponent("f1.txt"))
        try await repo.run("mv", "f2.txt", "moved.txt")
        try repo.edit("moved.txt", line: 9)
        try repo.write("old.bin", Data((0..<400).map { UInt8(truncatingIfNeeded: $0 * 11) }))
        try repo.write("latin1.txt", Data([0x63, 0x61, 0x66, 0xE9, 0x73, 0x0A]))
        try repo.write("added.txt", "staged new\n")
        try await repo.run("add", "added.txt")
        try repo.write("dir/new.txt", "new\n")
        try repo.write("empty", "")
        try repo.write("new.bin", Data((0...255).map { UInt8($0) }))
        try repo.write("odd\n:*name", "odd\n")
        try repo.write("run.sh", "#!/bin/sh\n")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.url.appendingPathComponent("run.sh").path)
        try fm.createSymbolicLink(atPath: repo.url.appendingPathComponent("link").path, withDestinationPath: "f0.txt")
        _ = try await repo.repository.stashPush(message: "all")
        let stash = try #require(try await repo.repository.stashes().first)
        let files = try await repo.repository.stashFiles(stash)
        func byPath(_ files: [CommitFileChange]) -> [String: CommitFileChange] { Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0) }) }
        return (repo, stash, byPath(files.tracked), byPath(files.untracked))
    }

    @Test func eachFileComesBackAloneAndGoesAgain() async throws {
        let (repo, stash, tracked, untracked) = try await stashed()
        #expect(Set(tracked.keys) == ["f0.txt", "f1.txt", "moved.txt", "old.bin", "latin1.txt", "added.txt"])
        #expect(Set(untracked.keys) == ["dir/new.txt", "empty", "new.bin", "odd\n:*name", "run.sh", "link"])
        let clean = try await repo.snapshot()
        // What a whole apply brings.
        _ = try await repo.repository.stashApply(stash)
        let all = repo.files()
        try await repo.run("reset", "-q", "--hard")
        try await repo.run("clean", "-fdq")
        #expect(repo.files() == clean.files)

        for (files, commit) in [(tracked, stash.oid), (untracked, GitRepository.untrackedRevision(of: stash))] {
            for (path, file) in files {
                let patch = try await repo.repository.applyStashedFile(file, from: commit)
                var expected = clean.files
                expected[path] = all[path]
                if let from = file.originalPath { expected[from] = nil }
                #expect(repo.files() == expected, "\(path)")
                #expect(try await repo.snapshot().index == clean.index, "\(path)")
                try await repo.repository.undoStashedFile(patch)
                #expect(repo.files() == clean.files, "\(path)")
            }
        }
        #expect(try await repo.repository.stashes().count == 1)
    }

    @Test func otherChangesToTheSameFileStay() async throws {
        let (repo, stash, tracked, _) = try await stashed()
        let file = try #require(tracked["f0.txt"])
        try repo.edit("f0.txt", line: 18, "mine")
        let patch = try await repo.repository.applyStashedFile(file, from: stash.oid)
        #expect(try repo.read("f0.txt").contains("edited\n") && repo.read("f0.txt").contains("mine\n"))
        // Edited on the same line since: the undo leaves it alone.
        try repo.write("f0.txt", try repo.read("f0.txt").replacingOccurrences(of: "edited\n", with: "newer\n"))
        let before = try await repo.snapshot()
        await #expect(throws: StashError.otherChanges) { try await repo.repository.undoStashedFile(patch) }
        #expect(try await repo.snapshot() == before)
    }

    @Test func whatIsInTheWayIsNeverReplaced() async throws {
        let (repo, stash, tracked, untracked) = try await stashed()
        let commit = GitRepository.untrackedRevision(of: stash), fm = FileManager.default
        func refused(_ file: CommitFileChange?, _ commit: String, _ error: StashError, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let file = try #require(file), before = try await repo.snapshot()
            await #expect(throws: error, sourceLocation: sourceLocation) { try await repo.repository.applyStashedFile(file, from: commit) }
            #expect(try await repo.snapshot() == before, sourceLocation: sourceLocation)
        }
        try repo.edit("f0.txt", line: 5, "mine")
        try await refused(tracked["f0.txt"], stash.oid, .otherChanges)
        try fm.removeItem(at: repo.url.appendingPathComponent("f0.txt"))
        try await refused(tracked["f0.txt"], stash.oid, .fileMissing)
        try repo.write("run.sh", "mine\n")
        try await refused(untracked["run.sh"], commit, .nameTaken)
        try repo.write("added.txt", "mine\n")
        try await refused(tracked["added.txt"], stash.oid, .nameTaken)
        // A file, then a link, where the folder should be.
        try repo.write("dir", "mine\n")
        try await refused(untracked["dir/new.txt"], commit, .nameTaken)
        try fm.removeItem(at: repo.url.appendingPathComponent("dir"))
        try fm.createSymbolicLink(atPath: repo.url.appendingPathComponent("dir").path, withDestinationPath: "sub0")
        try await refused(untracked["dir/new.txt"], commit, .nameTaken)
        #expect(!repo.exists("sub0/new.txt"))
    }

    @Test func aFileCommittedMeanwhileIsMergedOrConflicts() async throws {
        let (repo, stash, tracked, _) = try await stashed()
        let file = try #require(tracked["f0.txt"])
        // Beside the stash's line: only the context differs.
        try repo.edit("f0.txt", line: 7, "committed")
        try await repo.commitAll("beside")
        await #expect(throws: StashError.otherChanges) { try await repo.repository.applyStashedFile(file, from: stash.oid) }
        try await repo.repository.applyStashedFile(file, from: stash.oid, merging: true)
        #expect(try repo.read("f0.txt").contains("edited\n") && repo.read("f0.txt").contains("committed\n"))
        #expect(try await repo.porcelain() == " M f0.txt\n")

        try await repo.run("reset", "-q", "--hard")
        try repo.edit("f0.txt", line: 5, "committed too")
        try await repo.commitAll("same line")
        try await repo.repository.applyStashedFile(file, from: stash.oid, merging: true)
        #expect(try await repo.porcelain() == "UU f0.txt\n")
        #expect(try await repo.conflict("f0.txt")?.ours != nil)
        #expect(try await repo.repository.stashes().count == 1)
    }

    /// Line endings and filters on disk differ from what the stash holds.
    @Test func convertedFiles() async throws {
        let repo = try await TempRepository.withFiles(config: ["filter.turn.clean": "tr a-z n-za-m", "filter.turn.smudge": "tr a-z n-za-m"],
                                                      attributes: "*.txt text eol=crlf\nsub0/** filter=turn\n")
        try await repo.run("rm", "-rq", "--cached", ".")
        try await repo.run("reset", "-q", "--hard")
        for path in ["f0.txt", "sub0/g0.txt"] { try repo.write(path, try repo.read(path).replacingOccurrences(of: "line 4", with: "edited")) }
        try repo.write("new.txt", "new\r\n")
        let edited = repo.files()
        _ = try await repo.repository.stashPush(message: "")
        let stash = try #require(try await repo.repository.stashes().first)
        let files = try await repo.repository.stashFiles(stash)
        for file in files.tracked { try await repo.repository.applyStashedFile(file, from: stash.oid) }
        for file in files.untracked { try await repo.repository.applyStashedFile(file, from: GitRepository.untrackedRevision(of: stash)) }
        #expect(repo.files() == edited)
    }

    @Test func aDroppedStashIsPutBackAndNoOtherIsDropped() async throws {
        let repo = try await TempRepository.withFiles()
        for i in 0..<3 {
            try repo.edit("f\(i).txt", line: 1)
            _ = try await repo.repository.stashPush(message: "number \(i)")
        }
        let first = try #require(try await repo.repository.stashes().last)
        #expect(first.message == "On main: number 0")
        // Made elsewhere since the list was read: every position moved.
        try repo.edit("f3.txt", line: 1)
        try await repo.run("stash", "push", "-q", "-m", "elsewhere")
        _ = try await repo.repository.stashDrop(first)
        #expect(try await repo.repository.stashes().map(\.message) == ["On main: elsewhere", "On main: number 2", "On main: number 1"])
        await #expect(throws: StashError.stashNotFound) { try await repo.repository.stashDrop(first) }

        try await repo.repository.stashStore(first)
        let stashes = try await repo.repository.stashes()
        #expect(stashes.count == 4 && stashes[0].oid == first.oid && stashes[0].message == first.message)
        #expect(try await repo.repository.stashFiles(stashes[0]).tracked.map(\.path) == ["f0.txt"])
    }
}
