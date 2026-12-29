import Foundation
import Testing
@testable import SourceDeckCore

@Suite struct LineStashTests {
    private func hunks(_ repo: TempRepository, _ path: String = "f0.txt") async throws -> DiffFile {
        try #require(try await repo.repository.diff(path: path, area: .unstaged))
    }

    /// `git show <revision>:<path>`
    private func text(_ repo: TempRepository, _ revision: String, _ path: String = "f0.txt") async throws -> String {
        try await repo.run("show", "\(revision):\(path)")
    }

    @Test func aHunkGoesAndComesBack() async throws {
        let repo = try await TempRepository.withFiles()
        try repo.edit("f0.txt", line: 2, "first")
        try repo.edit("f0.txt", line: 15, "second")
        try await repo.mixOthers()
        let before = try await repo.snapshot(), file = try await hunks(repo)
        #expect(file.hunks.count == 2)

        let stash = try await repo.repository.stashLines(of: file, hunk: 1)
        #expect(stash.name == "f0.txt:15")
        #expect(try repo.read("f0.txt") == numbered(20).replacing("line 2\n", with: "first\n"))
        #expect(try await text(repo, "stash@{0}") == numbered(20).replacing("line 15\n", with: "second\n"))
        #expect(try await repo.stashedPaths(stash.oid) == ["f0.txt"])
        let list = try await repo.repository.stashes()
        #expect(list.map(\.message) == ["On main: f0.txt:15"] && list.first?.oid == stash.oid)
        #expect(try await repo.snapshot().index == before.index)

        try await repo.repository.undoStash(stash)
        #expect(try await repo.snapshot() == before)
        #expect(try await repo.repository.stashes().isEmpty)
    }

    /// Where `git stash push --staged` fails and leaves a stash behind.
    @Test func oneOfTwoLinesNextToEachOther() async throws {
        let repo = try await TempRepository.withFiles()
        try repo.edit("f0.txt", line: 8, "eight")
        try repo.edit("f0.txt", line: 9, "nine")
        let before = try await repo.snapshot(), file = try await hunks(repo), lines = file.hunks[0].lines
        let chosen = Set(lines.indices.filter { ["line 9", "nine"].contains(lines[$0].text) })
        let stash = try await repo.repository.stashLines(of: file, hunk: 0, lines: chosen, message: "later")
        #expect(stash.name == "later")
        #expect(try repo.read("f0.txt") == numbered(20).replacing("line 8\n", with: "eight\n"))
        #expect(try await text(repo, stash.oid) == numbered(20).replacing("line 9\n", with: "nine\n"))
        try await repo.repository.undoStash(stash)
        #expect(try await repo.snapshot() == before)
    }

    /// Popped on a clean file, as from Terminal: the lines come back unstaged.
    @Test func gitTakesItForAStashOfItsOwn() async throws {
        let repo = try await TempRepository.withFiles()
        try repo.edit("f0.txt", line: 5)
        _ = try await repo.repository.stashLines(of: try await hunks(repo), hunk: 0)
        #expect(try await repo.run("status", "--porcelain").isEmpty)
        try await repo.run("stash", "pop", "--index")
        #expect(try await repo.run("status", "--porcelain") == " M f0.txt\n")
    }

    /// Staged lines above, as many as one of the equal blocks below has: a
    /// patch alone would fit the block after the right one.
    @Test func besideStagedChangesOfTheSameFile() async throws {
        let repo = try await TempRepository.withFiles()
        let block = "a\nb\nc\nd\ne\nf\ng\nh\n", other = block.replacing("d\n", with: "D\n")
        try repo.write("f0.txt", block + block + block)
        try await repo.commitAll("blocks")
        try repo.write("f0.txt", numbered(8) + block + block + block)
        try await repo.run("add", "f0.txt")
        try repo.write("f0.txt", numbered(8) + block + other + block)
        let before = try await repo.snapshot()
        let stash = try await repo.repository.stashLines(of: try await hunks(repo), hunk: 0)
        #expect(try await repo.snapshot().index == before.index)
        #expect(try repo.read("f0.txt") == numbered(8) + block + block + block)
        #expect(try await text(repo, stash.oid) == block + other + block)
        try await repo.repository.undoStash(stash)
        #expect(try await repo.snapshot() == before)
    }

    @Test func whatCannotBeStashedChangesNothing() async throws {
        let repo = try await TempRepository.withFiles()
        // A staged line, edited again.
        try repo.edit("f0.txt", line: 5, "staged")
        try await repo.run("add", "f0.txt")
        try repo.write("f0.txt", try repo.read("f0.txt").replacing("staged\n", with: "again\n"))
        var before = try await repo.snapshot()
        await #expect(throws: StashError.linesOnStagedChanges) { try await repo.repository.stashLines(of: try await hunks(repo), hunk: 0) }
        #expect(try await repo.snapshot() == before)

        // A staged line taken back: the commit never had it.
        try repo.edit("f2.txt", line: 5, "staged")
        try await repo.run("add", "f2.txt")
        try repo.write("f2.txt", numbered(20))
        before = try await repo.snapshot()
        await #expect(throws: StashError.linesOnStagedChanges) { try await repo.repository.stashLines(of: try await hunks(repo, "f2.txt"), hunk: 0) }
        #expect(try await repo.snapshot() == before)

        // A file that is new.
        try repo.write("new.txt", numbered(9))
        try await repo.run("add", "new.txt")
        try repo.edit("new.txt", line: 4)
        before = try await repo.snapshot()
        await #expect(throws: StashError.linesOnStagedChanges) { try await repo.repository.stashLines(of: try await hunks(repo, "new.txt"), hunk: 0) }
        #expect(try await repo.snapshot() == before)

        // Edited after the diff was read, and gone.
        try repo.edit("f1.txt", line: 5, "seen")
        let seen = try await hunks(repo, "f1.txt")
        try repo.write("f1.txt", try repo.read("f1.txt").replacing("seen\n", with: "newer\n"))
        before = try await repo.snapshot()
        await #expect(throws: StashError.otherChanges) { try await repo.repository.stashLines(of: seen, hunk: 0) }
        #expect(try await repo.snapshot() == before)
        try FileManager.default.removeItem(at: repo.url.appendingPathComponent("f1.txt"))
        await #expect(throws: StashError.fileMissing) { try await repo.repository.stashLines(of: seen, hunk: 0) }
        #expect(try await repo.repository.stashes().isEmpty)

        let empty = try await TempRepository()
        try empty.write("a.txt", "one\n")
        try await empty.run("add", "a.txt")
        try empty.write("a.txt", "two\n")
        await #expect(throws: StashPlan.Block.noCommit) { try await empty.repository.stashLines(of: try await hunks(empty, "a.txt"), hunk: 0) }
    }

    /// The working copy can't be written: the stash is kept, and says so.
    @Test func aFolderThatCannotBeWrittenKeepsBoth() async throws {
        let repo = try await TempRepository.withFiles()
        try repo.edit("sub0/g0.txt", line: 5)
        let before = try await repo.snapshot(), folder = repo.url.appendingPathComponent("sub0").path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        do {
            _ = try await repo.repository.stashLines(of: try await hunks(repo, "sub0/g0.txt"), hunk: 0)
            Issue.record("it was stashed")
        } catch StashError.stillInWorkingCopy(let name, let files, _) {
            #expect(name == "g0.txt:5" && files == ["sub0/g0.txt"])
        }
        #expect(try await repo.snapshot() == before)
        #expect(try await repo.repository.stashes().count == 1)
    }

    @Test func undoOverNewerEditsIsRefusedAndKeepsTheStash() async throws {
        let repo = try await TempRepository.withFiles()
        try repo.edit("f0.txt", line: 5)
        let stash = try await repo.repository.stashLines(of: try await hunks(repo), hunk: 0)
        try repo.edit("f0.txt", line: 6, "newer")
        let before = try await repo.snapshot()
        await #expect(throws: StashError.otherChanges) { try await repo.repository.undoStash(stash) }
        #expect(try await repo.snapshot() == before)
        #expect(try await repo.repository.stashes().count == 1)
        try await repo.run("stash", "drop")
        await #expect(throws: StashError.stashNotFound) { try await repo.repository.undoStash(stash) }
        #expect(try await repo.snapshot() == before)
    }

    @Test(arguments: ["*.txt text eol=crlf\n", "*.txt filter=turn\n", "f0.txt working-tree-encoding=UTF-16LE-BOM text\n"])
    func lineEndingsFiltersAndEncodings(attributes: String) async throws {
        let repo = try await TempRepository.withFiles(config: ["filter.turn.clean": "tr a-z n-za-m", "filter.turn.smudge": "tr a-z n-za-m", "filter.turn.required": "true"])
        let encoding: String.Encoding = attributes.contains("UTF-16") ? .utf16LittleEndian : .utf8
        try repo.write(".gitattributes", attributes)
        if encoding != .utf8 { try repo.write("f0.txt", Data([0xFF, 0xFE]) + numbered(20).data(using: encoding)!) }
        try await repo.commitAll("attributes")
        try await repo.run("rm", "-rq", "--cached", ".")
        try await repo.run("reset", "-q", "--hard")
        let text = String(data: try repo.data("f0.txt"), encoding: encoding)!
        try repo.write("f0.txt", text.replacingOccurrences(of: "line 5", with: "edited").data(using: encoding)!)
        let before = try await repo.snapshot()
        let stash = try await repo.repository.stashLines(of: try await hunks(repo), hunk: 0)
        #expect(try await repo.run("status", "--porcelain").isEmpty)
        #expect(String(data: try repo.data("f0.txt"), encoding: encoding) == text)
        try await repo.repository.undoStash(stash)
        #expect(try await repo.snapshot() == before)
    }

    /// Every commit is to be signed, by a program that isn't there. A stash
    /// isn't signed, by git or here.
    @Test func signingDoesNotStandInTheWay() async throws {
        let repo = try await TempRepository.withFiles()
        for (name, value) in [("commit.gpgsign", "true"), ("gpg.program", "no-such-program")] { try await repo.run("config", name, value) }
        try repo.edit("f0.txt", line: 5)
        _ = try await repo.repository.stashLines(of: try await hunks(repo), hunk: 0)
        #expect(try await repo.run("status", "--porcelain").isEmpty)
    }

    // MARK: - Random

    /// Lines that repeat, some staged in the same file: what is chosen goes
    /// and nothing else, it is all in the stash, undoing it gives everything
    /// back, and what can't be done changes nothing.
    @Test func theChosenLinesAndNothingElse() async throws {
        let base = try await TempRepository()
        for name in ["a.txt", "d/b c.txt"] { try base.write(name, (0..<40).map { "\($0 % 7)\n" }.joined()) }
        try await base.commitAll("base")
        let (first, count) = (StashExactTests.firstSeed, UInt64(StashExactTests.count))
        let outcomes = await withTaskGroup(of: String.self) { group in
            var outcomes: [String: Int] = [:], seed = first
            func start() { let next = seed; seed += 1; group.addTask { await Self.outcome(seed: next, base: base) } }
            for _ in 0..<min(6, ProcessInfo.processInfo.activeProcessorCount) { start() }
            for await outcome in group {
                outcomes[outcome, default: 0] += 1
                if seed < first + count { start() }
            }
            return outcomes
        }
        for outcome in outcomes.keys where outcome.hasPrefix("seed") { Issue.record("\(outcome)") }
        // Where nothing of the file is staged, it always works.
        #expect(outcomes["done"] ?? 0 >= Int(count) / 3 && outcomes["refused, nothing staged"] == nil, "\(outcomes)")
        if count > 60 { print("line stash cases:", outcomes) }
    }

    private static func edited(_ lines: [String], _ random: inout SeededGenerator) -> [String] {
        var lines = lines
        for _ in 0..<Int.random(in: 1...6, using: &random) {
            let at = Int.random(in: 0...max(0, lines.count - 1), using: &random)
            switch Int.random(in: 0..<3, using: &random) {
            case 0 where !lines.isEmpty: lines.remove(at: at)
            case 1 where !lines.isEmpty: lines[at] = "\(Int.random(in: 0..<9, using: &random))"
            default: lines.insert("\(Int.random(in: 0..<9, using: &random))", at: at)
            }
        }
        return lines
    }

    /// How often each line is there.
    private static func counts(_ text: String) -> [Substring: Int] { text.split(separator: "\n").reduce(into: [:]) { $0[$1, default: 0] += 1 } }
    private static func change(_ from: String, _ to: String) -> [Substring: Int] {
        counts(to).merging(counts(from).mapValues { -$0 }, uniquingKeysWith: +).filter { $0.value != 0 }
    }

    /// The hunk with only the chosen lines undone, put together by hand.
    static func without(_ chosen: Set<Int>, _ hunk: DiffHunk, in text: String) -> String {
        var lines = text.split(separator: "\n").map(String.init), kept: [String] = [], removed: [String?] = [], added: [String?] = []
        func flush() {
            for i in 0..<max(removed.count, added.count) { kept += [i < removed.count ? removed[i] : nil, i < added.count ? added[i] : nil].compactMap { $0 } }
            (removed, added) = ([], [])
        }
        for (i, line) in hunk.lines.enumerated() {
            switch line.kind {
            case .removed:
                if !added.isEmpty { flush() }
                removed.append(chosen.contains(i) ? line.text : nil)
            case .added: added.append(chosen.contains(i) ? nil : line.text)
            default:
                flush()
                kept.append(line.text)
            }
        }
        flush()
        let start = hunk.newCount == 0 ? hunk.newStart : hunk.newStart - 1
        lines.replaceSubrange(start..<(start + hunk.newCount), with: kept)
        return lines.map { $0 + "\n" }.joined()
    }

    private static func outcome(seed: UInt64, base: TempRepository) async -> String {
        do {
            var random = SeededGenerator(state: seed)
            let repo = try TempRepository(copying: base)
            let path = Bool.random(using: &random) ? "a.txt" : "d/b c.txt", other = path == "a.txt" ? "d/b c.txt" : "a.txt"
            func edit(_ path: String) throws {
                let lines = try repo.read(path).split(separator: "\n").map(String.init)
                try repo.write(path, edited(lines, &random).map { $0 + "\n" }.joined())
            }
            let isPartlyStaged = Int.random(in: 0..<3, using: &random) == 0
            if isPartlyStaged { try edit(path) }
            try edit(other)
            try await repo.run("add", "-A")
            try edit(other)
            try edit(path)
            guard let file = try await repo.repository.diff(path: path, area: .unstaged), !file.hunks.isEmpty else { return "no change" }
            let index = Int.random(in: file.hunks.indices, using: &random), hunk = file.hunks[index]
            let changed = hunk.lines.indices.filter { hunk.lines[$0].kind != .context }
            let isWhole = Bool.random(using: &random)
            let chosen = isWhole ? Set(changed) : Set(changed.shuffled(using: &random).prefix(Int.random(in: 1...changed.count, using: &random)))
            let before = try await repo.snapshot(), old = try repo.read(path), committed = try await repo.run("show", "HEAD:\(path)")
            var expected: [Substring: Int] = [:]
            for i in chosen { expected[Substring(hunk.lines[i].text), default: 0] += hunk.lines[i].kind == .added ? 1 : -1 }
            expected = expected.filter { $0.value != 0 }

            let stash: LineStash
            do {
                stash = try await repo.repository.stashLines(of: file, hunk: index, lines: isWhole ? nil : chosen)
            } catch let error as StashError {
                guard try await repo.snapshot() == before, try await repo.repository.stashes().isEmpty else { return "seed \(seed): \(error), and something changed" }
                // A line taken out and the same one put in: nothing to stash.
                if error == .nothingSaved { return "same lines" }
                return isPartlyStaged && error == .linesOnStagedChanges ? "refused" : "refused, nothing staged"
            }
            let after = try await repo.snapshot(), new = try repo.read(path)
            var others = (before.files, after.files)
            (others.0[path], others.1[path]) = (nil, nil)
            if after.index != before.index || others.0 != others.1 { return "seed \(seed): something else changed" }
            if new != without(chosen, hunk, in: old) { return "seed \(seed): other lines went" }
            let stashed = try await repo.run("show", "\(stash.oid):\(path)")
            if change(committed, stashed) != expected { return "seed \(seed): the stash holds other lines" }
            if try await repo.stashedPaths(stash.oid) != [path] { return "seed \(seed): the stash holds other files" }

            // Back from the list, later: all of it or nothing.
            if let listed = try await repo.repository.stashes().first, let entry = try await repo.repository.stashFiles(listed).tracked.first {
                do {
                    let patch = try await repo.repository.applyStashedFile(entry, from: stash.oid)
                    if change(new, try repo.read(path)) != expected { return "seed \(seed): other lines came back" }
                    try await repo.repository.undoStashedFile(patch)
                } catch is StashError {}
                if try await repo.snapshot() != after { return "seed \(seed): applying changed something" }
            }
            try await repo.repository.undoStash(stash)
            if try await repo.snapshot() != before { return "seed \(seed): undoing left a difference" }
            return "done"
        } catch {
            return "seed \(seed): \(error)"
        }
    }
}

private extension TempRepository {
    /// f1 has staged and unstaged changes, f2 is staged, and one is new.
    func mixOthers() async throws {
        for path in ["f1.txt", "f2.txt"] { try edit(path, line: 3) }
        try await run("add", "f1.txt", "f2.txt")
        try edit("f1.txt", line: 15)
        try write("new.txt", "new\n")
    }
}
