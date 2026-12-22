import SourceDeckCore
import Foundation
import Testing
@testable import SourceDeck

/// The three groups the Dashboard, the sidebar and the panel list
/// repositories in, on real repositories in the temp folder.
@MainActor
@Suite struct AttentionTests {
    private let git = GitProcess(environment: GitEnvironment())

    private func sh(_ script: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try? process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(script)")
    }

    /// A list of repositories, each made by its script in a folder of its name.
    private func makeList(_ scripts: KeyValuePairs<String, String>) async throws -> (RepositoryList, URL) {
        let root = realpath(NSTemporaryDirectory(), nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        let parent = URL(fileURLWithPath: root).appendingPathComponent("dkbsc-app-\(UUID().uuidString)", isDirectory: true)
        for (name, script) in scripts {
            let folder = parent.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            sh("""
                cd '\(folder.path)' && git init -q -b main && git config user.name Test && git config user.email test@example.com \
                && git config commit.gpgsign false && git commit -q --allow-empty -m one && \(script)
                """)
        }
        let list = RepositoryList(database: try AppDatabase.inMemory(), git: git)
        await list.add(scripts.map { parent.appendingPathComponent($0.key) }, select: false)
        for _ in 0..<150 where list.models.count != scripts.count || list.models.contains(where: { $0.status == nil || $0.isRefreshing }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        return (list, parent)
    }

    private func names(_ list: RepositoryList, _ attention: Attention) -> [String] { list.models(attention).map(\.record.name) }

    private static let publish = "git init -q --bare ../r-$(basename $PWD).git && git remote add origin ../r-$(basename $PWD).git && git push -q -u origin main"

    @Test func repositoriesAreGroupedByWhatIsLeftToDo() async throws {
        let (list, parent) = try await makeList([
            "level": Self.publish,
            "local": "true",
            "ahead": "\(Self.publish) && git commit -q --allow-empty -m two",
            "both": "\(Self.publish) && git commit -q --allow-empty -m two && echo a > a.txt",
            "unpublished": "\(Self.publish) && git switch -q -c topic",
            "edited": "echo a > a.txt",
        ])
        defer { try? FileManager.default.removeItem(at: parent) }
        #expect(names(list, .needsYou) == ["both"])
        #expect(names(list, .readyToSync) == ["ahead", "unpublished", "edited"])
        // With no remote there is nowhere to publish "local" to.
        #expect(names(list, .inSync) == ["level", "local"])

        // A failure needs the user until it is dismissed.
        let level = try #require(list.models.first { $0.record.name == "level" })
        sh("rm -rf '\(parent.path)/r-level.git'")
        await level.run(.fetch, interactive: false)
        #expect(names(list, .needsYou) == ["level", "both"])
        level.dismissOperationError()
        #expect(names(list, .needsYou) == ["both"])

        // A remote added later is noticed.
        let local = try #require(list.models.first { $0.record.name == "local" })
        sh("cd '\(parent.path)/local' && git remote add origin ../r-ahead.git")
        await local.refresh()
        #expect(local.nextSteps == [.publish])
    }

    /// A card's button is the toolbar's push or pull: git refuses what it
    /// refuses there, nothing moves, and the card has the error to show.
    @Test func aStepThatGitRefusesMovesNothingAndNeedsTheUser() async throws {
        let (list, parent) = try await makeList([
            "work": "\(Self.publish) && git commit -q --allow-empty -m mine",
            "topic": "\(Self.publish) && git switch -q -c topic",
        ])
        // The pull mode is the app's real setting: put it back.
        let pullMode = UserDefaults.standard.string(forKey: AppSettings.pullModeKey)
        defer {
            try? FileManager.default.removeItem(at: parent)
            UserDefaults.standard.set(pullMode, forKey: AppSettings.pullModeKey)
        }
        UserDefaults.standard.set(PullMode.fastForwardOnly.rawValue, forKey: AppSettings.pullModeKey)
        let work = try #require(list.models.first { $0.record.name == "work" })
        let mine = work.status?.head.oid
        func remoteHead() -> String? { try? String(contentsOf: parent.appendingPathComponent("r-work.git/refs/heads/main"), encoding: .utf8) }

        // Someone else pushed meanwhile, and nothing here knows yet.
        sh("""
            cd '\(parent.path)' && git clone -q r-work.git other && cd other && git config user.name Test && git config user.email test@example.com \
            && git config commit.gpgsign false && git commit -q --allow-empty -m theirs && git push -q
            """)
        let theirs = remoteHead()
        #expect(work.nextSteps == [.push(1)])
        await list.perform(.push(1), on: work)
        #expect((work.operationError as? GitCommandError)?.kind == .nonFastForward)
        #expect(remoteHead() == theirs && work.status?.head.oid == mine && work.attention == .needsYou)

        // Both have commits of their own: the pull only fast-forwards.
        await work.run(.fetch, interactive: false)
        #expect(work.nextSteps == [.pull(1)] && work.attention == .needsYou)
        await list.perform(.pull(1), on: work)
        #expect((work.operationError as? GitCommandError)?.kind == .diverged)
        #expect(work.status?.head.oid == mine && work.status?.state == .normal)

        // A branch without an upstream is asked about before anything is sent.
        let topic = try #require(list.models.first { $0.record.name == "topic" })
        await list.perform(.publish, on: topic)
        #expect(topic.pendingPublish == "topic" && topic.status?.head.upstream == nil)
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("r-topic.git/refs/heads/topic").path))
    }

    @Test func aDragInAGroupMovesAmongItsOwnOnly() async throws {
        let (list, parent) = try await makeList(["a": "echo a > a.txt", "x": "true", "b": "echo a > a.txt", "y": "true", "c": "echo a > a.txt"])
        defer { try? FileManager.default.removeItem(at: parent) }
        #expect(names(list, .readyToSync) == ["a", "b", "c"])
        func drag(_ source: Int, to destination: Int, expecting order: [String]) async throws {
            list.move(list.models(.readyToSync), fromOffsets: [source], toOffset: destination)
            for _ in 0..<100 where names(list, .readyToSync) != order { try await Task.sleep(for: .milliseconds(20)) }
            #expect(names(list, .readyToSync) == order && names(list, .inSync) == ["x", "y"])
        }
        try await drag(0, to: 3, expecting: ["b", "c", "a"])
        try await drag(2, to: 0, expecting: ["a", "b", "c"])
        try await drag(2, to: 1, expecting: ["a", "c", "b"])
    }
}
