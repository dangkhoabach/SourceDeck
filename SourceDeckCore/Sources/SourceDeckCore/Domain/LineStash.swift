import Foundation

/// A stash made of one hunk, or of some of its lines.
public struct LineStash: Sendable, Equatable {
    public let oid: String
    public let name: String
    /// What was taken out of the working copy.
    let patch: String

    /// "App.tsx:12-18": where the lines were.
    public static func defaultName(_ file: DiffFile, hunk index: Int, lines: Set<Int>?) -> String {
        let hunk = file.hunks[index]
        let chosen = hunk.lines.indices.filter { lines?.contains($0) != false }.map { hunk.lines[$0] }
        // Where lines were only taken out, the numbers they had.
        let added = chosen.filter { $0.kind == .added }.compactMap(\.newLine)
        let numbers = added.isEmpty ? chosen.filter { $0.kind == .removed }.compactMap(\.oldLine) : added
        let name = (file.path as NSString).lastPathComponent
        guard let first = numbers.min(), let last = numbers.max() else { return name }
        return name + (first == last ? ":\(first)" : ":\(first)-\(last)")
    }
}

/// `git stash push` has no way to take some lines of a file: with `--staged`
/// it fails on lines next to each other and leaves a stash behind. So the
/// stash is put together here, the way git builds its own.
extension GitRepository {
    /// Moves lines of an unstaged diff into a stash. Nothing leaves the
    /// working copy before the stash is in the list, and what is staged isn't
    /// touched at all: the stash is made in an index of its own.
    /// - Parameters:
    ///   - file: as `diff(path:area:)` gave it for the unstaged changes.
    ///   - lines: indexes into the hunk's lines; nil for the whole hunk.
    public func stashLines(of file: DiffFile, hunk: Int, lines: Set<Int>? = nil, message: String = "") async throws -> LineStash {
        func patch(reverse: Bool) -> String {
            lines.map { PatchBuilder.patch(file, hunk: hunk, lines: $0, reverse: reverse) } ?? PatchBuilder.patch(file, hunks: [hunk], reverse: reverse)
        }
        let forward = patch(reverse: false)
        let stash = LineStashDraft(name: message.isEmpty ? LineStash.defaultName(file, hunk: hunk, lines: lines) : message, patch: patch(reverse: true))
        return try await queued {
            let oid = try await self.storeLines(forward, of: file.path, name: stash.name)
            do {
                try await self.runWrite(["apply", "--reverse", "--whitespace=nowarn", "-"], stdin: Data(stash.patch.utf8))
            } catch let error as GitCommandError {
                // Checked before anything is written: the file is as it was,
                // so the stash says nothing new.
                guard let refused = Self.stashedFileError(error) else {
                    throw StashError.stillInWorkingCopy(stash: stash.name, files: [file.path], output: error.output)
                }
                try await self.runWrite(["stash", "drop", try await self.reference(of: oid)])
                throw refused
            }
            return LineStash(oid: oid, name: stash.name, patch: stash.patch)
        }
    }

    /// Puts the lines back and drops the stash. Refused, with the stash kept,
    /// when the lines around them were edited since.
    public func undoStash(_ stash: LineStash) async throws {
        try await queued {
            _ = try await self.reference(of: stash.oid)
            do {
                try await self.runWrite(["apply", "--whitespace=nowarn", "-"], stdin: Data(stash.patch.utf8))
            } catch let error as GitCommandError {
                throw Self.stashedFileError(error) ?? error
            }
            try await self.runWrite(["stash", "drop", try await self.reference(of: stash.oid)])
        }
    }

    /// How many more or fewer of each line a patch leaves: two diffs of one
    /// change can show it at different places among equal lines.
    private static func changes(_ patch: String) -> [String: Int] {
        DiffParser.parse(patch, maxLines: .max).flatMap(\.hunks).flatMap(\.lines).reduce(into: [String: Int]()) { counts, line in
            if line.kind == .added { counts[line.text, default: 0] += 1 }
            if line.kind == .removed { counts[line.text, default: 0] -= 1 }
        }.filter { $0.value != 0 }
    }

    private struct LineStashDraft: Sendable {
        let name: String
        let patch: String
    }

    /// HEAD with only these lines changed, as a stash commit in the list.
    private func storeLines(_ patch: String, of path: String, name: String) async throws -> String {
        let fields = try await run(["log", "-1", "--no-show-signature", "--format=%H%x00%T%x00%h %s"], readOnly: true, allowedExitCodes: [0, 128])
            .stdout.nullSeparatedFields()
        guard fields.count == 3 else { throw StashPlan.Block.noCommit }
        let (head, tree) = (fields[0], fields[1])
        let branch = try await run(["symbolic-ref", "--short", "--quiet", "HEAD"], readOnly: true, allowedExitCodes: [0, 1]).stdoutText
            .trimmingCharacters(in: .newlines)
        let place = branch.isEmpty ? "(no branch)" : branch

        let index = FileManager.default.temporaryDirectory.appendingPathComponent("sourcedeck-index-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: index)
            try? FileManager.default.removeItem(atPath: index.path + ".lock")
        }
        try await run(["read-tree", head], readOnly: false, index: index)
        // The lines were compared with what is staged. Where that differs
        // from the commit, only a merge finds their place in it.
        let isPartlyStaged = try await run([Self.literal, "diff", "--cached", "--quiet", "--", path], readOnly: true, allowedExitCodes: [0, 1]).exitCode == 1
        do {
            try await run(["apply", "--cached"] + (isPartlyStaged ? ["--3way"] : []) + ["--whitespace=nowarn", "-"], stdin: Data(patch.utf8), readOnly: false, index: index)
        } catch let error as GitCommandError {
            if isPartlyStaged { throw StashError.linesOnStagedChanges }
            throw Self.stashedFileError(error) ?? error
        }
        if isPartlyStaged {
            // Lines that only take a staged change back are nothing new to
            // the commit: the merge leaves them out without a word.
            let merged = try await run([Self.literal, "diff", "--cached"] + Self.diffOptions + ["--unified=0", "--", path], readOnly: true, index: index).stdoutText
            guard Self.changes(merged) == Self.changes(patch) else { throw StashError.linesOnStagedChanges }
        }
        func commit(_ tree: String, parents: [String], _ message: String) async throws -> String {
            try await run(["commit-tree"] + parents.flatMap { ["-p", $0] } + ["-m", message, tree], readOnly: false).stdoutText.trimmingCharacters(in: .newlines)
        }
        let changed = try await run(["write-tree", "--missing-ok"], readOnly: false, index: index).stdoutText.trimmingCharacters(in: .newlines)
        guard changed != tree else { throw StashError.nothingSaved }
        let staged = try await commit(tree, parents: [head], "index on \(place): \(fields[2])")
        let message = "On \(place): \(name)"
        let stash = try await commit(changed, parents: [head, staged], message)
        try await runWrite(["stash", "store", "--message=\(message)", stash])
        return stash
    }
}
