import Foundation
import Testing
@testable import SourceDeckCore

/// A conflicted file is split by git and put together from bytes, and the
/// result must be what git itself would write: every check here compares with
/// git, not with an expected text alone.
@Suite struct ConflictReaderTests {
    @Test func bothSidesOfTwoConflictsAndACleanChange() async throws {
        let repo = try await TempRepository.merging(
            numbered(30), numbered(30, [3: "three ours", 15: "clean ours", 28: "last ours"]),
            numbered(30, [3: "three theirs", 9: "clean theirs", 28: "last theirs"]))
        let text = try #require(try await repo.text())
        #expect(text.regions.count == 2)
        #expect(text.regions.map(\.kind) == [.bothChanged, .bothChanged])
        #expect(text.regions[0].firstLines == [.ours: 3, .base: 3, .theirs: 3])
        #expect(text.result([0: .ours]) == nil)
        // The clean changes of both sides stay whichever side is chosen,
        // which `git checkout --ours` would lose.
        #expect(text.result([0: .ours, 1: .theirs])
            == Data(numbered(30, [3: "three ours", 9: "clean theirs", 15: "clean ours", 28: "last theirs"]).utf8))
        #expect(text.result([0: .base, 1: .theirsThenOurs])
            == Data(numbered(30, [9: "clean theirs", 15: "clean ours", 28: "last theirs\nlast ours"]).utf8))
        let context = text.context(of: 1)
        #expect(context.before == ["line 25", "line 26", "line 27"] && context.after == ["line 29", "line 30"])
    }

    /// Each version numbers its own lines: ours has two more above.
    @Test func lineNumbersAreEachVersionsOwn() async throws {
        let repo = try await TempRepository.merging(
            numbered(20), "new 1\nnew 2\n" + numbered(20, [10: "ours"]), numbered(20, [5: "five\nand a half", 10: "theirs"]))
        let region = try #require(try await repo.text()?.regions.first)
        #expect(region.firstLines == [.ours: 12, .base: 10, .theirs: 11])
    }

    @Test func aFileBothSidesAddedHasNoCommonVersion() async throws {
        let repo = try await TempRepository.merging(path: "new.txt", nil, "a\nours\nz\n", "a\ntheirs\nz\n")
        let text = try #require(try await repo.text("new.txt"))
        #expect(text.regions.count == 1)
        #expect(text.regions[0].base == nil && text.regions[0].kind == .bothAdded && text.regions[0].combined == nil)
        #expect(text.regions[0].firstLines == [.ours: 2, .theirs: 2])
        #expect(text.all(.theirs) == Data("a\ntheirs\nz\n".utf8))
    }

    /// The branches crossed before, so git merges two common versions into
    /// one of its own, with markers in it.
    @Test func aCrissCrossMergeSaysItsBaseIsProvisional() async throws {
        let repo = try await TempRepository()
        try repo.write("f.txt", "a\nb\nc\n")
        try await repo.commitAll("base")
        try await repo.run("switch", "-q", "-c", "topic")
        try repo.write("f.txt", "a\ntopic\nc\n")
        try await repo.commitAll("t1")
        try await repo.run("switch", "-q", "main")
        try repo.write("f.txt", "a\nmain\nc\n")
        try await repo.commitAll("m1")
        for (branch, other, line) in [("main", "topic", "main 2"), ("topic", "main~1", "topic 2")] {
            try await repo.run("switch", "-q", branch)
            _ = try await repo.git.run(["merge", "-q", other], in: repo.url)
            try repo.write("f.txt", "a\n\(line)\nc\n")
            try await repo.commitAll("cross \(branch)")
        }
        _ = try await repo.git.run(["merge", "main"], in: repo.url)
        let text = try #require(try await repo.text())
        #expect(text.hasProvisionalBase)
        #expect(text.regions.count == 1 && text.regions[0].combined == nil)
        #expect(text.leavesMarkers([0: .base]) && !text.leavesMarkers([0: .ours]))
        #expect(text.all(.theirs) == Data("a\nmain 2\nc\n".utf8))
        #expect(try await repo.repository.conflictSides(branch: "topic").baseRevision == nil)
    }

    @Test(arguments: ["merge", "diff3", "zdiff3"], [nil, "* conflict-marker-size=20\n"])
    func settingsForMarkersChangeNothing(style: String, attributes: String?) async throws {
        let repo = try await TempRepository.merging(attributes: attributes, config: ["merge.conflictStyle": style],
                                                    numbered(9), numbered(9, [2: "o", 8: "o"]), numbered(9, [2: "t", 8: "t"]))
        let text = try #require(try await repo.text())
        #expect(text.regions.map { [$0.ours, $0.base, $0.theirs] } == [["o\n", "line 2\n", "t\n"], ["o\n", "line 8\n", "t\n"]].map { $0.map { Data($0.utf8) } })
    }

    /// Lines in the file that look like markers are only lines.
    @Test func markersInTheFileItselfAreText() async throws {
        let inside = "<<<<<<< HEAD\nx\n=======\n>>>>>>>>>> y\n"
        let repo = try await TempRepository.merging(inside + "a\n" + inside, inside + "ours\n" + inside, inside + "theirs\n" + inside)
        let text = try #require(try await repo.text())
        #expect(text.regions.count == 1)
        #expect(!text.leavesMarkers([0: .ours]) && !text.hasProvisionalBase)
        #expect(text.all(.ours) == Data((inside + "ours\n" + inside).utf8))
    }

    @Test func rerereSettledTheFileButNotTheIndex() async throws {
        let repo = try await TempRepository.merging(config: ["rerere.enabled": "true"], numbered(5), numbered(5, [3: "o"]), numbered(5, [3: "t"]))
        try repo.write("f.txt", numbered(5, [3: "both"]))
        try await repo.run("add", "f.txt")
        try await repo.run("commit", "-q", "-m", "merge")
        try await repo.run("reset", "-q", "--hard", "HEAD~1")
        #expect(try await repo.repository.status().state == .normal)
        _ = try await repo.git.run(["merge", "topic"], in: repo.url)
        #expect(try repo.read("f.txt") == numbered(5, [3: "both"]))
        #expect(try await repo.text()?.regions.count == 1)
        #expect(try await repo.repository.fileOnDisk("f.txt") == .edited)
        #expect(try await !repo.repository.hasConflictMarkers("f.txt"))
    }

    @Test func aFileEditedByHandIsNoticed() async throws {
        let repo = try await TempRepository.merging(numbered(5), numbered(5, [3: "o"]), numbered(5, [3: "t"]))
        #expect(try await repo.repository.fileOnDisk("f.txt") == .untouched)
        #expect(try await repo.repository.hasConflictMarkers("f.txt"))
        try repo.write("f.txt", try repo.read("f.txt") + "more\n")
        #expect(try await repo.repository.fileOnDisk("f.txt") == .edited)
    }

    // MARK: - Bytes

    /// CRLF, mixed endings, no last line ending on either side or both, and
    /// bytes that aren't UTF-8.
    @Test(arguments: [
        ("a\r\nb\r\nc\r\n", "a\r\no\r\nc\r\n", "a\r\nt\r\nc\r\n"),
        ("a\r\nb\nc\r\n", "a\r\no\nc\r\n", "a\r\nt\r\nc\r\n"),
        ("a\nb", "a\no", "a\nt\n"),
        ("a\nb\n", "a\no", "a\nt"),
        ("a\r\nb", "a\r\no", "a\r\nt\r\nmore"),
        ("a\r\nb\r\n", "a\r\n", "a\r\nt"),
        ("", "o", "t\n"),
    ])
    func endingsStayAsTheyAre(base: String, ours: String, theirs: String) async throws {
        let repo = try await TempRepository.merging(base, ours, theirs)
        try await compareWithGit(repo, base: Data(base.utf8), ours: Data(ours.utf8), theirs: Data(theirs.utf8))
    }

    @Test func bytesThatAreNotUTF8StayAndCanNotBeEdited() async throws {
        let (base, ours, theirs) = (Data([0x63, 0x61, 0xE9, 0x0A]), Data([0x63, 0xE8, 0x0A]), Data([0x74, 0xFF, 0x0A]))
        let repo = try await TempRepository.merging(base, ours, theirs)
        let text = try #require(try await repo.text())
        #expect(!text.regions[0].isEditable && text.regions[0].combined == nil)
        try await compareWithGit(repo, base: base, ours: ours, theirs: theirs)
    }

    private func compareWithGit(_ repo: TempRepository, base: Data, ours: Data, theirs: Data) async throws {
        let text = try #require(try await repo.text())
        for (name, data) in [("o", ours), ("b", base), ("t", theirs)] { try repo.write(".git/\(name)", data) }
        for (choice, option) in [(ConflictChoice.ours, "--ours"), (.theirs, "--theirs")] {
            let git = try await repo.git.run(["merge-file", "-p", option, ".git/o", ".git/b", ".git/t"], in: repo.url)
            #expect(text.all(choice) == git.stdout, "\(option)")
        }
    }

    /// The lines typed end as the lines around them do, and never run into
    /// the next line; at the end of the file they are taken as typed.
    @Test func editedLinesTakeTheEndingsOfTheConflict() {
        let crlf = ConflictRegion(ours: Data("a\r\n".utf8), base: Data("b\r\n".utf8), theirs: Data("c\r\n".utf8), isLast: false)
        #expect(crlf.editableText(for: .ours) == "a\n")
        #expect(crlf.editableText(for: nil) == "a\nc\n")
        #expect(crlf.data(for: .edited("x\ny")) == Data("x\r\ny\r\n".utf8))
        #expect(crlf.data(for: .edited("")) == Data())
        let end = ConflictRegion(ours: Data("a".utf8), base: Data("b".utf8), theirs: Data("c".utf8), isLast: true)
        #expect(end.data(for: .edited("x\ny")) == Data("x\ny".utf8))
        #expect(end.data(for: .oursThenTheirs) == Data("a\nc".utf8))
    }

    @Test func kindsOfConflict() async throws {
        let repo = try await TempRepository.merging(
            numbered(40),
            numbered(40, [5: "  line 5", 15: "ours", 25: "line 25\nours new", 35: "x"]).replacingOccurrences(of: "ours\nline 16\n", with: "line 16\n"),
            numbered(40, [5: "\tline 5", 15: "theirs", 25: "line 25\ntheirs new", 35: "y"]))
        let text = try #require(try await repo.text())
        #expect(text.regions.map(\.kind) == [.whitespace, .deleted(.ours), .bothAdded, .bothChanged])
    }

    // MARK: - Any file

    /// Files of random lines, some like markers, some not UTF-8, with every
    /// mix of line endings. `CONFLICT_CASES` runs more of them.
    @Test func randomFilesComeOutAsGitWritesThem() async throws {
        let repo = try await TempRepository()
        let count = ProcessInfo.processInfo.environment["CONFLICT_CASES"].flatMap(Int.init) ?? 240
        var generator = SeededGenerator(state: 20_261_226)
        let cases = (0..<count).map { index in RandomCase(lines: [12, 40, 160][index % 3], using: &generator) }
        for (index, one) in cases.enumerated() {
            for (name, data) in [("o", one.ours), ("b", one.base), ("t", one.theirs)] { try repo.write("\(index)\(name)", data) }
        }
        let names = cases.indices.flatMap { index in ["o", "b", "t"].map { "\(index)\($0)" } }
        let hashed = try await repo.git.run(["hash-object", "-w", "--no-filters", "--stdin-paths"], in: repo.url,
                                            stdin: Data(names.joined(separator: "\n").utf8)).stdoutText
        let oids = hashed.split(separator: "\n").map(String.init)
        let versions = MergeFileVersions.allCases
        let wrong = try await withThrowingTaskGroup(of: [String].self) { group in
            var wrong: [String] = []
            for (index, one) in cases.enumerated() {
                if index >= 8 { wrong += try await group.next() ?? [] }
                group.addTask {
                    let stages = ConflictStages(base: .init(mode: "100644", oid: oids[index * 3 + 1]), ours: .init(mode: "100644", oid: oids[index * 3]),
                                                theirs: .init(mode: "100644", oid: oids[index * 3 + 2]))
                    guard stages.ours != stages.theirs else { return [] }
                    // Newer and older gits, in turn.
                    let support = versions[index % versions.count]
                    guard case .text(var text) = try await repo.repository.conflictContent(path: "x", stages: stages, support: support.value)
                    else { return ["\(index): not text"] }
                    var problems: [String] = []
                    for (choice, option) in [(ConflictChoice.ours, "--ours"), (.theirs, "--theirs")] {
                        let git = try await repo.git.run(["merge-file", "-p", option] + support.algorithm + ["\(index)o", "\(index)b", "\(index)t"], in: repo.url)
                        if text.all(choice) != git.stdout { problems.append("\(index) \(support): \(option)") }
                    }
                    let plain = try await repo.git.run(["merge-file", "-p"] + support.algorithm + ["\(index)o", "\(index)b", "\(index)t"], in: repo.url)
                    if (plain.exitCode == 0) != text.regions.isEmpty { problems.append("\(index) \(support): conflicts") }
                    // The numbers point at the conflict's own lines.
                    if support == .current {
                        for region in text.regions {
                            for (stage, file) in [(ConflictStage.ours, one.ours), (.theirs, one.theirs)] {
                                guard let first = region.firstLines[stage] else { problems.append("\(index): no line number"); continue }
                                if Data(file.lines().dropFirst(first - 1).prefix(region[stage]!.lines().count).joined()) != region[stage]! {
                                    problems.append("\(index): line number")
                                }
                            }
                        }
                    }
                    text.regions = []
                    return problems
                }
            }
            for try await problems in group { wrong += problems }
            return wrong
        }
        #expect(wrong.isEmpty, "\(wrong.prefix(10))")
    }

    enum MergeFileVersions: CaseIterable {
        case current, withoutBlobs, withoutZdiff3

        var value: GitRepository.MergeFileSupport {
            switch self {
            case .current: .init(GitVersion(major: 2, minor: 54, patch: 0))
            case .withoutBlobs: .init(GitVersion(major: 2, minor: 40, patch: 0))
            case .withoutZdiff3: .init(.minimumSupported)
            }
        }

        var algorithm: [String] { value.choosesAlgorithm ? ["--diff-algorithm=histogram"] : [] }
    }

    private struct RandomCase {
        let base: Data
        let ours: Data
        let theirs: Data

        init(lines: Int, using generator: inout SeededGenerator) {
            let endings = Int.random(in: 0..<4, using: &generator)
            let fixed = ["}", "", "    return x", "<<<<<<< HEAD", "=======", ">>>>>>> topic", "||||||| base", "<<<<<<<<< x", "end"].map { Array($0.utf8) }
                + [[0x63, 0xE9, 0x20, 0xFF]]
            func line() -> [UInt8] {
                let text = Int.random(in: 0..<10, using: &generator) < 3 ? fixed.randomElement(using: &generator)!
                    : Array("line \(Int.random(in: 0..<60, using: &generator))".utf8)
                let isCRLF = endings == 2 || (endings == 3 && Bool.random(using: &generator))
                return text + (isCRLF ? [13, 10] : [10])
            }
            func edited(_ source: [[UInt8]]) -> [[UInt8]] {
                var result = source
                for _ in 0..<Int.random(in: 0...max(3, lines / 6), using: &generator) {
                    let index = result.isEmpty ? 0 : Int.random(in: 0..<result.count, using: &generator)
                    switch Int.random(in: 0..<4, using: &generator) {
                    case 0 where !result.isEmpty: result.remove(at: index)
                    case 0, 1: result.insert(line(), at: index)
                    default: if result.isEmpty { result = [line()] } else { result[index] = line() }
                    }
                }
                return result
            }
            func bytes(_ lines: [[UInt8]]) -> Data {
                var data = Data(lines.joined())
                if Int.random(in: 0..<3, using: &generator) == 0, data.last == 10 {
                    data.removeLast()
                    if data.last == 13 { data.removeLast() }
                }
                return data
            }
            let start = (0..<Int.random(in: 0...lines, using: &generator)).map { _ in line() }
            let (mine, other) = (edited(start), edited(start))
            (base, ours, theirs) = (bytes(start), bytes(mine), bytes(other))
        }
    }

    /// The conflicts in the app are the ones `git merge` left in the file.
    @Test func conflictsAreTheOnesGitFound() async throws {
        var generator = SeededGenerator(state: 7)
        let cases = (0..<120).map { _ in RandomCase(lines: 200, using: &generator) }
        func put(_ version: @escaping (RandomCase) -> Data) -> TempRepository.Edit {
            { repo in for (index, one) in cases.enumerated() { try repo.write("f\(index)", version(one)) } }
        }
        let repo = try await TempRepository.merging(attributes: "f* conflict-marker-size=40 -text merge=text\n",
                                                    config: ["merge.conflictStyle": "zdiff3", "merge.renames": "false"],
                                                    base: put(\.base), ours: put(\.ours), theirs: put(\.theirs))
        var compared = 0
        for entry in try await repo.repository.status().entries where entry.isConflict {
            guard let stages = entry.conflict, stages.base != nil, stages.ours != nil, stages.theirs != nil,
                  let index = Int(entry.path.dropFirst()), let text = try await repo.text(entry.path) else { continue }
            let written = try #require(ConflictReader.split(try repo.data(entry.path), markerSize: 40, ours: cases[index].ours,
                                                            base: cases[index].base, theirs: cases[index].theirs))
            #expect(text.regions.map(\.ours) == written.regions.map(\.ours) && text.all(.theirs) == written.all(.theirs), "\(entry.path)")
            compared += 1
        }
        #expect(compared > 60)
    }

    /// Opened in the time it takes git to answer: 10,000 lines with 100
    /// conflicts. Measured only when asked for (`CONFLICT_TIMES=1`).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CONFLICT_TIMES"] != nil), arguments: [(10_000, 100), (200_000, 100), (200_000, 66_000)])
    func largeFiles(lines: Int, every: Int) async throws {
        func content(_ side: String?) -> String {
            (0..<lines).map { $0 % every == every / 2 && side != nil ? "line \($0) changed by \(side!), and made longer\n" : "line number \($0) of a file, made longer\n" }.joined()
        }
        let repo = try await TempRepository.merging(content(nil), content("us"), content("them"))
        let stages = try #require(try await repo.conflict())
        var before = rusage()
        getrusage(RUSAGE_SELF, &before)
        let start = ContinuousClock.now
        let text = try #require(try await repo.text())
        let read = ContinuousClock.now - start
        var after = rusage()
        getrusage(RUSAGE_SELF, &after)
        let writing = ContinuousClock.now
        _ = try await repo.repository.settleConflict(path: "f.txt", stages: stages, contents: text.all(.theirs))
        print("\(lines) lines, \(text.regions.count) conflicts: read \(read), write \(ContinuousClock.now - writing), peak memory +\((after.ru_maxrss - before.ru_maxrss) / 1_000_000) MB")
        #expect(text.regions.allSatisfy { $0.firstLines.count == 3 })
    }
}

@Suite struct ConflictLineTests {
    @Test func changedLinesAndWordsAgainstTheCommonVersion() {
        let region = ConflictRegion(ours: Data("same\nlet total = price * quantity\nnew\n".utf8), base: Data("same\nlet total = price * count\n".utf8),
                                    theirs: Data("same\n".utf8), isLast: false)
        let lines = region.lines(.ours)
        #expect(lines.map(\.isChanged) == [false, true, true])
        #expect(lines[1].changedWords == [20..<28] && lines[2].changedWords.isEmpty)
        #expect(region.lines(.base).allSatisfy { !$0.isChanged })
        #expect(region.lines(.theirs).map(\.text) == ["same"])
    }

    @Test func spacesShowWhenTheyAreAllThatDiffers() {
        let region = ConflictRegion(ours: Data("  a\tb\r\n".utf8), base: Data("a b\n".utf8), theirs: Data("a\tb\n".utf8), isLast: false)
        #expect(region.lines(.ours).map(\.text) == ["··a→b␍␊"])
        #expect(region.lines(.theirs).map(\.text) == ["a→b␊"])
    }
}
