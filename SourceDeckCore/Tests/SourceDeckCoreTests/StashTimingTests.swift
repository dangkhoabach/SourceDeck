import Foundation
import Testing
@testable import SourceDeckCore

/// Times, processes and memory of a stash in a repository of 20,000 files.
/// Only when asked for (`STASH_TIMING=1`), and by itself.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["STASH_TIMING"] != nil, "a measurement, run by hand"))
struct StashTimingTests {
    @Test func stashingFewAndManyFiles() async throws {
        let repo = try await TempRepository()
        func path(_ i: Int) -> String { "d\(i % 200)/f\(i).txt" }
        for i in 0..<20_000 { try repo.write(path(i), String(repeating: "file \(i)\n", count: 20)) }
        try await repo.commitAll("base")

        // Every git the app starts, with the most memory it used.
        let log = repo.journal.deletingLastPathComponent().appendingPathComponent("memory.txt"), wrapper = log.deletingLastPathComponent().appendingPathComponent("git")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexec /usr/bin/time -l -a -o '\(log.path)' /usr/bin/git \"$@\"\n".utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let counted = GitRepository(root: repo.url, git: GitProcess(environment: GitEnvironment(gitPath: wrapper.path)))
        _ = try await counted.gitDirectory()

        /// - Returns: milliseconds, processes, the largest one's megabytes.
        func measure(_ body: (GitRepository) async throws -> Void) async throws -> (Double, Int, Double) {
            try? FileManager.default.removeItem(at: log)
            let start = ContinuousClock.now
            try await body(counted)
            let time = (ContinuousClock.now - start) / .milliseconds(1)
            let peaks = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0.contains("maximum resident") }
                .compactMap { Double($0.split(separator: " ")[0]) }
            return (time, peaks.count, (peaks.max() ?? 0) / 1_048_576)
        }

        for (name, chosen, staged, limits) in [("H1: 5 files", 0..<5, 0..<0, (400.0, 4)), ("H2: 500 files, 300 others staged", 0..<500, 1_000..<1_300, (2_000.0, 8))] {
            var stashes: [(Double, Int, Double)] = [], undos: [(Double, Int, Double)] = []
            for _ in 0..<3 {
                for i in chosen { try repo.write(path(i), "edited\n") }
                for i in staged { try repo.write(path(i), "staged\n") }
                if !staged.isEmpty { try await repo.run(["add", "--"] + staged.map(path)) }
                _ = try await repo.repository.status()
                var stash: SelectedStash?
                stashes.append(try await measure { stash = try await $0.stashSelected(Set(chosen.map(path)), journal: repo.journal) })
                undos.append(try await measure { try await $0.undoStash(stash!, journal: repo.journal) })
                try await repo.run("reset", "-q", "--hard")
            }
            for (what, runs) in [("stash", stashes), ("undo", undos)] {
                print("\(name), \(what): \(runs.map { String(format: "%.0f ms", $0.0) }.joined(separator: ", ")); \(runs[0].1) git; \(String(format: "%.1f", runs.map(\.2).max()!)) MB")
            }
            #expect(stashes.map(\.0).min()! <= limits.0)
            #expect(undos.map(\.0).min()! <= 1_000)
            #expect(stashes.allSatisfy { $0.1 <= limits.1 && $0.2 <= 20 })
        }

        // One hunk, beside 300 staged files and with some of its own file staged.
        let lines = (0..<20).map { "file 7 \($0)\n" }
        try repo.write(path(7), lines.joined())
        try await repo.commitAll("lines")
        for isPartlyStaged in [false, true] {
            for i in 1_000..<1_300 { try repo.write(path(i), "staged \(isPartlyStaged)\n") }
            if isPartlyStaged { try repo.write(path(7), (["staged\n"] + lines.dropFirst()).joined()) }
            try await repo.run("add", "-A")
            try repo.write(path(7), try repo.read(path(7)).replacingOccurrences(of: "file 7 15\n", with: "edited\n"))
            let diff = try #require(try await repo.repository.diff(path: path(7), area: .unstaged))
            var stash: LineStash?
            let made = try await measure { stash = try await $0.stashLines(of: diff, hunk: 0) }
            let undone = try await measure { try await $0.undoStash(stash!) }
            print("a hunk\(isPartlyStaged ? ", partly staged file" : ""): \(String(format: "%.0f ms, %d git, %.1f MB; undo %.0f ms, %d git", made.0, made.1, made.2, undone.0, undone.1))")
            #expect(made.0 <= 400 && made.2 <= 20 && undone.0 <= 300)
            try await repo.run("reset", "-q", "--hard")
        }

        // Looking into a stash of 500 files, and one of them applied and undone.
        for i in 0..<500 { try repo.write(path(i), "edited\n") }
        _ = try await repo.repository.stashSelected(Set((0..<500).map(path)), journal: repo.journal)
        let stash = try #require(try await repo.repository.stashes().first)
        let file = CommitFileChange(path: path(3), originalPath: nil, change: .modified)
        var patch = Data()
        for (name, limit, body) in [
            ("H3: the files of a stash", 200.0, { git in _ = try await git.stashFiles(stash) }),
            ("H3: the diff of one", 150, { git in _ = try await git.diff(path: file.path, area: .commit(stash.oid)) }),
            ("H4: one file applied", 300, { git in patch = try await git.applyStashedFile(file, from: stash.oid) }),
            ("H4: and undone", 300, { git in try await git.undoStashedFile(patch) }),
        ] as [(String, Double, (GitRepository) async throws -> Void)] {
            let run = try await measure(body)
            print("\(name): \(String(format: "%.0f ms", run.0)), \(run.1) git")
            #expect(run.0 <= limit)
        }
        repo.removeJournal()
    }
}
