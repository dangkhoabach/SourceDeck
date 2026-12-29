import Darwin
import Foundation

/// The SSH keys trusted to sign, and for whom: a file in the format of
/// `ssh-keygen`'s "allowed signers", the user's own or the app's.
public struct AllowedSigners: Sendable, Equatable {
    public struct Entry: Sendable, Equatable, Identifiable {
        /// As written: "ben@example.com", or patterns with commas between.
        public let principals: String
        public let type: String
        public let fingerprint: String
        /// It holds for a time only, which git judges, not the app.
        let hasDates: Bool
        /// It may sign in git.
        let signsInGit: Bool

        public var id: String { principals + " " + fingerprint }

        /// `*` and `?` as in ssh, "!" for all but, and never by case.
        func covers(_ email: String) -> Bool {
            var isCovered = false
            for pattern in principals.lowercased().split(separator: ",") {
                let isNegated = pattern.hasPrefix("!")
                guard fnmatch(String(isNegated ? pattern.dropFirst() : pattern), email.lowercased(), 0) == 0 else { continue }
                if isNegated { return false }
                isCovered = true
            }
            return isCovered
        }
    }

    public private(set) var entries: [Entry]
    /// Of the whole file: what was checked with another one is checked again.
    let contents: Data

    /// A line ssh couldn't use is left out, as it leaves it out.
    public init(_ contents: Data) {
        self.contents = contents
        entries = String(decoding: contents, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { Self.entry(String($0)) }
    }

    /// Empty when the file isn't there.
    public init(file: URL) {
        self.init((try? Data(contentsOf: file)) ?? Data())
    }

    /// Whether the signature by this key, which git found good, is by the
    /// one who committed. A key may be listed for several people and git
    /// names only the first, so the list is what counts.
    func covers(fingerprint: String, email: String, signer: String) -> Bool {
        signer.lowercased() == email.lowercased()
            || entries.contains { $0.fingerprint == fingerprint && $0.signsInGit && !$0.hasDates && $0.covers(email) }
    }

    /// Whether a commit by this e-mail, signed with this key, is "Verified".
    public func trusts(_ fingerprint: String, for email: String) -> Bool { covers(fingerprint: fingerprint, email: email, signer: "") }

    /// `principals [options] keytype key [comment]`.
    private static func entry(_ line: String) -> Entry? {
        var words = words(line)
        guard words.count >= 3, !words[0].hasPrefix("#") else { return nil }
        let principals = words.removeFirst().replacing("\"", with: "")
        var options = ""
        if SigningKey.typeName(words[0]) == nil { options = words.removeFirst().lowercased() }
        guard words.count >= 2, let type = SigningKey.typeName(words[0]), let fingerprint = SigningKey.fingerprint(ofBase64: words[1]),
              !options.split(separator: ",").contains("cert-authority") else { return nil }
        let namespaces = options.firstMatch(of: #/namespaces="([^"]*)"/#)?.1.split(separator: ",")
        return Entry(principals: principals, type: type, fingerprint: fingerprint, hasDates: options.contains("valid-"),
                     signsInGit: namespaces.map { $0.contains { fnmatch(String($0), "git", 0) == 0 } } ?? true)
    }

    /// Split at blanks outside of quotes.
    private static func words(_ line: String) -> [String] {
        var words = [""], isQuoted = false
        for character in line {
            if character == "\"" { isQuoted.toggle() }
            if !isQuoted, character == " " || character == "\t" {
                if words.last != "" { words.append("") }
            } else {
                words[words.count - 1].append(character)
            }
        }
        return words.filter { !$0.isEmpty }
    }

    // MARK: - The app's own file

    /// - Parameter publicKey: "ssh-ed25519 AAAA…", from a `.pub` file or a
    ///   signature.
    /// - Returns: nil when either isn't one that can be written on a line.
    public func adding(_ publicKey: String, for email: String) -> AllowedSigners? {
        let parts = publicKey.split(separator: " ")
        guard parts.count >= 2, SigningKey.typeName(String(parts[0])) != nil, SigningKey.fingerprint(ofBase64: String(parts[1])) != nil,
              email.wholeMatch(of: #/[^\s",#!*?]+/#) != nil else { return nil }
        let line = "\(email) namespaces=\"git\" \(parts[0]) \(parts[1])"
        guard let added = Self.entry(line), !entries.contains(where: { $0.id == added.id }) else { return self }
        return AllowedSigners(contents + (contents.isEmpty || contents.last == UInt8(ascii: "\n") ? Data() : Data("\n".utf8)) + Data((line + "\n").utf8))
    }

    public func removing(_ entry: Entry) -> AllowedSigners {
        let lines = String(decoding: contents, as: UTF8.self).split(whereSeparator: \.isNewline)
        return AllowedSigners(Data(lines.filter { Self.entry(String($0))?.id != entry.id }.map { $0 + "\n" }.joined().utf8))
    }

    /// Readable by the user alone: it says whom they work with.
    public func save(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
