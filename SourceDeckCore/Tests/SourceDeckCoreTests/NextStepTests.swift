import Foundation
import Testing
@testable import SourceDeckCore

struct NextStepTests {
    private func status(ahead: Int = 0, behind: Int = 0, upstream: String? = "origin/main", branch: String? = "main",
                        oid: String? = "a1", changes: Int = 0, conflicts: Int = 0, state: RepositoryState = .normal) -> RepositoryStatus {
        let entries = (0..<changes).map { StatusEntry(path: "\($0).txt", index: .unmodified, workTree: .modified) }
            + (0..<conflicts).map { StatusEntry(path: "c\($0).txt", index: .unmerged, workTree: .unmerged, isConflict: true) }
        return RepositoryStatus(head: BranchHead(oid: oid, branch: branch, upstream: upstream, ahead: ahead, behind: behind),
                                entries: entries, state: state)
    }

    private func steps(_ status: RepositoryStatus, hasRemote: Bool = true) -> [NextStep] { status.nextSteps(hasRemote: hasRemote) }
    private func group(_ status: RepositoryStatus, hasRemote: Bool = true) -> Attention { Attention(status: status, hasRemote: hasRemote) }

    @Test func nothingLeftIsInSync() {
        #expect(steps(status()).isEmpty)
        #expect(group(status()) == .inSync)
    }

    @Test func oneStepLeftIsReady() {
        #expect(steps(status(ahead: 2)) == [.push(2)])
        #expect(steps(status(behind: 3)) == [.pull(3)])
        #expect(steps(status(changes: 4)) == [.commit(4)])
        #expect(steps(status(upstream: nil)) == [.publish])
        for one in [status(ahead: 2), status(behind: 3), status(changes: 4), status(upstream: nil)] {
            #expect(group(one) == .readyToSync)
        }
    }

    @Test func moreThanOneStepNeedsYou() {
        #expect(steps(status(ahead: 1, changes: 6)) == [.commit(6), .push(1)])
        #expect(steps(status(behind: 1, changes: 6)) == [.commit(6), .pull(1)])
        #expect(steps(status(upstream: nil, changes: 3)) == [.commit(3), .publish])
        #expect(group(status(ahead: 1, changes: 6)) == .needsYou)
        #expect(group(status(upstream: nil, changes: 3)) == .needsYou)
    }

    /// Only a pull is offered, but it may not be a click away.
    @Test func aBranchThatDivergedNeedsYou() {
        #expect(steps(status(ahead: 1, behind: 2)) == [.pull(2)])
        #expect(group(status(ahead: 1, behind: 2)) == .needsYou)
    }

    @Test func conflictsAndHalfDoneOperationsComeBeforeAllElse() {
        #expect(steps(status(ahead: 1, changes: 2, conflicts: 1, state: .merging)) == [.resolve(1)])
        #expect(steps(status(changes: 2, state: .merging)) == [.finish])
        // A stash popped into a conflict leaves no operation behind.
        #expect(group(status(conflicts: 1)) == .needsYou)
        #expect(group(status(state: .rebasing)) == .needsYou)
    }

    /// Nowhere to publish to, nothing to publish, or no branch to publish.
    @Test func publishNeedsARemoteACommitAndABranch() {
        #expect(steps(status(upstream: nil), hasRemote: false).isEmpty)
        #expect(steps(status(upstream: nil, oid: nil)).isEmpty)
        #expect(steps(status(upstream: nil, branch: nil)).isEmpty)
    }

    @Test func theRailRunsFromTheRemoteToWhatIsNotCommitted() {
        #expect(status().rail() == [.remote, .local])
        #expect(status(ahead: 1, changes: 6).rail() == [.remote, .local, .local, .uncommitted])
        #expect(status(behind: 2).rail() == [.remote, .incoming, .incoming, .local])
        #expect(status(changes: 1, conflicts: 1, state: .merging).rail() == [.remote, .local, .unresolved])
        #expect(status(upstream: nil).rail() == [.local])
        #expect(status(upstream: nil, oid: nil, changes: 1).rail() == [.uncommitted])
    }

    @Test func aLongRunIsCountedNotDrawn() {
        #expect(status(ahead: 3).rail() == [.remote, .local, .local, .local, .local])
        #expect(status(ahead: 12).rail() == [.remote, .local, .local, .more(10), .local])
        #expect(status(behind: 2).rail(limit: 1) == [.remote, .incoming, .incoming, .local])
        #expect(status(behind: 5).rail(limit: 1) == [.remote, .incoming, .more(3), .incoming, .local])
    }
}
