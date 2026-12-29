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
    /// What makes signing impossible, or would once it is turned on, found
    /// without trying it.
    public var problem: SigningFailure?

    /// `gpg.ssh.defaultKeyCommand`: git asks it for a key when none is named.
    public private(set) var hasKeyCommand = false
    /// All that was read, for what turning signing on and off has to change.
    private(set) var settings: [Setting] = []
    var programs: [String: String] = [:]
    /// `gpg.ssh.allowedSignersFile`: the user's own list of trusted keys.
    public private(set) var allowedSignersFile: String?

    static let arguments = ["config", "--show-scope", "-z", "--get-regexp",
                            #"^(commit\.gpgsign|tag\.gpgsign|user\.signingkey|gpg\..*)$"#]

    /// One line of the configuration that has to do with signing.
    struct Setting: Equatable {
        var scope: Scope?
        /// In lower case, as git prints it.
        var name: String
        var value: String
    }

    /// From `scope NUL key LF value NUL …`, in the order git applies them.
    static func settings(_ output: Data) -> [Setting] {
        let fields = String(decoding: output, as: UTF8.self).components(separatedBy: "\0")
        return stride(from: 0, to: fields.count - 1, by: 2).map { i in
            let parts = fields[i + 1].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            // A name with nothing after it ("[commit] gpgsign") means true.
            return Setting(scope: Scope(rawValue: fields[i]), name: parts[0], value: parts.count > 1 ? parts[1] : "true")
        }
    }

    static func parse(_ output: Data) -> SigningStatus { SigningStatus(settings(output)) }

    public init() {}

    /// The last one wins.
    init(_ settings: [Setting]) {
        self.settings = settings
        for setting in settings {
            let value = setting.value
            switch setting.name {
            case "commit.gpgsign":
                signsCommits = Self.isTrue(value)
                scope = setting.scope
            case "tag.gpgsign": signsTags = Self.isTrue(value)
            case "gpg.format": format = Format(rawValue: value) ?? .openPGP
            case "user.signingkey": key = value.isEmpty ? nil : value
            case "gpg.ssh.defaultkeycommand": hasKeyCommand = !value.isEmpty
            case "gpg.program", "gpg.openpgp.program": programs["openpgp"] = value
            case "gpg.ssh.program": programs["ssh"] = value
            case "gpg.x509.program": programs["x509"] = value
            case "gpg.ssh.allowedsignersfile": allowedSignersFile = value.isEmpty ? nil : value
            default: break
            }
        }
    }

    /// git's own words for a boolean.
    private static func isTrue(_ value: String) -> Bool {
        ["true", "yes", "on"].contains(value.lowercased()) || (Int(value) ?? 0) != 0
    }

    /// What git signs and checks with.
    static func program(_ format: Format, _ status: SigningStatus?) -> String {
        if let program = status?.programs[format.rawValue] { return program }
        return switch format {
        case .openPGP: "gpg"
        case .ssh: "ssh-keygen"
        case .x509: "gpgsm"
        }
    }

    /// - Parameter root: where git runs, for a key file given relative to it.
    func findProblem(environment: GitEnvironment, root: URL, version: GitVersion) -> SigningFailure? {
        let program = Self.program(format, self)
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

extension GitEnvironment {
    /// "~/…" with the home folder git itself gets.
    func expand(_ path: String, in root: URL) -> URL {
        path.hasPrefix("~/") ? URL(fileURLWithPath: home).appendingPathComponent(String(path.dropFirst(2)))
            : URL(fileURLWithPath: path, relativeTo: root)
    }

    /// The home folder as "~", which git and the shell both understand.
    func abbreviate(_ path: String) -> String {
        path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// Found the way git starts it: a path as it is, a bare name through PATH.
    func hasProgram(_ name: String, in root: URL) -> Bool {
        let candidates = name.contains("/") ? [expand(name, in: root).path] : path.split(separator: ":").map { "\($0)/\(name)" }
        return candidates.contains(where: FileManager.default.isExecutableFile)
    }
}
