import Foundation

/// What a commit's signature says, once it is checked.
public struct CommitSignature: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// There is one; it isn't checked yet.
        case unread
        /// Good, by a trusted key of the one who committed.
        case verified
        /// Good, by a trusted key of someone else.
        case signedBy(String)
        /// It fits the commit, but the key isn't one that is trusted.
        case unknownKey
        /// The commit was changed after it was signed.
        case bad
        case expired
        /// The key was taken back, or may not sign commits.
        case notAccepted
        /// git has no way to check it here: no `gpg`, say.
        case uncheckable
    }

    public var state: State
    public let format: SigningStatus.Format
    /// "SHA256:…" of an SSH key, or gpg's.
    public var fingerprint: String?

    public init(state: State, format: SigningStatus.Format, fingerprint: String? = nil) {
        self.state = state
        self.format = format
        self.fingerprint = fingerprint
    }
}

/// Which list of trusted keys a repository's signatures are checked with.
public struct TrustedList: Sendable, Equatable {
    public let signers: AllowedSigners
    /// nil when it is the one git is set up with, which it finds by itself.
    let file: String?

    /// - Parameter appFile: used while `gpg.ssh.allowedSignersFile` isn't set.
    ///   Given to git for one command; its configuration stays as it is.
    init(status: SigningStatus?, appFile: URL, environment: GitEnvironment, root: URL) {
        if let own = status?.allowedSignersFile {
            signers = AllowedSigners(file: environment.expand(own, in: root))
            file = nil
        } else {
            signers = AllowedSigners(file: appFile)
            // Without one git doesn't even tell a good signature from a bad.
            file = FileManager.default.fileExists(atPath: appFile.path) ? appFile.path : "/dev/null"
        }
    }
}

extension GitRepository {
    public nonisolated func trustedList(_ status: SigningStatus?, appFile: URL) -> TrustedList {
        TrustedList(status: status, appFile: appFile, environment: git.environment, root: root)
    }

    /// Which of these commits carry a signature, and of what kind: one
    /// process for all of them, a few milliseconds a page.
    public func signatureFormats(_ oids: [String]) async throws -> [String: SigningStatus.Format] {
        var formats: [String: SigningStatus.Format] = [:]
        try await readCommits(oids) { oid, commit in
            guard let signature = Self.signature(in: commit) else { return }
            formats[oid] = signature.hasPrefix(Data("-----BEGIN SSH".utf8)) ? .ssh : signature.hasPrefix(Data("-----BEGIN PGP".utf8)) ? .openPGP : .x509
        }
        return formats
    }

    /// The SSH key that signed a commit and the e-mail of the one who
    /// committed, for a list of trusted keys. It says nothing about whether
    /// the signature is good.
    public func signer(of oid: String) async throws -> (key: SigningKey, email: String)? {
        var signer: (SigningKey, String)?
        try await readCommits([oid]) { _, commit in
            guard let line = Self.signature(in: commit).flatMap(Self.publicKey(ofSignature:)), let key = SigningKey(line: line, file: nil),
                  let committer = String(decoding: commit, as: UTF8.self).split(separator: "\n").first(where: { $0.hasPrefix("committer ") }),
                  let email = committer.lastMatch(of: #/<([^<>]*)>/#) else { return }
            signer = (key, String(email.1))
        }
        return signer
    }

    /// git checks each signature with ssh-keygen or gpg, about 10 ms each, so
    /// it is asked for a few at a time and only for commits that have one.
    public func checkSignatures(_ formats: [String: SigningStatus.Format], in oids: [String], with list: TrustedList,
                                status: SigningStatus?) async throws -> [String: CommitSignature] {
        var signatures = formats.mapValues { CommitSignature(state: .uncheckable, format: $0) }
        // git would start one missing program per commit only to be told so.
        let checkable = oids.filter { oid in
            guard let format = formats[oid] else { return false }
            return git.environment.hasProgram(SigningStatus.program(format, status), in: root)
        }
        guard !checkable.isEmpty else { return signatures }
        let trusted = list.file.map { ["-c", "gpg.ssh.allowedSignersFile=\($0)"] } ?? []
        let output = try await run(trusted + ["log", "-z", "--no-walk=unsorted", "--stdin", "--format=%H%x1f%G?%x1f%GS%x1f%GK%x1f%GF%x1f%ce%x1f%GG"],
                                   stdin: Data(checkable.map { $0 + "\n" }.joined().utf8), readOnly: true).stdout
        for record in String(decoding: output, as: UTF8.self).split(separator: "\0") {
            let fields = record.split(separator: "\u{1F}", maxSplits: 6, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 7, let format = formats[fields[0]] else { continue }
            let key = format == .ssh || fields[4].isEmpty ? fields[3] : fields[4]
            signatures[fields[0]] = CommitSignature(state: Self.state(fields, format: format, list.signers), format: format,
                                                    fingerprint: key.isEmpty ? nil : key)
        }
        return signatures
    }

    /// - Parameter fields: commit, `%G?`, signer, key, fingerprint, the
    ///   committer's e-mail, and what the program itself said.
    static func state(_ fields: [String], format: SigningStatus.Format, _ signers: AllowedSigners) -> CommitSignature.State {
        let (signer, email, output) = (fields[2], fields[5], fields[6])
        switch fields[1] {
        case "G" where format == .ssh:
            return signers.covers(fingerprint: fields[3], email: email, signer: signer) ? .verified : .signedBy(signer)
        case "G":
            let addresses = addresses(output) ?? [address(signer)]
            return addresses.contains { $0.lowercased() == email.lowercased() } ? .verified : .signedBy(addresses.first { $0.contains("@") } ?? signer)
        case "U": return format == .ssh && output.contains("key has expired") ? .expired : .unknownKey
        // git says "bad" for a key that was revoked or may not sign commits as
        // well; only ssh-keygen's own words tell them from a changed commit.
        case "B": return format == .ssh && !output.contains("incorrect signature") ? .notAccepted : .bad
        case "X", "Y": return .expired
        case "R": return .notAccepted
        default: return .uncheckable
        }
    }

    /// Whom a key is trusted to sign for, from what gpg and gpgsm say to
    /// people. Of a key with several addresses git names only the first, which
    /// need not be the trusted one, and of a certificate only the name.
    /// - Returns: nil when no line says so.
    private static func addresses(_ output: String) -> [String]? {
        let lines = output.split(separator: "\n").compactMap { $0.wholeMatch(of: #/gpg(?:sm)?: +(?:Good signature from|aka) "(.*)"(?: \[(\w+)\])?/#) }
        // A key of the user's own is trusted for all it names; gpg says so of
        // an address added since only once it has gone over its list again.
        let levels = ["ultimate", "full", "marginal"] + (lines.contains { $0.2 == "ultimate" } ? ["unknown"] : [])
        let trusted = lines.filter { line in line.2.map { levels.contains(String($0)) } ?? true }
        return trusted.isEmpty ? nil : trusted.map { address(String($0.1)) }
    }

    /// Of "Ben Carter <ben@example.com>".
    private static func address(_ person: String) -> String {
        person.lastMatch(of: #/<([^<>]+)>/#).map { String($0.1) } ?? person
    }

    // MARK: - Commits as they are stored

    /// `<oid> commit <size>\n<contents>\n` for each.
    private func readCommits(_ oids: [String], _ body: (_ oid: String, _ commit: Data) -> Void) async throws {
        let output = try await run(["cat-file", "--batch"], stdin: Data(oids.map { $0 + "\n" }.joined().utf8), readOnly: true).stdout
        var rest = output[...]
        while let newline = rest.firstIndex(of: UInt8(ascii: "\n")) {
            let header = String(decoding: rest[..<newline], as: UTF8.self).split(separator: " ")
            rest = rest[rest.index(after: newline)...]
            // "<oid> missing": in a shallow clone, say.
            guard header.count == 3, let size = Int(header[2]), rest.count > size else { continue }
            if header[1] == "commit" { body(String(header[0]), rest.prefix(size)) }
            rest = rest.dropFirst(size + 1)
        }
    }

    /// The `gpgsig` header, its lines joined again as they were signed.
    static func signature(in commit: Data) -> Data? {
        var signature: Data?
        for line in commit.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            // The message begins after an empty line and may say anything.
            if line.isEmpty { break }
            if line.first == UInt8(ascii: " ") {
                signature?.append(contentsOf: line.dropFirst() + [UInt8(ascii: "\n")])
            } else if signature != nil {
                break
            } else if line.starts(with: "gpgsig ".utf8) || line.starts(with: "gpgsig-sha256 ".utf8) {
                signature = Data(line.drop { $0 != UInt8(ascii: " ") }.dropFirst() + [UInt8(ascii: "\n")])
            }
        }
        return signature
    }

    /// From an armoured SSH signature: "SSHSIG", a version, then the key.
    static func publicKey(ofSignature signature: Data) -> String? {
        let lines = String(decoding: signature, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("-----") }
        guard let blob = Data(base64Encoded: lines.joined()), blob.starts(with: "SSHSIG".utf8) else { return nil }
        /// Four bytes of length, then as many bytes.
        func string(_ data: Data) -> Data? {
            guard data.count >= 4 else { return nil }
            let length = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            return data.count >= 4 + length ? Data(data.dropFirst(4).prefix(length)) : nil
        }
        guard let key = string(blob.dropFirst(10)), let type = string(key).map({ String(decoding: $0, as: UTF8.self) }),
              SigningKey.typeName(type) != nil else { return nil }
        return type + " " + key.base64EncodedString()
    }
}

private extension Data {
    func hasPrefix(_ prefix: Data) -> Bool { starts(with: prefix) }
}

private extension StringProtocol where SubSequence == Substring {
    func lastMatch<Output>(of pattern: some RegexComponent<Output>) -> Regex<Output>.Match? { matches(of: pattern).last }
}
