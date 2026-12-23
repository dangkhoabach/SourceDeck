import SourceDeckCore
import SwiftUI

/// One repository with something left to do: where it stands, its last
/// commit, and a button for each step. Anywhere else on the card opens it.
struct RepositoryCard: View {
    let list: RepositoryList
    let model: RepositoryModel
    /// Among those that need the user: the first step is the main button,
    /// and a badge says why. Otherwise the button says it all.
    let isUrgent: Bool
    let abort: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                list.selection = .repository(model.id)
            } label: {
                content.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            StepButtons(list: list, model: model, isUrgent: isUrgent, abort: abort)
            if let languages = model.languages, !languages.isEmpty {
                LanguageBar(slices: LanguageSlice.slices(of: languages), height: 4)
            } else if model.isReadingLanguages {
                // Its height too, so the cards don't grow when it comes.
                SkeletonBlock(height: 4).skeleton()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .card()
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .onTapGesture { list.selection = .repository(model.id) }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                RepositoryAvatar(model: model, size: 24)
                Text(model.record.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if model.runningOperation != nil || model.isRefreshing {
                    ProgressView().controlSize(.small)
                }
                if isUrgent { badge }
            }
            .frame(height: 24)
            if let status = model.status {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.triangle.branch").foregroundStyle(Theme.mutedText)
                    BranchLabel(head: status.head).foregroundStyle(Theme.secondaryText)
                    Spacer(minLength: 0)
                    if let commit = model.lastCommit {
                        Text(commit.commitDate, format: .relative(presentation: .named))
                            .foregroundStyle(Theme.mutedText)
                            .fixedSize()
                    }
                }
                .font(.system(size: 12.5))
                .lineLimit(1)
                CommitRail(status: status, lastFetch: model.lastFetch)
            }
            if let commit = model.lastCommit {
                Text(commit.title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.mutedText)
                    .lineLimit(1)
            }
            if !model.folderExists {
                Label("The folder was moved or deleted", systemImage: "folder.badge.questionmark")
                    .font(.caption).foregroundStyle(Theme.red)
            } else if let error = model.refreshError ?? model.operationError {
                Label { Text(GitErrorText.hint(for: error)) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .font(.caption).foregroundStyle(Theme.red)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private var badge: some View {
        if let status = model.status {
            if let state = StateBadge.text(status.state) {
                Chip(text: Text(state), systemImage: "exclamationmark.triangle", color: Theme.red)
            } else if !status.isClean {
                Chip(text: status.entries.count == 1 ? Text("1 change") : Text("\(status.entries.count) changes"),
                     color: status.hasConflicts ? Theme.red : Theme.amber)
                    .help(Text(verbatim: status.changeSummary))
            }
        }
    }
}

/// The steps left, the first one first: what each does is one click away,
/// or the page to do it on.
struct StepButtons: View {
    let list: RepositoryList
    let model: RepositoryModel
    let isUrgent: Bool
    let abort: () -> Void

    var body: some View {
        let steps = model.nextSteps
        HStack(spacing: 8) {
            if steps.isEmpty {
                // Only an error to look at.
                Button("Open") { list.selection = .repository(model.id) }.glassButton()
            }
            ForEach(steps.indices, id: \.self) { index in
                let step = steps[index]
                let button = Button { Task { await list.perform(step, on: model) } } label: {
                    if isUrgent, index == 0 { PrimaryLabel { label(step) } } else { label(step) }
                }
                if isUrgent, index == 0 { button.primaryButton() } else { button.glassButton() }
            }
            if model.status?.state.abortArguments != nil {
                Button("Abort…", action: abort).glassButton()
            }
        }
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .font(.system(size: 12.5, weight: .medium))
        .lineLimit(1)
        .disabled(model.runningOperation != nil)
    }

    @ViewBuilder
    private func label(_ step: NextStep) -> some View {
        switch step {
        case .resolve(1): Text("Resolve 1 conflict")
        case .resolve(let count): Text("Resolve \(count) conflicts")
        case .finish: Text("Finish…")
        // The badge has the count already.
        case .commit(let count): isUrgent ? Text("Commit") : Text("Commit \(count)")
        case .pull(let count): Label("Pull \(count)", systemImage: "arrow.down")
        case .push(let count): Label("Push \(count)", systemImage: "arrow.up")
        case .publish: Label("Publish branch", systemImage: "arrow.up")
        }
    }
}

/// One repository with nothing left to do, on one line.
struct InSyncRow: View {
    let model: RepositoryModel
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            if model.status != nil {
                Image(systemName: "checkmark").foregroundStyle(Theme.green).fontWeight(.semibold)
                    .accessibilityLabel(Text("In sync"))
            } else {
                SkeletonBlock(width: 13, height: 13).skeleton()
            }
            HStack(spacing: 8) {
                RepositoryAvatar(model: model, size: 20)
                Text(model.record.name).fontWeight(.semibold).foregroundStyle(Theme.text)
            }
            .frame(width: 170, alignment: .leading)
            HStack(spacing: 6) {
                if let status = model.status {
                    Image(systemName: "arrow.triangle.branch").foregroundStyle(Theme.mutedText)
                    BranchLabel(head: status.head).foregroundStyle(Theme.secondaryText)
                } else {
                    SkeletonBlock(width: 60, height: 8).skeleton()
                }
            }
            .frame(width: 120, alignment: .leading)
            Group {
                if model.status != nil {
                    Text(model.lastCommit?.title ?? "").foregroundStyle(Theme.mutedText)
                } else {
                    SkeletonBlock(width: 240, height: 8).skeleton()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let languages = model.languages, !languages.isEmpty {
                LanguageBar(slices: LanguageSlice.slices(of: languages), height: 4).frame(width: 56)
            } else if model.isReadingLanguages {
                SkeletonBlock(width: 56, height: 4).skeleton()
            }
            if let commit = model.lastCommit {
                Text(commit.commitDate, format: .relative(presentation: .named))
                    .foregroundStyle(Theme.mutedText)
                    .fixedSize()
            }
        }
        .font(.system(size: 13))
        .lineLimit(1)
        .padding(.horizontal, 16)
        .frame(height: 43)
        .background(isHovered ? Theme.selection.opacity(0.5) : .clear, in: Rectangle())
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}
