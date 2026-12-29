@testable import SourceDeckCore
import Foundation
import Testing
@testable import SourceDeck

/// Turning commit signing on, testing it and turning it off, with keys made
/// for one test in its own home folder: nothing here reads or changes the
/// keys, the agent or the configuration of this Mac.
@MainActor
@Suite struct SigningFlowTests {
    @MainActor private final class Sandbox {
        let home: URL
        var url: URL { home.appendingPathComponent("repo", isDirectory: true) }
        let git: GitProcess

        init() throws {
            let root = URL(fileURLWithPath: realpath(NSTemporaryDirectory(), nil).map { String(cString: $0) } ?? NSTemporaryDirectory())
            home = root.appendingPathComponent("dkbsc-app-\(UUID().uuidString)", isDirectory: true)
            for folder in ["repo", ".ssh"] {
                try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            let config = home.appendingPathComponent("gitconfig")
            try Data("[user]\n\tname = Test\n\temail = test@example.com\n[init]\n\tdefaultBranch = main\n".utf8).write(to: config)
            git = GitProcess(environment: GitEnvironment(home: home.path, sshAuthSock: nil,
                                                         extraVariables: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": config.path]))
        }

        deinit { try? FileManager.default.removeItem(at: home) }

        func run(_ arguments: String...) async throws { _ = try await git.run(arguments, in: url) }

        func edit(_ text: String) async throws {
            try Data(text.utf8).write(to: url.appendingPathComponent("f.txt"))
            try await run("add", "f.txt")
        }

        func makeKey(_ name: String, passphrase: String = "") throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            process.arguments = ["-q", "-t", "ed25519", "-N", passphrase, "-C", "test@example.com", "-f", home.appendingPathComponent(".ssh/\(name)").path]
            try process.run()
            process.waitUntilExit()
        }

        func read(_ path: String) -> String? { try? String(contentsOf: home.appendingPathComponent(path), encoding: .utf8) }
    }

    private func open(_ sandbox: Sandbox) async throws -> RepositoryModel {
        try await sandbox.run("init", "-q")
        try await sandbox.edit("one\n")
        try await sandbox.run("commit", "-q", "-m", "one")
        let database = try AppDatabase.inMemory()
        let record = try RepositoryStore(dbQueue: database.dbQueue).add(path: sandbox.url.path)
        let model = RepositoryModel(record: record, git: sandbox.git, log: OperationLog(), drafts: CommitDraftStore(dbQueue: database.dbQueue),
                                    conflictStore: ConflictStore(directory: sandbox.home.appendingPathComponent("store", isDirectory: true)),
                                    trustedKeys: TrustedKeys(file: sandbox.home.appendingPathComponent("store/signers")))
        await model.refresh()
        await model.signing.refresh()
        return model
    }

    private func commit(_ model: RepositoryModel, _ sandbox: Sandbox, _ text: String) async throws {
        try await sandbox.edit(text)
        await model.refresh()
        model.composer.draft = CommitDraft(keyword: .update, lines: [.init(text: text.trimmingCharacters(in: .newlines))])
        await model.composer.commit(push: false)
    }

    /// Whoever has a key: the seal, Turn On, Commit. No Terminal.
    @Test func threeClicksToASignedCommit() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeKey("id_ed25519")
        let model = try await open(sandbox), signing = model.signing
        let before = sandbox.read("repo/.git/config"), global = sandbox.read("gitconfig")
        #expect(signing.mark == .off)

        await signing.loadKeys()                      // 1: the seal opens the sheet
        #expect(signing.commands == """
            git config --local gpg.format ssh
            git config --local user.signingkey ~/.ssh/id_ed25519.pub
            git config --local commit.gpgsign true
            git config --local tag.gpgsign true
            """)
        #expect(sandbox.read("repo/.git/config") == before)
        await signing.turnOn()                        // 2
        #expect(signing.mark == .on && signing.outcome == .works && signing.currentKey?.name == "id_ed25519")
        try await commit(model, sandbox, "two\n")     // 3
        #expect(model.operationError == nil)
        let object = try await sandbox.git.run(["cat-file", "-p", "HEAD"], in: sandbox.url).stdoutText
        #expect(object.contains("-----BEGIN SSH SIGNATURE-----"))

        signing.askToTurnOff()
        await signing.turnOff(try #require(signing.turningOff))
        #expect(signing.mark == .off)
        #expect(sandbox.read("repo/.git/config") == before)
        #expect(sandbox.read("gitconfig") == global)
    }

    /// Turned on, it would only stop the next commit.
    @Test func aKeyThatCannotSignIsNotTurnedOn() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeKey("locked", passphrase: "made-up")
        let model = try await open(sandbox), signing = model.signing
        let before = sandbox.read("repo/.git/config")
        await signing.loadKeys()
        await signing.turnOn()
        #expect(signing.outcome == .failed(.keyNeedsPassphrase, command: "ssh-add --apple-use-keychain ~/.ssh/locked"))
        #expect(signing.mark == .off && sandbox.read("repo/.git/config") == before)
    }

    /// A commit that couldn't be signed turns the seal amber; the next that
    /// could turns it back.
    @Test func theSealFollowsRealCommits() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeKey("a")
        let model = try await open(sandbox), signing = model.signing
        await signing.loadKeys()
        await signing.turnOn()
        let key = sandbox.home.appendingPathComponent(".ssh/a"), away = sandbox.home.appendingPathComponent("away")
        try FileManager.default.moveItem(at: key, to: away)
        try await commit(model, sandbox, "two\n")
        #expect(signing.mark == .broken && signing.problem == .failed(.keyNotInAgent, command: nil))
        try FileManager.default.moveItem(at: away, to: key)
        await model.composer.commit(push: false)
        #expect(model.operationError == nil && signing.mark == .on)
    }

    @Test func changesMadeInTerminalShow() async throws {
        let sandbox = try Sandbox()
        let model = try await open(sandbox), signing = model.signing
        await signing.loadKeys()
        #expect(signing.keys?.isEmpty == true && signing.setup == nil)
        for (name, value) in [("gpg.format", "ssh"), ("commit.gpgsign", "true")] { try await sandbox.run("config", name, value) }
        await signing.refresh()
        #expect(signing.mark == .broken && signing.problem == .failed(.noKey, command: nil))
    }

    /// GPG set up in `~/.gitconfig` is turned on as it is, never replaced.
    @Test func whatGitIsSetUpToDoIsOnlyTurnedOn() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeKey("a")
        let gpg = sandbox.home.appendingPathComponent("gpg")
        // Says what gpg does when it has signed.
        try Data("#!/bin/sh\ncat >/dev/null\necho '[GNUPG:] SIG_CREATED D' >&2\necho '-----BEGIN PGP SIGNATURE-----'\n".utf8).write(to: gpg)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gpg.path)
        for (name, value) in [("gpg.program", gpg.path), ("user.signingkey", "MADEUP")] { try await sandbox.run("config", "--global", name, value) }
        let model = try await open(sandbox), signing = model.signing
        await signing.loadKeys()
        #expect(signing.hasOwnSetup && signing.usesOwnSetup)
        #expect(signing.commands == "git config --local commit.gpgsign true\ngit config --local tag.gpgsign true")
        await signing.turnOn()
        #expect(signing.mark == .on && signing.status?.key == "MADEUP")
        signing.usesOwnSetup = false
        #expect(signing.commands?.contains("gpg.format ssh") == true)
    }

    @Test func theKeyPageOfTheHost() async throws {
        let sandbox = try Sandbox()
        let model = try await open(sandbox)
        #expect(model.signing.keyPage == nil)
        try await sandbox.run("remote", "add", "origin", "git@git.example.com:team/app.git")
        await model.refresh()
        #expect(model.signing.keyPage?.url.absoluteString == "https://git.example.com")
    }

    @Test func aTagIsSignedWhenAsked() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeKey("a")
        let model = try await open(sandbox)
        await model.signing.loadKeys()
        await model.signing.turnOn()
        let head = try #require(model.lastCommit)
        await model.branches.createTag("v1", message: "One", signed: true, at: head)
        await model.branches.createTag("v1-plain", message: "One", at: head)
        func text(_ tag: String) async throws -> String { try await sandbox.git.run(["cat-file", "-p", tag], in: sandbox.url).stdoutText }
        #expect(try await text("v1").contains("BEGIN SSH SIGNATURE"))
        #expect(try await !text("v1-plain").contains("BEGIN SSH SIGNATURE"))
    }

    /// Marks come after the list, a batch at a time; trusting a key checks
    /// again, and only the app's own list is written.
    @Test func signaturesInHistory() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeKey("a")
        let model = try await open(sandbox), history = model.history
        await model.signing.loadKeys()
        await model.signing.turnOn()
        for n in 0..<(HistoryModel.signatureBatch + 5) { try await sandbox.run("commit", "-q", "--allow-empty", "-m", "\(n)") }
        let config = sandbox.read("repo/.git/config")
        await model.refresh()
        await history.reload()
        #expect(history.signatures.isEmpty)
        await history.loadSignatures()
        // Not the first commit: it was made before signing was on.
        #expect(history.commits.count == HistoryModel.signatureBatch + 6 && history.signatures.count == HistoryModel.signatureBatch + 5)
        #expect(history.signatures.values.allSatisfy { $0.state == .unknownKey })

        let head = try #require(history.commits.first)
        #expect(history.canTrustKey(of: head) && model.signing.ownKeyIsNotTrusted)
        await history.askToTrustKey(of: head)
        let signer = try #require(history.pendingTrust)
        #expect(signer.email == "test@example.com" && signer.key.fingerprint == model.signing.currentKey?.fingerprint)
        model.trustedKeys.add(signer.key.publicKey, for: signer.email)
        await history.loadSignatures()
        #expect(history.signatures.values.allSatisfy { $0.state == .verified })
        #expect(!history.canTrustKey(of: head) && !model.signing.ownKeyIsNotTrusted)
        #expect(sandbox.read("repo/.git/config") == config)

        model.trustedKeys.remove(try #require(model.trustedKeys.signers.entries.first))
        await history.loadSignatures()
        #expect(history.signatures.values.allSatisfy { $0.state == .unknownKey })
    }

    /// Leaving History stops the check; coming back takes up what is left.
    @Test func leavingHistoryStopsTheCheck() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeKey("a")
        let model = try await open(sandbox), history = model.history
        await model.signing.loadKeys()
        await model.signing.turnOn()
        for n in 0..<60 { try await sandbox.run("commit", "-q", "--allow-empty", "-m", "\(n)") }
        await history.reload()
        let check = Task { await history.loadSignatures() }
        while !history.signatures.values.contains(where: { $0.state != .unread }) { try await Task.sleep(for: .milliseconds(2)) }
        check.cancel()
        await check.value
        #expect(history.signatures.values.contains { $0.state == .unread })
        #expect(!history.signatures.values.contains { $0.state == .uncheckable })
        await history.loadSignatures()
        #expect(history.signatures.count == 60 && history.signatures.values.allSatisfy { $0.state == .unknownKey })
    }

    /// The user's own list is used as it is: nothing is offered to be added.
    @Test func aListGitIsSetUpWithIsLeftAlone() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeKey("a")
        let model = try await open(sandbox), history = model.history
        await model.signing.loadKeys()
        await model.signing.turnOn()
        try await commit(model, sandbox, "two\n")
        let own = sandbox.home.appendingPathComponent("own")
        try Data().write(to: own)
        try await sandbox.run("config", "--global", "gpg.ssh.allowedSignersFile", own.path)
        await model.signing.refresh()
        await history.reload()
        await history.loadSignatures()
        let head = try #require(history.commits.first)
        #expect(history.signatures[head.oid]?.state == .unknownKey && !history.canTrustKey(of: head) && !model.signing.ownKeyIsNotTrusted)
    }

    /// The sheet's test by itself, with a key file: at most 300 ms.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SIGNING_TIMING"] != nil, "a measurement, run by hand"))
    func howLongTheTestTakes() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeKey("a")
        let model = try await open(sandbox)
        await model.signing.loadKeys()
        var times: [Double] = []
        for _ in 0..<20 {
            let start = ContinuousClock.now
            await model.signing.test()
            times.append((ContinuousClock.now - start) / .milliseconds(1))
        }
        times.sort()
        print(String(format: "H7 test: median %.1f ms, slowest %.1f ms", times[10], times[19]))
        #expect(model.signing.outcome == .works && times[10] <= 300)

        // A whole page: 200 signed commits, two processes at a time.
        await model.signing.turnOn()
        for n in 0..<200 { try await sandbox.run("commit", "-q", "--allow-empty", "-m", "\(n)") }
        await model.history.reload()
        let start = ContinuousClock.now
        await model.history.loadSignatures()
        let page = (ContinuousClock.now - start) / .milliseconds(1)
        print(String(format: "H10 page of 200: %.0f ms", page))
        #expect(page <= 2500 && model.history.signatures.count == 200)
    }
}
