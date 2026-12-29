import Foundation
import Testing
@testable import SourceDeckCore

/// Which keys there are to choose from, and whether one can sign.
@Suite struct SigningKeyTests {
    @Test func namesTypesAndFingerprintsAsSSHDoes() async throws {
        let box = try await SigningSandbox()
        for (name, type) in [("a", "ed25519"), ("b", "ecdsa"), ("c", "rsa")] {
            let file = try await box.makeKey(".ssh/" + name, type: type)
            let line = try String(contentsOfFile: file, encoding: .utf8)
            let key = try #require(SigningKey(line: line, file: (name, file)))
            let said = try await box.git.runSSHTool("ssh-keygen", ["-lf", file]).stdoutText
            #expect(said.contains(" \(key.fingerprint) ") && said.contains("(\(key.type))"))
            #expect(key.setting == file && key.name == name)
        }
        for line in ["", "# a note", "ssh-ed25519", "ssh-ed25519 ???", "ssh-ed25519-cert-v01@openssh.com AAAA x"] {
            #expect(SigningKey(line: line, file: nil) == nil)
        }
    }

    /// The one with no private half in sight comes last; the agent's own
    /// between; one that is in both is its file. No private key is read.
    @Test func thoseInTheFolderAndInTheAgent() async throws {
        let box = try await SigningSandbox(agent: true)
        try await box.startAgent()
        _ = try await box.makeKey(".ssh/a-public", publicOnly: true)
        let both = try await box.makeKey(".ssh/both")
        try await box.addToAgent(String(both.dropLast(4)))
        let loaded = try await box.makeKey("elsewhere")
        try await box.addToAgent(String(loaded.dropLast(4)))
        try Data("not a key".utf8).write(to: box.home.appendingPathComponent(".ssh/notes.pub"))
        // Unreadable, so opening it would show.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: String(both.dropLast(4)))

        let keys = await GitRepository.signingKeys(git: box.git)
        #expect(keys.map(\.name) == ["both", "test@example.com", "a-public"])
        #expect(keys.first?.setting == "~/.ssh/both.pub")
        #expect(keys[1].setting.hasPrefix("key::ssh-ed25519 AAAA"))
    }

    /// However it is written, the key it means.
    @Test func theKeyAConfigurationNames() async throws {
        let box = try await SigningSandbox()
        let file = try await box.makeKey(".ssh/id")
        let line = try String(contentsOfFile: file, encoding: .utf8)
        let expected = try #require(await box.repository.signingKey(file))
        #expect(expected.name == "id" && expected.setting == "~/.ssh/id.pub")
        for setting in ["~/.ssh/id", "~/.ssh/id.pub", String(file.dropLast(4)), line, "key::" + line] {
            #expect(await box.repository.signingKey(setting)?.id == expected.id)
        }
        for setting in ["~/.ssh/none", "0123456789ABCDEF", ""] { #expect(await box.repository.signingKey(setting) == nil) }
    }

    @Test func noneAtAll() async throws {
        let box = try await SigningSandbox()
        #expect(await GitRepository.signingKeys(git: box.git).isEmpty)
    }

    @Test func theTestSignsNothingThatStays() async throws {
        let box = try await SigningSandbox(agent: true)
        try await box.startAgent()
        let key = try await box.makeKey()
        let config = box.localConfig
        try await box.repository.testSigning(SigningSetup(key: key, signsTags: false))
        let loaded = try await box.makeKey("loaded")
        try await box.addToAgent(String(loaded.dropLast(4)))
        let literal = try #require(await GitRepository.signingKeys(git: box.git).first)
        try await box.repository.testSigning(SigningSetup(key: literal.setting, signsTags: false))
        #expect(box.localConfig == config)
        #expect(try await box.run("rev-list", "--count", "--all") == "1\n")
        #expect(try await box.run("status", "--porcelain").isEmpty)
    }

    @Test func theTestSaysWhy() async throws {
        let box = try await SigningSandbox(agent: true)
        try await box.startAgent()
        let locked = try await box.makeKey("locked", passphrase: "made-up")
        let away = try await box.makeKey("away", publicOnly: true)
        func failure(_ key: String?) async -> SigningFailure? {
            do { try await box.repository.testSigning(key.map { SigningSetup(key: $0, signsTags: false) }) } catch { return error as? SigningFailure }
            return nil
        }
        #expect(await failure(locked) == .keyNeedsPassphrase)
        #expect(await failure(away) == .keyNotInAgent)
        #expect(await failure(box.home.path + "/nothing.pub") == .keyFileMissing)
        // By a name of its own: this Mac may have a gpg.
        try await box.setGlobal("gpg.program", "no-such-gpg")
        #expect(await failure(nil) == .programMissing("no-such-gpg"))
        try await box.run("config", "gpg.format", "ssh")
        #expect(await failure(nil) == .noKey)
    }

    @Test func theTestWorksBeforeTheFirstCommit() async throws {
        let box = try await SigningSandbox()
        try await box.run("checkout", "-q", "--orphan", "new")
        try await box.repository.testSigning(SigningSetup(key: try await box.makeKey(), signsTags: false))
    }

    @Test func anAgentOnlySSHKnowsOf() async throws {
        let box = try await SigningSandbox(agent: true)
        #expect(await box.repository.agentOnlySSHKnows(host: nil) == nil)
        try FileManager.default.createDirectory(at: box.home.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        func config(_ text: String) throws { try Data(text.utf8).write(to: box.home.appendingPathComponent(".ssh/config")) }
        try config("Host git.example.com\n  IdentityAgent \"/made up/agent.sock\"\n")
        #expect(await box.repository.agentOnlySSHKnows(host: "git.example.com") == "/made up/agent.sock")
        #expect(await box.repository.agentOnlySSHKnows(host: nil) == nil)
        for ordinary in ["SSH_AUTH_SOCK", "none", box.socket] {
            try config("Host *\n  IdentityAgent \(ordinary)\n")
            #expect(await box.repository.agentOnlySSHKnows(host: "git.example.com") == nil)
        }
    }
}

/// Turning signing on and off writes only the repository's own `.git/config`,
/// only what was shown, and gives back what was there.
@Suite struct LocalSigningConfigTests {
    private struct Box {
        let box: SigningSandbox
        var backup: URL { box.home.appendingPathComponent("store/signing.json") }
        var global: String { get throws { try String(contentsOf: box.home.appendingPathComponent("gitconfig"), encoding: .utf8) } }

        func turnOn(_ setup: SigningSetup) async throws {
            _ = try await box.repository.apply(box.repository.signingStatus().turnedOn(setup), backup: backup, turningOff: false)
        }

        @discardableResult
        func turnOff() async throws -> String {
            let change = try await box.repository.signingStatus().turnedOff(backup: backup)
            _ = try await box.repository.apply(change, backup: backup, turningOff: true)
            return change.commands
        }
    }

    @Test func onAndOffLeavesTheFileAsItWas() async throws {
        let box = Box(box: try await SigningSandbox())
        let (local, global) = (box.box.localConfig, try box.global)
        let key = try await box.box.makeKey(".ssh/id")
        let setup = SigningSetup(key: "~/.ssh/id.pub", signsTags: true)
        #expect(try await box.box.repository.signingStatus().turnedOn(setup).commands == """
            git config --local gpg.format ssh
            git config --local user.signingkey ~/.ssh/id.pub
            git config --local commit.gpgsign true
            git config --local tag.gpgsign true
            """)
        #expect(box.box.localConfig == local)
        try await box.turnOn(setup)
        let status = try await box.box.repository.signingStatus()
        #expect(status.signsCommits && status.signsTags && status.scope == .local && status.problem == nil)
        #expect(key.hasSuffix("/.ssh/id.pub"))
        try await box.box.edit()
        _ = try await box.box.repository.commit("two\n")
        #expect(try await box.box.isSigned())
        let permissions = try FileManager.default.attributesOfItem(atPath: box.backup.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)

        try await box.turnOff()
        #expect(box.box.localConfig == local)
        #expect(try box.global == global)
        #expect(!FileManager.default.fileExists(atPath: box.backup.path))
    }

    @Test func whatWasThereComesBack() async throws {
        let box = Box(box: try await SigningSandbox())
        for (name, value) in [("gpg.format", "openpgp"), ("user.signingkey", "OLD KEY"), ("commit.gpgsign", "false")] {
            try await box.box.run("config", name, value)
        }
        let local = box.box.localConfig
        try await box.turnOn(SigningSetup(key: "~/a key.pub", signsTags: false))
        #expect(try await box.box.repository.signingStatus().key == "~/a key.pub")
        // A second time, with another key: still what was there at first.
        try await box.turnOn(SigningSetup(key: "~/b.pub", signsTags: true))
        try await box.turnOff()
        #expect(box.box.localConfig == local)
    }

    /// Changed in Terminal meanwhile: that stays, but nothing signs any more.
    @Test func whatTheUserChangedSinceStays() async throws {
        let box = Box(box: try await SigningSandbox())
        try await box.turnOn(SigningSetup(key: "~/a.pub", signsTags: false))
        try await box.box.run("config", "user.signingkey", "~/mine.pub")
        try await box.turnOff()
        let status = try await box.box.repository.signingStatus()
        #expect(status.key == "~/mine.pub" && !status.signsCommits)
    }

    @Test func signingFromTheGlobalConfigurationIsTurnedOffHere() async throws {
        let box = Box(box: try await SigningSandbox())
        for (name, value) in [("gpg.format", "ssh"), ("user.signingkey", "~/a.pub"), ("commit.gpgsign", "true"), ("tag.gpgsign", "true")] {
            try await box.box.setGlobal(name, value)
        }
        let (local, global) = (box.box.localConfig, try box.global)
        let status = try await box.box.repository.signingStatus()
        #expect(status.scope == .global)
        #expect(try await box.turnOff() == "git config --local commit.gpgsign false\ngit config --local tag.gpgsign false")
        #expect(try await box.box.repository.signingStatus().signsCommits == false)
        #expect(try await box.box.repository.globalSigningStatus().signsCommits)
        // And on again, the way it is set up already.
        try await box.turnOn(SigningSetup(key: nil, signsTags: true))
        #expect(try await box.box.repository.signingStatus().signsCommits)
        #expect(try box.global == global)
        #expect(box.box.localConfig != local)
    }

    /// Turned on over a global configuration and then, in Terminal, for every
    /// repository: bringing back "nothing" would leave it on.
    @Test func offMeansOffWhateverElseChanged() async throws {
        let box = Box(box: try await SigningSandbox())
        try await box.turnOn(SigningSetup(key: "~/a.pub", signsTags: true))
        try await box.box.setGlobal("commit.gpgsign", "true")
        try await box.turnOff()
        let status = try await box.box.repository.signingStatus()
        #expect(!status.signsCommits && !status.signsTags)
    }

    @Test func aNameThereTwiceCanBeChanged() async throws {
        let box = Box(box: try await SigningSandbox())
        try await box.box.run("config", "--add", "user.signingkey", "one")
        try await box.box.run("config", "--add", "user.signingkey", "two")
        try await box.turnOn(SigningSetup(key: "~/a.pub", signsTags: false))
        #expect(try await box.box.repository.signingStatus().key == "~/a.pub")
        try await box.turnOff()
        #expect(try await box.box.repository.signingStatus().key == "two")
    }

    /// git can't write the file: all of it is as before, and nothing is kept.
    @Test func aFailureChangesNothing() async throws {
        let box = Box(box: try await SigningSandbox())
        let local = box.box.localConfig
        let lock = box.box.url.appendingPathComponent(".git/config.lock")
        let change = try await box.box.repository.signingStatus().turnedOn(SigningSetup(key: "~/a.pub", signsTags: true))
        try Data().write(to: lock)
        await #expect(throws: GitCommandError.self) {
            try await box.box.repository.apply(change, backup: box.backup, turningOff: false)
        }
        try FileManager.default.removeItem(at: lock)
        #expect(box.box.localConfig == local)
        #expect(!FileManager.default.fileExists(atPath: box.backup.path))
        // The second of its lines fails: the first is taken back.
        let half = SigningChange(steps: [["config", "--local", "gpg.format", "ssh"], ["config", "--local", "no-section", "x"]])
        await #expect(throws: GitCommandError.self) {
            try await box.box.repository.apply(half, backup: box.backup, turningOff: false)
        }
        #expect(box.box.localConfig == local)
    }

    /// Pasted into a shell, the commands do what the app does.
    @Test(arguments: ["~/.ssh/id.pub", "~/a key's.pub", "key::ssh-ed25519 AAAA+/=", "$(touch no)"])
    func theCommandsCanBePasted(key: String) async throws {
        let box = try await SigningSandbox()
        let change = try await box.repository.signingStatus().turnedOn(SigningSetup(key: key, signsTags: false))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", change.commands]
        process.currentDirectoryURL = box.url
        process.environment = box.git.environment.variables(readOnly: false)
        #expect(try await ProcessRunner.run(process, stdin: nil, timeout: .seconds(20)).exitCode == 0)
        let expected = key.hasPrefix("~/") ? box.home.path + key.dropFirst(1) : key
        #expect(try await box.repository.signingStatus().key == expected)
        #expect(SigningChange.globalCommands(SigningSetup(key: "~/a.pub", signsTags: false))
            == "git config --global gpg.format ssh\ngit config --global user.signingkey ~/a.pub\ngit config --global commit.gpgsign true")
    }

    @Test func aTagIsSignedOnlyWhenAsked() async throws {
        let box = try await SigningSandbox()
        try await box.signWithSSH(try await box.makeKey(), tags: true)
        _ = try await box.repository.createTag("signed", at: "HEAD", message: "one\n", signed: true)
        _ = try await box.repository.createTag("plain", at: "HEAD", message: "one\n")
        #expect(try await box.isSigned("signed"))
        #expect(try await !box.isSigned("plain"))
    }
}
