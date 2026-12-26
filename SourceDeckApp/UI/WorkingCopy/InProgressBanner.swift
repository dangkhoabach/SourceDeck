import SourceDeckCore
import SwiftUI

/// A merge, rebase or other operation git left half done: what it is, how
/// many files still conflict, what comes next, and Abort. Conflicts a stash
/// left are here too, though git has nothing in progress for them.
struct InProgressBanner: View {
    let model: RepositoryModel
    let status: RepositoryStatus
    @State private var confirmingAbort = false

    var body: some View {
        let conflicts = status.entries.count(where: \.isConflict)
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).fontWeight(.medium)
                    if let progress = status.rebaseProgress, progress.total > 1 {
                        Text("commit \(progress.step) of \(progress.total)").foregroundStyle(.secondary)
                    }
                }
                if let next = nextStep(conflicts) {
                    next.font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            settledFiles
            if let sourcetree = ExternalApp.installed.first(where: { $0.bundleID == ExternalApp.sourcetree }) {
                Button("Open in Sourcetree") { sourcetree.open(model.record.url) }
            }
            if status.state.abortArguments != nil {
                Button("Abort…") { confirmingAbort = true }
            }
            if status.state.continueArguments != nil {
                Button { Task { await model.continueInProgress() } } label: { PrimaryLabel { status.state == .rebasing ? Text("Continue the Rebase") : Text("Continue") } }
                    .primaryButton()
                    .disabled(conflicts > 0)
            }
        }
        .padding(10)
        .background(Theme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .abortConfirmation(isPresented: $confirmingAbort, of: model)
    }

    private func nextStep(_ conflicts: Int) -> Text? {
        switch status.state {
        case .normal: Text("If they came from a stash, it is still in the list.")
        case _ where conflicts > 0: Text("Files with conflicts: \(conflicts). Settle them in Working Copy.")
        case .rebasing: Text("Continue to replay the rest, or abort to go back.")
        case .applying: Text("Continue with the next patch, or abort to go back.")
        // A revert from History stops here on purpose.
        case .merging, .cherryPicking, .reverting: Text("Commit to finish it, or abort to go back.")
        case .bisecting: nil
        }
    }

    /// Any of them can be opened again until the commit.
    @ViewBuilder
    private var settledFiles: some View {
        if let settled = model.conflicts?.settled.keys.sorted(), !settled.isEmpty {
            Menu("Settled: \(settled.count)") {
                Section("Reopen the Conflict") {
                    ForEach(settled, id: \.self) { path in
                        Button(path) { Task { await model.reopenConflict(path) } }
                    }
                }
            }
            .fixedSize()
        }
    }

    private var title: LocalizedStringKey {
        switch status.state {
        case .normal: "Some files have conflicts"
        case .merging: "A merge is in progress"
        case .rebasing: "A rebase is in progress"
        case .applying: "Patches are being applied"
        case .cherryPicking: "A cherry-pick is in progress"
        case .reverting: "A revert is in progress"
        case .bisecting: "A bisect is in progress"
        }
    }
}

extension View {
    /// Asks before throwing away what is in progress in `model`.
    func abortConfirmation(isPresented: Binding<Bool>, of model: RepositoryModel?) -> some View {
        let title: LocalizedStringKey = switch model?.status?.state {
        case .normal, nil: ""
        case .merging: "Abort the merge?"
        case .rebasing: "Abort the rebase?"
        case .applying: "Abort applying the patches?"
        case .cherryPicking: "Abort the cherry-pick?"
        case .reverting: "Abort the revert?"
        case .bisecting: "End the bisect?"
        }
        return confirmationDialog(title, isPresented: isPresented) {
            Button("Abort", role: .destructive) { Task { await model?.abortInProgress() } }
        } message: {
            let settled = model?.conflicts?.settled.count ?? 0
            Text("The repository goes back to how it was before it started. Conflict resolutions made so far are lost.")
                + (settled > 0 ? Text(verbatim: " ") + Text("Files settled so far: \(settled).") : Text(verbatim: ""))
        }
    }
}
