import Foundation

public enum ConflictError: Error, Equatable, Sendable {
    /// The versions in the index aren't the ones the choices were made for:
    /// another tool settled the file, or the operation moved on.
    case changedMeanwhile(String)
    /// The version chosen isn't one either side made: git put it together
    /// with conflict markers in it, and the originals can't be told.
    case markersInside(String)
}

/// The conflicts of a merge, rebase, cherry-pick, revert or stash: read from
/// the index, never from the markers in the file, and written back through
/// git, which applies the repository's line endings, encoding and filters.
extension GitRepository {
    /// Over this a file is one version or the other.
    static let maxConflictFileSize = 50_000_000

    /// What this git can do; older ones get the same result another way.
    struct MergeFileSupport: Sendable {
        /// `--object-id`, from 2.43.
        var readsBlobs: Bool
        /// `--diff-algorithm`, from 2.44.
        var choosesAlgorithm: Bool
        /// `--zdiff3`, from 2.35.
        var hasZdiff3: Bool

        init(_ version: GitVersion) {
            readsBlobs = version >= GitVersion(major: 2, minor: 43, patch: 0)
            choosesAlgorithm = version >= GitVersion(major: 2, minor: 44, patch: 0)
            hasZdiff3 = version >= GitVersion(major: 2, minor: 35, patch: 0)
        }
    }

    // MARK: - Reading

    public func conflictContent(path: String, stages: ConflictStages) async throws -> ConflictContent {
        try await conflictContent(path: path, stages: stages, support: MergeFileSupport(await version()))
    }

    func conflictContent(path: String, stages: ConflictStages, support: MergeFileSupport) async throws -> ConflictContent {
        let versions = ConflictStage.allCases.compactMap { stage in stages[stage].map { (stage, $0) } }
        if versions.contains(where: \.1.isSubmodule) { return .whole(.init(reason: .submodule, sizes: [:])) }
        async let attribute = run(["check-attr", "-z", "merge", "--", path], readOnly: true)
        let listed = try await run(["cat-file", "--batch-check=%(objectsize)"], stdin: Self.lines(versions.map(\.1.oid)), readOnly: true)
        let sizes = Dictionary(uniqueKeysWithValues: zip(versions.map(\.0), listed.stdoutText.split(separator: "\n").map { Int($0) ?? 0 }))
        func whole(_ reason: WholeFileConflict.Reason) -> ConflictContent { .whole(.init(reason: reason, sizes: sizes)) }

        guard let ours = stages.ours, let theirs = stages.theirs else {
            guard stages.base != nil, stages.ours != nil || stages.theirs != nil else {
                return whole(.single(versions.first?.0 ?? .base))
            }
            return whole(.deleted(stages.ours == nil ? .ours : .theirs))
        }
        if ours.oid == theirs.oid { return whole(.mode) }
        if ours.isLink || theirs.isLink { return whole(.link) }
        // "binary" and "-merge" keep git from merging the file as text.
        let merge = try await attribute.stdout.nullSeparatedFields().last
        if merge == "unset" || merge == "binary" { return whole(.binary) }
        if sizes.values.contains(where: { $0 > Self.maxConflictFileSize }) { return whole(.tooLarge) }

        let blobs = try await blobs(versions.map(\.1.oid))
        if blobs.contains(where: ConflictReader.isBinary) { return whole(.binary) }
        let base = stages.base == nil ? nil : blobs[0]
        let (mine, other) = (blobs[blobs.count - 2], blobs[blobs.count - 1])
        async let oursChanges = changes(from: stages.base, to: ours, contents: mine)
        async let theirsChanges = changes(from: stages.base, to: theirs, contents: other)
        let size = ConflictReader.markerSize(for: blobs)
        let output = try await mergeFile(stages, ours: mine, base: base, theirs: other, markerSize: size, support: support)
        guard var text = ConflictReader.split(output, markerSize: size, ours: mine, base: base, theirs: other) else {
            return whole(.binary)
        }
        ConflictReader.number(&text, ours: mine, base: base, theirs: other,
                              oursChanges: try await oursChanges, theirsChanges: try await theirsChanges)
        return .text(text)
    }

    /// git's own merge of the three versions, with markers. `histogram` is
    /// what `git merge` itself compares lines with: the conflicts are then
    /// the ones it left in the file, which the default gets different now and
    /// then.
    private func mergeFile(_ stages: ConflictStages, ours: Data, base: Data?, theirs: Data, markerSize: Int,
                           support: MergeFileSupport) async throws -> Data {
        var arguments = ["merge-file", "-p", support.hasZdiff3 ? "--zdiff3" : "--diff3", "--marker-size=\(markerSize)",
                         "-L", "ours", "-L", "base", "-L", "theirs"]
        if support.choosesAlgorithm { arguments.append("--diff-algorithm=histogram") }
        // The exit code is how many conflicts there are, 127 at most.
        let allowed = Set<Int32>(0...127)
        if support.readsBlobs, let base = stages.base, let ours = stages.ours, let theirs = stages.theirs {
            return try await run(arguments + ["--object-id", ours.oid, base.oid, theirs.oid], readOnly: true, allowedExitCodes: allowed).stdout
        }
        // Without a common version git merges with an empty file.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("conflict-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try [("ours", ours), ("base", base ?? Data()), ("theirs", theirs)].map { name, data in
            let file = folder.appendingPathComponent(name)
            try data.write(to: file)
            return file.path
        }
        return try await run(arguments + files, readOnly: true, allowedExitCodes: allowed).stdout
    }

    /// The same diff git merges by; everything was added when there is no
    /// common version.
    private func changes(from base: ConflictVersion?, to side: ConflictVersion, contents: Data) async throws -> [ConflictReader.Change] {
        guard let base else {
            return contents.isEmpty ? [] : [.init(base: 0..<0, side: 0..<ConflictReader.lineCount(contents))]
        }
        guard base.oid != side.oid else { return [] }
        let arguments = ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--text", "-U0", "--no-indent-heuristic",
                         "--diff-algorithm=histogram", base.oid, side.oid]
        return ConflictReader.changes(fromPatch: try await run(arguments, readOnly: true).stdout)
    }

    /// Several blobs in one command: "<oid> blob <size>", the bytes, a line
    /// ending.
    private func blobs(_ oids: [String]) async throws -> [Data] {
        let output = try await run(["cat-file", "--batch"], stdin: Self.lines(oids), readOnly: true).stdout
        var position = output.startIndex
        return try oids.map { oid in
            guard let end = output[position...].firstIndex(of: UInt8(ascii: "\n")),
                  let size = String(decoding: output[position..<end], as: UTF8.self).split(separator: " ").last.flatMap({ Int($0) }),
                  end + 1 + size <= output.endIndex else { throw GitRepositoryError.invalidArgument(oid) }
            let start = end + 1
            position = min(start + size + 1, output.endIndex)
            return output[start..<(start + size)]
        }
    }

    /// Contents of one version, for a preview.
    public func contents(of version: ConflictVersion) async throws -> Data {
        try await blobs([version.oid])[0]
    }

    /// What one side changed against the common version, as a diff to show.
    public func conflictDiff(from base: ConflictVersion, to side: ConflictVersion, path: String) async throws -> DiffFile? {
        let arguments = ["diff"] + Self.diffOptions + DiffOptions().arguments + [base.oid, side.oid]
        return DiffParser.parse(try await run(arguments, readOnly: true).stdoutText).first
    }

    private static func lines(_ values: [String]) -> Data {
        Data(values.map { $0 + "\n" }.joined().utf8)
    }

    /// What the file on disk is, next to what git left there.
    public enum FileOnDisk: Sendable, Equatable {
        case untouched, edited
        /// This git keeps no copy of what it left (before 2.34).
        case unknown
    }

    public func fileOnDisk(_ path: String) async throws -> FileOnDisk {
        let arguments = [Self.literal, "diff", "--quiet", "AUTO_MERGE", "--", path]
        return switch try await run(arguments, readOnly: true, allowedExitCodes: [0, 1, 128, 129]).exitCode {
        case 0: .untouched
        case 1: .edited
        default: .unknown
        }
    }

    /// Whether the file on disk still has conflict markers, by git's own
    /// check.
    public func hasConflictMarkers(_ path: String) async throws -> Bool {
        let result = try await run([Self.literal, "diff", "--check", "--", path], readOnly: true, allowedExitCodes: [0, 2])
        return result.stdoutText.contains("leftover conflict marker")
    }

    /// Whose work each side is. Asked while there are conflicts.
    public func conflictSides(branch: String?) async throws -> ConflictSides {
        let directory = try await gitDirectory()
        func contents(_ name: String) -> String? {
            (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8))?
                .split(separator: "\n").first.map(String.init)
        }
        switch RepositoryState.detect(gitDirectory: directory) {
        case .merging:
            let head = contents("MERGE_HEAD") ?? "MERGE_HEAD"
            let bases = try? await run(["merge-base", "--all", "HEAD", head], readOnly: true).stdoutText.split(separator: "\n").map(String.init)
            let name = try await mergedName(head: head, message: contents("MERGE_MSG") ?? "")
            return ConflictSides(operation: .merge(fromRemote: name.isRemote), otherName: name.name, mineName: branch,
                                 baseRevision: bases?.count == 1 ? bases?[0] : nil, otherRevision: head)
        case .rebasing:
            let onto = contents("rebase-merge/onto") ?? contents("rebase-apply/onto")
            let name = if let onto { try await refName(at: onto) } else { (name: String?.none, isRemote: false) }
            var replayed = 0
            if let onto, let count = try? await run(["rev-list", "--count", "\(onto)..HEAD"], readOnly: true).stdoutText {
                replayed = Int(count.trimmingCharacters(in: .newlines)) ?? 0
            }
            return ConflictSides(operation: .rebase(ontoRemote: name.isRemote, replayed: replayed), otherName: name.name,
                                 mineName: await title(of: "REBASE_HEAD"), baseRevision: "REBASE_HEAD^", otherRevision: "REBASE_HEAD")
        case .cherryPicking:
            return ConflictSides(operation: .cherryPick, otherName: await title(of: "CHERRY_PICK_HEAD"), mineName: branch,
                                 baseRevision: "CHERRY_PICK_HEAD^", otherRevision: "CHERRY_PICK_HEAD")
        case .reverting:
            return ConflictSides(operation: .revert, otherName: await title(of: "REVERT_HEAD"), mineName: branch,
                                 baseRevision: "REVERT_HEAD", otherRevision: "REVERT_HEAD^")
        case .applying:
            return ConflictSides(operation: .cherryPick, otherName: contents("rebase-apply/final-commit"), mineName: branch,
                                 baseRevision: nil, otherRevision: nil)
        case .normal, .bisecting:
            if let stash = try await conflictingStash() {
                return ConflictSides(operation: .stash, otherName: branch, mineName: nil, baseRevision: "\(stash)^", otherRevision: stash)
            }
            // `merge --squash`, `cherry-pick -n`: git keeps no note of them,
            // but the current branch is always its "ours".
            return ConflictSides(operation: .merge(fromRemote: false), otherName: nil, mineName: branch, baseRevision: nil, otherRevision: nil)
        }
    }

    /// The stash the conflicts come from, found by its versions of the files:
    /// it stays in the list until they are settled. Files with a new name
    /// can't be compared; they alone don't speak against it.
    private func conflictingStash() async throws -> String? {
        let conflicts = Self.stages(try await run(["ls-files", "-u", "-z"], readOnly: true).stdout).prefix(100)
        guard !conflicts.isEmpty else { return nil }
        for stash in try await run(["stash", "list", "--format=%H", "-n", "10"], readOnly: true).stdoutText.split(separator: "\n").map(String.init) {
            let paths = conflicts.map(\.key)
            async let before = versions(of: paths, at: "\(stash)^")
            async let after = versions(of: paths, at: stash)
            let (base, theirs) = (try await before, try await after)
            let matches = conflicts.allSatisfy { path, stages in
                (stages.base == nil || stages.base == base[path]) && (stages.theirs == nil || stages.base == nil || stages.theirs == theirs[path])
            }
            if matches { return stash }
        }
        return nil
    }

    /// The branch as it was named to `git merge`, read from the message git
    /// prepared: several branches can be at the same commit.
    private func mergedName(head: String, message: String) async throws -> (name: String?, isRemote: Bool) {
        let parts = message.split(separator: "'", omittingEmptySubsequences: false)
        if parts.count >= 3 {
            if parts[0] == "Merge remote-tracking branch " { return (String(parts[1]), true) }
            if parts[0] == "Merge branch " {
                // "Merge branch 'main' of <address>", from `git pull`.
                guard parts[2].hasPrefix(" of ") else { return (String(parts[1]), false) }
                let name = try await refName(at: head)
                return name.isRemote ? name : (String(parts[1]), true)
            }
        }
        let name = try await refName(at: head)
        if name.name != nil { return name }
        return (await title(of: "MERGE_HEAD"), false)
    }

    /// A branch at `oid`, one of the remote before one of this Mac.
    private func refName(at oid: String) async throws -> (name: String?, isRemote: Bool) {
        let arguments = ["for-each-ref", "--points-at=\(oid)", "--format=%(refname)", "refs/remotes", "refs/heads"]
        let names = try await run(arguments, readOnly: true).stdoutText.split(separator: "\n").map(String.init)
        if let remote = names.first(where: { $0.hasPrefix("refs/remotes/") && !$0.hasSuffix("/HEAD") }) {
            return (String(remote.dropFirst("refs/remotes/".count)), true)
        }
        return (names.first { $0.hasPrefix("refs/heads/") }.map { String($0.dropFirst("refs/heads/".count)) }, false)
    }

    /// "1a2b3c4 Fix the prices", as History shows it.
    private func title(of revision: String) async -> String? {
        (try? await log(revision: revision, limit: 1).first).map { "\($0.shortOID) \($0.title)" }
    }

    /// The conflicted files that are one file under two new names. git lists
    /// the three names on their own; with more than one such file they are
    /// matched by the renames it finds on each side.
    public func renameConflicts(_ entries: [StatusEntry], sides: ConflictSides) async throws -> [RenameConflict] {
        func paths(_ stage: ConflictStage) -> [String] {
            entries.filter { entry in
                entry.conflict.map { stages in ConflictStage.allCases.allSatisfy { (stages[$0] != nil) == ($0 == stage) } } ?? false
            }.map(\.path)
        }
        let (old, ours, theirs) = (paths(.base), paths(.ours), paths(.theirs))
        guard !old.isEmpty, !ours.isEmpty, !theirs.isEmpty else { return [] }
        if old.count == 1, ours.count == 1, theirs.count == 1 { return [RenameConflict(base: old[0], ours: ours[0], theirs: theirs[0])] }
        guard let base = sides.baseRevision, let other = sides.otherRevision else { return [] }
        func renames(to revision: String) async throws -> [String: String] {
            let arguments = ["diff-tree", "-r", "-M", "-z", "--name-status", "--diff-filter=R", base, revision]
            let changes = NameStatusParser.parse(try await run(arguments, readOnly: true).stdout)
            return Dictionary(changes.compactMap { change in change.originalPath.map { ($0, change.path) } }, uniquingKeysWith: { first, _ in first })
        }
        async let mine = renames(to: "HEAD")
        async let others = renames(to: other)
        let (oursNames, theirsNames) = (try await mine, try await others)
        return old.compactMap { path in
            guard let mine = oursNames[path], let other = theirsNames[path], ours.contains(mine), theirs.contains(other) else { return nil }
            return RenameConflict(base: path, ours: mine, theirs: other)
        }
    }

    /// Files settled since the operation began, which can be opened again.
    /// git keeps the list after the commit too: only meaningful while
    /// something is in progress.
    public func settledConflicts() async throws -> [String: ConflictStages] {
        Self.stages(try await run(["ls-files", "--resolve-undo", "-z"], readOnly: true).stdout)
    }

    /// Files both sides changed that git put together by itself: worth a
    /// look before the commit. Only for a merge with one common ancestor.
    public func filesMergedByGit(_ sides: ConflictSides) async throws -> Set<String> {
        guard case .merge = sides.operation, let base = sides.baseRevision, let other = sides.otherRevision else { return [] }
        func changed(in revision: String) async throws -> Set<String> {
            Set(try await run(["diff", "--name-only", "-z", base, revision], readOnly: true).stdout.nullSeparatedFields())
        }
        async let mine = changed(in: "HEAD")
        async let others = changed(in: other)
        return try await mine.intersection(others)
    }

    /// "<mode> <oid> <stage>\t<path>", of `ls-files -u` and `--resolve-undo`.
    private static func stages(_ data: Data) -> [String: ConflictStages] {
        var versions: [String: [ConflictStage: ConflictVersion]] = [:]
        for field in data.nullSeparatedFields() {
            guard let tab = field.firstIndex(of: "\t") else { continue }
            let parts = field[..<tab].split(separator: " ")
            guard parts.count == 3, let stage = Int(parts[2]).flatMap(ConflictStage.init) else { continue }
            versions[String(field[field.index(after: tab)...]), default: [:]][stage] = ConflictVersion(mode: String(parts[0]), oid: String(parts[1]))
        }
        return versions.mapValues { ConflictStages(base: $0[.base], ours: $0[.ours], theirs: $0[.theirs]) }
    }

    // MARK: - Writing

    /// Called in the write's own turn, right before a file on disk is
    /// replaced: whatever an editor saved while it waited is seen too.
    public typealias BeforeReplacing = @Sendable () async throws -> Void

    /// The settled text of a file, staged. git writes the file on disk from
    /// it, so line endings, encoding and filters are its own doing.
    public func settleConflict(path: String, stages: ConflictStages, contents: Data,
                               beforeReplacing: @escaping BeforeReplacing = {}) async throws -> OperationOutput {
        try await queued {
            try await self.requireUnchanged(path, stages)
            try await beforeReplacing()
            let oid = try await self.runWrite(["hash-object", "-w", "--no-filters", "--stdin"], stdin: contents).stdoutText
                .trimmingCharacters(in: .newlines)
            try await self.settle(path, as: ConflictVersion(mode: stages.mode ?? "100644", oid: oid))
            return OperationOutput(stdout: oid)
        }
    }

    /// One whole version, staged; a side that deleted the file deletes it.
    public func settleConflict(path: String, stages: ConflictStages, keeping stage: ConflictStage,
                               beforeReplacing: @escaping BeforeReplacing = {}) async throws -> OperationOutput {
        try await queued {
            try await self.requireUnchanged(path, stages)
            if let version = stages[stage] {
                // Alone, it may be a file git merged itself under a new name.
                if stages.isSingle, !version.isSubmodule, ConflictReader.hasMarkers(try await self.contents(of: version)) {
                    throw ConflictError.markersInside(path)
                }
                try await beforeReplacing()
                try await self.settle(path, as: version)
                return OperationOutput(stdout: version.oid)
            }
            try await beforeReplacing()
            let result = try await self.runWrite([Self.literal, "rm", "-q", "-f"] + self.sparse() + ["--", path])
            return OperationOutput(stdout: result.stdoutText, stderr: result.stderr)
        }
    }

    /// `stage` under the file's own name, the other side's version next to
    /// it as "photo (other).png"; both staged, in one step.
    public func settleConflict(path: String, stages: ConflictStages, keeping stage: ConflictStage, other: ConflictStage,
                               beforeReplacing: @escaping BeforeReplacing = {}) async throws -> OperationOutput {
        try await queued {
            try await self.requireUnchanged(path, stages)
            guard let kept = stages[stage], let copy = stages[other] else { throw ConflictError.changedMeanwhile(path) }
            let otherPath = try await self.freeName(for: path)
            try await beforeReplacing()
            let index = "\(kept.mode) \(kept.oid) 0\t\(path)\0\(copy.mode) \(copy.oid) 0\t\(otherPath)\0"
            try await self.checkOut([path], undoing: {
                _ = try? await self.runWrite(["update-index", "--force-remove", "--", otherPath])
                try? FileManager.default.removeItem(at: self.root.appendingPathComponent(otherPath))
            }) {
                try await self.runWrite(["update-index", "-z", "--index-info"], stdin: Data(index.utf8))
                try await self.runWrite(["checkout-index", "--", otherPath])
            }
            return OperationOutput(stdout: ["\(kept.oid) \(path)", "\(copy.oid) \(otherPath)"].joined(separator: "\n"))
        }
    }

    /// Taken neither on disk, not even by a broken link, nor by a file git
    /// tracks that isn't there.
    private func freeName(for path: String) async throws -> String {
        let name = path as NSString
        let base = name.deletingPathExtension
        let suffix = name.pathExtension.isEmpty ? "" : "." + name.pathExtension
        for note in [" (other)"] + (2...99).map({ " (other \($0))" }) {
            let candidate = base + note + suffix
            if (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(candidate).path)) == nil,
               try await run([Self.literal, "ls-files", "-z", "--", candidate], readOnly: true).stdout.isEmpty { return candidate }
        }
        return base + " (\(UUID().uuidString))" + suffix
    }

    /// `git add` and `git rm` refuse files outside a sparse checkout unless
    /// told, from 2.34; before that they didn't mind.
    private func sparse() async -> [String] {
        await version() >= GitVersion(major: 2, minor: 34, patch: 0) ? ["--sparse"] : []
    }

    /// The file on disk as it is, for one settled in an editor.
    public func markSettled(_ path: String) async throws -> OperationOutput {
        let result = try await queued { try await self.runWrite([Self.literal, "add", "-A"] + self.sparse() + ["--", path]) }
        return OperationOutput(stdout: result.stdoutText, stderr: result.stderr)
    }

    /// One of the two names, or both. git has already merged the contents
    /// into both files; where those conflict too it stages them with markers
    /// in the text, so the conflict is given back to be settled like any
    /// other, under the chosen name.
    /// Without the versions to do that with, the chosen file stays
    /// conflicted, to be finished in an editor.
    /// - Parameter keeping: nil keeps both files.
    public func settleRename(_ rename: RenameConflict, sides: ConflictSides, keeping stage: ConflictStage?,
                             beforeReplacing: @escaping BeforeReplacing = {}) async throws -> OperationOutput {
        try await queued {
            let current = Self.stages(try await self.run(["ls-files", "-u", "-z"], readOnly: true).stdout)
            guard let base = current[rename.base]?.base, let ours = current[rename.ours]?.ours, let theirs = current[rename.theirs]?.theirs
            else { throw ConflictError.changedMeanwhile(rename.ours) }
            let kept = stage.map { $0 == .theirs ? [(rename.theirs, theirs)] : [(rename.ours, ours)] } ?? [(rename.ours, ours), (rename.theirs, theirs)]
            var index = rename.paths.map { "0 \(String(repeating: "0", count: base.oid.count))\t\($0)\0" }.joined()
            var isTextLeft = false
            var isEditorLeft = false
            let hasMarkers = ConflictReader.hasMarkers(try await self.contents(of: ours))
            if hasMarkers, let other = sides.otherRevision,
               let mine = try await self.version(of: rename.ours, at: "HEAD"), let others = try await self.version(of: rename.theirs, at: other) {
                isTextLeft = true
                for (path, _) in kept {
                    index += "\(base.mode) \(base.oid) 1\t\(path)\0\(mine.mode) \(mine.oid) 2\t\(path)\0\(others.mode) \(others.oid) 3\t\(path)\0"
                }
            } else {
                isEditorLeft = hasMarkers
                for (path, version) in kept {
                    index += "\(version.mode) \(version.oid) \(!hasMarkers ? 0 : path == rename.ours ? 2 : 3)\t\(path)\0"
                }
            }
            try await beforeReplacing()
            try await self.runWrite(["update-index", "-z", "--index-info"], stdin: Data(index.utf8))
            if stage != nil {
                let left = stage == .theirs ? rename.ours : rename.theirs
                try? FileManager.default.removeItem(at: self.root.appendingPathComponent(left))
            }
            // With markers in it, the file on disk is the one to finish.
            for (path, _) in kept where !isEditorLeft {
                try await self.runWrite([Self.literal] + (isTextLeft ? ["checkout", "-m", "--", path] : ["checkout-index", "-f", "--", path]))
            }
            return OperationOutput()
        }
    }

    private func version(of path: String, at revision: String) async throws -> ConflictVersion? {
        try await versions(of: [path], at: revision)[path]
    }

    /// "<mode> <type> <oid>\t<path>"
    private func versions(of paths: [String], at revision: String) async throws -> [String: ConflictVersion] {
        let output = try await run([Self.literal, "ls-tree", "-z", revision, "--"] + paths, readOnly: true).stdout
        return output.nullSeparatedFields().reduce(into: [:]) { versions, field in
            guard let tab = field.firstIndex(of: "\t") else { return }
            let parts = field[..<tab].split(separator: " ")
            if parts.count == 3 { versions[String(field[field.index(after: tab)...])] = ConflictVersion(mode: String(parts[0]), oid: String(parts[2])) }
        }
    }

    /// Back to the conflict as git left it. `checkout -m` needs both sides;
    /// with one of them deleted only the index can be put back, and the file
    /// from the side that has it. The output names the version that was
    /// staged, so it can be found again.
    public func reopenConflict(_ path: String, stages: ConflictStages,
                               beforeReplacing: @escaping BeforeReplacing = {}) async throws -> OperationOutput {
        try await queued {
            let staged = try await self.run([Self.literal, "ls-files", "-s", "-z", "--", path], readOnly: true).stdoutText.split(separator: "\t").first
            try await beforeReplacing()
            let result: GitResult
            if stages.ours != nil, stages.theirs != nil {
                result = try await self.runWrite([Self.literal, "checkout", "-m", "--", path])
            } else {
                result = try await self.runWrite(["update-index", "--unresolve", "--", path])
                if stages.ours != nil || stages.theirs != nil {
                    try await self.runWrite([Self.literal, "checkout", stages.ours != nil ? "--ours" : "--theirs", "--", path])
                }
            }
            return OperationOutput(stdout: [staged.map(String.init) ?? "", result.stdoutText].filter { !$0.isEmpty }.joined(separator: "\n"),
                                   stderr: result.stderr)
        }
    }

    private func requireUnchanged(_ path: String, _ stages: ConflictStages) async throws {
        let current = Self.stages(try await run([Self.literal, "ls-files", "-u", "-z", "--", path], readOnly: true).stdout)
        guard current[path] == stages else { throw ConflictError.changedMeanwhile(path) }
    }

    private func settle(_ path: String, as version: ConflictVersion) async throws {
        try await checkOut([path]) { try await self.runWrite(["update-index", "--cacheinfo", "\(version.mode),\(version.oid),\(path)"]) }
    }

    /// Into the index, then to disk. git removes a file before writing it
    /// anew, so when a filter of the repository fails both are put back.
    private func checkOut(_ paths: [String], undoing undo: () async -> Void = {}, staging stage: () async throws -> Void) async throws {
        let before = paths.map { path in
            let file = root.appendingPathComponent(path)
            let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil
            return (file, isLink ? nil : try? Data(contentsOf: file))
        }
        do {
            try await stage()
            try await runWrite(["checkout-index", "-f", "--"] + paths)
        } catch {
            await undo()
            _ = try? await runWrite(["update-index", "--unresolve", "--"] + paths)
            for (file, contents) in before where !FileManager.default.fileExists(atPath: file.path) { try? contents?.write(to: file) }
            throw error
        }
    }
}
