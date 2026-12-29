import Foundation

/// How git signs in one repository, read from its configuration. git decides
/// and signs by itself on every commit; this only tells what it will do.
public struct SigningStatus: Sendable, Equatable {
    public enum Format: String, Sendable {
        case openPGP = "openpgp", ssh, x509
    }

    /// Where git read a setting. `local` is the repository's own `.git/config`.
    public enum Scope: String, Sendable {
        case system, global, local, worktree, command
    }

    public var format = Format.openPGP
    public var signsCommits = false
    public var signsTags = false
    /// Where commit signing is turned on or off; nil when nothing says.
    public var scope: Scope?
    /// `user.signingkey` as written: a file for SSH, or the key itself.
    public var key: String?
    /// What makes signing impossible, found without trying it.
    public var problem: SigningFailure?

    /// `gpg.ssh.defaultKeyCommand`: git asks it for a key when none is named.
    var hasKeyCommand = false
    var programs: [String: String] = [:]

    static let arguments = ["config", "--show-scope", "-z", "--get-regexp",
                            #"^(commit\.gpgsign|tag\.gpgsign|user\.signingkey|gpg\..*)$"#]

    /// From `scope NUL key LF value NUL …`, in the order git applies them:
    /// the last one wins.
    static func parse(_ output: Data) -> SigningStatus {
        var status = SigningStatus()
        let fields = String(decoding: output, as: UTF8.self).components(separatedBy: "\0")
        for i in stride(from: 0, to: fields.count - 1, by: 2) {
            let parts = fields[i + 1].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            // A name with nothing after it ("[commit] gpgsign") means true.
            let value = parts.count > 1 ? parts[1] : "true"
            switch parts[0] {
            case "commit.gpgsign":
                status.signsCommits = isTrue(value)
                status.scope = Scope(rawValue: fields[i])
            case "tag.gpgsign": status.signsTags = isTrue(value)
            case "gpg.format": status.format = Format(rawValue: value) ?? .openPGP
            case "user.signingkey": status.key = value.isEmpty ? nil : value
            case "gpg.ssh.defaultkeycommand": status.hasKeyCommand = !value.isEmpty
            case "gpg.program", "gpg.openpgp.program": status.programs["openpgp"] = value
            case "gpg.ssh.program": status.programs["ssh"] = value
            case "gpg.x509.program": status.programs["x509"] = value
            default: break
            }
        }
        return status
    }

    /// git's own words for a boolean.
    private static func isTrue(_ value: String) -> Bool {
        ["true", "yes", "on"].contains(value.lowercased()) || (Int(value) ?? 0) != 0
    }

    /// - Parameter root: where git runs, for a key file given relative to it.
    func findProblem(environment: GitEnvironment, root: URL, version: GitVersion) -> SigningFailure? {
        guard signsCommits || signsTags else { return nil }
        let program = programs[format.rawValue] ?? ["openpgp": "gpg", "ssh": "ssh-keygen", "x509": "gpgsm"][format.rawValue]!
        if format == .ssh {
            if version < GitVersion(major: 2, minor: 34, patch: 0) { return .gitTooOld }
            if let key {
                let isLiteral = key.hasPrefix("ssh-") || key.hasPrefix("key::")
                if !isLiteral, !FileManager.default.fileExists(atPath: environment.expand(key, in: root).path) { return .keyFileMissing }
            } else if !hasKeyCommand {
                return .noKey
            }
        }
        return environment.hasProgram(program, in: root) ? nil : .programMissing(program)
    }
}

private extension GitEnvironment {
    /// "~/…" with the home folder git itself gets.
    func expand(_ path: String, in root: URL) -> URL {
        path.hasPrefix("~/") ? URL(fileURLWithPath: home).appendingPathComponent(String(path.dropFirst(2)))
            : URL(fileURLWithPath: path, relativeTo: root)
    }

    /// Found the way git starts it: a path as it is, a bare name through PATH.
    func hasProgram(_ name: String, in root: URL) -> Bool {
        let candidates = name.contains("/") ? [expand(name, in: root).path] : path.split(separator: ":").map { "\($0)/\(name)" }
        return candidates.contains(where: FileManager.default.isExecutableFile)
    }
}
