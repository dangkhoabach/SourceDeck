import AppKit
import SourceDeckCore
import Foundation
import Testing
@testable import SourceDeck

@MainActor
@Suite struct RepositoryListTests {
    private let git = GitProcess(environment: GitEnvironment())

    private func makeFolder(repository: Bool) async throws -> URL {
        let root = URL(fileURLWithPath: realpath(NSTemporaryDirectory(), nil).map { String(cString: $0) } ?? NSTemporaryDirectory())
        let url = root.appendingPathComponent("dkbsc-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("src/app"), withIntermediateDirectories: true)
        if repository { _ = try await git.run(["init", "-q", "-b", "main"], in: url) }
        return url
    }

    /// The database observation delivers asynchronously.
    private func waitForModels(_ list: RepositoryList, count: Int) async throws {
        for _ in 0..<100 where list.models.count != count { try await Task.sleep(for: .milliseconds(20)) }
        #expect(list.models.count == count)
    }

    @Test func addingASubfolderAddsTheWorkTreeOnceAndRejectsPlainFolders() async throws {
        let repo = try await makeFolder(repository: true)
        let plain = try await makeFolder(repository: false)
        defer { [repo, plain].forEach { try? FileManager.default.removeItem(at: $0) } }
        let list = RepositoryList(database: try AppDatabase.inMemory(), git: git)

        await list.add([repo.appendingPathComponent("src/app"), plain], select: false)
        try await waitForModels(list, count: 1)
        #expect(list.models.first?.record.path == repo.path)
        #expect(list.rejectedFolders == [plain.lastPathComponent])

        await list.add([repo], select: false)
        try await waitForModels(list, count: 1)
    }

    @Test func newModelsRefreshThemselvesAndRemovalLeavesTheFolder() async throws {
        let repo = try await makeFolder(repository: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        let list = RepositoryList(database: try AppDatabase.inMemory(), git: git)
        await list.add([repo], select: false)
        try await waitForModels(list, count: 1)
        let model = try #require(list.models.first)
        for _ in 0..<100 where model.status == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.status?.head.isUnborn == true)

        list.remove(model)
        try await waitForModels(list, count: 0)
        #expect(FileManager.default.fileExists(atPath: repo.path))
    }

    @Test func aMissingFolderIsReportedNotRun() async throws {
        let repo = try await makeFolder(repository: true)
        let list = RepositoryList(database: try AppDatabase.inMemory(), git: git)
        await list.add([repo], select: false)
        try await waitForModels(list, count: 1)
        try FileManager.default.removeItem(at: repo)
        let model = try #require(list.models.first)
        await model.refresh()
        // A refresh still running from the add runs once more, after it.
        for _ in 0..<100 where model.isRefreshing { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!model.folderExists)
        #expect(model.status == nil)
        #expect(model.refreshError != nil)
    }

    @Test func cloneListsSelectsAndLogsTheNewRepository() async throws {
        let remote = try await makeFolder(repository: true)
        _ = try await git.run(["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                               "commit", "--allow-empty", "-q", "-m", "one"], in: remote)
        let parent = try await makeFolder(repository: false)
        // Selecting writes the app's real defaults: put them back.
        let selected = UserDefaults.standard.string(forKey: AppSettings.lastSelectedRepositoryKey)
        defer {
            [remote, parent].forEach { try? FileManager.default.removeItem(at: $0) }
            UserDefaults.standard.set(selected, forKey: AppSettings.lastSelectedRepositoryKey)
        }
        let list = RepositoryList(database: try AppDatabase.inMemory(), git: git)

        let destination = parent.appendingPathComponent("copy", isDirectory: true)
        try await list.clone(remote.path, into: destination)
        try await waitForModels(list, count: 1)
        let model = try #require(list.models.first)
        #expect(model.record.path == destination.path)
        #expect(list.selection == .repository(model.id))
        #expect(list.log.entries.first?.succeeded == true)

        await #expect(throws: GitCommandError.self) {
            try await list.clone(parent.appendingPathComponent("nothing").path, into: parent.appendingPathComponent("other"))
        }
        #expect(list.log.entries.first?.succeeded == false)
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("other").path))
        try await waitForModels(list, count: 1)
    }

    /// A chosen picture is stored as a 256-point square PNG and shown in
    /// place of the initials until it is removed.
    @Test func aChosenPictureReplacesTheInitialsUntilRemoved() async throws {
        let repo = try await makeFolder(repository: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        let list = RepositoryList(database: try AppDatabase.inMemory(), git: git)
        await list.add([repo], select: false)
        try await waitForModels(list, count: 1)
        let model = try #require(list.models.first)

        // A wide logo, written as a file the way the open panel hands it over.
        let wide = NSImage(size: NSSize(width: 400, height: 100), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let file = repo.appendingPathComponent("logo.tiff")
        try #require(wide.tiffRepresentation).write(to: file)
        let png = try #require(RepositoryAvatar.png(from: file))
        let rep = try #require(NSBitmapImageRep(data: png))
        #expect(rep.pixelsWide == 256 && rep.pixelsHigh == 256)
        // Fitted whole: the corners stay transparent.
        #expect(rep.colorAt(x: 0, y: 0)?.alphaComponent == 0 && rep.colorAt(x: 128, y: 128)?.alphaComponent == 1)
        #expect(RepositoryAvatar.png(from: repo.appendingPathComponent("missing.png")) == nil)

        list.setAvatar(model, to: png)
        for _ in 0..<100 where model.avatarImage == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.record.avatar == png && model.avatarImage != nil)
        list.setAvatar(model, to: nil)
        for _ in 0..<100 where model.avatarImage != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.record.avatar == nil && model.avatarImage == nil)
    }

    /// Setup steps that are shorter as a shell line than as git calls.
    private func sh(_ script: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try? process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(script)")
    }

    @Test func theAutomaticFetchReachesRepositoriesNotOpenedOnlyOnceStale() async throws {
        let mine = try await makeFolder(repository: false)
        let remote = mine.path + "-remote.git", theirs = mine.path + "-theirs"
        defer { [mine.path, remote, theirs].forEach { try? FileManager.default.removeItem(atPath: $0) } }
        let identity = "-c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false"
        let theirsPush = "cd '\(theirs)' && git \(identity) commit -q --allow-empty -m theirs && git push -q"
        sh("""
            git init -q --bare '\(remote)' && cd '\(mine.path)' && git init -q -b main && git remote add origin '\(remote)' \
            && git \(identity) commit -q --allow-empty -m one && git push -q -u origin main \
            && git clone -q '\(remote)' '\(theirs)' && \(theirsPush)
            """)
        let list = RepositoryList(database: try AppDatabase.inMemory(), git: git)
        await list.add([mine], select: false)
        try await waitForModels(list, count: 1)
        let model = try #require(list.models.first)
        for _ in 0..<100 where model.status == nil || model.isRefreshing { try await Task.sleep(for: .milliseconds(20)) }
        #expect(list.selectedModel !== model && model.lastFetch == nil && model.status?.head.behind == 0)

        // Off fetches nothing.
        await list.fetchStale(minutes: 0)
        #expect(model.lastFetch == nil)

        // Never fetched: it fetches, unopened.
        await list.fetchStale(minutes: 10)
        let fetched = try #require(model.lastFetch)
        #expect(model.status?.head.behind == 1)

        // Fetched within the interval: not again.
        sh(theirsPush)
        await list.fetchStale(minutes: 10)
        #expect(model.lastFetch == fetched && model.status?.head.behind == 1)
    }

    /// Five clones of one remote: four behind it by a commit that changes
    /// a.txt, one up to date.
    @Test func pullAllFastForwardsOnlyWhatIsJustBehindWhateverThePullMode() async throws {
        let parent = try await makeFolder(repository: false)
        // The pull mode is the app's real setting: put it back.
        let pullMode = UserDefaults.standard.string(forKey: AppSettings.pullModeKey)
        defer {
            try? FileManager.default.removeItem(at: parent)
            UserDefaults.standard.set(pullMode, forKey: AppSettings.pullModeKey)
        }
        let identity = "-c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false"
        let names = ["ff", "apart", "same", "diverged", "current"]
        sh("""
            cd '\(parent.path)' && git init -q --bare -b main remote.git && git clone -q remote.git seed 2>/dev/null && cd seed \
            && echo one > a.txt && echo one > b.txt && git add . && git \(identity) commit -q -m one && git push -q -u origin main && cd .. \
            && for name in ff apart same diverged; do git clone -q remote.git $name || exit 1; done \
            && cd seed && echo two > a.txt && git \(identity) commit -q -a -m theirs && git push -q && cd .. \
            && git clone -q remote.git current && echo mine > apart/b.txt && echo mine > same/a.txt \
            && cd diverged && git \(identity) commit -q --allow-empty -m mine
            """)
        let list = RepositoryList(database: try AppDatabase.inMemory(), git: git)
        await list.add(names.map { parent.appendingPathComponent($0) }, select: false)
        try await waitForModels(list, count: names.count)
        for _ in 0..<100 where list.models.contains(where: { $0.status == nil || $0.isRefreshing }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        func model(_ name: String) throws -> RepositoryModel { try #require(list.models.first { $0.record.name == name }) }
        func text(_ file: String) -> String? { try? String(contentsOf: parent.appendingPathComponent(file), encoding: .utf8) }

        // Nothing is known to be behind before a fetch.
        #expect(list.pullableCount == 0)
        await list.fetchAll()
        #expect(list.pullableCount == 3)
        let sameHead = try model("same").status?.head.oid, divergedHead = try model("diverged").status?.head.oid

        // With rebase, git would refuse "apart" for its edited file.
        UserDefaults.standard.set(PullMode.rebase.rawValue, forKey: AppSettings.pullModeKey)
        await list.pullAll()
        UserDefaults.standard.set(pullMode, forKey: AppSettings.pullModeKey)

        let summary = try #require(list.syncSummary)
        #expect(summary.operation == .pull && summary.done.sorted() == ["apart", "ff"] && summary.skipped == ["diverged"] && summary.failed == ["same"])
        #expect(!list.isPullingAll)
        #expect(list.log.entries.filter { $0.command == "git pull" }.map(\.repository).sorted() == ["apart", "ff", "same"])

        #expect(try model("ff").status?.head.behind == 0 && text("ff/a.txt") == "two\n")
        // An edited file the pull doesn't touch stays as it was.
        #expect(try model("apart").status?.head.behind == 0 && text("apart/a.txt") == "two\n" && text("apart/b.txt") == "mine\n")
        // git refused: nothing moved.
        let same = try model("same")
        #expect(same.status?.head.oid == sameHead && same.status?.head.behind == 1 && text("same/a.txt") == "mine\n")
        #expect((same.operationError as? GitCommandError)?.kind == .localChangesWouldBeOverwritten)
        let diverged = try model("diverged")
        #expect(diverged.status?.head.oid == divergedHead && diverged.status?.head.ahead == 1 && diverged.status?.head.behind == 1)
        #expect(diverged.operationError == nil)
        // "same" can still be tried once its file is committed or put back.
        #expect(list.pullableCount == 1)
    }

    /// Each repository has its own remote, one commit behind what is here.
    @Test func pushAllSendsOnlyTheCommitsThatWereShown() async throws {
        let parent = try await makeFolder(repository: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let git = "git -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false"
        let names = ["ready", "edited", "moved", "stale", "diverged", "other", "unpublished", "merging", "current"]
        sh("""
            cd '\(parent.path)' && for name in \(names.joined(separator: " ")); do \
            git init -q --bare -b main $name.git && git clone -q $name.git $name 2>/dev/null && cd $name && echo one > a.txt && git add . \
            && \(git) commit -q -m one && git push -q -u origin main && cd .. || exit 1; done
            for name in stale diverged; do git clone -q $name.git theirs && (cd theirs && \(git) commit -q --allow-empty -m theirs && git push -q) \
            && rm -rf theirs || exit 1; done
            (cd diverged && git fetch -q) && (cd other && git switch -q -c feature --track origin/main) && (cd unpublished && git switch -q -c feature)
            for name in ready edited moved stale diverged other unpublished merging; do (cd $name && \(git) commit -q --allow-empty -m mine) || exit 1; done
            (cd ready && \(git) commit -q --allow-empty -m 'mine too') && echo mine > edited/a.txt
            cd merging && git switch -q -c side HEAD~1 && echo side > b.txt && git add . && \(git) commit -q -m side && git switch -q main \
            && \(git) merge -q --no-commit --no-ff side
            """)
        let list = RepositoryList(database: try AppDatabase.inMemory(), git: self.git)
        await list.add(names.map { parent.appendingPathComponent($0) }, select: false)
        try await waitForModels(list, count: names.count)
        for _ in 0..<200 where list.models.contains(where: { $0.status == nil || $0.isRefreshing }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        func model(_ name: String) throws -> RepositoryModel { try #require(list.models.first { $0.record.name == name }) }

        #expect(list.pushable.map(\.record.name) == ["ready", "edited", "moved", "stale"])
        #expect(list.pushedOneByOne.map(\.record.name) == ["diverged", "other", "unpublished", "merging"])
        let newest = try #require(await list.pushCandidates(commitLimit: 1).first)
        #expect(newest.commits.map(\.message) == ["mine too"] && newest.olderCount == 1)
        let candidates = await list.pushCandidates()
        #expect(candidates.map { $0.commits.map(\.message) } == [["mine too", "mine"], ["mine"], ["mine"], ["mine"]])
        #expect(candidates.allSatisfy { $0.olderCount == 0 })

        // Committed while the list was on screen: not what the user saw.
        sh("cd '\(parent.path)/moved' && \(git) commit -q --allow-empty -m unseen")
        // A fetch running on one is waited for, not taken for a change, and
        // so is one that starts once the push has.
        let edited = try model("edited"), ready = try model("ready")
        async let running = edited.run(.fetch, interactive: false)
        while edited.runningOperation == nil { await Task.yield() }
        async let starting = ready.run(.fetch, interactive: false)
        await list.pushAll(candidates)
        _ = await (running, starting)

        let summary = try #require(list.syncSummary)
        #expect(summary.operation == .push && summary.done.sorted() == ["edited", "ready"])
        #expect(summary.skipped == ["moved"] && summary.failed == ["stale"] && !list.isPushingAll)
        #expect((try model("stale").operationError as? GitCommandError)?.kind == .nonFastForward)
        #expect(list.log.entries.filter { $0.command == "git push" }.map(\.repository).sorted() == ["edited", "ready", "stale"])
        // Every commit of every branch each remote has now, newest first.
        var remotes: [String: String] = [:]
        for name in names {
            remotes[name] = try await self.git.run(["log", "--all", "--topo-order", "--format=%s"], in: parent.appendingPathComponent("\(name).git"))
                .stdoutText.split(separator: "\n").joined(separator: ", ")
        }
        #expect(remotes == [
            "ready": "mine too, mine, one", "edited": "mine, one", "moved": "one", "stale": "theirs, one", "diverged": "theirs, one",
            "other": "one", "unpublished": "one", "merging": "one", "current": "one",
        ])
        #expect(try String(contentsOf: parent.appendingPathComponent("edited/a.txt"), encoding: .utf8) == "mine\n")
        #expect(try model("ready").status?.head.ahead == 0)
    }

    @Test func aCommitMadeOutsideShowsInARepositoryNotOnScreen() async throws {
        let repo = try await makeFolder(repository: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        let commit = "cd '\(repo.path)' && git -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false commit -q --allow-empty -m"
        sh("\(commit) one")
        let list = RepositoryList(database: try AppDatabase.inMemory(), git: git)
        await list.add([repo], select: false)
        try await waitForModels(list, count: 1)
        let model = try #require(list.models.first)
        for _ in 0..<100 where model.lastCommit == nil || model.isRefreshing { try await Task.sleep(for: .milliseconds(20)) }
        #expect(list.selectedModel !== model && model.lastCommit?.message == "one")
        // The stream starts once the git directory is known.
        try await Task.sleep(for: .milliseconds(500))

        // As in Terminal: nothing in the app asks for a refresh.
        sh("\(commit) two")
        for _ in 0..<150 where model.lastCommit?.message != "two" { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.lastCommit?.message == "two")
    }
}
