import Foundation

/// What it takes to stash the chosen files and nothing else: which paths go
/// to git, and which staged changes of other files have to step aside
/// meanwhile, because `git stash` saves the whole index whatever paths it is
/// given. Worked out from the status alone.
public struct StashPlan: Sendable, Equatable {
    /// Why nothing can be stashed at all.
    public enum Block: Error, Sendable, Equatable {
        case conflicts
        /// A stash starts from a commit, and there is none yet.
        case noCommit
        /// `git add -N`: git refuses to stash anything beside such a file.
        case intentToAdd(String)
        /// A file replaced by a folder of the same name, or the other way
        /// round: git stashes one half of it.
        case fileAndFolder(String)
        /// Marked skip-worktree or assume-unchanged. The mark would be lost.
        case hiddenFromStatus(String)
        /// With why the first of the chosen files stays, if one does.
        case nothingToStash(Excluded?)
    }

    /// Why one of the chosen files stays where it is.
    public enum Reason: Sendable, Equatable {
        case submodule
        /// A repository inside this one.
        case nestedRepository
        /// Removed from git, or renamed, and still on disk under that name.
        case stillOnDisk
        /// New and staged, then deleted: there is no file left to stash.
        case deletedAfterStaging
    }

    public struct Excluded: Sendable, Equatable {
        public let path: String
        public let reason: Reason
    }

    /// The files that are stashed, as the change list shows them.
    public let files: [String]
    public let excluded: [Excluded]
    /// `files`, with the old name of each renamed one.
    let paths: [String]
    let includesUntracked: Bool
    /// Deletions and renames among `paths`. Unstaged first: git finds no
    /// file of that name in the index, reports an error and still stashes.
    let unstagedFirst: [String]
    /// Staged paths of the files that aren't stashed.
    let others: [String]

    /// Names the stash by its files: "a.txt, b.txt (+3)", without
    /// their folders, which would leave no room for the second name.
    public var defaultName: String {
        files.prefix(2).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") + (files.count > 2 ? " (+\(files.count - 2))" : "")
    }

    /// - Parameter exists: whether something of that name is on disk, a link
    ///   not followed.
    public init(_ status: RepositoryStatus, chosen: Set<String>, exists: (String) -> Bool) throws {
        let entries = status.entries
        if status.head.isUnborn { throw Block.noCommit }
        if status.hasConflicts { throw Block.conflicts }
        if let entry = entries.first(where: { [.added, .renamed, .copied].contains($0.workTree) }) { throw Block.intentToAdd(entry.path) }
        try Self.requireNoFolderSwap(entries, chosen: chosen)

        // Two rows for one path: deleted from the index, untracked on disk.
        let stillOnDisk = Set(entries.filter { entry in
            entry.index == .deleted && exists(entry.path) || entry.index == .renamed && exists(entry.originalPath ?? entry.path)
        }.map(\.path))
        func reasonToStay(_ entry: StatusEntry) -> Reason? {
            if entry.isSubmodule { return .submodule }
            if entry.path.hasSuffix("/") { return .nestedRepository }
            if stillOnDisk.contains(entry.path) { return .stillOnDisk }
            guard entry.workTree == .deleted else { return nil }
            if entry.index == .added || entry.index == .renamed || entry.index == .copied { return .deletedAfterStaging }
            return exists(entry.path) ? .stillOnDisk : nil
        }

        var files: [String] = [], excluded: [Excluded] = [], paths: [String] = [], unstagedFirst: [String] = [], others: [String] = []
        var includesUntracked = false
        for entry in entries {
            let renamedFrom = entry.index == .renamed ? entry.originalPath.map { [$0] } ?? [] : []
            let reason = chosen.contains(entry.path) ? reasonToStay(entry) : nil
            if let reason, excluded.last?.path != entry.path { excluded.append(Excluded(path: entry.path, reason: reason)) }
            if chosen.contains(entry.path), reason == nil {
                files.append(entry.path)
                paths += [entry.path] + renamedFrom
                if entry.index == .deleted { unstagedFirst.append(entry.path) }
                if entry.index == .renamed { unstagedFirst += [entry.path] + renamedFrom }
                // An unstaged rename is a deletion and an untracked file.
                if entry.isUntracked || entry.index == .renamed { includesUntracked = true }
            } else if entry.hasStagedChange {
                others += [entry.path] + renamedFrom
            }
        }
        if files.isEmpty { throw Block.nothingToStash(excluded.first) }
        self.files = files
        self.excluded = excluded
        self.paths = paths
        self.includesUntracked = includesUntracked
        self.unstagedFirst = unstagedFirst
        self.others = others
    }

    private static func requireNoFolderSwap(_ entries: [StatusEntry], chosen: Set<String>) throws {
        /// Every changed path, and whether the stash touches it.
        var touched: [String: Bool] = [:]
        for entry in entries {
            for path in [entry.path, entry.originalPath].compactMap({ $0 }) {
                touched[path] = touched[path] == true || chosen.contains(entry.path) || entry.hasStagedChange
            }
        }
        for (path, isTouched) in touched {
            var parent = path[...]
            while let slash = parent.lastIndex(of: "/") {
                parent = parent[..<slash]
                if let isParentTouched = touched[String(parent)], isTouched || isParentTouched { throw Block.fileAndFolder(String(parent)) }
            }
        }
    }
}
