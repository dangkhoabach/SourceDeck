import Foundation
import Testing
@testable import SourceDeckCore

/// `gpg`, `gpgsm` and `gpgconf`, where Homebrew puts them; nil without one.
private let programs: [String]? = {
    let found = ["gpg", "gpgsm", "gpgconf"].compactMap { name in
        ["/opt/homebrew/bin/", "/usr/local/bin/"].map { $0 + name }.first(where: FileManager.default.isExecutableFile)
    }
    return found.count == 3 ? found : nil
}()

/// The same with a real GnuPG, where one is installed. Its keys, its agent
/// and its settings are in the sandbox's own home folder.
@Suite(.enabled(if: programs != nil)) struct RealGPGTests {
    private final class Box {
        let box: SigningSandbox
        var repository: GitRepository { box.repository }

        /// - Parameter pinentry: never one with a window: a test that asked in one would wait for ever.
        init(pinentry: String = "/usr/bin/false") async throws {
            box = try await SigningSandbox()
            let folder = box.home.appendingPathComponent(".gnupg")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data("pinentry-program \(pinentry)\nallow-loopback-pinentry\n".utf8).write(to: folder.appendingPathComponent("gpg-agent.conf"))
            try Data("disable-crl-checks\n".utf8).write(to: folder.appendingPathComponent("gpgsm.conf"))
        }

        /// The agent that gpg started is the sandbox's, and ends with it.
        deinit {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: programs![2])
            process.arguments = ["--kill", "all"]
            process.environment = ["HOME": box.home.path]
            try? process.run()
            process.waitUntilExit()
        }

        @discardableResult
        func gpg(_ arguments: String..., input: String = "", program: Int = 0) async throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: programs![program])
            process.arguments = (program < 2 ? ["--batch", "--yes", "--quiet"] : []) + arguments
            process.environment = ["HOME": box.home.path, "LC_ALL": "en_US.UTF-8"]
            let output = try await ProcessRunner.run(process, stdin: Data(input.utf8), timeout: .seconds(30))
            #expect(output.exitCode == 0, "\(arguments): \(String(decoding: output.stderr, as: UTF8.self))")
            return String(decoding: output.stdout, as: UTF8.self)
        }

        /// - Returns: its fingerprint.
        func makeKey(_ person: String, passphrase: String = "") async throws -> String {
            try await gpg("--pinentry-mode", "loopback", "--passphrase", passphrase, "--quick-gen-key", person, "ed25519", "sign", "never")
            return try await fingerprint(person)
        }

        func fingerprint(_ person: String, program: Int = 0) async throws -> String {
            let line = try await gpg("--with-colons", "--list-keys", person, program: program).split(separator: "\n").first { $0.hasPrefix("fpr:") }
            return try #require(line?.split(separator: ":").last.map(String.init))
        }

        func commit(by email: String = "test@example.com", key: String) async throws {
            try await box.run("-c", "user.email=\(email)", "-c", "user.signingkey=\(key)", "commit", "-q", "--allow-empty", "-S", "-m", "two")
        }

        func state() async throws -> CommitSignature.State {
            let oid = try await box.run("rev-parse", "HEAD").trimmingCharacters(in: .newlines), status = try await repository.signingStatus()
            let list = repository.trustedList(status, appFile: box.home.appendingPathComponent("none"))
            let formats = try await repository.signatureFormats([oid])
            return try #require(try await repository.checkSignatures(formats, in: [oid], with: list, status: status)[oid]).state
        }
    }

    @Test func turnedOnTestedAndUsed() async throws {
        let box = try await Box(), key = try await box.makeKey("Test <test@example.com>")
        try await box.box.setGlobal("user.signingkey", key)
        try await box.repository.testSigning()
        let status = try await box.repository.signingStatus()
        _ = try await box.repository.apply(status.turnedOn(SigningSetup(key: nil, signsTags: true)), backup: box.box.home.appendingPathComponent("backup"), turningOff: false)
        try await box.box.edit()
        _ = try await box.repository.commit("two\n")
        _ = try await box.repository.createTag("v1", at: "HEAD", message: "one\n", signed: true)
        try await box.box.run("verify-tag", "v1")
        #expect(try await box.state() == .verified)
    }

    /// git names a key's first address only; the others count as well, each
    /// as far as it is trusted itself.
    @Test func aKeyWithSeveralAddresses() async throws {
        let box = try await Box(), key = try await box.makeKey("Test <test@example.com>")
        try await box.gpg("--quick-add-uid", key, "Test <work@example.com>")
        for email in ["test@example.com", "Work@example.com"] {
            try await box.commit(by: email, key: key)
            #expect(try await box.state() == .verified, "\(email)")
        }
        try await box.commit(by: "ben@example.com", key: key)
        guard case .signedBy = try await box.state() else { Issue.record("taken for Ben's"); return }

        // Signed for by a trusted key at one of its two addresses.
        let ben = try await box.makeKey("Ben <ben@example.com>")
        try await box.gpg("--quick-add-uid", ben, "Boss <boss@example.com>")
        try await box.gpg("--import-ownertrust", input: "\(ben):2:\n")
        try await box.gpg("--default-key", key, "--quick-sign-key", ben, "Ben <ben@example.com>")
        try await box.commit(by: "ben@example.com", key: ben)
        #expect(try await box.state() == .verified)
        try await box.commit(by: "boss@example.com", key: ben)
        #expect(try await box.state() == .signedBy("ben@example.com"))
    }

    @Test func aKeyNotTrustedThenRevokedThenGone() async throws {
        let box = try await Box(), key = try await box.makeKey("Test <test@example.com>")
        try await box.commit(key: key)
        try await box.gpg("--import-ownertrust", input: "\(key):2:\n")
        #expect(try await box.state() == .unknownKey)
        let revocation = try String(contentsOf: box.box.home.appendingPathComponent(".gnupg/openpgp-revocs.d/\(key).rev"), encoding: .utf8)
        try await box.gpg("--import", input: revocation.replacing("\n:---", with: "\n---"))
        #expect(try await box.state() == .notAccepted)
        try await box.gpg("--delete-secret-and-public-key", key)
        #expect(try await box.state() == .uncheckable)
    }

    @Test(arguments: [("/usr/bin/false", SigningFailure.programCannotAsk), ("/nonexistent/pinentry", .programCannotAsk)])
    func aPassphraseAndNoWindowToAskIn(pinentry: String, failure: SigningFailure) async throws {
        let box = try await Box(pinentry: pinentry), key = try await box.makeKey("Test <test@example.com>", passphrase: "secret words")
        try await box.box.setGlobal("user.signingkey", key)
        await #expect(throws: failure) { try await box.repository.testSigning() }
        try await box.box.setGlobal("user.signingkey", "nobody@example.com")
        await #expect(throws: SigningFailure.programHasNoKey) { try await box.repository.testSigning() }
    }

    /// Its certificate has a name and an address apart from each other.
    @Test func aCertificate() async throws {
        let box = try await Box()
        try await box.box.setGlobal("gpg.format", "x509")
        try await box.box.setGlobal("user.signingkey", "test@example.com")
        let certificate = box.box.home.appendingPathComponent("certificate").path
        let request = box.box.home.appendingPathComponent("request")
        try Data("%no-protection\nKey-Type: RSA\nKey-Length: 2048\nKey-Usage: sign, cert\nSerial: random\nName-DN: CN=Test\nName-Email: test@example.com\n".utf8).write(to: request)
        try await box.gpg("--pinentry-mode", "loopback", "--passphrase-fd", "0", "--output", certificate, "--gen-key", request.path, input: "\n", program: 1)
        try await box.gpg("--import", certificate, program: 1)
        let key = try await box.fingerprint("test@example.com", program: 1)
        guard case SigningFailure.programFailed(let words)? = await #expect(throws: SigningFailure.self, performing: { try await box.repository.testSigning() })
        else { Issue.record("not told apart"); return }
        #expect(words.contains("Not trusted"))

        try Data("\(key) S relax\n".utf8).write(to: box.box.home.appendingPathComponent(".gnupg/trustlist.txt"))
        try await box.gpg("--kill", "gpg-agent", program: 2)
        try await box.commit(key: "test@example.com")
        #expect(try await box.state() == .verified)
        try await box.commit(by: "ben@example.com", key: "test@example.com")
        #expect(try await box.state() == .signedBy("test@example.com"))
    }
}
