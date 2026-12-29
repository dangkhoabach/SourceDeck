import Foundation
import Testing
@testable import SourceDeckCore

/// Signing with keys made for one test: its own home folder, its own global
/// configuration and its own SSH agent, so nothing reads or changes the keys,
/// the agent or the configuration of this Mac. Removed when it goes away.
final class SigningSandbox: @unchecked Sendable {
    /// Short: an agent's socket path has room for 104 characters.
    let home = TempRepository.tempRoot.appendingPathComponent("dkbsg-\(UUID().uuidString.prefix(8))", isDirectory: true)
    let url: URL
    let git: GitProcess
    let repository: GitRepository
    private var agent: Process?

    var socket: String { home.appendingPathComponent("agent").path }

    /// - Parameter agent: git is told of an agent; it runs after `startAgent`.
    init(agent: Bool = false, gitPath: String = GitEnvironment.defaultGitPath) async throws {
        url = home.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let config = home.appendingPathComponent("gitconfig")
        try Data("[user]\n\tname = Test\n\temail = test@example.com\n[init]\n\tdefaultBranch = main\n".utf8).write(to: config)
        git = GitProcess(environment: GitEnvironment(
            gitPath: gitPath, home: home.path, sshAuthSock: agent ? home.appendingPathComponent("agent").path : nil,
            extraVariables: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": config.path]))
        repository = GitRepository(root: url, git: git)
        try await run("init", "-q")
        try write("f.txt", "one\n")
        try await run("add", "f.txt")
        try await run("commit", "-q", "-m", "one")
    }

    deinit {
        agent?.terminate()
        try? FileManager.default.removeItem(at: home)
    }

    func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: url.appendingPathComponent(path)) }

    @discardableResult
    func run(_ arguments: String...) async throws -> String {
        let result = try await git.run(arguments, in: url)
        guard result.succeeded else { throw GitCommandError(arguments: arguments, result: result) }
        return result.stdoutText
    }

    /// - Returns: the path of the public key; the private one is beside it.
    func makeKey(_ name: String = "key", type: String = "ed25519", passphrase: String = "", publicOnly: Bool = false) async throws -> String {
        let key = home.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: (key as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try await tool("/usr/bin/ssh-keygen", ["-q", "-t", type, "-N", passphrase, "-C", "test@example.com", "-f", key])
        if publicOnly { try FileManager.default.moveItem(atPath: key, toPath: key + "-away") }
        return key + ".pub"
    }

    func startAgent() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
        process.arguments = ["-D", "-a", socket]
        process.environment = ["HOME": home.path, "SSH_ASKPASS": "/usr/bin/false", "SSH_ASKPASS_REQUIRE": "force"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        agent = process
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: socket) { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// - Parameter asking: the agent asks before each use. Nothing can show
    ///   its question here, so it refuses.
    func addToAgent(_ key: String, asking: Bool = false) async throws {
        try await tool("/usr/bin/ssh-add", ["-q"] + (asking ? ["-c"] : []) + [key], environment: ["SSH_AUTH_SOCK": socket, "HOME": home.path])
    }

    /// The global configuration of the sandbox.
    func setGlobal(_ name: String, _ value: String) async throws { try await run("config", "--global", name, value) }

    /// The repository's `.git/config`, which only a click may change.
    var localConfig: String { (try? String(contentsOf: url.appendingPathComponent(".git/config"), encoding: .utf8)) ?? "" }

    /// The repository's own configuration, as a user would have set it.
    func signWithSSH(_ key: String?, tags: Bool = false) async throws {
        try await run("config", "gpg.format", "ssh")
        try await run("config", "commit.gpgsign", "true")
        if let key { try await run("config", "user.signingkey", key) }
        if tags { try await run("config", "tag.gpgsign", "true") }
    }

    func edit(_ text: String = "two\n") async throws {
        try write("f.txt", text)
        try await run("add", "f.txt")
    }

    func isSigned(_ object: String = "HEAD") async throws -> Bool {
        try await run("cat-file", "-p", object).contains("-----BEGIN SSH SIGNATURE-----")
    }

    /// What the app tells apart when `body` fails, nil for another error.
    func failure(of body: () async throws -> Void) async -> SigningFailure? {
        do { try await body() } catch let error as GitCommandError {
            if case .signing(let failure) = error.kind { return failure }
            Issue.record("not told apart: \(error.output)")
        } catch { Issue.record(error) }
        return nil
    }

    private func tool(_ path: String, _ arguments: [String], environment: [String: String]? = nil) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let output = try await ProcessRunner.run(process, stdin: nil, timeout: .seconds(20))
        #expect(output.exitCode == 0, "\(String(decoding: output.stderr, as: UTF8.self))")
    }
}
