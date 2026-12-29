import SourceDeckCore
import Foundation
import Observation

/// The SSH keys the user trusts and for whom, which make a signature in
/// History "Verified". In the app's own folder: git's configuration has no
/// part in it, and one that names its own list is left to that list.
@MainActor
@Observable
final class TrustedKeys {
    /// Debug builds keep their own, as with the database.
    static let production: TrustedKeys = {
        let database = AppDatabaseLocation.productionPath()
        return TrustedKeys(file: database.deletingLastPathComponent()
            .appendingPathComponent(database.deletingPathExtension().lastPathComponent + "-allowed-signers"))
    }()

    let file: URL
    private(set) var signers: AllowedSigners
    /// It couldn't be written; what is on screen is what is on disk.
    private(set) var error: Error?

    init(file: URL) {
        self.file = file
        signers = AllowedSigners(file: file)
    }

    func add(_ publicKey: String, for email: String) {
        if let changed = signers.adding(publicKey, for: email) { save(changed) }
    }

    func remove(_ entry: AllowedSigners.Entry) {
        save(signers.removing(entry))
    }

    private func save(_ changed: AllowedSigners) {
        do {
            try changed.save(to: file)
            signers = changed
            error = nil
        } catch {
            self.error = error
        }
    }
}
