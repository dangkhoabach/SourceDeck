import SourceDeckCore
import SwiftUI

/// "Push All": the commits each repository would send, to read before they
/// go out. Every repository is ticked; one that should wait is unticked.
struct PushAllSheet: View {
    let list: RepositoryList
    @Environment(\.dismiss) private var dismiss
    /// nil until read, then as it was: what is pushed is what is shown.
    @State private var candidates: [RepositoryList.PushCandidate]?
    @State private var leftOut: [String] = []
    @State private var unticked: Set<String> = []

    private var chosen: [RepositoryList.PushCandidate] { (candidates ?? []).filter { !unticked.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Push All").font(.headline)
                Text("These commits go to origin. Once there, the app can't take them back.")
                    .foregroundStyle(Theme.mutedText)
            }
            Group {
                if let candidates {
                    List(candidates) { candidate in
                        Toggle(isOn: Binding(get: { !unticked.contains(candidate.id) },
                                             set: { if $0 { unticked.remove(candidate.id) } else { unticked.insert(candidate.id) } })) {
                            PushCandidateRow(candidate: candidate)
                        }
                        // The tick is white: on `accent` it is lost in dark mode.
                        .tint(Theme.segment)
                    }
                } else {
                    List { SkeletonRows(count: 6, secondLine: true, fills: false) }
                }
            }
            .listStyle(.bordered)
            if !leftOut.isEmpty {
                Text("Not listed: \(leftOut.joined(separator: ", ")). To push from their own page: they have commits to pull, something half done, or a branch that isn't on origin under its name.")
                    .font(.callout)
                    .foregroundStyle(Theme.mutedText)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    let chosen = chosen
                    Task { await list.pushAll(chosen) }
                    dismiss()
                } label: {
                    if chosen.count == 1 { Text("Push 1 repo") } else { Text("Push \(chosen.count) repos") }
                }
                .keyboardShortcut(.defaultAction)
                .defaultButtonTint()
                .disabled(chosen.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560, height: 480)
        .task {
            leftOut = list.pushedOneByOne.map(\.record.name)
            candidates = await list.pushCandidates()
        }
    }
}

/// A repository's name, branch and the commits it would send.
private struct PushCandidateRow: View {
    let candidate: RepositoryList.PushCandidate

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: candidate.model.record.name).fontWeight(.semibold).foregroundStyle(Theme.text)
                if let head = candidate.model.status?.head { BranchLabel(head: head).foregroundStyle(Theme.mutedText) }
                Spacer(minLength: 8)
                Chip(text: Text(candidate.commits.count + candidate.olderCount, format: .number), systemImage: "arrow.up")
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(candidate.commits) { commit in
                    Text(verbatim: commit.title).help(Text(verbatim: commit.message))
                }
                if candidate.olderCount > 0 { Text("Older commits: \(candidate.olderCount)").foregroundStyle(Theme.mutedText) }
            }
            .font(.system(size: 12))
            .foregroundStyle(Theme.secondaryText)
        }
        .lineLimit(1)
        .padding(.vertical, 4)
        .padding(.leading, 4)
    }
}
