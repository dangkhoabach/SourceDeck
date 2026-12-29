import Foundation
import Testing
@testable import SourceDeckCore

/// Signing with real keys and a real agent, through the app's own commands.
@Suite struct SigningCommitTests {
    @Test func aKeyFileSignsCommitsAndTagsWithAMessage() async throws {
        let box = try await SigningSandbox()
        try await box.signWithSSH(try await box.makeKey(), tags: true)
        #expect(try await box.repository.signingStatus().problem == nil)
        try await box.edit()
        _ = try await box.repository.commit("two\n")
        #expect(try await box.isSigned())
        _ = try await box.repository.commit("two again\n", amend: true)
        #expect(try await box.isSigned())
        _ = try await box.repository.createTag("v1", at: "HEAD", message: "one\n", signed: true)
        #expect(try await box.isSigned("v1"))
        // A tag without a message can't hold a signature.
        _ = try await box.repository.createTag("light", at: "HEAD")
        #expect(try await box.run("cat-file", "-t", "light") == "commit\n")
    }

    @Test func aKeyThatOnlyTheAgentHasSigns() async throws {
        let box = try await SigningSandbox(agent: true)
        let key = try await box.makeKey(publicOnly: true)
        try await box.signWithSSH(key)
        try await box.edit()
        #expect(await box.failure { _ = try await box.repository.commit("two\n") } == .keyNotInAgent)
        try await box.startAgent()
        #expect(await box.failure { _ = try await box.repository.commit("two\n") } == .keyNotInAgent)
        let away = String(key.dropLast(4)) + "-away"
        try await box.addToAgent(away, asking: true)
        #expect(await box.failure { _ = try await box.repository.commit("two\n") } == .refusedByAgent)
        try await box.addToAgent(away)
        _ = try await box.repository.commit("two\n")
        #expect(try await box.isSigned())
    }

    /// Nothing can type a passphrase here: git has to give up, not wait.
    @Test func aKeyWithAPassphraseFailsAtOnceAndKeepsWhatIsStaged() async throws {
        let box = try await SigningSandbox()
        try await box.signWithSSH(try await box.makeKey(passphrase: "secret"))
        try await box.edit()
        let before = try await box.run("rev-parse", "HEAD"), start = ContinuousClock.now
        #expect(await box.failure { _ = try await box.repository.commit("two\n") } == .keyNeedsPassphrase)
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(try await box.run("rev-parse", "HEAD") == before)
        #expect(try await box.run("status", "--porcelain") == "M  f.txt\n")
    }

    @Test func whatIsMissingIsNamed() async throws {
        let box = try await SigningSandbox()
        try await box.edit()
        func commit() async throws { _ = try await box.repository.commit("two\n") }
        /// Found before trying, and told from git's words when it is tried.
        func expect(_ failure: SigningFailure, _ line: Int = #line) async throws {
            #expect(try await box.repository.signingStatus().problem == failure, "line \(line)")
            #expect(await box.failure(of: commit) == failure, "line \(line)")
        }
        try await box.signWithSSH(nil)
        try await expect(.noKey)
        try await box.run("config", "user.signingkey", "~/no-such-key.pub")
        try await expect(.keyFileMissing)
        let key = try await box.makeKey()
        try await box.run("config", "user.signingkey", "~/key.pub")
        try await box.run("config", "gpg.ssh.program", "/nonexistent/op-ssh-sign")
        try await expect(.programMissing("/nonexistent/op-ssh-sign"))
        try await box.run("config", "--unset", "gpg.ssh.program")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: String(key.dropLast(4)))
        #expect(await box.failure(of: commit) == .keyFileReadableByOthers)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: String(key.dropLast(4)))
        try await commit()
        #expect(try await box.isSigned())
    }

    @Test func gpgIsMissing() async throws {
        let box = try await SigningSandbox()
        try await box.edit()
        try await box.run("config", "commit.gpgsign", "true")
        for format in ["openpgp", "x509"] {
            try await box.run("config", "gpg.format", format)
            try await box.run("config", "gpg.\(format).program", "no-such-program")
            #expect(try await box.repository.signingStatus().problem == .programMissing("no-such-program"))
            #expect(await box.failure { _ = try await box.repository.commit("two\n") } == .programMissing("no-such-program"))
        }
    }

    /// Cherry-pick, a rebase and a tag end with other words than a commit.
    @Test func otherCommandsThatSignAreToldApartToo() async throws {
        let box = try await SigningSandbox()
        try await box.run("switch", "-q", "-c", "side")
        try box.write("side.txt", "side\n")
        try await box.run("add", "side.txt")
        try await box.run("commit", "-q", "-m", "side")
        try await box.run("switch", "-q", "main")
        try await box.edit()
        try await box.run("commit", "-q", "-m", "two")
        try await box.signWithSSH(try await box.makeKey(publicOnly: true), tags: true)
        let side = try #require(try await box.repository.log(revision: "side", limit: 1).first)
        #expect(await box.failure { _ = try await box.repository.cherryPick(side) } == .keyNotInAgent)
        // Stopped half way: the app offers to abort it.
        #expect(try await box.repository.status().state == .cherryPicking)
        _ = try await box.repository.abortInProgress()
        #expect(await box.failure { _ = try await box.repository.createTag("v1", at: "HEAD", message: "one\n", signed: true) } == .keyNotInAgent)
        #expect(await box.failure { _ = try await box.run("rebase", "side") } == .keyNotInAgent)
        // A merge is staged, not committed; the commit is what fails.
        try await box.run("rebase", "--abort")
        _ = try await box.repository.merge("side", fastForward: false)
        #expect(await box.failure { _ = try await box.repository.commit("merge\n") } == .keyNotInAgent)
        #expect(try await box.repository.status().state == .merging)
    }

    /// Only where git will sign, and as soon as the setting changes.
    @Test func aSignedCommandMayTakeLonger() async throws {
        let box = try await SigningSandbox()
        func timeouts() async -> [Duration] {
            [await box.repository.timeout(signedWhen: \.signsCommits), await box.repository.timeout(signedWhen: \.signsTags)]
        }
        #expect(await timeouts() == [.seconds(30), .seconds(30)])
        try await box.signWithSSH(nil)
        #expect(await timeouts() == [.seconds(120), .seconds(30)])
        try await box.run("config", "tag.gpgsign", "on")
        try await box.run("config", "commit.gpgsign", "false")
        #expect(await timeouts() == [.seconds(30), .seconds(120)])
    }
}

/// What git 2.54 and OpenSSH 10.6 print, and what must not be taken for it.
@Suite struct SigningFailureTests {
    static let end = "\n\nfatal: failed to write commit object"

    @Test(arguments: [
        (#"error: Enter passphrase for "/h/k": Load key "/h/k": incorrect passphrase supplied to decrypt private key?"# + end, SigningFailure.keyNeedsPassphrase),
        (#"error: No private key found for public key "/h/k.pub"?"# + end, .keyNotInAgent),
        ("error: Couldn't load public key /h/k.pub: No such file or directory?" + end, .keyFileMissing),
        ("fatal: either user.signingkey or gpg.ssh.defaultKeyCommand needs to be configured", .noKey),
        ("error: Signing file /tmp/.git_signing_buffer_tmpHqjiCy\nCouldn't sign message (signer): agent refused operation?" + end, .refusedByAgent),
        ("error: cannot run gpg: No such file or directory\nerror: gpg failed to sign the data:\n(no gpg output)\nfatal: failed to write commit object", .programMissing("gpg")),
        ("error: cannot run gpgsm: No such file or directory\nerror: gpg failed to sign the data:\n(no gpg output)\nfatal: failed to write commit object", .programMissing("gpgsm")),
        ("fatal: cannot exec '/Applications/My App/sign': No such file or directory\nerror: \nfatal: failed to write commit object", .programMissing("/Applications/My App/sign")),
        ("error: gpg failed to sign the data:\n[GNUPG:] KEY_CONSIDERED\ngpg: signing failed: No secret key\nfatal: failed to write commit object", .programHasNoKey),
        ("error: gpg failed to sign the data:\n[GNUPG:] PINENTRY_LAUNCHED 1 curses\ngpg: signing failed: Inappropriate ioctl for device\n[GNUPG:] FAILURE sign 83918950\n\nfatal: failed to write commit object", .programCannotAsk),
        ("error: gpg failed to sign the data:\ngpg: signing failed: No pinentry\n\nerror: unable to sign the tag", .programCannotAsk),
        ("error: gpg failed to sign the data:\ngpg: using \"AB\" as default secret key for signing\ngpg: signing failed: Operation cancelled\n[GNUPG:] FAILURE sign 83886179\n\nfatal: failed to write commit object",
         .programFailed("gpg: signing failed: Operation cancelled")),
        ("error: gpg failed to sign the data:\n(no gpg output)\nfatal: failed to write commit object", .programFailed("")),
        (#"error: No private key found for public key "/h/k.pub"?"# + "\n\nerror: unable to sign the tag\nThe tag message has been left in .git/TAG_EDITMSG", .keyNotInAgent),
    ])
    func isToldApart(output: String, failure: SigningFailure) {
        #expect(GitErrorClassifier.classify(output) == .signing(failure))
    }

    @Test(arguments: [
        "error: insufficient permission for adding an object to repository database .git/objects\nfatal: failed to write commit object",
        "fatal: cannot exec '.git/hooks/pre-commit': No such file or directory",
        "error: cannot run .git/hooks/pre-commit: No such file or directory",
    ])
    func anotherFailureIsNotASignature(output: String) {
        #expect(GitErrorClassifier.classify(output) == .other)
    }
}

@Suite struct SigningStatusTests {
    private func parse(_ entries: [(scope: String, setting: String)]) -> SigningStatus {
        SigningStatus.parse(Data(entries.map { "\($0.scope)\0\($0.setting)\0" }.joined().utf8))
    }

    @Test func nothingConfiguredSignsNothing() {
        #expect(parse([]) == SigningStatus())
        #expect(!SigningStatus().signsCommits)
    }

    @Test func theLastScopeWins() {
        let status = parse([("global", "commit.gpgsign\ntrue"), ("global", "gpg.format\nssh"), ("global", "user.signingkey\n~/.ssh/id.pub"),
                            ("local", "commit.gpgsign\nfalse"), ("local", "user.signingkey\nkey::ssh-ed25519 made-up")])
        #expect(!status.signsCommits)
        #expect(status.scope == .local)
        #expect(status.format == .ssh)
        #expect(status.key == "key::ssh-ed25519 made-up")
    }

    @Test(arguments: [("true", true), ("Yes", true), ("on", true), ("1", true), ("0", false), ("no", false), ("off", false), ("", false)])
    func readsBooleansAsGitDoes(value: String, isOn: Bool) {
        #expect(parse([("local", "tag.gpgsign\n" + value)]).signsTags == isOn)
    }

    @Test func aNameAloneMeansTrue() { #expect(parse([("local", "commit.gpgsign")]).signsCommits) }

    @Test func gitTooOldForSSHIsSaid() {
        let status = parse([("local", "commit.gpgsign\ntrue"), ("local", "gpg.format\nssh"), ("local", "user.signingkey\nssh-ed25519 made-up")])
        let root = FileManager.default.temporaryDirectory
        #expect(status.findProblem(environment: GitEnvironment(), root: root, version: GitVersion(major: 2, minor: 33, patch: 9)) == .gitTooOld)
        #expect(status.findProblem(environment: GitEnvironment(), root: root, version: GitVersion(major: 2, minor: 34, patch: 0)) == nil)
    }
}

/// How long it takes, by hand: `SIGNING_TIMING=1`, and by itself.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SIGNING_TIMING"] != nil, "a measurement, run by hand"))
struct SigningTimingTests {
    @Test func readingTheStatusAndSigning() async throws {
        let box = try await SigningSandbox()
        let key = try await box.makeKey()
        func milliseconds(_ count: Int, _ body: () async throws -> Void) async throws -> [Double] {
            var times: [Double] = []
            for _ in 0..<count {
                let start = ContinuousClock.now
                try await body()
                times.append((ContinuousClock.now - start) / .milliseconds(1))
            }
            return times.sorted()
        }
        var n = 0
        func commits() async throws -> [Double] {
            try await milliseconds(20) {
                n += 1
                try await box.edit("\(n)\n")
                _ = try await box.repository.commit("\(n)\n")
            }
        }
        let plain = try await commits()
        try await box.signWithSSH(key)
        let status = try await milliseconds(20) { _ = try await box.repository.signingStatus() }
        let signed = try await commits()
        print(String(format: "H6 status: median %.1f ms, slowest %.1f ms", status[10], status[19]))
        print(String(format: "H14 commit: median %.1f ms unsigned, %.1f ms signed", plain[10], signed[10]))
        #expect(status[10] <= 60)
        #expect(signed[10] - plain[10] <= 100)
    }
}
