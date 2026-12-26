import Foundation
import Testing
@testable import SourceDeckCore

/// Settling, reopening and finishing conflicts in real repositories.
@Suite struct ConflictRepositoryTests {
    private let content = numbered(9)

    private func settle(_ repo: TempRepository, _ path: String = "f.txt", _ choice: ConflictChoice = .theirs) async throws {
        let stages = try #require(try await repo.conflict(path))
        let text = try #require(try await repo.text(path))
        _ = try await repo.repository.settleConflict(path: path, stages: stages, contents: text.all(choice))
    }

    // MARK: - Text

    @Test func aSettledFileIsStagedAndCleanOnDisk() async throws {
        let path = "a folder/Cà phê [*].txt"
        let repo = try await TempRepository.merging(path: path, content, numbered(9, [2: "ours"]), numbered(9, [2: "theirs", 8: "clean"]))
        try await settle(repo, path, .oursThenTheirs)
        let expected = numbered(9, [2: "ours\ntheirs", 8: "clean"])
        #expect(try repo.read(path) == expected)
        #expect(try await repo.run("cat-file", "blob", ":0:\(path)") == expected)
        #expect(try await repo.run("diff", "--name-only").isEmpty)
        #expect(try await repo.repository.status().entries.map(\.hasStagedChange) == [true])
    }

    /// Settled as the file already was: nothing left to commit in it, but it
    /// can still be opened again.
    @Test func aFileSettledAsItWasLeavesTheList() async throws {
        let repo = try await TempRepository.merging(content, numbered(9, [2: "ours"]), numbered(9, [2: "theirs"]))
        try await settle(repo, "f.txt", .ours)
        #expect(try await repo.repository.status().entries.isEmpty)
        #expect(try await repo.repository.settledConflicts().keys.sorted() == ["f.txt"])
    }

    /// git writes the file on disk from the settled text, in the form the
    /// repository asks for.
    @Test(arguments: ["autocrlf", "eol", "utf16", "filter"])
    func theFileOnDiskHasTheRepositorysForm(kind: String) async throws {
        let rotate: (String) -> Data = { text in
            Data(text.utf8.map { (65...90).contains($0) ? ($0 - 65 + 13) % 26 + 65 : (97...122).contains($0) ? ($0 - 97 + 13) % 26 + 97 : $0 })
        }
        let crlf: (String) -> Data = { Data($0.replacingOccurrences(of: "\n", with: "\r\n").utf8) }
        let (attributes, config, disk): (String?, [String: String], (String) -> Data) = switch kind {
        case "autocrlf": (nil, ["core.autocrlf": "true"], crlf)
        case "eol": ("*.txt text eol=crlf\n", [:], crlf)
        case "utf16": ("*.txt text working-tree-encoding=UTF-16LE eol=lf\n", [:], { $0.data(using: .utf16LittleEndian)! })
        default: ("*.txt filter=rotate\n", ["filter.rotate.clean": "tr a-zA-Z n-za-mN-ZA-M", "filter.rotate.smudge": "tr a-zA-Z n-za-mN-ZA-M"], rotate)
        }
        let repo = try await TempRepository.merging(attributes: attributes, config: config, disk(content), disk(numbered(9, [2: "ours"])),
                                                    disk(numbered(9, [2: "theirs", 7: "clean"])))
        #expect(try await repo.repository.fileOnDisk("f.txt") == .untouched)
        try await settle(repo, "f.txt", .oursThenTheirs)
        let expected = numbered(9, [2: "ours\ntheirs", 7: "clean"])
        #expect(try repo.data("f.txt") == disk(expected))
        #expect(try await repo.run("cat-file", "blob", ":0:f.txt") == expected)
        #expect(try await repo.run("diff", "--name-only").isEmpty)
    }

    /// git deletes the file before writing it: a filter that fails must not
    /// cost the user the file, nor leave it looking settled.
    @Test func aFilterThatFailsLeavesTheConflictAsItWas() async throws {
        let repo = try await TempRepository.merging(content, numbered(9, [2: "ours"]), numbered(9, [2: "theirs"]))
        let before = try repo.data("f.txt")
        let stages = try #require(try await repo.conflict())
        try repo.write(".git/info/attributes", "f.txt filter=broken\n")
        for (key, value) in ["clean": "cat", "smudge": "false", "required": "true"] { try await repo.run("config", "filter.broken.\(key)", value) }
        await #expect(throws: GitCommandError.self) {
            _ = try await repo.repository.settleConflict(path: "f.txt", stages: stages, contents: Data("x\n".utf8))
        }
        #expect(try repo.data("f.txt") == before)
        #expect(try await repo.conflict() == stages)
    }

    @Test func nothingIsWrittenWhenTheConflictChangedMeanwhile() async throws {
        let repo = try await TempRepository.merging(content, numbered(9, [2: "ours"]), numbered(9, [2: "theirs"]))
        let stages = try #require(try await repo.conflict())
        try repo.write("f.txt", "settled elsewhere\n")
        try await repo.run("add", "f.txt")
        await #expect(throws: ConflictError.changedMeanwhile("f.txt")) {
            _ = try await repo.repository.settleConflict(path: "f.txt", stages: stages, contents: Data("x\n".utf8))
        }
        #expect(try repo.read("f.txt") == "settled elsewhere\n")
    }

    /// Changes of the executable bit survive, whichever side made them.
    @Test(arguments: [true, false])
    func anExecutableStaysOne(onOurs: Bool) async throws {
        func edit(_ line: String, _ executable: Bool) -> TempRepository.Edit {
            { repo in
                try repo.write("f.txt", numbered(9, [2: line]))
                if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.url.appendingPathComponent("f.txt").path) }
            }
        }
        let repo = try await TempRepository.merging(base: { try $0.write("f.txt", numbered(9)) }, ours: edit("ours", onOurs), theirs: edit("theirs", !onOurs))
        try await settle(repo)
        #expect(try await repo.run("ls-files", "-s", "f.txt").hasPrefix("100755"))
        #expect(FileManager.default.isExecutableFile(atPath: repo.url.appendingPathComponent("f.txt").path))
    }

    @Test func aSettledFileOpensAgain() async throws {
        let repo = try await TempRepository.merging(content, numbered(9, [2: "ours"]), numbered(9, [2: "theirs"]))
        let stages = try #require(try await repo.conflict())
        try await settle(repo)
        #expect(try await repo.repository.settledConflicts() == ["f.txt": stages])
        _ = try await repo.repository.reopenConflict("f.txt", stages: stages)
        #expect(try await repo.conflict() == stages)
        #expect(try await repo.repository.hasConflictMarkers("f.txt"))
        #expect(try await repo.repository.settledConflicts().isEmpty)
    }

    /// Settled in an editor: the file on disk is what gets staged.
    @Test func theFileAsItIsCanBeUsed() async throws {
        let repo = try await TempRepository.merging(content, numbered(9, [2: "ours"]), numbered(9, [2: "theirs"]))
        try repo.write("f.txt", numbered(9, [2: "by hand"]))
        _ = try await repo.repository.markSettled("f.txt")
        #expect(try await repo.run("show", ":f.txt") == numbered(9, [2: "by hand"]))
        #expect(try await repo.conflict() == nil)
    }

    // MARK: - Whole files

    private func deletedAndChanged() async throws -> TempRepository {
        try await TempRepository.merging(base: { repo in
            try repo.write("f.txt", content)
            try repo.write("g.txt", "another file\n")
        }, ours: { repo in
            try await repo.run("rm", "-q", "f.txt")
            try repo.write("g.txt", "another file\nours\n")
        }, theirs: { repo in
            try repo.write("f.txt", content + "theirs\n")
            try await repo.run("rm", "-q", "g.txt")
        })
    }

    @Test func deletedOnOneSideAndChangedOnTheOther() async throws {
        let repo = try await deletedAndChanged()
        #expect(try await repo.reason("f.txt") == .deleted(.ours))
        #expect(try await repo.reason("g.txt") == .deleted(.theirs))
        let (f, g) = (try #require(try await repo.conflict("f.txt")), try #require(try await repo.conflict("g.txt")))
        let diff = try await repo.repository.conflictDiff(from: try #require(f.base), to: try #require(f.theirs), path: "f.txt")
        #expect(diff?.lineCounts == LineCounts(added: 1, removed: 0))
        _ = try await repo.repository.settleConflict(path: "f.txt", stages: f, keeping: .ours)
        _ = try await repo.repository.settleConflict(path: "g.txt", stages: g, keeping: .ours)
        #expect(!repo.exists("f.txt") && repo.exists("g.txt"))
        #expect(try await repo.repository.status().entries.isEmpty)
        // Neither has both sides, which `git checkout -m` needs.
        for (path, stages) in try await repo.repository.settledConflicts() {
            _ = try await repo.repository.reopenConflict(path, stages: stages)
        }
        #expect(try await repo.conflict("f.txt") == f)
        #expect(try await repo.conflict("g.txt") == g)
        #expect(try repo.read("f.txt") == content + "theirs\n")
        _ = try await repo.repository.settleConflict(path: "f.txt", stages: f, keeping: .theirs)
        _ = try await repo.repository.settleConflict(path: "g.txt", stages: g, keeping: .theirs)
        #expect(try await repo.porcelain() == "A  f.txt\nD  g.txt\n")
    }

    @Test(arguments: ["zero byte", "utf-16", "binary", "-merge"])
    func filesGitDoesNotMergeAsText(kind: String) async throws {
        func bytes(_ word: String) -> Data {
            switch kind {
            case "zero byte": Data("a\u{0}\(word)".utf8)
            case "utf-16": "one\n\(word)\n".data(using: .utf16)!
            default: Data("one\n\(word)\n".utf8)
            }
        }
        let attributes = kind == "binary" ? "*.dat merge=binary\n" : kind == "-merge" ? "*.dat -merge\n" : nil
        let repo = try await TempRepository.merging(path: "f.dat", attributes: attributes, bytes("base"), bytes("ours"), bytes("theirs"))
        #expect(try await repo.reason("f.dat") == .binary)
        let stages = try #require(try await repo.conflict("f.dat"))
        _ = try await repo.repository.settleConflict(path: "f.dat", stages: stages, keeping: .theirs)
        #expect(try repo.data("f.dat") == bytes("theirs"))
        _ = try await repo.repository.reopenConflict("f.dat", stages: stages)
        _ = try await repo.repository.settleConflict(path: "f.dat", stages: stages, keeping: .ours, other: .theirs)
        #expect(try repo.data("f.dat") == bytes("ours"))
        #expect(try repo.data("f (other).dat") == bytes("theirs"))
        #expect(try await repo.porcelain() == "A  \"f (other).dat\"\n")
    }

    /// The names taken: by a file on disk, by one git tracks that isn't
    /// there, and by a link to nowhere. A failure puts everything back.
    @Test func bothFilesAreKeptUnderAFreeName() async throws {
        let repo = try await TempRepository.merging(path: "f.dat", Data("a\u{0}base".utf8), Data("a\u{0}ours".utf8), Data("a\u{0}theirs".utf8))
        try repo.write("f (other).dat", "tracked")
        try await repo.run("add", "f (other).dat")
        try FileManager.default.removeItem(at: repo.url.appendingPathComponent("f (other).dat"))
        try FileManager.default.createSymbolicLink(atPath: repo.url.appendingPathComponent("f (other 2).dat").path, withDestinationPath: "nowhere")
        let stages = try #require(try await repo.conflict("f.dat"))
        _ = try await repo.repository.settleConflict(path: "f.dat", stages: stages, keeping: .ours, other: .theirs)
        #expect(try repo.data("f (other 3).dat") == Data("a\u{0}theirs".utf8) && repo.data("f.dat") == Data("a\u{0}ours".utf8))
        #expect(try await repo.run("show", ":f (other).dat") == "tracked")
    }

    @Test func keepingBothPutsEverythingBackWhenAFilterFails() async throws {
        let repo = try await TempRepository.merging(path: "f.dat", Data("a\u{0}base".utf8), Data("a\u{0}ours".utf8), Data("a\u{0}theirs".utf8))
        try await repo.run("config", "filter.broken.smudge", "false")
        try await repo.run("config", "filter.broken.required", "true")
        try repo.write(".git/info/attributes", "f.dat filter=broken\n")
        let stages = try #require(try await repo.conflict("f.dat"))
        let before = try repo.data("f.dat")
        await #expect(throws: GitCommandError.self) {
            _ = try await repo.repository.settleConflict(path: "f.dat", stages: stages, keeping: .ours, other: .theirs)
        }
        #expect(try await repo.conflict("f.dat") == stages && repo.data("f.dat") == before && !repo.exists("f (other).dat"))
        #expect(try await repo.run("ls-files", "f (other).dat").isEmpty)
    }

    /// Outside the folders checked out, `git add` and `git rm` refuse.
    @Test(arguments: [true, false])
    func aConflictOutsideASparseCheckout(deletes: Bool) async throws {
        let repo = try await TempRepository.merging(base: { try $0.write("far/f.txt", "base\n"); try $0.write("near/a.txt", "a\n") },
                                                    ours: { try await $0.run("rm", "-q", "far/f.txt") }, theirs: { try $0.write("far/f.txt", "theirs\n") })
        try await repo.run("config", "core.sparseCheckout", "true")
        try repo.write(".git/info/sparse-checkout", "/near/\n")
        let stages = try #require(try await repo.conflict("far/f.txt"))
        if deletes {
            _ = try await repo.repository.settleConflict(path: "far/f.txt", stages: stages, keeping: .ours)
        } else {
            _ = try await repo.repository.markSettled("far/f.txt")
        }
        #expect(try await !repo.repository.status().hasConflicts)
        #expect(try await repo.run("ls-files", "far/f.txt").isEmpty == deletes)
    }

    @Test func onlyOneSideMadeItExecutable() async throws {
        let repo = try await TempRepository.merging(base: { _ in }, ours: { repo in
            try repo.write("run.sh", "echo\n")
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.url.appendingPathComponent("run.sh").path)
        }, theirs: { try $0.write("run.sh", "echo\n") })
        #expect(try await repo.reason("run.sh") == .mode)
        let stages = try #require(try await repo.conflict("run.sh"))
        _ = try await repo.repository.settleConflict(path: "run.sh", stages: stages, keeping: .theirs)
        #expect(try await repo.run("ls-files", "-s", "run.sh").hasPrefix("100644"))
    }

    /// git moved one of them aside: each is kept or not on its own.
    @Test func aFileWhereTheOtherSideHasAFolder() async throws {
        let repo = try await TempRepository.merging(base: { _ in }, ours: { try $0.write("p", "file\n") }, theirs: { try $0.write("p/q", "in a folder\n") })
        #expect(try await repo.reason("p~HEAD") == .single(.ours))
        let stages = try #require(try await repo.conflict("p~HEAD"))
        _ = try await repo.repository.settleConflict(path: "p~HEAD", stages: stages, keeping: .ours)
        #expect(try await repo.porcelain().contains("p~HEAD"))
        _ = try await repo.repository.reopenConflict("p~HEAD", stages: stages)
        _ = try await repo.repository.settleConflict(path: "p~HEAD", stages: stages, keeping: .theirs)
        #expect(!repo.exists("p~HEAD"))
        #expect(try await !repo.repository.status().hasConflicts)
    }

    @Test func aSubmodule() async throws {
        let repo = try await TempRepository()
        let oids = ["1", "2", "3"].map { String(repeating: $0, count: 40) }
        let index = zip(1...3, oids).map { "160000 \($1) \($0)\tsub\n" }.joined()
        _ = try await repo.git.run(["update-index", "--index-info"], in: repo.url, stdin: Data(index.utf8))
        #expect(try await repo.reason("sub") == .submodule)
    }

    // MARK: - Without a note of what was going on

    /// `merge --squash` and `cherry-pick -n` leave none: never the stash's
    /// labels, which are the other way round, not even with one in the list.
    @Test(arguments: [["merge", "--squash", "topic"], ["cherry-pick", "-n", "topic"]])
    func anUnnamedMergeIsNotAStash(arguments: [String]) async throws {
        let repo = try await TempRepository()
        try repo.write("f.txt", content)
        try repo.write("g.txt", "g\n")
        try await repo.commitAll("base")
        try await repo.run("switch", "-q", "-c", "topic")
        try repo.write("f.txt", numbered(9, [2: "topic"]))
        try await repo.commitAll("topic")
        try await repo.run("switch", "-q", "main")
        try repo.write("f.txt", numbered(9, [2: "main"]))
        try await repo.commitAll("main")
        try repo.write("g.txt", "put aside\n")
        try await repo.run("stash", "-q")
        _ = try await repo.git.run(arguments, in: repo.url)
        #expect(try await repo.repository.status().hasConflicts)
        let sides = try await repo.repository.conflictSides(branch: "main")
        #expect(sides.operation == .merge(fromRemote: false) && sides.mine == .ours && sides.mineName == "main")
    }

    @Test func patchesGoOnWithAm() async throws {
        let repo = try await TempRepository()
        try repo.write("f.txt", content)
        try await repo.commitAll("base")
        try await repo.run("switch", "-q", "-c", "topic")
        try repo.write("f.txt", numbered(9, [2: "patched"]))
        try await repo.commitAll("The patch")
        try await repo.run("format-patch", "-q", "-1", "-o", ".git/patches")
        try await repo.run("switch", "-q", "main")
        try repo.write("f.txt", numbered(9, [2: "main"]))
        try await repo.commitAll("main")
        let patch = try #require(try FileManager.default.contentsOfDirectory(atPath: repo.url.appendingPathComponent(".git/patches").path).first)
        _ = try await repo.git.run(["am", "-3", ".git/patches/\(patch)"], in: repo.url)
        #expect(try await repo.repository.status().state == .applying)
        #expect(try await repo.repository.conflictSides(branch: "main").mine == .ours)
        try await settle(repo)
        _ = try await repo.repository.continueInProgress()
        #expect(try await repo.repository.status().state == .normal)
        #expect(try await repo.run("log", "-1", "--format=%s") == "The patch\n")
    }

    // MARK: - Renames

    private func renamed(_ names: [String], clashing: Bool) async throws -> TempRepository {
        func body(_ name: String, _ changes: [Int: String]) -> String { (1...12).map { (changes[$0] ?? "\(name) \($0)") + "\n" }.joined() }
        func rename(_ side: String, _ line: Int) -> TempRepository.Edit {
            { repo in
                for name in names {
                    try await repo.run("mv", name, "\(name)-\(side)")
                    try repo.write("\(name)-\(side)", body(name, [line: side]))
                }
            }
        }
        return try await TempRepository.merging(base: { repo in for name in names { try repo.write(name, body(name, [:])) } },
                                                ours: rename("ours", 3), theirs: rename("theirs", clashing ? 3 : 9))
    }

    @Test func aFileRenamedTwiceKeepsOneName() async throws {
        let repo = try await renamed(["a"], clashing: false)
        let sides = try await repo.repository.conflictSides(branch: "main")
        let renames = try await repo.repository.renameConflicts(try await repo.repository.status().entries, sides: sides)
        #expect(renames == [RenameConflict(base: "a", ours: "a-ours", theirs: "a-theirs")])
        _ = try await repo.repository.settleRename(renames[0], sides: sides, keeping: .theirs)
        #expect(!repo.exists("a-ours") && !repo.exists("a"))
        // Both sides' changes are in it.
        #expect(try repo.read("a-theirs").contains("ours\n") && repo.read("a-theirs").contains("theirs\n"))
        #expect(try await repo.porcelain() == "R  a-ours -> a-theirs\n")
    }

    @Test func aFileRenamedTwiceKeepsBothNames() async throws {
        let repo = try await renamed(["a"], clashing: false)
        let sides = try await repo.repository.conflictSides(branch: "main")
        let renames = try await repo.repository.renameConflicts(try await repo.repository.status().entries, sides: sides)
        _ = try await repo.repository.settleRename(renames[0], sides: sides, keeping: nil)
        #expect(try repo.data("a-ours") == repo.data("a-theirs"))
        #expect(try await !repo.repository.status().hasConflicts)
    }

    /// git stages the file with markers in it and calls it settled; the
    /// lines still have to be.
    @Test func aRenameWithTheSameLinesChangedIsATextConflictUnderTheNewName() async throws {
        let repo = try await renamed(["a"], clashing: true)
        let sides = try await repo.repository.conflictSides(branch: "main")
        let renames = try await repo.repository.renameConflicts(try await repo.repository.status().entries, sides: sides)
        _ = try await repo.repository.settleRename(renames[0], sides: sides, keeping: .ours)
        let text = try #require(try await repo.text("a-ours"))
        #expect(text.regions.map(\.ours) == [Data("ours\n".utf8)] && text.regions.map(\.theirs) == [Data("theirs\n".utf8)])
        #expect(try await repo.repository.status().entries.count(where: \.isConflict) == 1)
        try await settle(repo, "a-ours", .ours)
        #expect(try await repo.repository.status().entries.isEmpty)
    }

    /// The stash has the originals, found through the list.
    @Test func aStashThatRenamedAFileTheBranchRenamedToo() async throws {
        func body(_ line: String) -> String { numbered(12, [3: line]) }
        let repo = try await TempRepository()
        try repo.write("a", numbered(12))
        try await repo.commitAll("base")
        try await repo.run("mv", "a", "a-stash")
        try repo.write("a-stash", body("stashed"))
        try await repo.run("add", "-A")
        try await repo.run("stash", "-q")
        try await repo.run("mv", "a", "a-main")
        try repo.write("a-main", body("now"))
        try await repo.commitAll("now")
        _ = try await repo.git.run(["stash", "apply"], in: repo.url)
        let sides = try await repo.repository.conflictSides(branch: "main")
        let renames = try await repo.repository.renameConflicts(try await repo.repository.status().entries, sides: sides)
        #expect(sides.operation == .stash && renames.count == 1)
        // With the stash gone the originals can't be told: never staged with
        // markers in them, whichever way it is asked.
        let blind = ConflictSides(operation: .stash, otherName: "main", mineName: nil, baseRevision: nil, otherRevision: nil)
        let before = try repo.read("a-main")
        _ = try await repo.repository.settleRename(renames[0], sides: blind, keeping: .ours)
        #expect(try await repo.repository.status().entries.filter(\.isConflict).map(\.path) == ["a-main"])
        #expect(try repo.read("a-main") == before && before.contains("<<<<<<<") && !repo.exists("a-stash"))
        let stages = try #require(try await repo.conflict("a-main"))
        await #expect(throws: ConflictError.markersInside("a-main")) {
            _ = try await repo.repository.settleConflict(path: "a-main", stages: stages, keeping: .ours)
        }
        try repo.write("a-main", body("by hand"))
        _ = try await repo.repository.markSettled("a-main")
        #expect(try await repo.porcelain() == "M  a-main\n")
    }

    @Test func aStashedRenameIsATextConflictUnderTheNewName() async throws {
        let repo = try await TempRepository()
        try repo.write("a", numbered(12))
        try await repo.commitAll("base")
        try await repo.run("mv", "a", "a-stash")
        try repo.write("a-stash", numbered(12, [3: "stashed"]))
        try await repo.run("add", "-A")
        try await repo.run("stash", "-q")
        try await repo.run("mv", "a", "a-main")
        try repo.write("a-main", numbered(12, [3: "now"]))
        try await repo.commitAll("now")
        _ = try await repo.git.run(["stash", "apply"], in: repo.url)
        let sides = try await repo.repository.conflictSides(branch: "main")
        let renames = try await repo.repository.renameConflicts(try await repo.repository.status().entries, sides: sides)
        _ = try await repo.repository.settleRename(try #require(renames.first), sides: sides, keeping: .theirs)
        let region = try #require(try await repo.text("a-stash")?.regions.first)
        #expect(region[sides.mine] == Data("stashed\n".utf8) && region[sides.other] == Data("now\n".utf8))
    }

    @Test func severalRenamesAreMatched() async throws {
        let repo = try await renamed(["a", "b"], clashing: false)
        let sides = try await repo.repository.conflictSides(branch: "main")
        let renames = try await repo.repository.renameConflicts(try await repo.repository.status().entries, sides: sides)
        #expect(renames == [RenameConflict(base: "a", ours: "a-ours", theirs: "a-theirs"), RenameConflict(base: "b", ours: "b-ours", theirs: "b-theirs")])
    }

    // MARK: - Whose side is whose

    @Test func aMergeOfALocalBranch() async throws {
        let repo = try await TempRepository.merging(content, numbered(9, [2: "ours"]), numbered(9, [2: "theirs"]))
        let sides = try await repo.repository.conflictSides(branch: "main")
        #expect(sides.operation == .merge(fromRemote: false) && sides.mine == .ours)
        #expect(sides.otherName == "topic" && sides.mineName == "main")
        #expect(try await repo.repository.status().state.continueArguments == nil)
    }

    /// A clone behind and ahead of its remote, changing the same line.
    private func diverged(commits: Int = 1) async throws -> (TempRepository, TempRepository) {
        let remote = try await TempRepository(bare: true)
        let seed = try await TempRepository()
        try seed.write("f.txt", content)
        try seed.write("g.txt", content)
        try await seed.commitAll("base")
        try await seed.run("remote", "add", "origin", remote.url.path)
        try await seed.run("push", "-q", "-u", "origin", "main")
        let repo = try await TempRepository(cloning: remote)
        try seed.write("f.txt", numbered(9, [2: "remote"]))
        try seed.write("g.txt", numbered(9, [2: "remote"]))
        try await seed.commitAll("Change on the server")
        try await seed.run("push", "-q")
        for (index, path) in ["f.txt", "g.txt"].prefix(commits).enumerated() {
            try repo.write(path, numbered(9, [2: "mine"]))
            try await repo.commitAll("My change \(index + 1)")
        }
        return (repo, remote)
    }

    @Test func aMergeOfTheRemotesBranch() async throws {
        let (repo, remote) = try await diverged()
        try await repo.run("fetch", "-q")
        _ = try? await repo.repository.merge("origin/main", fastForward: false)
        let sides = try await repo.repository.conflictSides(branch: "main")
        #expect(sides.operation == .merge(fromRemote: true) && sides.otherName == "origin/main")
        // From `git pull`, whose message names the address instead.
        try await repo.run("merge", "--abort")
        _ = try await repo.git.run(["pull", "-q", "--no-rebase"], in: repo.url)
        let pulled = try await repo.repository.conflictSides(branch: "main")
        #expect(pulled.operation == .merge(fromRemote: true) && pulled.otherName == "origin/main")
        withExtendedLifetime(remote) {}
    }

    /// The sides are swapped: git's "ours" is the remote. Two commits stop
    /// one after the other, and the rebase goes on to the end.
    @Test(arguments: [false, true])
    func aRebaseStopsTwiceAndEnds(apply: Bool) async throws {
        let (repo, remote) = try await diverged(commits: 2)
        if apply {
            try await repo.run("fetch", "-q")
            _ = try await repo.git.run(["rebase", "--apply", "origin/main"], in: repo.url)
        } else {
            await #expect(throws: GitCommandError.self) { _ = try await repo.repository.pull(mode: .rebase) }
        }
        var status = try await repo.repository.status()
        #expect(status.state == .rebasing && status.rebaseProgress == RebaseProgress(step: 1, total: 2))
        var sides = try await repo.repository.conflictSides(branch: status.head.branch)
        #expect(sides.mine == .theirs && sides.operation == .rebase(ontoRemote: true, replayed: 0))
        #expect(sides.otherName == "origin/main" && sides.mineName?.hasSuffix(" My change 1") == true)
        let text = try #require(try await repo.text())
        #expect(text.regions[0][sides.mine] == Data("mine\n".utf8) && text.regions[0][sides.other] == Data("remote\n".utf8))

        try await settle(repo, "f.txt", .theirs)
        // Stops at the next commit, which git reports as a failure.
        await #expect(throws: GitCommandError.self) { _ = try await repo.repository.continueInProgress() }
        status = try await repo.repository.status()
        #expect(status.rebaseProgress == RebaseProgress(step: 2, total: 2))
        sides = try await repo.repository.conflictSides(branch: nil)
        #expect(sides.operation == .rebase(ontoRemote: true, replayed: 1) && sides.mineName?.hasSuffix(" My change 2") == true)
        // What was settled for the commit before can't be opened any more.
        #expect(try await repo.repository.settledConflicts().isEmpty)
        try await settle(repo, "g.txt", .oursThenTheirs)
        _ = try await repo.repository.continueInProgress()
        status = try await repo.repository.status()
        #expect(status.state == .normal && status.head.branch == "main" && status.isClean && status.head.ahead == 2)
        #expect(try repo.read("g.txt") == numbered(9, [2: "remote\nmine"]))
        #expect(try await repo.run("log", "--format=%s", "-2") == "My change 2\nMy change 1\n")
        withExtendedLifetime(remote) {}
    }

    @Test func aCherryPickAndARevert() async throws {
        let repo = try await TempRepository()
        try repo.write("f.txt", content)
        try await repo.commitAll("base")
        try await repo.run("switch", "-q", "-c", "topic")
        try repo.write("f.txt", numbered(9, [2: "picked"]))
        try await repo.commitAll("Picked commit")
        try await repo.run("switch", "-q", "main")
        try repo.write("f.txt", numbered(9, [2: "main"]))
        try await repo.commitAll("main")
        _ = try await repo.git.run(["cherry-pick", "topic"], in: repo.url)
        var sides = try await repo.repository.conflictSides(branch: "main")
        #expect(sides.operation == .cherryPick && sides.mine == .ours && sides.mineName == "main")
        #expect(sides.otherName?.hasSuffix(" Picked commit") == true)
        try await settle(repo)
        _ = try await repo.repository.commit("+ Update +\n - Pick")
        #expect(try await repo.repository.status().state == .normal)

        try repo.write("f.txt", numbered(9, [2: "later"]))
        try await repo.commitAll("later")
        _ = try await repo.git.run(["revert", "--no-commit", "HEAD~1"], in: repo.url)
        sides = try await repo.repository.conflictSides(branch: "main")
        #expect(sides.operation == .revert && sides.mine == .ours && sides.otherName?.hasSuffix(" Pick") == true)
        // The other side is the file without that commit.
        #expect(try await repo.text()?.regions.first?.theirs == Data("main\n".utf8))
    }

    @Test func aStashLeavesConflictsAndStaysInTheList() async throws {
        let repo = try await TempRepository()
        try repo.write("f.txt", content)
        try await repo.commitAll("base")
        try repo.write("f.txt", numbered(9, [2: "stashed"]))
        try await repo.run("stash", "-q")
        try repo.write("f.txt", numbered(9, [2: "now"]))
        try await repo.commitAll("now")
        _ = try await repo.git.run(["stash", "pop"], in: repo.url)
        let status = try await repo.repository.status()
        #expect(status.state == .normal && status.hasConflicts)
        let sides = try await repo.repository.conflictSides(branch: "main")
        #expect(sides.operation == .stash && sides.mine == .theirs)
        #expect(try await repo.text()?.regions.first?[sides.mine] == Data("stashed\n".utf8))
        try await settle(repo)
        #expect(try await repo.repository.stashes().count == 1)
        #expect(try await repo.porcelain() == "M  f.txt\n")
    }

    /// Both sides changed them, in different places: git's work, worth a look.
    @Test func filesGitPutTogetherByItself() async throws {
        let repo = try await TempRepository.merging(base: { repo in
            for path in ["f.txt", "both.txt", "one.txt"] { try repo.write(path, content) }
        }, ours: { repo in
            try repo.write("f.txt", numbered(9, [2: "ours"]))
            try repo.write("both.txt", numbered(9, [2: "ours"]))
        }, theirs: { repo in
            try repo.write("f.txt", numbered(9, [2: "theirs"]))
            try repo.write("both.txt", numbered(9, [8: "theirs"]))
            try repo.write("one.txt", numbered(9, [8: "theirs"]))
        })
        let sides = try await repo.repository.conflictSides(branch: "main")
        #expect(try await repo.repository.filesMergedByGit(sides) == ["f.txt", "both.txt"])
    }
}
