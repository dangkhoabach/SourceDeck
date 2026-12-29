import Foundation

public enum StashError: Error, Equatable, Sendable {
    /// git found no change in the chosen files any more.
    case nothingSaved
    /// The stash was saved, and git then failed to take these files' changes
    /// out of the working copy: they are in both places.
    case stillInWorkingCopy(stash: String, files: [String], output: String)
    /// The stash doesn't hold exactly the chosen files: something else
    /// changed the repository meanwhile. It is kept as it is.
    case unexpectedFiles(stash: String, files: [String])
    /// The stash isn't in the list any more.
    case stashNotFound
    // Of one file of a stash, applied by itself; nothing was changed.
    /// The lines around its changes aren't the ones the stash was made on.
    case otherChanges
    /// Something of that name, or of its folder's, is on disk.
    case nameTaken
    /// Its changes are to a file that isn't on disk.
    case fileMissing
    /// Lines that change what is staged and not committed: git has no commit
    /// to take them from. Nothing was changed.
    case linesOnStagedChanges
    /// git takes a stash back only onto files with no changes of their own.
    case overLocalChanges(output: String)
}

/// One path of the index as `git update-index --index-info` takes it back.
struct IndexEntry: Codable, Equatable, Sendable {
    let path: String
    /// "<mode> <object> <stage>"; mode 0 removes the path.
    let info: String

    var record: String { "\(info)\t\(path)\0" }
}

/// A stash made of chosen files, with what undoing it needs.
public struct SelectedStash: Sendable, Equatable {
    public let oid: String
    public let name: String
    public let plan: StashPlan
    let head: String
    /// How the chosen files were staged.
    let index: [IndexEntry]
}

/// The staged changes the app has set aside for the length of a stash, on
/// disk in case it ends before putting them back. Modes, object names and
/// paths only: the contents stay in the repository.
struct StashJournal: Codable, Equatable {
    let head: String
    let others: [IndexEntry]
    let chosen: [IndexEntry]

    func write(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// Stashing some files and not others. git moves the contents, into a commit
/// before it touches the working copy; the app only sets aside the staged
/// changes of the other files, which the stash would otherwise take too.
extension GitRepository {
    /// Printed once the stash is in the list, before the files are cleaned.
    static let stashSaved = "Saved working directory and index state"
    /// A stash runs the repository's filters over every file.
    private static let stashTimeout = Duration.seconds(120)

    public nonisolated func stashPlan(_ status: RepositoryStatus, chosen: Set<String>) throws -> StashPlan {
        try StashPlan(status, chosen: chosen) { path in
            var info = stat()
            return lstat(root.appendingPathComponent(path).path, &info) == 0
        }
    }

    /// Stashes exactly the chosen files, their staged and unstaged changes
    /// alike. Everything else keeps its contents and stays staged as it was.
    /// - Parameters:
    ///   - chosen: paths as `status()` gives them.
    ///   - message: names the stash; empty for `StashPlan.defaultName`.
    ///   - journal: a file of the app's own for this repository.
    public func stashSelected(_ chosen: Set<String>, message: String = "", journal: URL) async throws -> SelectedStash {
        try await queued {
            try await self.restoreStaging(from: journal)
            let status = try await self.status()
            let plan = try self.stashPlan(status, chosen: chosen)
            let head = status.head.oid ?? ""
            let name = message.isEmpty ? plan.defaultName : message
            let staging = StashJournal(head: head, others: try await self.indexEntries(plan.others, head: head),
                                       chosen: try await self.indexEntries(plan.paths, head: head))

            var failure: Error?
            do {
                try await self.unstage(plan.others + plan.unstagedFirst, keeping: staging, in: journal)
                let arguments = ["stash", "push"] + (plan.includesUntracked ? ["--include-untracked"] : [])
                    + ["--message=\(name)", "--pathspec-from-file=-", "--pathspec-file-nul"]
                let output = try await self.runWrite(arguments, stdin: Self.pathspecs(plan.paths), timeout: Self.stashTimeout).stdoutText
                if !output.contains(Self.stashSaved) { failure = StashError.nothingSaved }
            } catch {
                failure = error
            }
            if let failure {
                try await self.restoreStaging(staging, journal: journal)
                guard let output = (failure as? GitCommandError)?.output, output.contains(Self.stashSaved) else { throw failure }
                // git also fails when every chosen file on disk already is as
                // in HEAD: nothing to clean, and nothing wrong.
                let left = Set(try await self.status().entries.map(\.path)).intersection(plan.paths)
                guard left.isEmpty else { throw StashError.stillInWorkingCopy(stash: name, files: left.sorted(), output: output) }
            } else {
                try await self.putBack(staging.others, journal: journal)
            }
            let stash = try await self.latestStash()
            guard stash.files == Set(plan.paths) else {
                throw StashError.unexpectedFiles(stash: name, files: stash.files.symmetricDifference(plan.paths).sorted())
            }
            return SelectedStash(oid: stash.oid, name: name, plan: plan, head: head, index: staging.chosen)
        }
    }

    /// Puts a stash's files back as they were, staged the way they were, and
    /// drops it. Not `pop --index`: git refuses that when another file has
    /// both staged and unstaged changes. When git can't put a file back, the
    /// stash stays.
    public func undoStash(_ stash: SelectedStash, journal: URL) async throws {
        try await queued {
            try await self.restoreStaging(from: journal)
            let status = try await self.status()
            let reference = try await self.reference(of: stash.oid)
            let head = status.head.oid ?? ""
            let staged = status.entries.filter(\.hasStagedChange).flatMap { entry in
                [entry.path] + (entry.index == .renamed ? entry.originalPath.map { [$0] } ?? [] : [])
            }
            let others = try await self.indexEntries(staged, head: head)
            do {
                try await self.unstage(staged, keeping: StashJournal(head: head, others: others, chosen: []), in: journal)
                try await self.runWrite(["stash", "pop", reference], timeout: Self.stashTimeout)
            } catch {
                try await self.restoreStaging(StashJournal(head: head, others: others, chosen: []), journal: journal)
                throw error
            }
            // On another commit, what was staged no longer means the same.
            let staging = StashJournal(head: head, others: others, chosen: head == stash.head ? stash.index : [])
            try staging.write(to: journal)
            try await self.putBack(staging.chosen + others, journal: journal)
        }
    }

    /// Puts back the staged changes a stash had set aside when the app or git
    /// ended in the middle of it. For when a repository is read.
    /// - Returns: false when there are none, or not yet: git stopped at the
    ///   wrong moment leaves its lock on the index.
    @discardableResult
    public func restoreInterruptedStash(journal: URL) async throws -> Bool {
        guard FileManager.default.fileExists(atPath: journal.path) else { return false }
        let lock = try await gitDirectory().appendingPathComponent("index.lock")
        guard !FileManager.default.fileExists(atPath: lock.path) else { return false }
        try await queued { try await self.restoreStaging(from: journal) }
        return true
    }

    /// This stash and no other, wherever it is in the list by now. Its
    /// commit stays in the repository until git clears it out, two weeks by
    /// default: `stashStore` puts it back.
    public func stashDrop(_ stash: Stash) async throws -> OperationOutput {
        try await queued {
            let result = try await self.runWrite(["stash", "drop", try await self.reference(of: stash.oid)])
            return OperationOutput(stdout: result.stdoutText, stderr: result.stderr)
        }
    }

    /// Back in the list after `stashDrop`, as the newest one.
    public func stashStore(_ stash: Stash) async throws {
        _ = try await queued { try await self.runWrite(["stash", "store", "--message=\(stash.message)", stash.oid]) }
    }

    // MARK: - One file of a stash

    /// Applies what a stash did to one file, to the working copy only; the
    /// stash stays. By a patch, which git applies whole or not at all: a file
    /// taken from the stash as it is would undo what was committed since.
    /// - Parameters:
    ///   - commit: the stash, or `untrackedRevision(of:)` for a file it holds
    ///     as untracked.
    ///   - merging: with a three-way merge, which can leave a conflict. The
    ///     file must have no uncommitted change.
    /// - Returns: the patch, for `undoStashedFile`.
    @discardableResult
    public func applyStashedFile(_ file: CommitFileChange, from commit: String, merging: Bool = false) async throws -> Data {
        try Self.requireArgument(commit)
        let paths = [file.originalPath, file.path].compactMap { $0 }
        let patch = try await run([Self.literal, "diff-tree", "-p", "--binary", "--full-index", "--no-commit-id", "--root", Self.firstParent]
                                  + Self.diffOptions + [commit, "--"] + paths, readOnly: true).stdout
        try await queued {
            do {
                try await self.runWrite(["apply"] + (merging ? ["--3way"] : []) + ["--whitespace=nowarn", "-"], stdin: patch)
                // It stages what it merged; the stash's changes come back unstaged.
                if merging { try await self.runWrite([Self.literal, "restore", "--staged", "--"] + paths) }
            } catch let error as GitCommandError {
                if merging, error.output.contains("with conflicts") { return }
                throw Self.stashedFileError(error) ?? error
            }
        }
        return patch
    }

    /// Refused when the file was edited since: nothing newer is lost.
    public func undoStashedFile(_ patch: Data) async throws {
        try await queued {
            do {
                try await self.runWrite(["apply", "--reverse", "--whitespace=nowarn", "-"], stdin: patch)
            } catch let error as GitCommandError {
                throw Self.stashedFileError(error) ?? error
            }
        }
    }

    static func stashedFileError(_ error: GitCommandError) -> StashError? {
        func says(_ words: String...) -> Bool { words.contains { error.output.contains($0) } }
        // In git's words for a file, then for a file or a link where its folder should be.
        if says("already exists in working directory", "Not a directory", "beyond a symbolic link") { return .nameTaken }
        if says("No such file or directory") { return .fileMissing }
        return error.kind == .patchDoesNotApply ? .otherChanges : nil
    }

    // MARK: - Steps

    /// "stash@{2}" for a stash by its commit.
    func reference(of oid: String) async throws -> String {
        let list = try await run(["stash", "list", "--format=%H"], readOnly: true).stdoutText.split(separator: "\n")
        guard let position = list.firstIndex(where: { $0 == oid }) else { throw StashError.stashNotFound }
        return "stash@{\(position)}"
    }

    private func restoreStaging(from journal: URL) async throws {
        guard let data = try? Data(contentsOf: journal) else { return }
        // Cut off while it was written, before anything was unstaged.
        guard let saved = try? JSONDecoder().decode(StashJournal.self, from: data) else { return try FileManager.default.removeItem(at: journal) }
        try await restoreStaging(saved, journal: journal)
    }

    /// For a stash that didn't run to its end. What is staged by now is
    /// newer, and stays. A chosen file with no change left is in the stash.
    /// After another commit nothing is put back: it would stage the
    /// difference between the two.
    private func restoreStaging(_ saved: StashJournal, journal: URL) async throws {
        let status = try await status()
        guard status.head.oid == saved.head else { return try await putBack([], journal: journal) }
        let staged = Set(status.entries.filter { $0.isConflict || $0.hasStagedChange }.flatMap { [$0.path, $0.originalPath].compactMap { $0 } })
        let changed = Set(status.entries.map(\.path))
        try await putBack(saved.chosen.filter { !staged.contains($0.path) && changed.contains($0.path) }
                          + saved.others.filter { !staged.contains($0.path) }, journal: journal)
    }

    /// The journal is written first, so there is no moment when the staged
    /// changes are nowhere.
    private func unstage(_ paths: [String], keeping staging: StashJournal, in journal: URL) async throws {
        if paths.isEmpty { return }
        try staging.write(to: journal)
        try await runWrite(["restore", "--staged", "--pathspec-from-file=-", "--pathspec-file-nul"], stdin: Self.pathspecs(paths))
    }

    /// Tried for a few seconds when another tool holds the index. When it
    /// can't be done the journal stays, for the next stash or opening.
    private func putBack(_ entries: [IndexEntry], journal: URL) async throws {
        if !entries.isEmpty {
            let arguments = ["update-index", "-z", "--index-info"], records = Data(entries.map(\.record).joined().utf8)
            for attempt in 1... {
                do {
                    try await runWrite(arguments, stdin: records)
                    break
                } catch let error as GitCommandError where error.kind == .indexLocked && attempt < 10 {}
            }
        }
        if FileManager.default.fileExists(atPath: journal.path) { try FileManager.default.removeItem(at: journal) }
    }

    /// The index's entries for these paths; one that isn't in the index gets
    /// an entry that removes it. The whole index is read: `ls-files` takes
    /// paths only as arguments, and there can be more than fit.
    private func indexEntries(_ paths: [String], head: String) async throws -> [IndexEntry] {
        if paths.isEmpty { return [] }
        let wanted = Set(paths)
        var found: [String: IndexEntry] = [:]
        // "H 100644 <object> 0\t<path>"
        for line in try await run(["ls-files", "--stage", "-v", "-z"], readOnly: true).stdout.split(separator: 0) {
            guard let tab = line.firstIndex(of: UInt8(ascii: "\t")) else { continue }
            let path = String(decoding: line[(tab + 1)...], as: UTF8.self)
            guard wanted.contains(path) else { continue }
            guard line.first == UInt8(ascii: "H") else { throw StashPlan.Block.hiddenFromStatus(path) }
            found[path] = IndexEntry(path: path, info: String(decoding: line[..<tab].dropFirst(2), as: UTF8.self))
        }
        let removal = "0 " + String(repeating: "0", count: head.count)
        return paths.map { found[$0] ?? IndexEntry(path: $0, info: removal) }
    }

    /// The newest stash and every file in it: its own commit has the working
    /// copy's changes, its second parent the staged ones (a file staged and
    /// then taken back is only there) and its third, if any, the untracked
    /// files.
    private func latestStash() async throws -> (oid: String, files: Set<String>) {
        let arguments = ["log", "-z", "--no-walk=unsorted", "--ignore-missing", "--root", "--no-renames", "--no-show-signature", Self.firstParent,
                         "--name-only", "--format=%x00%H", "refs/stash", "refs/stash^2", "refs/stash^3"]
        let fields = try await run(arguments, readOnly: true).stdout.nullSeparatedFields()
        var oids: [String] = [], files: Set<String> = []
        // An empty field, the commit, then its files: "\n" before the first.
        var next = fields.startIndex
        while next < fields.endIndex {
            if fields[next].isEmpty {
                if next + 1 < fields.endIndex { oids.append(fields[next + 1]) }
                next += 2
                if next < fields.endIndex, fields[next].hasPrefix("\n") {
                    files.insert(String(fields[next].dropFirst()))
                    next += 1
                }
            } else {
                files.insert(fields[next])
                next += 1
            }
        }
        guard let oid = oids.first else { throw StashError.nothingSaved }
        return (oid, files)
    }

    private static func pathspecs(_ paths: [String]) -> Data {
        Data(paths.map { ":(literal)\($0)\0" }.joined().utf8)
    }
}
