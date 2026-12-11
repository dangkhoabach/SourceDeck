import Foundation
import SourceDeckCore
import Testing
@testable import SourceDeck

@MainActor
@Suite struct LanguagesTests {
    private let git = GitProcess(environment: GitEnvironment())

    private func run(_ arguments: String..., in url: URL) async throws {
        let result = try await git.run(arguments, in: url)
        #expect(result.succeeded, "\(result.stderr)")
    }

    /// Read once a status shows a HEAD, and again only when HEAD moves.
    @Test func languagesFollowHead() async throws {
        let root = URL(fileURLWithPath: realpath(NSTemporaryDirectory(), nil).map { String(cString: $0) } ?? NSTemporaryDirectory())
        let url = root.appendingPathComponent("dkbsc-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        try await run("init", "-q", "-b", "main", in: url)
        try await run("config", "user.name", "Test", in: url)
        try await run("config", "user.email", "test@example.com", in: url)
        try await run("config", "commit.gpgsign", "false", in: url)
        let database = try AppDatabase.inMemory()
        let record = try RepositoryStore(dbQueue: database.dbQueue).add(path: url.path)
        let model = RepositoryModel(record: record, git: git, log: OperationLog(), drafts: CommitDraftStore(dbQueue: database.dbQueue))

        await model.refresh()
        for _ in 0..<100 where model.languages == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.languages == [])  // no commits yet
        try Data("let a = 1\n".utf8).write(to: url.appendingPathComponent("a.swift"))
        try await run("add", "-A", in: url)
        try await run("commit", "-q", "-m", "one", in: url)
        await model.refresh()
        for _ in 0..<100 where model.languages?.isEmpty != false { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.languages?.map(\.name) == ["Swift"])

        // An uncommitted file changes nothing; a commit does.
        try Data(String(repeating: "echo hi\n", count: 10).utf8).write(to: url.appendingPathComponent("run.sh"))
        await model.refresh()
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.languages?.map(\.name) == ["Swift"])
        try await run("add", "-A", in: url)
        try await run("commit", "-q", "-m", "two", in: url)
        await model.refresh()
        for _ in 0..<100 where model.languages?.count != 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.languages?.map(\.name) == ["Shell", "Swift"])
    }
}
