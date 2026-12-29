import Foundation

/// Which `git` to run and the environment every invocation gets.
///
/// The app never prompts and never opens an editor: credentials come from the
/// helpers the user already configured (`osxkeychain` on this Mac), and when
/// they are missing git fails at once with a readable stderr instead of
/// waiting on a terminal that does not exist (513 ms measured).
public struct GitEnvironment: Sendable, Equatable {
    public static let defaultGitPath = "/usr/bin/git"

    /// Used when the login shell can't be asked. Enough for git itself and
    /// Homebrew tools; not enough for a hook that needs nvm's `node`.
    public static let fallbackPath = "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"

    public enum PathSource: Sendable, Equatable {
        case loginShell
        case fallback
    }

    public let gitURL: URL
    public let path: String
    public let pathSource: PathSource
    let home: String
    let sshAuthSock: String?
    /// Where gpg keeps its keys, when it isn't `~/.gnupg`.
    let gnupgHome: String?
    /// Added last to every git process. Tests point git at a throwaway
    /// config this way (`GIT_CONFIG_NOSYSTEM`, `GIT_CONFIG_GLOBAL`), so
    /// nothing they sign in with reaches the Keychain.
    let extraVariables: [String: String]

    public init(gitPath: String = defaultGitPath, path: String = fallbackPath, pathSource: PathSource = .fallback,
                home: String = NSHomeDirectory(), sshAuthSock: String? = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"],
                gnupgHome: String? = nil, extraVariables: [String: String] = [:]) {
        gitURL = URL(fileURLWithPath: gitPath)
        self.path = path
        self.pathSource = pathSource
        self.home = home
        self.sshAuthSock = sshAuthSock
        self.gnupgHome = gnupgHome
        self.extraVariables = extraVariables
    }

    /// An app started from Finder inherits launchd's minimal PATH, not the
    /// shell's, so a hook calling `node` (installed through nvm, which only
    /// `.zshrc` sets up) would fail with "node: not found". Asking an
    /// interactive login shell once at launch costs ~400 ms. The same goes
    /// for an SSH agent that only the shell's profile names: without it, a
    /// key that signs and fetches in Terminal would not in the app; and for
    /// the folder of gpg's keys.
    public static func resolve(gitPath: String = defaultGitPath, shell: String = userShell(),
                               timeout: Duration = .seconds(5)) async -> GitEnvironment {
        if let found = await askLoginShell(shell, timeout: timeout) {
            let own = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
            return GitEnvironment(gitPath: gitPath, path: found.path, pathSource: .loginShell, sshAuthSock: found.sshAuthSock ?? own,
                                  gnupgHome: found.gnupgHome)
        }
        return GitEnvironment(gitPath: gitPath)
    }

    /// The variables every git process runs with. `readOnly` adds
    /// `GIT_OPTIONAL_LOCKS=0` so a status refresh never rewrites the index
    /// while another tool (Sourcetree, VS Code) has the repository open.
    func variables(readOnly: Bool) -> [String: String] {
        var env = [
            "HOME": home,
            "PATH": path,
            // English messages: GitErrorClassifier matches stderr text.
            "LC_ALL": "en_US.UTF-8",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_EDITOR": "true",
        ]
        if readOnly { env["GIT_OPTIONAL_LOCKS"] = "0" }
        if let sshAuthSock { env["SSH_AUTH_SOCK"] = sshAuthSock }
        if let gnupgHome { env["GNUPGHOME"] = gnupgHome }
        env.merge(extraVariables) { _, extra in extra }
        return env
    }

    public static func userShell() -> String {
        if let pw = getpwuid(getuid()), let shell = pw.pointee.pw_shell { return String(cString: shell) }
        return "/bin/zsh"
    }

    static let pathMarker = "__DKBSC_PATH__"

    static func askLoginShell(_ shell: String, timeout: Duration) async -> (path: String, sshAuthSock: String?, gnupgHome: String?)? {
        let start = Date()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        // `+m`: no job control. Started from Terminal (`swift test`,
        // release.sh) the shell shares its terminal, and an interactive zsh
        // with job control waits to take that terminal over until the
        // timeout; from Finder there is no terminal and it made no difference.
        process.arguments = ["-l", "-i", "+m", "-c", "printf '\(pathMarker)%s\(pathMarker)%s\(pathMarker)%s\(pathMarker)' \"$PATH\" \"$SSH_AUTH_SOCK\" \"$GNUPGHOME\""]
        let output = try? await ProcessRunner.run(process, stdin: nil, timeout: timeout)
        guard let output, output.exitCode == 0 else { return nil }
        let text = String(decoding: output.stdout, as: UTF8.self)
        guard let path = parseMarkedPath(text) else { return nil }
        let values = text.components(separatedBy: pathMarker)
        let (socket, gnupgHome) = (values[2], values.count > 3 ? values[3] : "")
        return (path, isAgent(socket, olderThan: start) ? socket : nil, gnupgHome.isEmpty ? nil : gnupgHome)
    }

    /// A profile may start an agent for every shell. The one this shell just
    /// started has no key, so it must not take the place of the app's own;
    /// neither must one that is gone. One the app may not look at is used:
    /// the agent of another app can sit in that app's own container.
    private static func isAgent(_ socket: String, olderThan start: Date) -> Bool {
        guard !socket.isEmpty else { return false }
        var info = stat()
        guard stat(socket, &info) == 0 else { return errno != ENOENT }
        let created = Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9
        return created < start.timeIntervalSince1970
    }

    /// An interactive shell may print a banner or warnings around the value,
    /// so the PATH is read between markers. A PATH without `/usr/bin` is not
    /// one git can run with, whatever the shell returned.
    static func parseMarkedPath(_ text: String) -> String? {
        let parts = text.components(separatedBy: pathMarker)
        guard parts.count >= 3 else { return nil }
        let path = parts[1]
        return path.split(separator: ":").contains("/usr/bin") ? path : nil
    }
}
