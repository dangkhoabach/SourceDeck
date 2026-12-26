import Foundation

/// The versions of a conflicted file git keeps in the index, by its own
/// numbers. During a rebase git swaps the two sides: `ours` is then the
/// branch being rebased onto (see `ConflictSides`).
public enum ConflictStage: Int, Sendable, Codable, CaseIterable {
    case base = 1, ours = 2, theirs = 3
}

/// One version: what `git status` prints for it, never read from the file on
/// disk, whose markers depend on settings, `rerere` and editing by hand.
public struct ConflictVersion: Sendable, Equatable, Hashable {
    /// "100644", "100755", "120000" (a link) or "160000" (a submodule).
    public let mode: String
    public let oid: String

    public init(mode: String, oid: String) {
        self.mode = mode
        self.oid = oid
    }

    public var isSubmodule: Bool { mode == "160000" }
    public var isLink: Bool { mode == "120000" }
    public var isExecutable: Bool { mode == "100755" }
}

public struct ConflictStages: Sendable, Equatable, Hashable {
    /// nil where git has none: a file both sides added, or one deleted.
    public let base: ConflictVersion?
    public let ours: ConflictVersion?
    public let theirs: ConflictVersion?

    public init(base: ConflictVersion?, ours: ConflictVersion?, theirs: ConflictVersion?) {
        self.base = base
        self.ours = ours
        self.theirs = theirs
    }

    public subscript(stage: ConflictStage) -> ConflictVersion? {
        switch stage {
        case .base: base
        case .ours: ours
        case .theirs: theirs
        }
    }

    /// One version and nothing to compare it with.
    var isSingle: Bool { [base, ours, theirs].count { $0 != nil } == 1 }

    /// The mode of a settled file: a change of it on one side is kept.
    var mode: String? {
        guard let ours else { return theirs?.mode }
        guard let theirs, let base, ours.mode == base.mode else { return ours.mode }
        return theirs.mode
    }
}

/// What a conflicted file needs from the user.
public enum ConflictContent: Sendable, Equatable {
    /// Text, settled one conflict at a time.
    case text(ConflictText)
    /// One version of the whole file or the other.
    case whole(WholeFileConflict)
}

public struct WholeFileConflict: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        /// Not text, or `.gitattributes` says not to merge it.
        case binary
        case tooLarge
        case link
        /// The same contents; only one side made it executable.
        case mode
        /// Deleted on that side, changed on the other.
        case deleted(ConflictStage)
        /// git has one version only: the other side has a folder or
        /// something else at this path.
        case single(ConflictStage)
        /// One file under two new names (`RenameConflict`).
        case renamed
        case submodule
    }

    public let reason: Reason
    /// Bytes of each version there is.
    public let sizes: [ConflictStage: Int]

    public init(reason: Reason, sizes: [ConflictStage: Int]) {
        self.reason = reason
        self.sizes = sizes
    }
}

/// A file renamed on both sides, to two names.
public struct RenameConflict: Sendable, Equatable {
    public let base: String
    public let ours: String
    public let theirs: String

    public var paths: [String] { [base, ours, theirs] }
}

/// Whose work each side of a conflict is, by what git was doing.
public struct ConflictSides: Sendable, Equatable {
    public enum Operation: Sendable, Equatable {
        case merge(fromRemote: Bool)
        /// `replayed`: this branch's commits already on top of the other.
        case rebase(ontoRemote: Bool, replayed: Int)
        case cherryPick, revert
        /// A stash leaves nothing in progress, only conflicts.
        case stash
    }

    public let operation: Operation
    /// "origin/main", or a commit's short id and title; nil when unknown.
    public let otherName: String?
    /// The branch, or during a rebase the commit being replayed.
    public let mineName: String?
    /// What both sides started from and the other side, for finding renames.
    let baseRevision: String?
    let otherRevision: String?

    /// The side with this Mac's work. A rebase and a stash put it on git's
    /// "theirs".
    public var mine: ConflictStage {
        switch operation {
        case .rebase, .stash: .theirs
        case .merge, .cherryPick, .revert: .ours
        }
    }

    public var other: ConflictStage { mine == .ours ? .theirs : .ours }
}

/// "commit 2 of 5" of a rebase that stopped.
public struct RebaseProgress: Sendable, Equatable {
    public let step: Int
    public let total: Int

    /// `rebase-merge` is git's usual way, `rebase-apply` the older one.
    static func read(gitDirectory: URL) -> RebaseProgress? {
        func number(_ path: String) -> Int? {
            (try? String(contentsOf: gitDirectory.appendingPathComponent(path), encoding: .utf8))
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        guard let step = number("rebase-merge/msgnum") ?? number("rebase-apply/next"),
              let total = number("rebase-merge/end") ?? number("rebase-apply/last") else { return nil }
        return RebaseProgress(step: step, total: total)
    }
}
