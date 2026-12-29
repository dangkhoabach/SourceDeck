import CryptoKit
import SourceDeckCore
import Foundation

/// What the app keeps about conflicts, in its own Application Support
/// folder, readable by the user alone: the choices made in a file not saved
/// yet, and a copy of a file edited elsewhere before it is replaced. Never
/// in the database, which holds nothing of a repository's contents.
struct ConflictStore: Sendable {
    let directory: URL

    /// Debug builds keep their own, as with the database.
    static let production: ConflictStore = {
        let folder = AppDatabaseLocation.productionPath().deletingPathExtension().lastPathComponent
        return ConflictStore(directory: AppDatabaseLocation.productionPath().deletingLastPathComponent()
            .appendingPathComponent("\(folder)-conflicts", isDirectory: true))
    }()

    static let kept: TimeInterval = 30 * 24 * 3600

    /// The choices of one file, for exactly the versions and the conflicts
    /// they were made in.
    struct Draft: Codable, Equatable {
        var choices: [Int: ConflictChoice] = [:]
        /// Of the text of every conflict.
        var conflicts = ""
        /// Of the file on disk right after the app reopened its conflict:
        /// git's own check calls that file edited, as its markers are
        /// labelled another way.
        var reopened: String?
        /// Of the file as the app settled it: still the same, it needs no
        /// copy before its conflict is opened again.
        var settled: String?
    }

    func draft(_ path: String, _ stages: ConflictStages, repository: String) -> Draft? {
        (try? Data(contentsOf: draftFile(path, stages, repository: repository))).flatMap { try? JSONDecoder().decode(Draft.self, from: $0) }
    }

    func save(_ draft: Draft, _ path: String, _ stages: ConflictStages, repository: String) {
        let file = draftFile(path, stages, repository: repository)
        if draft.choices.isEmpty, draft.reopened == nil, draft.settled == nil {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard let data = try? JSONEncoder().encode(draft) else { return }
        try? Self.makeFolder(file.deletingLastPathComponent())
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// Once nothing is in progress any more: committed, finished or aborted.
    func removeDrafts(repository: String) {
        let folder = drafts(repository)
        if FileManager.default.fileExists(atPath: folder.path) { try? FileManager.default.removeItem(at: folder) }
    }

    /// The staged changes set aside while chosen files are stashed; there
    /// only for that long, or after the app ended in the middle of it.
    func stagingJournal(repository: String) -> URL {
        directory.appendingPathComponent("Staging/\(repository).json")
    }

    /// What a repository's `.git/config` said before signing was turned on in
    /// it, until it is turned off again.
    func signingBackup(repository: String) -> URL {
        directory.appendingPathComponent("Signing/\(repository).json")
    }

    /// Copies the file out of the way of the version about to replace it.
    /// - Returns: the copy; nil when there is no file.
    func backUp(_ path: String, in root: URL, repository: String) throws -> URL? {
        let file = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        let copy = directory.appendingPathComponent("Backups/\(repository)/\(formatter.string(from: .now))/\(path)")
        try Self.makeFolder(copy.deletingLastPathComponent())
        try FileManager.default.copyItem(at: file, to: copy)
        return copy
    }

    /// Drafts and copies older than a month, at launch.
    func removeOld(now: Date = .now) {
        for kind in ["Drafts", "Backups"] {
            for repository in Self.contents(directory.appendingPathComponent(kind)) {
                for item in Self.contents(repository) {
                    guard let changed = try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                          now.timeIntervalSince(changed) > Self.kept else { continue }
                    try? FileManager.default.removeItem(at: item)
                }
            }
        }
    }

    /// Of a file on disk; nil when there is none.
    static func digest(of file: URL) -> String? {
        (try? Data(contentsOf: file)).map(digest)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func drafts(_ repository: String) -> URL {
        directory.appendingPathComponent("Drafts/\(repository)", isDirectory: true)
    }

    private func draftFile(_ path: String, _ stages: ConflictStages, repository: String) -> URL {
        let versions = [stages.base, stages.ours, stages.theirs].map { $0?.oid ?? "" }
        let name = Self.digest(Data(([path] + versions).joined(separator: "\0").utf8))
        return drafts(repository).appendingPathComponent("\(name).json")
    }

    private static func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private static func contents(_ folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    }
}
