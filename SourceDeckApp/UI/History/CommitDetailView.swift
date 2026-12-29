import SourceDeckCore
import SwiftUI

/// One commit: who, when, the whole message, the files it
/// changed (a merge against its first parent) and a read-only diff.
struct CommitDetailView: View {
    @Bindable var history: HistoryModel
    @AppStorage(AppSettings.fileListLayoutKey) private var layout = FileListLayout.list

    /// The diff follows the file, the commit and the viewer's options.
    private struct DiffKey: Equatable {
        let commit: String?
        let file: String?
        let options: DiffOptions
    }

    var body: some View {
        if let commit = history.selectedCommit {
            PaneSplit(.vertical, size: 240...760, idealSize: 360, otherMinSize: 200, gap: nil) {
                VStack(alignment: .leading, spacing: 0) {
                    CommitMeta(history: history, commit: commit)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                    Rectangle().fill(Theme.line).frame(height: 1)
                    if history.isLoadingFiles {
                        SkeletonRows(count: 6)
                    } else {
                        fileList(commit)
                    }
                }
            } second: {
                VStack(spacing: 0) {
                    DiffHeader(path: history.selectedFile, counts: history.isLoadingFileDiff ? nil : history.fileDiff?.lineCounts,
                               options: Bindable(history.model.workingCopy).diffOptions)
                    if history.isLoadingFiles || history.isLoadingFileDiff {
                        SkeletonCode()
                    } else if let diff = history.fileDiff {
                        DiffFileView(file: diff, root: history.model.record.url, actions: nil)
                            // Back to the top for another file, not for other options.
                            .id([history.selection, history.selectedFile])
                    } else {
                        ContentUnavailableView("No file selected", systemImage: "doc.text.magnifyingglass",
                                               description: Text("Select a file to see what this commit changed in it."))
                    }
                }
            }
            .task(id: DiffKey(commit: history.selection, file: history.selectedFile, options: history.model.workingCopy.diffOptions)) {
                await history.loadFileDiff()
            }
        } else {
            ContentUnavailableView("No commit selected", systemImage: "clock",
                                   description: Text("Select a commit to see its message and files."))
        }
    }

    /// The commit's files, as a list or a tree, with their menu.
    private func fileList(_ commit: Commit) -> some View {
        List(selection: $history.selectedFile) {
            if history.files.isEmpty {
                // git shows a merge against its first parent.
                Text(commit.isMerge ? "This merge brought in nothing its first parent didn't already have."
                                    : "This commit changed no files.")
                    .foregroundStyle(.secondary)
            }
            Section {
                if layout == .tree {
                    fileTree
                } else {
                    ForEach(history.files) { file in
                        CommitFileRow(file: file, showsFolder: true, isSelected: history.selectedFile == file.path)
                    }
                }
            } header: {
                HStack(spacing: 8) {
                    (history.files.count == 1 ? Text("1 file") : Text("\(history.files.count) files"))
                        .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text)
                    if let counts = history.lineCounts { LineCountChips(counts: counts) }
                    Spacer()
                    FileListLayoutPicker().controlSize(.small)
                }
            }
            .listSectionSeparator(.hidden)
        }
        .cardList()
        .contextMenu(forSelectionType: String.self) { paths in
            if paths.count == 1, let file = history.files.first(where: { $0.path == paths.first }) {
                CommitFileMenuItems(history: history, commit: commit, file: file)
            }
        }
    }

    /// Folders have no tag: only files can be selected.
    private var fileTree: some View {
        let rows = FileTree.rows(history.files, path: \.path, collapsed: history.collapsedFolders).map { row in
            switch row {
            case .folder(let folder, _): (id: "folder:" + folder.path, row: row)
            case .file(let file, _): (id: file.path, row: row)
            }
        }
        return ForEach(rows, id: \.id) { _, row in
            switch row {
            case .folder(let folder, let depth):
                FolderRow(folder: folder, depth: depth, isExpanded: !history.collapsedFolders.contains(folder.path)) {
                    history.collapsedFolders.formSymmetricDifference([folder.path])
                }
            case .file(let file, let depth):
                CommitFileRow(file: file, showsFolder: false, isSelected: history.selectedFile == file.path)
                    .treeIndent(depth)
            }
        }
    }
}

/// A file of a commit: its history and blame; this version of it compared
/// with the working copy, opened, saved or put back in it. A deleted file
/// has no version at the commit.
private struct CommitFileMenuItems: View {
    let history: HistoryModel
    let commit: Commit
    let file: CommitFileChange

    var body: some View {
        Button("Show File History") { history.showHistory(of: file.path) }
        if file.change != .deleted {
            Button("Blame") { history.model.inspection = .blame(path: file.path, commit: commit) }
            Button("Compare with Working Copy") { history.model.inspection = .compare(file, commit: commit) }
            Divider()
            Button("Open This Version") { Task { await history.open(file, at: commit) } }
            Button("Save This Version As…") { Task { await history.save(file, at: commit) } }
            // Never over a change of the user's.
            let changed = history.model.status?.entries.contains { $0.path == file.path } != false
            Button("Restore This Version") { Task { await history.restore(file, from: commit) } }
                .disabled(changed)
                .help(changed ? "The file has uncommitted changes. Commit, stash or discard them first."
                      : "Put this version of the file in the working copy, not staged")
        }
    }
}

/// Status letter and path, or the name alone under its folder in the tree;
/// a rename shows where it came from.
private struct CommitFileRow: View {
    let file: CommitFileChange
    let showsFolder: Bool
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 6) {
            StatusLetter(change: file.change)
            FilePath(path: file.path, originalPath: file.originalPath, showsFolder: showsFolder)
            Spacer(minLength: 0)
        }
        .frame(height: 24)
        .tag(file.path)
        .softSelection(isSelected)
    }
}

/// The keyword, the headline and who and when, then the rest of the
/// message; the SHA, the parents of a merge and the refs under them.
private struct CommitMeta: View {
    @Bindable var history: HistoryModel
    let commit: Commit
    @AppStorage(AppSettings.showsSignaturesKey) private var showsSignatures = true

    private var signature: CommitSignature? { showsSignatures ? history.signatures[commit.oid] : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let keyword = commit.keyword { Chip(text: Text(verbatim: keyword)) }
                if commit.isMerge { Chip(text: Text("Merge"), systemImage: "arrow.triangle.merge", color: Theme.purple) }
                if let signature { SignatureChip(state: signature.state) }
                Spacer(minLength: 0)
                Button("Copy SHA", systemImage: "square.on.square") { CommitMenuItems.copy(commit.oid) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Copy SHA")
                Menu {
                    CommitMenuItems(history: history, commit: commit)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(Text("More actions"))
            }
            .foregroundStyle(Theme.mutedText)
            .frame(height: 21)
            Text(verbatim: commit.headline)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(Theme.text)
                .lineLimit(3)
                .textSelection(.enabled)
                .help(Text(verbatim: commit.headline))
            Text("\(commit.authorName) · \(commit.authorDate, format: .dateTime.year().month().day().hour().minute())")
                .foregroundStyle(Theme.mutedText)
                .textSelection(.enabled)
                .help(Text(verbatim: "\(commit.authorName) <\(commit.authorEmail)>"))
            if let fingerprint = signature?.fingerprint {
                HStack(spacing: 8) {
                    Text(verbatim: SigningKey.shortened(fingerprint))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Theme.secondaryText)
                        .help(Text("The key that signed it: \(fingerprint)"))
                        .accessibilityLabel(Text("The key that signed it: \(fingerprint)"))
                    Spacer(minLength: 0)
                    if history.canTrustKey(of: commit) {
                        Button("Trust This Key…") { Task { await history.askToTrustKey(of: commit) } }
                            .glassButton().buttonBorderShape(.capsule).controlSize(.small)
                    }
                }
            }
            if !commit.details.isEmpty {
                ScrollView {
                    details.frame(maxWidth: .infinity, alignment: .leading)
                }
                // Never squeezed by the file list below it to less than a few lines.
                .frame(minHeight: 44, maxHeight: 150)
                .fixedSize(horizontal: false, vertical: commit.details.count < 200)
            }
            HStack(spacing: 6) {
                Text(verbatim: commit.shortOID).monospaced().textSelection(.enabled).help(Text(verbatim: commit.oid))
                if commit.isMerge {
                    Text("Parents")
                    Text(verbatim: commit.parents.map { String($0.prefix(7)) }.joined(separator: " · ")).monospaced().textSelection(.enabled)
                }
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    refs(commit.decorations.count)
                    refs(1)
                }
            }
            .foregroundStyle(Theme.mutedText)
            .lineLimit(1)
        }
        .font(.system(size: 12.5))
        .confirmationDialog("Trust this key for \(history.pendingTrust?.email ?? "")?",
                            isPresented: Binding(get: { history.pendingTrust != nil }, set: { if !$0 { history.pendingTrust = nil } }),
                            presenting: history.pendingTrust) { signer in
            Button("Trust") { history.model.trustedKeys.add(signer.key.publicKey, for: signer.email) }
        } message: { signer in
            Text("\(signer.key.fingerprint)\n\nFrom now on, commits by this address that this key signed show as Verified on this Mac. Anyone can write any address into a commit, so ask its owner whether the key is theirs.")
        }
    }

    private func refs(_ count: Int) -> some View {
        HStack(spacing: 5) {
            ForEach(commit.decorations.prefix(count), id: \.self) { RefChip(ref: $0) }
            if count < commit.decorations.count {
                Chip(text: Text(verbatim: "+\(commit.decorations.count - count)"), color: Theme.mutedText)
            }
        }
        .help(Text(verbatim: commit.decorations.map(\.name).joined(separator: "\n")))
    }

    /// " - " and "  + " as coral marks with the text beside them; any other
    /// message as it was written.
    @ViewBuilder
    private var details: some View {
        if commit.keyword == nil {
            Text(verbatim: commit.details)
                .foregroundStyle(Theme.secondaryText)
                .textSelection(.enabled)
        } else {
            let lines = commit.details.split(separator: "\n")
            VStack(alignment: .leading, spacing: 5) {
                ForEach(lines.indices, id: \.self) { index in
                    let line = lines[index]
                    let mark = line.hasPrefix("  + ") ? "+" : line.hasPrefix(" - ") ? "-" : ""
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if !mark.isEmpty {
                            Text(verbatim: mark).fontWeight(.bold).monospaced().foregroundStyle(Theme.accent)
                        }
                        Text(verbatim: String(mark.isEmpty ? line : line.dropFirst(mark == "+" ? 4 : 3)))
                            .foregroundStyle(Theme.secondaryText)
                            .textSelection(.enabled)
                    }
                    .padding(.leading, mark == "+" ? 14 : 0)
                }
            }
        }
    }
}
