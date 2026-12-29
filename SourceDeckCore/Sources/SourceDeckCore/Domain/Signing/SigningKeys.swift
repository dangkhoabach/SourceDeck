import CryptoKit
import Foundation

/// An SSH key git could sign with. Only ever its public half: the private one
/// is ssh's business and is never opened.
public struct SigningKey: Sendable, Equatable, Identifiable {
    /// "id_ed25519", or the comment of a key that only the agent has.
    public let name: String
    /// "ED25519", "RSA", "ECDSA"…
    public let type: String
    /// "SHA256:…", as `ssh-keygen -l` prints it.
    public let fingerprint: String
    /// "ssh-ed25519 AAAA… comment", to add to an account on a host.
    public let publicKey: String
    /// For `user.signingkey`: the file, or the key itself.
    public let setting: String

    public var id: String { fingerprint }

    /// - Parameter line: of a `.pub` file or of `ssh-add -L`.
    /// - Returns: nil when it is no public key, or a certificate.
    init?(line: String, file: (name: String, path: String)?) {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2, let type = Self.typeName(parts[0]), let fingerprint = Self.fingerprint(ofBase64: parts[1]) else { return nil }
        self.type = type
        self.fingerprint = fingerprint
        publicKey = line
        name = file?.name ?? (parts.count > 2 ? parts[2] : type)
        setting = file?.path ?? "key::\(parts[0]) \(parts[1])"
    }

    static func typeName(_ algorithm: String) -> String? {
        switch algorithm {
        case "ssh-ed25519": "ED25519"
        case "ssh-rsa": "RSA"
        case "sk-ssh-ed25519@openssh.com": "ED25519-SK"
        case "sk-ecdsa-sha2-nistp256@openssh.com": "ECDSA-SK"
        case let name where name.hasPrefix("ecdsa-sha2-") && !name.contains("@"): "ECDSA"
        default: nil
        }
    }

    static func fingerprint(ofBase64 key: String) -> String? {
        guard let data = Data(base64Encoded: key.padding(toLength: (key.count + 3) / 4 * 4, withPad: "=", startingAt: 0)), !data.isEmpty else { return nil }
        return "SHA256:" + Data(SHA256.hash(data: data)).base64EncodedString().trimmingCharacters(in: ["="])
    }
}

extension GitRepository {
    /// The key a configuration names, wherever it is: `user.signingkey` may
    /// be the public file, the private one beside it, or the key itself.
    public func signingKey(_ setting: String) -> SigningKey? {
        let literal = setting.hasPrefix("key::") ? String(setting.dropFirst(5)) : setting
        if let key = SigningKey(line: literal, file: nil) { return key }
        let path = git.environment.expand(setting, in: root).path
        let file = path.hasSuffix(".pub") ? path : path + ".pub"
        guard let line = Self.publicKey(at: URL(fileURLWithPath: file)) else { return nil }
        let name = String((file as NSString).lastPathComponent.dropLast(4))
        return SigningKey(line: line, file: (name, git.environment.abbreviate(file)))
    }

    /// A public key is one line; anything big by that name is something else.
    private static func publicKey(at file: URL) -> String? {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 64 * 1024,
              let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return text.split(separator: "\n").first.map(String.init)
    }

    /// The keys in `~/.ssh` and in the SSH agent, one that can sign without
    /// an agent this app doesn't know first. A key in both is its file.
    public static func signingKeys(git: GitProcess) async -> [SigningKey] {
        let environment = git.environment
        let folder = URL(fileURLWithPath: environment.home).appendingPathComponent(".ssh")
        let agent = (try? await git.runSSHTool("ssh-add", ["-L"])).map { $0.succeeded ? $0.stdoutText : "" } ?? ""
        let loaded = agent.split(separator: "\n").compactMap { SigningKey(line: String($0), file: nil) }
        let inAgent = Set(loaded.map(\.fingerprint))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let files: [(key: SigningKey, isReady: Bool)] = names.filter { $0.hasSuffix(".pub") }.sorted().compactMap { name in
            let file = folder.appendingPathComponent(name)
            guard let line = publicKey(at: file),
                  let key = SigningKey(line: line, file: (String(name.dropLast(4)), environment.abbreviate(file.path))) else { return nil }
            return (key, inAgent.contains(key.fingerprint) || FileManager.default.fileExists(atPath: String(file.path.dropLast(4))))
        }
        var seen: Set<String> = []
        return (files.filter(\.isReady).map(\.key) + loaded.filter { key in !files.contains { $0.key.id == key.id } }
            + files.filter { !$0.isReady }.map(\.key)).filter { seen.insert($0.id).inserted }
    }

    /// The agent that ssh is told of in `~/.ssh/config` (`IdentityAgent`), as
    /// some password managers have their users set it up. git signs with
    /// ssh-keygen, which doesn't read that file: a key can fetch and push
    /// and still not sign.
    /// - Returns: its socket, when it isn't the one git gets.
    public func agentOnlySSHKnows(host: String?) async -> String? {
        let config = URL(fileURLWithPath: git.environment.home).appendingPathComponent(".ssh/config").path
        guard FileManager.default.fileExists(atPath: config) else { return nil }
        let host = host.flatMap { $0.hasPrefix("-") ? nil : $0 } ?? "github.com"
        guard let result = try? await git.runSSHTool("ssh", ["-G", "-F", config, host]), result.succeeded else { return nil }
        let prefix = "identityagent "
        guard let line = result.stdoutText.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else { return nil }
        let socket = String(line.dropFirst(prefix.count))
        return socket.contains("/") && socket != git.environment.sshAuthSock ? socket : nil
    }
}
