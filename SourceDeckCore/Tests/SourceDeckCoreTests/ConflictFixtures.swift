import Foundation
@testable import SourceDeckCore

/// Conflicts of every kind, made by the real git in a throwaway repository.
extension TempRepository {
    typealias Edit = (TempRepository) async throws -> Void

    /// A base commit, one on "topic" and one on main, then `git merge topic`,
    /// stopped by the conflicts.
    static func merging(attributes: String? = nil, config: [String: String] = [:], base: Edit, ours: Edit, theirs: Edit) async throws -> TempRepository {
        let repo = try await TempRepository()
        for (key, value) in config { try await repo.run("config", key, value) }
        if let attributes { try repo.write(".gitattributes", attributes) }
        try repo.write("other.txt", "other\n")
        try await base(repo)
        try await repo.commitAll("base")
        try await repo.run("switch", "-q", "-c", "topic")
        try await theirs(repo)
        try await repo.commitAll("theirs")
        try await repo.run("switch", "-q", "main")
        try await ours(repo)
        try await repo.commitAll("ours")
        _ = try await repo.git.run(["merge", "topic"], in: repo.url)
        return repo
    }

    /// One text file, by its three versions.
    static func merging(path: String = "f.txt", attributes: String? = nil, config: [String: String] = [:],
                        _ base: Data?, _ ours: Data, _ theirs: Data) async throws -> TempRepository {
        try await merging(attributes: attributes, config: config, base: { if let base { try $0.write(path, base) } },
                          ours: { try $0.write(path, ours) }, theirs: { try $0.write(path, theirs) })
    }

    static func merging(path: String = "f.txt", attributes: String? = nil, config: [String: String] = [:],
                        _ base: String?, _ ours: String, _ theirs: String) async throws -> TempRepository {
        try await merging(path: path, attributes: attributes, config: config, base.map { Data($0.utf8) }, Data(ours.utf8), Data(theirs.utf8))
    }

    func conflict(_ path: String = "f.txt") async throws -> ConflictStages? {
        try await repository.status().entries.first { $0.path == path }?.conflict
    }

    func text(_ path: String = "f.txt") async throws -> ConflictText? {
        guard let stages = try await conflict(path), case .text(let text) = try await repository.conflictContent(path: path, stages: stages)
        else { return nil }
        return text
    }

    func reason(_ path: String = "f.txt") async throws -> WholeFileConflict.Reason? {
        guard let stages = try await conflict(path), case .whole(let whole) = try await repository.conflictContent(path: path, stages: stages)
        else { return nil }
        return whole.reason
    }

    func porcelain() async throws -> String { try await run("status", "--porcelain") }
}

extension ConflictText {
    /// Every conflict settled the same way.
    func all(_ choice: ConflictChoice) -> Data {
        result(Dictionary(uniqueKeysWithValues: regions.indices.map { ($0, choice) }))!
    }
}

func numbered(_ count: Int, _ changes: [Int: String] = [:]) -> String {
    (1...count).map { (changes[$0] ?? "line \($0)") + "\n" }.joined()
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
