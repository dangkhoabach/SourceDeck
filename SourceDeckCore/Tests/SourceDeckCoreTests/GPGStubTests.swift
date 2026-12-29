import Foundation
import Testing
@testable import SourceDeckCore

/// Signing with GPG and S/MIME through a stand-in: a Mac has no gpg of its
/// own. It answers in gpg's status lines, as GnuPG's doc/DETAILS has them, and
/// its "signature" is the checksum of what was signed, so a changed commit is
/// found out. It says nothing about how a real gpg asks for a passphrase.
@Suite struct GPGStubTests {
    private static let key = "0123456789ABCDEF0123456789ABCDEF01234567"
    private static let program = #"""
    #!/bin/sh
    # Set by a test: how to end instead of signing, or what is known of the key.
    here=$(dirname "$0"); mode=$(cat "$here/mode" 2>/dev/null)
    case "$*" in
    *--verify*)
        for argument; do case "$argument" in -) ;; *) file=$argument ;; esac; done
        sum=$(shasum | cut -c1-40)
        [ "$mode" = unknown ] && { echo "[GNUPG:] ERRSIG 89ABCDEF01234567 1 8 00 1767000000 9"; echo "[GNUPG:] NO_PUBKEY 89ABCDEF01234567"; exit 2; }
        grep -q "$sum" "$file" || { echo "[GNUPG:] BADSIG 89ABCDEF01234567 Test <test@example.com>"; exit 1; }
        echo "[GNUPG:] NEWSIG"
        case "$mode" in expired) word=EXPKEYSIG ;; revoked) word=REVKEYSIG ;; *) word=GOODSIG ;; esac
        echo "[GNUPG:] $word 89ABCDEF01234567 Test <test@example.com>"
        echo "[GNUPG:] VALIDSIG KEY 2026-01-01 1767000000 0 4 0 1 8 00 KEY"
        case "$mode" in untrusted) echo "[GNUPG:] TRUST_UNDEFINED 0 pgp" ;; *) echo "[GNUPG:] TRUST_ULTIMATE 0 pgp" ;; esac ;;
    *)
        echo "[GNUPG:] KEY_CONSIDERED KEY 2" >&2
        case "$mode" in
        "gpg: "*) echo "$mode" >&2; echo "[GNUPG:] FAILURE sign 83918950" >&2; exit 2 ;; esac
        sum=$(shasum | cut -c1-40)
        echo "[GNUPG:] BEGIN_SIGNING H8" >&2; echo "[GNUPG:] SIG_CREATED D 1 8 00 1767000000 KEY" >&2
        echo "-----BEGIN PGP SIGNATURE-----"; echo; echo "$sum"; echo "-----END PGP SIGNATURE-----" ;;
    esac
    """#

    private struct Box {
        let box: SigningSandbox

        init(format: String = "openpgp") async throws {
            box = try await SigningSandbox()
            let program = box.home.appendingPathComponent("gpg")
            try Data(GPGStubTests.program.replacing("KEY ", with: GPGStubTests.key + " ").replacing(" KEY\"", with: " \(GPGStubTests.key)\"").utf8).write(to: program)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
            try await box.setGlobal("gpg.format", format)
            try await box.setGlobal("gpg.\(format).program", program.path)
            try await box.setGlobal("user.signingkey", GPGStubTests.key)
            try await box.edit()
        }

        func mode(_ text: String) throws { try Data(text.utf8).write(to: box.home.appendingPathComponent("mode")) }

        func state(_ commit: String = "HEAD") async throws -> CommitSignature {
            let oid = try await box.run("rev-parse", commit).trimmingCharacters(in: .newlines), status = try await box.repository.signingStatus()
            let formats = try await box.repository.signatureFormats([oid])
            let list = box.repository.trustedList(status, appFile: box.home.appendingPathComponent("none"))
            return try #require(try await box.repository.checkSignatures(formats, in: [oid], with: list, status: status)[oid])
        }
    }

    /// The user's own setup is kept: turning on only says that it is used.
    @Test func turnedOnTestedAndUsed() async throws {
        let box = try await Box(), repository = box.box.repository
        let status = try await repository.signingStatus()
        #expect(status.format == .openPGP && !status.signsCommits && status.problem == nil)
        let setup = SigningSetup(key: nil, signsTags: true)
        try await repository.testSigning(setup)
        let change = status.turnedOn(setup)
        #expect(change.commands == "git config --local commit.gpgsign true\ngit config --local tag.gpgsign true")
        try await repository.apply(change, backup: box.box.home.appendingPathComponent("backup"), turningOff: false)
        _ = try await repository.commit("two\n")
        _ = try await repository.createTag("v1", at: "HEAD", message: "one\n", signed: true)
        #expect(try await box.box.run("cat-file", "-p", "v1").contains("BEGIN PGP SIGNATURE"))
        #expect(try await box.state() == CommitSignature(state: .verified, format: .openPGP, fingerprint: Self.key))
    }

    @Test func eachStateByName() async throws {
        let box = try await Box()
        try await box.box.run("commit", "-q", "-S", "-m", "two")
        for (mode, state) in [("untrusted", CommitSignature.State.unknownKey), ("unknown", .uncheckable), ("expired", .expired), ("revoked", .notAccepted), ("", .verified)] {
            try box.mode(mode)
            #expect(try await box.state().state == state, "\(mode)")
        }
        // Someone else's commit with this key.
        try await box.box.run("-c", "user.email=ben@example.com", "commit", "-q", "--amend", "-S", "-m", "two")
        #expect(try await box.state().state == .signedBy("test@example.com"))
        // Changed after it was signed.
        let raw = try await box.box.run("cat-file", "commit", "HEAD").replacing("two", with: "too")
        let changed = try await box.box.git.run(["hash-object", "-t", "commit", "-w", "--stdin"], in: box.box.url, stdin: Data(raw.utf8)).stdoutText
        #expect(try await box.state(changed.trimmingCharacters(in: .newlines)).state == .bad)
    }

    @Test(arguments: [
        ("gpg: signing failed: Inappropriate ioctl for device", SigningFailure.programCannotAsk), ("gpg: signing failed: No pinentry", .programCannotAsk),
        ("gpg: skipped \"ben@example.com\": No secret key", .programHasNoKey),
        ("gpg: signing failed: Operation cancelled", .programFailed("gpg: signing failed: Operation cancelled")),
    ])
    func whyItCouldNotSign(words: String, failure: SigningFailure) async throws {
        for format in ["openpgp", "x509"] {
            let box = try await Box(format: format)
            try box.mode(words)
            await #expect(throws: failure) { try await box.box.repository.testSigning(SigningSetup(key: nil, signsTags: false)) }
            try await box.box.run("config", "commit.gpgsign", "true")
            #expect(await box.box.failure { _ = try await box.box.repository.commit("two\n") } == failure)
        }
    }
}
