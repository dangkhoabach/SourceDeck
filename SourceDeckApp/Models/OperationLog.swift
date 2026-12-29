import SourceDeckCore
import Foundation
import Observation

/// Every fetch, pull, push, commit and discard, and every write that
/// failed, with git's own output: the verbatim text, never just
/// "an error occurred". Shown in the inspector.
@MainActor
@Observable
final class OperationLog {
    struct Entry: Identifiable {
        let id = UUID()
        let repository: String
        let command: String
        var started = Date()
        var finished: Date?
        var output = ""
        /// nil while running.
        var succeeded: Bool?
    }

    /// Newest first. Old entries go once there are this many; it is a log
    /// of this session, not history.
    private(set) var entries: [Entry] = []
    static let limit = 200

    /// - Parameter started: when the command began, for one logged only
    ///   once it has failed.
    func start(repository: String, command: String, started: Date = Date()) -> Entry.ID {
        entries.insert(Entry(repository: repository, command: command, started: started), at: 0)
        if entries.count > Self.limit { entries.removeLast() }
        return entries[0].id
    }

    func finish(_ id: Entry.ID, output: OperationOutput) {
        update(id, succeeded: true, output: [output.stderr, output.stdout])
    }

    func fail(_ id: Entry.ID, error: Error) {
        update(id, succeeded: false, output: [GitErrorText.output(of: error)])
    }

    func clear() {
        entries.removeAll { $0.succeeded != nil }
    }

    private func update(_ id: Entry.ID, succeeded: Bool, output: [String]) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].succeeded = succeeded
        entries[index].finished = Date()
        entries[index].output = output.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// One plain sentence above git's own message, picked by the kind of failure.
enum GitErrorText {
    static func hint(for error: Error) -> LocalizedStringResource {
        switch error {
        case let error as GitCommandError:
            switch error.kind {
            case .authenticationFailed:
                if error.needsSignIn {
                    "git needs an account for this remote. Sign in to continue."
                } else {
                    "git couldn't sign in to the remote. Check the credentials saved in Keychain or your SSH key."
                }
            case .networkUnreachable: "The remote's server can't be reached. Check the network connection, then try again."
            case .remoteNotFound: "The remote can't be reached: there is no remote named origin, or its address is wrong."
            case .repositoryNotFound: "There is no repository at this address, or your account can't see it. Check the URL and your access."
            case .hostKeyUnverified: "This Mac doesn't trust the server's SSH key yet. Run “ssh -T git@github.com” once in Terminal and answer yes, or use the HTTPS URL."
            case .noUpstream: "This branch has no upstream yet. Push it once to publish it."
            case .detachedHead: "HEAD isn't on a branch. Switch to a branch in Branches first."
            case .indexLocked: "Another git process is using this repository. Wait for it to finish, then try again."
            case .nonFastForward: "The remote has commits you don't have yet. Pull first, then push."
            case .remoteRejected: "The server refused the push, for example a protected branch."
            case .diverged: "Your branch and the remote both have new commits. Pull with rebase (Settings › Remote) or merge the remote's branch in Branches."
            case .localChangesWouldBeOverwritten: "Your local changes would be overwritten. Commit or stash them first."
            case .conflict: "There are conflicts to resolve before you can continue."
            case .patchDoesNotApply: "The change no longer matches the file. Refresh and try again."
            case .branchNotFullyMerged: "This branch has commits that aren't merged anywhere else, so it was kept."
            case .notARepository: "This folder is not a git repository any more."
            case .signing(let failure): hint(for: failure)
            case .other: "git reported an error."
            }
        case ConflictError.changedMeanwhile: "This conflict changed outside SourceDeck, so nothing was written. Look at it again."
        case ConflictError.markersInside: "git left conflict markers inside this file. Settle them in an editor, then choose Use the File as It Is."
        case StashError.nothingSaved: "The chosen files have no changes any more, so nothing was stashed."
        case StashError.stillInWorkingCopy: "The stash was saved, but git couldn't take every change out of the working copy. They are in both places now."
        case StashError.unexpectedFiles: "Something else changed the repository meanwhile, so the stash doesn't hold exactly the chosen files. Look at it in Branches."
        case StashError.stashNotFound: "This stash isn't in the list any more."
        case StashError.otherChanges: "This file has other changes on the same lines. Nothing was changed."
        case StashError.nameTaken: "Something with this name is already there. Nothing was changed."
        case StashError.fileMissing: "This file isn't in the working copy any more, so its changes have nowhere to go. Nothing was changed."
        case StashError.linesOnStagedChanges: "These lines change what is staged and not committed, so they can't be stashed by themselves. Commit or unstage the staged part first, or stash the whole file. Nothing was changed."
        case StashError.overLocalChanges: "Files in this stash have changes here too, so git put nothing back. Commit or stash those first, or choose Show Changes on the stash and use Apply This File, which also works beside other changes."
        case StashPlan.Block.noCommit: "There is no commit yet to stash against. Make a first commit first."
        case StashPlan.Block.hiddenFromStatus: "git was told to hide changes to a file, and a stash would undo that. Nothing was stashed. This makes git show them again:"
        case is StashPlan.Block: "These files can't be stashed as they are now. Nothing was changed."
        case is TrashService.Failure: "A file couldn't be moved to the Trash, so the discard stopped there."
        case GitError.timedOut: "git didn't finish in time and was stopped."
        case GitError.launchFailed: "git couldn't be started."
        case is CancellationError: "Stopped before it finished."
        default: "Something went wrong."
        }
    }

    /// Signing failed: what to do so that it works.
    static func hint(for failure: SigningFailure) -> LocalizedStringResource {
        switch failure {
        case .noKey: "Signing is on, but git has no key to sign with. Set user.signingkey for this repository."
        case .keyFileMissing: "The signing key in git's settings isn't there, or isn't an SSH key. Check user.signingkey."
        case .keyNeedsPassphrase: "The signing key has a passphrase and isn't in the SSH agent. Load it with ssh-add in Terminal, then try again."
        case .keyNotInAgent: "Only the public half of the signing key is here, and the SSH agent doesn't have the private one. Open the app that keeps it, or load it with ssh-add, then try again."
        case .keyFileReadableByOthers: "Other users of this Mac can read the signing key, so ssh won't use it. Run chmod 600 on the key file in Terminal, then try again."
        case .refusedByAgent: "The SSH agent refused to sign. Approve the request when it asks, then try again."
        case .programMissing(let program): "git can't find \(program), which it needs to sign. Install it, or change git's signing settings."
        case .programCannotAsk: "gpg couldn't ask for the key's passphrase, because it has no window to ask in. Install pinentry-mac, name it as pinentry-program in ~/.gnupg/gpg-agent.conf, then try again."
        case .programHasNoKey: "gpg doesn't have the private half of the signing key. Check user.signingkey, or import the key into gpg."
        case .programFailed(""): "gpg couldn't sign. Its own message says why."
        case .programFailed(let reason): "gpg couldn't sign: \(reason)"
        case .gitTooOld: "Signing with an SSH key needs git 2.34 or later."
        }
    }

    /// git's own text, or the error's description when git never ran.
    static func output(of error: Error) -> String {
        switch error {
        case let error as GitCommandError: error.output
        case GitError.launchFailed(let path, let reason): "\(path): \(reason)"
        case let error as TrashService.Failure: "\(error.path): \(error.underlying.localizedDescription)"
        case is CancellationError: ""
        case ConflictError.changedMeanwhile(let path), ConflictError.markersInside(let path): path
        case StashError.stillInWorkingCopy(let stash, let files, let output): ([stash] + files + [output]).joined(separator: "\n")
        case StashError.unexpectedFiles(let stash, let files): ([stash] + files).joined(separator: "\n")
        case StashError.overLocalChanges(let output): output
        case is StashError: ""
        case StashPlan.Block.hiddenFromStatus(let path): "git update-index --no-skip-worktree --no-assume-unchanged -- \(path)"
        case let block as StashPlan.Block: StashText.reason(block)
        default: error.localizedDescription
        }
    }
}
