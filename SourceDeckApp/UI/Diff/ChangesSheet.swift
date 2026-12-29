import SourceDeckCore
import SwiftUI

/// Read-only changes in a sheet: what a stash
/// holds, or a commit's version of a file against the working copy. The
/// file list is left out when there is one file. A stash's files can be
/// applied one at a time.
struct ChangesSheet: View {
    /// A file and the diff that shows it.
    struct Entry: Identifiable {
        let file: CommitFileChange
        let area: DiffArea

        var id: String { file.path }

        var commit: String { if case .commit(let oid) = area { oid } else { "" } }
    }

    let model: RepositoryModel
    let title: Text
    var appliesFiles = false
    let load: () async throws -> [Entry]
    @State private var entries: [Entry]?
    @State private var selection: String?
    @State private var diff: DiffFile?
    /// The entry `diff` was read for: another one selected is being read.
    @State private var diffFor: String?
    @State private var error: Error?
    /// What came of applying the file on screen.
    @State private var result: BranchesModel.FileResult?
    @State private var isApplying = false
    @Environment(\.dismiss) private var dismiss

    private struct DiffKey: Equatable {
        let file: String?
        let options: DiffOptions
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                title.font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                DiffOptionsControls(options: Bindable(model.workingCopy).diffOptions).controlSize(.small)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .defaultButtonTint()
            }
            .padding(12)
            Divider()
            if let error {
                GitErrorBanner(error: error).padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else if let entries {
                HStack(spacing: 0) {
                    if entries.count > 1 {
                        List(entries, selection: $selection) { entry in
                            HStack(spacing: 6) {
                                StatusLetter(change: entry.file.change)
                                Text(verbatim: entry.file.path).lineLimit(1).truncationMode(.head)
                            }
                            .softSelection(entry.id == selection)
                        }
                        .frame(width: 260)
                        Divider()
                    }
                    VStack(spacing: 0) {
                        if appliesFiles, let entry = entries.first(where: { $0.id == selection }) {
                            if let result { FileResultLine(file: entry.file, result: result, isBusy: isApplying) { act(on: result, entry) } }
                            fileHeader(entry)
                            Divider()
                        }
                        detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else {
                SkeletonCode()
            }
        }
        .frame(minWidth: 760, idealWidth: 1000, minHeight: 440, idealHeight: 620)
        .task {
            do {
                let loaded = try await load()
                entries = loaded
                selection = loaded.first?.id
            } catch {
                self.error = error
            }
        }
        .task(id: DiffKey(file: selection, options: model.workingCopy.diffOptions)) { await loadDiff() }
        .onChange(of: selection) { result = nil }
    }

    private func fileHeader(_ entry: Entry) -> some View {
        HStack(spacing: 10) {
            FilePath(path: entry.file.path, originalPath: entry.file.originalPath, isStacked: true).font(.system(size: 14))
            if let diff, diffFor == entry.id { LineCountChips(counts: diff.lineCounts) }
            Spacer(minLength: 0)
            Button {
                run { result = await model.branches.applyFile(entry.file, from: entry.commit) }
            } label: {
                Label("Apply This File", systemImage: "arrow.down")
            }
            .glassButton()
            .buttonBorderShape(.capsule)
            .fixedSize()
            .disabled(isApplying || result?.isDone == true)
            .help("Bring this file's changes back and keep the stash")
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .frame(height: 48)
    }

    /// The one button beside the result: Undo, or the merge.
    private func act(on result: BranchesModel.FileResult, _ entry: Entry) {
        run {
            switch result {
            case .applied(let patch):
                self.result = await model.branches.undoFile(entry.file, patch: patch).map { .failed($0) }
            case .failed: self.result = await model.branches.mergeFile(entry.file, from: entry.commit)
            case .merged: break
            }
        }
    }

    private func run(_ action: @escaping () async -> Void) {
        isApplying = true
        Task {
            await action()
            isApplying = false
        }
    }

    @ViewBuilder
    private var detail: some View {
        if selection != nil, diffFor != selection {
            SkeletonCode()
        } else if let diff {
            DiffFileView(file: diff, root: model.record.url, actions: nil).id(selection)
        } else if entries?.isEmpty == true {
            ContentUnavailableView("No changes", systemImage: "checkmark.circle")
        } else if selection != nil {
            ContentUnavailableView("No differences", systemImage: "equal.circle",
                                   description: Text("The working copy has this version of the file."))
        }
    }

    private func loadDiff() async {
        guard let entry = entries?.first(where: { $0.id == selection }) else {
            diff = nil
            diffFor = nil
            return
        }
        let loaded = try? await model.repository.diff(path: entry.file.path, originalPath: entry.file.originalPath,
                                                      area: entry.area, options: model.workingCopy.diffOptions)
        guard !Task.isCancelled else { return }
        diff = loaded
        diffFor = entry.id
    }
}

/// Above the file: applied, with Undo, or why not, with the merge that can
/// still bring it in.
private struct FileResultLine: View {
    let file: CommitFileChange
    let result: BranchesModel.FileResult
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: result.isDone ? "checkmark" : "exclamationmark.triangle").foregroundStyle(color)
            text.foregroundStyle(Theme.text)
            Spacer(minLength: 0)
            Group {
                switch result {
                case .applied: Button("Undo", action: action)
                case .failed(_, merge: .now): Button("Merge as a Conflict…", action: action)
                case .failed, .merged: EmptyView()
                }
            }
            .glassButton()
            .buttonBorderShape(.capsule)
            .fixedSize()
            .disabled(isBusy)
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .background(color.opacity(0.12), in: Rectangle())
    }

    private var color: Color { result.isDone ? Theme.green : Theme.amber }

    @ViewBuilder
    private var text: some View {
        let name = (file.path as NSString).lastPathComponent
        switch result {
        case .applied, .merged: Text("Applied “\(name)”. The stash is still in the list.")
        case .failed(let error as StashError, let merge):
            VStack(alignment: .leading, spacing: 2) {
                Text(GitErrorText.hint(for: error))
                if merge == .afterCommit { Text("Commit or stash the file first, then the two can be merged.").foregroundStyle(Theme.mutedText) }
            }
        case .failed(let error, _):
            VStack(alignment: .leading, spacing: 2) {
                Text(GitErrorText.hint(for: error))
                Text(verbatim: GitErrorText.output(of: error)).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(3)
            }
        }
    }
}

extension BranchesModel.FileResult {
    /// Its changes are in the working copy.
    var isDone: Bool { if case .failed = self { false } else { true } }
}
