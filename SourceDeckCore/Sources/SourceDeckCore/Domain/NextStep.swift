import Foundation

/// What is left to do in a repository, for the Dashboard, the sidebar and
/// the menu bar panel.
public enum NextStep: Sendable, Equatable {
    /// Conflicted files, to resolve before anything else.
    case resolve(Int)
    /// A merge, rebase or other operation half done, with no conflict left.
    case finish
    /// Files with uncommitted changes.
    case commit(Int)
    /// Commits the upstream has and the branch doesn't.
    case pull(Int)
    /// Commits the upstream doesn't have.
    case push(Int)
    /// The branch was never pushed.
    case publish
}

extension RepositoryStatus {
    /// The most pressing first. Behind its upstream, a branch can't push
    /// before it pulls.
    /// - Parameter hasRemote: a branch is only waiting to be published when
    ///   there is somewhere to publish it.
    public func nextSteps(hasRemote: Bool) -> [NextStep] {
        let conflicts = entries.count(where: \.isConflict)
        if conflicts > 0 { return [.resolve(conflicts)] }
        if state != .normal { return [.finish] }
        var steps: [NextStep] = []
        if !isClean { steps.append(.commit(entries.count)) }
        if head.behind > 0 {
            steps.append(.pull(head.behind))
        } else if head.ahead > 0 {
            steps.append(.push(head.ahead))
        } else if head.upstream == nil, hasRemote, !head.isUnborn, !head.isDetached {
            steps.append(.publish)
        }
        return steps
    }
}

/// The three groups repositories are shown in.
public enum Attention: Sendable, Equatable, CaseIterable {
    /// Conflicts, something half done, a branch and its upstream gone
    /// different ways, or more than one step left.
    case needsYou
    /// One step left.
    case readyToSync
    case inSync

    public init(status: RepositoryStatus, hasRemote: Bool) {
        let steps = status.nextSteps(hasRemote: hasRemote)
        switch steps.first {
        case nil: self = .inSync
        case .resolve, .finish: self = .needsYou
        default: self = steps.count > 1 || (status.head.ahead > 0 && status.head.behind > 0) ? .needsYou : .readyToSync
        }
    }
}

/// The dots of a repository's rail, from the remote on the left to what
/// isn't committed yet on the right.
public enum RailStop: Sendable, Equatable {
    /// The last commit both sides have, on the remote.
    case remote
    /// A commit the remote has and this Mac doesn't.
    case incoming
    /// A commit on this Mac.
    case local
    case uncommitted
    /// Conflicts, or an operation half done.
    case unresolved
    /// How many more commits like the ones around it.
    case more(Int)
}

extension RepositoryStatus {
    /// - Parameter limit: a run of more commits than this shows its first
    ///   and last, with the count of the rest between them.
    public func rail(limit: Int = 3) -> [RailStop] {
        func run(_ stop: RailStop, _ count: Int) -> [RailStop] {
            // Two have nothing between them to count.
            count <= max(limit, 2) ? Array(repeating: stop, count: count) : [stop, .more(count - 2), stop]
        }
        var stops: [RailStop] = []
        if head.upstream != nil, !head.isUnborn { stops.append(.remote) }
        stops += run(.incoming, head.behind)
        if !head.isUnborn { stops += [.local] + run(.local, head.ahead) }
        if hasConflicts || state != .normal {
            stops.append(.unresolved)
        } else if !isClean {
            stops.append(.uncommitted)
        }
        return stops
    }
}
