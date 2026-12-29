import Foundation
import Testing
@testable import SourceDeckCore

/// Random changes, random files chosen: the stash holds those files and no
/// other, nothing else changes at all, and undoing it brings everything back.
struct StashExactTests {
    /// 60 cases with every run; `STASH_CASES=500` for all of them.
    static let count = ProcessInfo.processInfo.environment["STASH_CASES"].flatMap(Int.init) ?? 60
    static let firstSeed = ProcessInfo.processInfo.environment["STASH_SEED"].flatMap(UInt64.init) ?? 1

    enum Outcome: Hashable { case done, blocked(String), wrong(String) }

    @Test func theChosenFilesAndNothingElse() async throws {
        let base = try await TempRepository()
        var random = SeededGenerator(state: 0)
        for name in RandomChanges.names {
            if name == "bin.dat" { try base.write(name, RandomChanges.bytes(&random)) } else {
                try base.write(name, (0..<30).map { "line \($0) \(random.next())\n" }.joined())
            }
        }
        try await base.commitAll("base")

        // As many complete cases as asked for: a blocked one is made again.
        let outcomes = await withTaskGroup(of: Outcome.self) { group in
            var outcomes: [Outcome: Int] = [:], seed = Self.firstSeed, done = 0
            func start() { let next = seed; seed += 1; group.addTask { await Self.outcome(seed: next, base: base) } }
            for _ in 0..<min(6, ProcessInfo.processInfo.activeProcessorCount) { start() }
            for await outcome in group {
                outcomes[outcome, default: 0] += 1
                if outcome == .done { done += 1 }
                if done < Self.count, seed < Self.firstSeed + UInt64(Self.count * 4) { start() }
            }
            return outcomes
        }
        for case .wrong(let what) in outcomes.keys { Issue.record("\(what)") }
        #expect(outcomes[.done] ?? 0 >= Self.count, "\(outcomes)")
        if Self.count > 60 { print("stash cases:", outcomes) }
    }

    static func outcome(seed: UInt64, base: TempRepository) async -> Outcome {
        do {
            var changes = try await RandomChanges(seed: seed, base: base)
            let repo = changes.repo
            defer { repo.removeJournal() }
            let entries = try await repo.repository.status().entries
            if entries.isEmpty { return .blocked("no changes") }
            let rows = Set(entries.map(\.path)).sorted()
            let chosen = Set(rows.shuffled(using: &changes.random).prefix(Int.random(in: 1...rows.count, using: &changes.random)))
            let before = try await repo.snapshot()

            let stash: SelectedStash
            do {
                stash = try await repo.repository.stashSelected(chosen, journal: repo.journal)
            } catch let block as StashPlan.Block {
                let after = try await repo.snapshot()
                guard after == before else { return .wrong("seed \(seed): blocked (\(block)), and something changed") }
                if case .fileAndFolder = block { return .blocked("file and folder") }
                return .blocked("\(block)")
            }

            var wrong: [String] = []
            let after = try await repo.snapshot(), paths = Set(stash.plan.paths)
            let stashed = Set(stash.plan.files)
            let kept = before.statusRows.filter { !stashed.contains($0.path) }.map(\.row).sorted(), now = after.statusRows.map(\.row).sorted()
            if now != kept { wrong.append("status \(Set(now).symmetricDifference(kept))") }
            let held = try await repo.stashedPaths(stash.oid)
            if held != paths { wrong.append("holds \(held.symmetricDifference(paths))") }
            for path in Set(before.files.keys).union(after.files.keys) where !paths.contains(path) && before.files[path] != after.files[path] {
                wrong.append("file \(path)")
            }
            if FileManager.default.fileExists(atPath: repo.journal.path) { wrong.append("journal left") }

            try await repo.repository.undoStash(stash, journal: repo.journal)
            let undone = try await repo.snapshot()
            if undone.files != before.files { wrong.append("files after undo") }
            if undone.index != before.index { wrong.append("index after undo") }
            if undone.status.sorted() != before.status.sorted() { wrong.append("status after undo") }
            if try await !repo.repository.stashes().isEmpty { wrong.append("stash left after undo") }
            if FileManager.default.fileExists(atPath: repo.journal.path) { wrong.append("journal left after undo") }
            return wrong.isEmpty ? .done : .wrong("seed \(seed): \(wrong.joined(separator: "; "))\nchosen \(chosen.sorted())\n\(changes.made)")
        } catch {
            return .wrong("seed \(seed): \(error)")
        }
    }
}

extension RepositorySnapshot {
    /// Each line of `status` with its path, a rename's two fields as one.
    var statusRows: [(path: String, row: String)] {
        var rows: [(String, String)] = []
        var fields = status.makeIterator()
        while let field = fields.next() {
            switch field.first {
            case "2": rows.append((String(field.split(separator: " ", maxSplits: 9)[9]), field + "\0" + (fields.next() ?? "")))
            case "1": rows.append((String(field.split(separator: " ", maxSplits: 8)[8]), field))
            default: rows.append((String(field.dropFirst(2)), field))
            }
        }
        return rows
    }
}
