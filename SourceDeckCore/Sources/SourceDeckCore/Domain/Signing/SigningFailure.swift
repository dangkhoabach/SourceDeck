import Foundation

/// Why git couldn't sign, told from its own output so the app can say what
/// to do about it. The patterns are what git 2.54 and OpenSSH 10.6 print.
public enum SigningFailure: Sendable, Equatable {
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
    /// gpg ran and couldn't sign; it says why in its own output.
    case programFailed
    /// Signing with SSH needs git 2.34.
    case gitTooOld

    /// nil when git failed at something else. "failed to write commit object"
    /// alone isn't enough: a full disk ends with the same line.
    static func find(in output: String) -> SigningFailure? {
        if output.contains("either user.signingkey or gpg.ssh.defaultKeyCommand needs to be configured") { return .noKey }
        let failedToSign = output.contains("failed to sign the data")
        guard failedToSign || output.contains("failed to write commit object") || output.contains("unable to sign the tag") else { return nil }
        if output.contains("incorrect passphrase supplied to decrypt private key") { return .keyNeedsPassphrase }
        if output.contains("UNPROTECTED PRIVATE KEY FILE") { return .keyFileReadableByOthers }
        if output.contains("agent refused operation") { return .refusedByAgent }
        if output.contains("No private key found for public key") { return .keyNotInAgent }
        if output.contains("Couldn't load public key") { return .keyFileMissing }
        if let match = output.firstMatch(of: #/(?:cannot run|cannot exec) '?(.+?)'?: No such file or directory/#) { return .programMissing(String(match.1)) }
        return failedToSign ? .programFailed : nil
    }
}
