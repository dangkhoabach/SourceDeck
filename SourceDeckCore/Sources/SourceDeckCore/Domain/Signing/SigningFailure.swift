import Foundation

/// Why git couldn't sign, told from its own output so the app can say what
/// to do about it. The patterns are what git 2.54 and OpenSSH 10.6 print.
public enum SigningFailure: Error, Sendable, Equatable {
    /// Signing is on and no key is named.
    case noKey
    /// The key named in the configuration isn't there, or isn't a key.
    case keyFileMissing
    /// The key file asks for a passphrase, which only an SSH agent can answer.
    case keyNeedsPassphrase
    /// Only the public key is here and the SSH agent doesn't have its other half.
    case keyNotInAgent
    /// ssh ignores a private key other people on this Mac can read.
    case keyFileReadableByOthers
    /// The agent asked and the answer was no, or nobody was there to give it.
    case refusedByAgent
    /// `gpg`, `gpgsm` or the program named in the configuration isn't there.
    case programMissing(String)
    /// gpg has a passphrase to ask for and no window to ask in.
    case programCannotAsk
    /// gpg doesn't have the private half of the key.
    case programHasNoKey
    /// gpg couldn't sign for another reason, in its own words.
    case programFailed(String)
    /// Signing with SSH needs git 2.34.
    case gitTooOld

    /// nil when git failed at something else. "failed to write commit object"
    /// alone isn't enough: a full disk ends with the same line.
    /// - Parameter signing: git was doing nothing but signing, and
    ///   `commit-tree` ends without saying that it failed to.
    static func find(in output: String, signing: Bool = false) -> SigningFailure? {
        if output.contains("either user.signingkey or gpg.ssh.defaultKeyCommand needs to be configured") { return .noKey }
        let failedToSign = output.contains("failed to sign the data")
        guard signing || failedToSign || output.contains("failed to write commit object") || output.contains("unable to sign the tag") else { return nil }
        if output.contains("incorrect passphrase supplied to decrypt private key") { return .keyNeedsPassphrase }
        if output.contains("UNPROTECTED PRIVATE KEY FILE") { return .keyFileReadableByOthers }
        if output.contains("agent refused operation") { return .refusedByAgent }
        if output.contains("No private key found for public key") { return .keyNotInAgent }
        if output.contains("Couldn't load public key") { return .keyFileMissing }
        if let match = output.firstMatch(of: #/(?:cannot run|cannot exec) '?(.+?)'?: No such file or directory/#) { return .programMissing(String(match.1)) }
        guard failedToSign else { return nil }
        if output.contains(#/Inappropriate ioctl for device|No pinentry|Screen or window too small/#) { return .programCannotAsk }
        if output.contains("No secret key") { return .programHasNoKey }
        // Between its lines for people, gpg writes some for programs.
        let own = output.split(separator: "\n").last { $0.hasPrefix("gpg: ") || $0.hasPrefix("gpgsm: ") }
        return .programFailed(own.map(String.init) ?? "")
    }
}
