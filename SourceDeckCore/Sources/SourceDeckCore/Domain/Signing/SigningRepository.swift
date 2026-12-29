import Foundation

/// How commits and tags are to be signed in one repository.
public struct SigningSetup: Sendable, Equatable {
    /// An SSH key for `user.signingkey`; nil to sign the way git is already
    /// set up to, which only has to be turned on.
    public var key: String?
    public var signsTags: Bool

    public init(key: String?, signsTags: Bool) {
        self.key = key
        self.signsTags = signsTags
    }

    /// Tried on one command, before anything is written.
    var overrides: [String] {
        key.map { ["-c", "gpg.format=ssh", "-c", "user.signingkey=\($0)"] } ?? []
    }

    /// - Parameter status: tags are turned off only where they are on.
    func values(_ status: SigningStatus) -> [(name: String, value: String?)] {
        var values: [(String, String?)] = []
        if let key { values += [("gpg.format", "ssh"), ("user.signingkey", key)] }
        values.append(("commit.gpgsign", "true"))
        if signsTags { values.append(("tag.gpgsign", "true")) } else if status.signsTags { values.append(("tag.gpgsign", "false")) }
        return values
    }
}

/// Settings about to be written to one repository's own `.git/config`, to be
/// shown before they are. The only thing the app ever writes there.
public struct SigningChange: Sendable, Equatable {
    /// Each the arguments of one `git`.
    let steps: [[String]]

    /// As they would be typed in Terminal.
    public var commands: String { Self.commands(steps) }

    /// `~/.gitconfig` is never written, only shown how to.
    public static func globalCommands(_ setup: SigningSetup) -> String {
        commands(setup.values(SigningStatus()).map { ["config", "--global", $0.name, $0.value ?? ""] })
    }

    /// One command for the shell, each word quoted where it needs it.
    public static func shell(_ words: [String]) -> String { words.map(quoted).joined(separator: " ") }

    private static func commands(_ steps: [[String]]) -> String {
        steps.map { shell(["git"] + $0) }.joined(separator: "\n")
    }

    /// For the shell. "~" stays outside the quotes, where it still means home.
    private static func quoted(_ word: String) -> String {
        if word.wholeMatch(of: #/[A-Za-z0-9_.,:=@%+/~-]+/#) != nil { return word }
        let (home, rest) = word.hasPrefix("~/") ? ("~/", String(word.dropFirst(2))) : ("", word)
        return home + "'" + rest.replacing("'", with: "'\\''") + "'"
    }
}

/// What the app changed in one repository's `.git/config`, kept outside of it
/// so that turning signing off brings back what was there.
struct SigningBackup: Codable, Equatable {
    struct Value: Codable, Equatable {
        /// nil: the repository said nothing.
        var before: String?
        var written: String?
    }

    var values: [String: Value] = [:]

    init() {}

    init?(at file: URL) {
        guard let data = try? Data(contentsOf: file), let backup = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = backup
    }

    func save(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

extension GitRepository {
    /// What git will do about signatures here, and what stands in the way.
    public func signingStatus() async throws -> SigningStatus {
        try await status(of: signingSettings())
    }

    /// Whose name the next commit has.
    public func userEmail() async throws -> String {
        try await run(["config", "--get", "user.email"], readOnly: true, allowedExitCodes: [0, 1]).stdoutText.trimmingCharacters(in: .newlines)
    }

    /// The same for repositories that say nothing themselves.
    public func globalSigningStatus() async throws -> SigningStatus {
        try await status(of: signingSettings().filter { $0.scope == .system || $0.scope == .global })
    }

    private func status(of settings: [SigningStatus.Setting]) async -> SigningStatus {
        var status = SigningStatus(settings)
        status.problem = status.findProblem(environment: git.environment, root: root, version: await version())
        return status
    }

    private func signingSettings() async throws -> [SigningStatus.Setting] {
        SigningStatus.settings(try await run(SigningStatus.arguments, readOnly: true, allowedExitCodes: [0, 1]).stdout)
    }

    /// Signs a commit nothing points at: no branch moves, neither the index
    /// nor a file changes, and git clears the object out in time. Outside the
    /// queue of writes, as it may wait two minutes for a touch.
    /// - Parameter setup: tried without being written; nil for what git is
    ///   set up to do.
    /// - Throws: `SigningFailure` for what the app can tell apart, git's own
    ///   error otherwise.
    public func testSigning(_ setup: SigningSetup? = nil) async throws {
        var arguments = ["commit-tree", "-S", "-m", "Signing test"]
        if try await run(["rev-parse", "--verify", "--quiet", "HEAD"], readOnly: true, allowedExitCodes: [0, 1]).succeeded {
            arguments += ["-p", "HEAD", "HEAD^{tree}"]
        } else {
            arguments.append(try await run(["hash-object", "-t", "tree", "--stdin"], stdin: Data(), readOnly: true).stdoutText.trimmingCharacters(in: .newlines))
        }
        do {
            try await run((setup?.overrides ?? []) + arguments, readOnly: true, timeout: Self.signingTimeout)
        } catch let error as GitCommandError {
            guard let failure = SigningFailure.find(in: error.output, signing: true), failure != .programFailed("") else { throw error }
            throw failure
        }
    }

    /// Writes exactly what was shown, all of it or nothing.
    /// - Parameters:
    ///   - backup: where what was there before is kept.
    ///   - turningOff: `change` brings it back, so it isn't needed any more.
    public func apply(_ change: SigningChange, backup: URL, turningOff: Bool) async throws -> OperationOutput {
        try await queued {
            let settings = try await self.signingSettings()
            let kept = SigningBackup(at: backup)
            if !turningOff {
                var next = SigningBackup()
                for step in change.steps {
                    guard let (name, value) = SigningStatus.setting(step) else { continue }
                    let now = SigningStatus.local(name, settings)
                    // Written by the app before and still so: what counts is
                    // what was there before that.
                    let before = kept?.values[name].flatMap { $0.written == now ? $0 : nil }
                    next.values[name] = .init(before: before != nil ? before?.before : now, written: value)
                }
                try next.save(to: backup)
            }
            var done: [[String]] = []
            do {
                for step in change.steps {
                    try await self.runWrite(step)
                    done.append(step)
                }
            } catch {
                for step in done.reversed() {
                    guard let (name, _) = SigningStatus.setting(step), let current = try? await self.signingSettings() else { continue }
                    _ = try? await self.runWrite(SigningStatus.step(name, SigningStatus.local(name, settings), current))
                }
                if let kept { try? kept.save(to: backup) } else { try? FileManager.default.removeItem(at: backup) }
                throw error
            }
            if turningOff { try? FileManager.default.removeItem(at: backup) }
            return OperationOutput()
        }
    }
}

// MARK: - Turning it on and off here

extension SigningStatus {
    public func turnedOn(_ setup: SigningSetup) -> SigningChange {
        SigningChange(steps: setup.values(self).map { Self.step($0.name, $0.value, settings) })
    }

    /// Brings back what was there before it was turned on, unless it was
    /// changed since; then, when git would still sign, says no to it here.
    public func turnedOff(backup: URL) -> SigningChange {
        var settings = settings
        var steps: [[String]] = []
        func set(_ name: String, _ value: String?) {
            steps.append(Self.step(name, value, settings))
            settings.removeAll { $0.scope == .local && $0.name == name }
            // Where git reads the repository's own: after the global ones,
            // before those of a work tree or of the command line.
            let index = settings.firstIndex { $0.scope == .worktree || $0.scope == .command } ?? settings.endIndex
            if let value { settings.insert(.init(scope: .local, name: name, value: value), at: index) }
        }
        for (name, value) in (SigningBackup(at: backup)?.values ?? [:]).sorted(by: { $0.key < $1.key }) where Self.local(name, settings) == value.written {
            set(name, value.before)
        }
        if SigningStatus(settings).signsCommits { set("commit.gpgsign", "false") }
        if SigningStatus(settings).signsTags { set("tag.gpgsign", "false") }
        return SigningChange(steps: steps)
    }

    /// The repository's own value; the last one, as git reads it.
    static func local(_ name: String, _ settings: [SigningStatus.Setting]) -> String? {
        settings.last { $0.scope == .local && $0.name == name }?.value
    }

    /// - Parameter value: nil takes the setting out.
    static func step(_ name: String, _ value: String?, _ settings: [SigningStatus.Setting]) -> [String] {
        // git refuses to set or unset a name that is there more than once.
        let isRepeated = settings.count { $0.scope == .local && $0.name == name } > 1
        guard let value else { return ["config", "--local", isRepeated ? "--unset-all" : "--unset", name] }
        return ["config", "--local"] + (isRepeated ? ["--replace-all"] : []) + [name, value]
    }

    /// The other way round.
    static func setting(_ step: [String]) -> (name: String, value: String?)? {
        let words = step.dropFirst(2)
        guard let first = words.first else { return nil }
        if first.hasPrefix("--unset") { return words.last.map { ($0, nil) } }
        let rest = first == "--replace-all" ? words.dropFirst() : words
        return rest.count == 2 ? (rest.first!, rest.last!) : nil
    }
}
