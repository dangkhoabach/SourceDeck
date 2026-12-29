import Foundation
import Testing
@testable import SourceDeckCore

/// What History says about a commit's signature, with commits signed by keys
/// made for the test, and changed or trusted in every way that matters.
@Suite struct SignatureReaderTests {
    private struct Box {
        let box: SigningSandbox
        let mine: String
        var list: URL { box.home.appendingPathComponent("app/allowed_signers") }

        init() async throws {
            box = try await SigningSandbox()
            mine = try await box.makeKey("mine")
        }

        /// - Returns: the new commit.
        @discardableResult
        func commit(_ text: String, key: String?, email: String = "test@example.com") async throws -> String {
            try await box.edit(text + "\n")
            if let key {
                try await box.run("-c", "user.email=" + email, "-c", "gpg.format=ssh", "-c", "user.signingkey=" + key, "commit", "-q", "-S", "-m", text)
            } else {
                try await box.run("-c", "user.email=" + email, "commit", "-q", "-m", text)
            }
            return try await box.run("rev-parse", "HEAD").trimmingCharacters(in: .newlines)
        }

        func trust(_ key: String, for email: String = "test@example.com") throws {
            let line = try String(contentsOfFile: key, encoding: .utf8)
            try #require(AllowedSigners(file: list).adding(line, for: email)).save(to: list)
        }

        func state(_ oid: String) async throws -> CommitSignature.State? {
            let status = try await box.repository.signingStatus()
            let formats = try await box.repository.signatureFormats([oid])
            return try await box.repository.checkSignatures(formats, in: [oid], with: box.repository.trustedList(status, appFile: list), status: status)[oid]?.state
        }

        /// The commit as it is stored, changed: `git commit` would sign anew.
        func rewrite(_ oid: String, _ change: (String) -> String) async throws -> String {
            let commit = try await box.run("cat-file", "commit", oid)
            let result = try await box.git.run(["hash-object", "-t", "commit", "-w", "--stdin"], in: box.url, stdin: Data(change(commit).utf8))
            return result.stdoutText.trimmingCharacters(in: .newlines)
        }
    }

    @Test func eachStateByName() async throws {
        let box = try await Box()
        let other = try await box.box.makeKey("other")
        let plain = try await box.commit("plain", key: nil)
        let signed = try await box.commit("signed", key: box.mine)
        #expect(try await box.state(plain) == nil)
        #expect(try await box.state(signed) == .unknownKey)
        try box.trust(box.mine)
        #expect(try await box.state(signed) == .verified)
        let stranger = try await box.commit("stranger", key: other)
        #expect(try await box.state(stranger) == .unknownKey)
        let changed = try await box.rewrite(signed) { $0.replacing("\nsigned\n", with: "\nchanged\n") }
        #expect(try await box.state(changed) == .bad)
        #expect(try FileManager.default.attributesOfItem(atPath: box.list.path)[.posixPermissions] as? Int == 0o600)
        // git's configuration was never written for it.
        #expect(!box.box.localConfig.contains("allowedSigners"))
    }

    /// git calls a signature good whoever the key belongs to.
    @Test func verifiedNeverForSomeoneElse() async throws {
        let box = try await Box()
        try box.trust(box.mine, for: "ben@example.com")
        let commit = try await box.commit("x", key: box.mine, email: "anna@example.com")
        #expect(try await box.state(commit) == .signedBy("ben@example.com"))
        // The same key for both: git still only names the first.
        try box.trust(box.mine, for: "Anna@example.com")
        #expect(try await box.state(commit) == .verified)
    }

    @Test func aKeyTakenBackIsNotABadSignature() async throws {
        let box = try await Box()
        try box.trust(box.mine)
        let commit = try await box.commit("x", key: box.mine)
        let line = try String(contentsOfFile: box.mine, encoding: .utf8)
        let revoked = box.box.home.appendingPathComponent("revoked")
        try Data(line.utf8).write(to: revoked)
        try await box.box.setGlobal("gpg.ssh.revocationFile", revoked.path)
        #expect(try await box.state(commit) == .notAccepted)
        try await box.box.run("config", "--global", "--unset", "gpg.ssh.revocationFile")

        // The user's own list decides once there is one.
        let own = box.box.home.appendingPathComponent("own signers")
        func list(_ options: String) throws { try Data("test@example.com \(options) \(line)".utf8).write(to: own) }
        try await box.box.setGlobal("gpg.ssh.allowedSignersFile", "~/own signers")
        try list("namespaces=\"git\"")
        #expect(try await box.state(commit) == .verified)
        try list("namespaces=\"file\"")
        #expect(try await box.state(commit) == .notAccepted)
        try list("valid-before=\"20200101\"")
        #expect(try await box.state(commit) == .expired)
        try list("valid-after=\"20200101\"")
        #expect(try await box.state(commit) == .verified)
        try Data().write(to: own)
        #expect(try await box.state(commit) == .unknownKey)
    }

    @Test func aProgramThatIsNotHereIsNotAsked() async throws {
        let box = try await Box()
        let commit = try await box.commit("x", key: nil)
        let signed = try await box.rewrite(commit) {
            $0.replacing("\n\n", with: "\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n bWFkZSB1cA==\n -----END PGP SIGNATURE-----\n\n", maxReplacements: 1)
        }
        #expect(try await box.box.repository.signatureFormats([signed]) == [signed: .openPGP])
        #expect(try await box.state(signed) == .uncheckable)
        let smime = try await box.rewrite(commit) {
            $0.replacing("\n\n", with: "\ngpgsig -----BEGIN SIGNED MESSAGE-----\n bWFkZSB1cA==\n -----END SIGNED MESSAGE-----\n\n", maxReplacements: 1)
        }
        #expect(try await box.box.repository.signatureFormats([smime]) == [smime: .x509])
    }

    /// Only a header is a signature, not what a message says.
    @Test func aMessageAboutSignaturesIsNotOne() async throws {
        let box = try await Box()
        let commit = try await box.commit("one\n\ngpgsig -----BEGIN SSH SIGNATURE-----\n made up", key: nil)
        #expect(try await box.box.repository.signatureFormats([commit, String(repeating: "0", count: 40)]).isEmpty)
    }

    @Test(arguments: ["ed25519", "ecdsa", "rsa"])
    func theKeyInsideASignature(type: String) async throws {
        let box = try await Box()
        let key = try await box.box.makeKey("typed", type: type)
        let commit = try await box.commit("x", key: key)
        let signer = try #require(try await box.box.repository.signer(of: commit))
        #expect(try String(contentsOfFile: key, encoding: .utf8).hasPrefix(signer.key.publicKey + " "))
        #expect(signer.email == "test@example.com")
        try #require(AllowedSigners(Data()).adding(signer.key.publicKey, for: signer.email)).save(to: box.list)
        #expect(try await box.state(commit) == .verified)
    }

    /// Told to show signatures in Terminal, git printed them into every list
    /// the app reads.
    @Test func showingSignaturesInTerminalDoesNotReachTheLists() async throws {
        let box = try await Box()
        let commit = try await box.commit("signed", key: box.mine)
        try await box.box.setGlobal("log.showSignature", "true")
        #expect(try await box.box.repository.log(limit: 1).map(\.oid) == [commit])
    }

    @Test(arguments: [
        ("G", "Ben Carter <ben@example.com>", "ben@example.com", CommitSignature.State.verified),
        ("G", "Ben (work) <Ben@Example.com>", "ben@example.com", .verified),
        ("G", "Ben Carter <ben@example.com>", "anna@example.com", .signedBy("ben@example.com")),
        ("U", "Ben Carter <ben@example.com>", "ben@example.com", .unknownKey), ("B", "", "ben@example.com", .bad),
        ("X", "", "", .expired), ("Y", "", "", .expired), ("R", "", "", .notAccepted), ("E", "", "", .uncheckable), ("N", "", "", .uncheckable),
    ])
    func whatGPGSays(letter: String, signer: String, email: String, state: CommitSignature.State) {
        #expect(GitRepository.state(["", letter, signer, "ABCDEF", "", email, ""], format: .openPGP, AllowedSigners(Data())) == state)
    }

    /// Lines as gpg and gpgsm 2.5 write them; the name in one is the key
    /// owner's own words, and may try to look like the rest of the line.
    @Test(arguments: [
        (#"gpg: Good signature from "Ben <work@example.com>" [full]\ngpg:                 aka "Ben <ben@example.com>" [full]"#, CommitSignature.State.verified),
        (#"gpg: Good signature from "Ben <work@example.com>" [full]\ngpg:                 aka "Ben <ben@example.com>" [unknown]"#, .signedBy("work@example.com")),
        (#"gpg: Good signature from "Ben <work@example.com>" [ultimate]\ngpg:                 aka "Ben <ben@example.com>" [unknown]"#, .verified),
        (#"gpg: Good signature from "Ben <work@example.com>" [ultimate]\ngpg:                 aka "Ben <ben@example.com>" [revoked]"#, .signedBy("work@example.com")),
        (#"gpg: Good signature from "Eve <eve@example.com>" [full]\ngpg:                 aka "<ben@example.com>" [full]" [unknown]"#, .signedBy("eve@example.com")),
        (#"gpg: Good signature from "Ben <ben@example.com>""#, .verified),
        (#"gpgsm: Good signature from "/CN=Ben"\ngpgsm:                 aka "ben@example.com""#, .verified),
        (#"gpgsm: Good signature from "/CN=Ben""#, .signedBy("/CN=Ben")),
        ("", .signedBy("/CN=Ben")),
    ])
    func whomAKeyIsTrustedFor(said: String, state: CommitSignature.State) {
        let output = said.replacing("\\n", with: "\n")
        #expect(GitRepository.state(["", "G", "/CN=Ben", "ABCDEF", "", "ben@example.com", output], format: .openPGP, AllowedSigners(Data())) == state)
    }
}

@Suite struct AllowedSignersTests {
    /// Made up: no key has them.
    private static func key(_ n: Int) -> String { Data([0, 0, 0, 11] + "ssh-ed25519".utf8 + [0, 0, 0, 32] + Data(repeating: UInt8(n), count: 32)).base64EncodedString() }

    @Test func readsWhatSSHReads() throws {
        let list = AllowedSigners(Data("""
            # people
            ben@example.com ssh-ed25519 \(Self.key(1)) a comment
            "anna@example.com,*@team.example.com" namespaces="file,git",valid-after="20200101" ssh-ed25519 \(Self.key(2))

            !x@old.example.com,*@old.example.com\tssh-ed25519 \(Self.key(3))
            ca@example.com cert-authority ssh-ed25519 \(Self.key(4))
            broken@example.com ssh-ed25519 ???
            files@example.com namespaces="file" ssh-ed25519 \(Self.key(5))
            """.utf8))
        #expect(list.entries.map(\.principals) == ["ben@example.com", "anna@example.com,*@team.example.com", "!x@old.example.com,*@old.example.com", "files@example.com"])
        #expect(list.entries.map(\.signsInGit) == [true, true, true, false])
        #expect(list.entries.map(\.hasDates) == [false, true, false, false])
        #expect(list.entries[0].covers("BEN@example.com") && !list.entries[0].covers("ben@example.com.evil.example"))
        #expect(list.entries[1].covers("x@team.example.com"))
        #expect(list.entries[2].covers("a@old.example.com") && !list.entries[2].covers("x@old.example.com"))
        // Dates are git's to judge: only whom it names counts.
        let print = list.entries[1].fingerprint
        #expect(!list.covers(fingerprint: print, email: "x@team.example.com", signer: "anna@example.com"))
        #expect(list.covers(fingerprint: print, email: "anna@example.com", signer: "Anna@example.com"))
    }

    @Test func addsOnceAndTakesOutOnlyThat() throws {
        let one = "ssh-ed25519 " + Self.key(1) + " comment", two = "ssh-ed25519 " + Self.key(2)
        let start = AllowedSigners(Data("# mine".utf8))
        let both = try #require(start.adding(one, for: "ben@example.com")?.adding(two, for: "anna@example.com"))
        #expect(both.adding(one, for: "ben@example.com") == both)
        #expect(both.entries.map(\.principals) == ["ben@example.com", "anna@example.com"])
        let left = both.removing(both.entries[0])
        #expect(String(decoding: left.contents, as: UTF8.self) == "# mine\nanna@example.com namespaces=\"git\" \(two)\n")
    }

    /// An e-mail comes from a commit, so from anyone: it can't smuggle in a
    /// pattern, an option or another line.
    @Test(arguments: ["", "*", "a,b@example.com", "a b", "a\nb ssh-ed25519 x", "\"a\"", "!a@example.com", "#a"])
    func anEmailThatIsNotOne(email: String) {
        #expect(AllowedSigners(Data()).adding("ssh-ed25519 " + Self.key(1), for: email) == nil)
    }
}

/// How long it takes, by hand: `SIGNING_TIMING=1`, and by itself.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SIGNING_TIMING"] != nil, "a measurement, run by hand"))
struct SignatureTimingTests {
    @Test func aPageOfSignedCommits() async throws {
        let box = try await SigningSandbox()
        let key = try await box.makeKey()
        try await box.signWithSSH(key)
        for n in 0..<200 { try await box.run("commit", "-q", "--allow-empty", "-m", "\(n)") }
        let oids = try await box.repository.log(limit: 200).map(\.oid)
        let file = box.home.appendingPathComponent("signers")
        try #require(AllowedSigners(Data()).adding(try String(contentsOfFile: key, encoding: .utf8), for: "test@example.com")).save(to: file)
        let status = try await box.repository.signingStatus(), list = box.repository.trustedList(status, appFile: file)
        func milliseconds(_ body: () async throws -> Void) async rethrows -> Double {
            let start = ContinuousClock.now
            try await body()
            return (ContinuousClock.now - start) / .milliseconds(1)
        }
        var formats: [String: SigningStatus.Format] = [:], read: [Double] = [], twenty: [Double] = []
        for _ in 0..<10 {
            read.append(try await milliseconds { formats = try await box.repository.signatureFormats(oids) })
            twenty.append(try await milliseconds { _ = try await box.repository.checkSignatures(formats, in: Array(oids.prefix(20)), with: list, status: status) })
        }
        print(String(format: "H9 formats of 200: median %.1f ms", read.sorted()[5]))
        print(String(format: "H10 check of 20: median %.1f ms", twenty.sorted()[5]))
        #expect(formats.count == 200 && read.sorted()[5] <= 100 && twenty.sorted()[5] <= 300)
    }
}
