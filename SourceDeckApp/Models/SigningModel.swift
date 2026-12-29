import SourceDeckCore
import Foundation
import Observation

/// Whether git signs the commits of one repository, whether it can, and the
/// way to turn it on and off, for the seal by the Commit button and its sheet.
@MainActor
@Observable
final class SigningModel {
    /// What came of the last try, by "Test Signing" or a real commit.
    enum Outcome: Equatable {
        case works
        /// `command`: what to type in Terminal about it, when that is all it takes.
        case failed(SigningFailure, command: String?)
        /// An agent only ssh was told of: git can't reach it.
        case agentOnlySSHKnows(command: String)
        /// git's own words, for what the app can't tell apart.
        case other(String)
    }

    enum Mark {
        case off, on, broken
    }

    unowned let model: RepositoryModel
    private(set) var status: SigningStatus?
    /// To choose from; nil until looked for.
    private(set) var keys: [SigningKey]?
    /// The one git is set up to use, when it is an SSH key.
    private(set) var currentKey: SigningKey?
    /// Whose commits these are.
    private(set) var email = ""
    private(set) var outcome: Outcome?
    private(set) var isWorking = false
    var isPresented = false

    // MARK: What the sheet has chosen, while signing is off.

    var chosenKey: SigningKey.ID?
    /// Sign the way git is set up to already, with GPG or S/MIME.
    var usesOwnSetup = false
    /// The commands for `~/.gitconfig`, only to copy, instead.
    var isForEveryRepository = false
    var signsTags = true
    /// Turning it off, while its commands are shown.
    var turningOff: SigningChange?

    init(model: RepositoryModel) {
        self.model = model
    }

    var mark: Mark {
        guard let status, status.signsCommits else { return .off }
        if status.problem != nil { return .broken }
        return switch outcome {
        case nil, .works: .on
        case .failed, .agentOnlySSHKnows, .other: .broken
        }
    }

    /// Why it doesn't work: the last try, or what the settings alone tell.
    var problem: Outcome? {
        if let outcome, outcome != .works { return outcome }
        return status.flatMap { $0.signsCommits ? $0.problem : nil }.map { .failed($0, command: nil) }
    }

    /// GPG or S/MIME, set up well enough to only be turned on.
    var hasOwnSetup: Bool {
        guard let status, status.format != .ssh else { return false }
        return status.problem == nil && (status.key != nil || status.scope != nil)
    }

    /// nil when there is no key to sign with.
    var setup: SigningSetup? {
        if usesOwnSetup, hasOwnSetup { return SigningSetup(key: nil, signsTags: signsTags) }
        guard let key = keys?.first(where: { $0.id == chosenKey }) else { return nil }
        return SigningSetup(key: key.setting, signsTags: signsTags)
    }

    /// Exactly what "Turn On" writes, or what is to be typed for every
    /// repository.
    var commands: String? {
        guard let setup, let status else { return nil }
        return isForEveryRepository ? SigningChange.globalCommands(setup) : status.turnedOn(setup).commands
    }

    /// The repository's own setting decides, unless a work tree's or the
    /// command line's stands above it.
    var canTurnOff: Bool { status?.scope != .worktree && status?.scope != .command }

    /// Its signatures would show as an unknown key's in History.
    var ownKeyIsNotTrusted: Bool {
        guard let currentKey, status?.allowedSignersFile == nil, !email.isEmpty else { return false }
        return !model.trustedKeys.signers.trusts(currentKey.fingerprint, for: email)
    }

    func trustOwnKey() {
        if let currentKey { model.trustedKeys.add(currentKey.publicKey, for: email) }
    }

    private var backup: URL { model.conflictStore.signingBackup(repository: model.id) }

    /// One quick `git config`: when the repository is opened, when the app
    /// comes to the front and after what the sheet did, not at every refresh.
    func refresh() async {
        guard model.folderExists, let status = try? await model.repository.signingStatus(), status != self.status else { return }
        self.status = status
        outcome = nil
        let key = status.format == .ssh ? status.key : nil
        currentKey = if let key { await model.repository.signingKey(key) } else { nil }
    }

    /// The sheet's, each time it opens and on "Look Again".
    func loadKeys() async {
        await refresh()
        email = (try? await model.repository.userEmail()) ?? ""
        var found = await GitRepository.signingKeys(git: model.repository.git)
        if let currentKey, !found.contains(where: { $0.id == currentKey.id }) { found.insert(currentKey, at: 0) }
        keys = found
        if !found.contains(where: { $0.id == chosenKey }) { chosenKey = currentKey?.id ?? found.first?.id }
        if status?.signsCommits != true { usesOwnSetup = hasOwnSetup }
    }

    func test() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        let result = await outcome(of: status?.signsCommits == true ? nil : setup)
        guard !Task.isCancelled else { return }
        outcome = result
    }

    /// Tried first: turned on without being able to sign, it would stop the
    /// next commit.
    func turnOn() async {
        guard !isWorking, let setup, let status else { return }
        isWorking = true
        defer { isWorking = false }
        let result = await outcome(of: setup)
        guard !Task.isCancelled else { return }
        outcome = result
        guard result == .works else { return }
        await write(status.turnedOn(setup), turningOff: false)
        if self.status?.signsCommits == true, outcome == nil { outcome = .works }
    }

    func askToTurnOff() {
        turningOff = status?.turnedOff(backup: backup)
    }

    func turnOff(_ change: SigningChange) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        await write(change, turningOff: true)
        turningOff = nil
        await loadKeys()
    }

    private func write(_ change: SigningChange, turningOff: Bool) async {
        let written = await model.write(change.commands, logsSuccess: true) { [repository = model.repository, backup] in
            try await repository.apply(change, backup: backup, turningOff: turningOff)
        }
        await refresh()
        if !written, let error = model.operationError { outcome = .other(GitErrorText.output(of: error)) }
    }

    /// A real commit tells as much as a test.
    func committed(_ error: Error?) async {
        if case .signing(let failure)? = (error as? GitCommandError)?.kind {
            outcome = await explain(failure, status?.key)
        } else if error == nil, status?.signsCommits == true {
            outcome = .works
        }
    }

    private func outcome(of setup: SigningSetup?) async -> Outcome {
        do {
            try await model.repository.testSigning(setup)
            return .works
        } catch let failure as SigningFailure {
            return await explain(failure, setup?.key ?? status?.key)
        } catch {
            return .other([String(localized: GitErrorText.hint(for: error)), GitErrorText.output(of: error)].filter { !$0.isEmpty }.joined(separator: "\n"))
        }
    }

    private func explain(_ failure: SigningFailure, _ key: String?) async -> Outcome {
        let file = key.map { $0.hasSuffix(".pub") ? String($0.dropLast(4)) : $0 }
        switch failure {
        case .keyNeedsPassphrase:
            return .failed(failure, command: file.map { SigningChange.shell(["ssh-add", "--apple-use-keychain", $0]) })
        case .keyFileReadableByOthers:
            return .failed(failure, command: file.map { SigningChange.shell(["chmod", "600", $0]) })
        case .keyNotInAgent:
            guard let socket = await model.repository.agentOnlySSHKnows(host: model.remoteHost) else { return .failed(failure, command: nil) }
            return .agentOnlySSHKnows(command: "export SSH_AUTH_SOCK=" + SigningChange.shell([socket]))
        default:
            return .failed(failure, command: nil)
        }
    }

    /// Where the host of `origin` takes a key that signs; its front page when
    /// the app doesn't know, and nil for a name only this Mac's ssh knows.
    var keyPage: (host: String, url: URL)? {
        guard let host = model.remoteHost else { return nil }
        switch host {
        case "github.com": return URL(string: "https://github.com/settings/keys").map { ("GitHub", $0) }
        case "gitlab.com": return URL(string: "https://gitlab.com/-/user_settings/ssh_keys").map { ("GitLab", $0) }
        default: return host.contains(".") ? URL(string: "https://\(host)").map { (host, $0) } : nil
        }
    }
}
