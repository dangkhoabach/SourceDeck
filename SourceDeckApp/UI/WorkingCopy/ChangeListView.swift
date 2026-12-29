import AppKit
import SourceDeckCore
import SwiftUI

/// Conflicts, Staged and Changes: a checkbox moves a file
/// between Staged and Changes, Space does it for the selection, ⌘⌫
/// discards it after asking. As a list or as a tree, where a folder's
/// checkbox moves every file under it.
struct ChangeListView: View {
    @Bindable var workingCopy: WorkingCopyModel
    @AppStorage(AppSettings.fileListLayoutKey) private var layout = FileListLayout.list
    @State private var stashName = ""
    @FocusState private var searchFocused: Bool
    @FocusState private var listFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                NativeSearchField(text: $workingCopy.search, placeholder: String(localized: "Filter files", bundle: AppLocale.bundle))
                    .focused($searchFocused)
                FileListLayoutPicker()
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 2)
            list
        }
        .background {
            Button("Find") { searchFocused = true }
                .keyboardShortcut("f")
                .hidden()
            // A ⌘ shortcut reaches a button, not `onKeyPress`. Only while the
            // list has focus: in a text field ⌘⌫ deletes to the line start.
            Button("Discard Changes…") { workingCopy.requestDiscard(workingCopy.selection) }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(!listFocused || workingCopy.selection.isEmpty)
                .hidden()
        }
        .confirmationDialog(discardTitle, isPresented: Binding(get: { workingCopy.discardRequest != nil },
                                                               set: { if !$0 { workingCopy.discardRequest = nil } }),
                            presenting: workingCopy.discardRequest) { request in
            Button("Discard", role: .destructive) { Task { await workingCopy.discard(request) } }
        } message: { request in
            if request.includingStaged {
                Text("Staged and unstaged changes both go back to the last commit. New files go to the Trash; the rest can't be undone.")
            } else {
                Text("Unstaged changes are thrown away. New files go to the Trash; the rest can't be undone.")
            }
        }
        .alert(workingCopy.stashRequest.map { StashText.title($0.plan) } ?? Text(verbatim: ""),
               isPresented: Binding(get: { workingCopy.stashRequest != nil }, set: { if !$0 { workingCopy.stashRequest = nil } }),
               presenting: workingCopy.stashRequest) { request in
            TextField(request.plan.defaultName, text: $stashName)
            Button("Stash") { Task { await workingCopy.stash(request, name: stashName) } }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(verbatim: StashText.explanation(request))
        }
    }

    private var list: some View {
        let conflicted = workingCopy.entries(.conflicted)
        let staged = workingCopy.entries(.staged)
        let unstaged = workingCopy.entries(.unstaged)
        return List(selection: $workingCopy.selection) {
            if !conflicted.isEmpty {
                Section {
                    rows(conflicted, area: .conflicted)
                } header: {
                    SectionTitle(title: "Conflicts", count: conflicted.count)
                }
                .listSectionSeparator(.hidden)
            }
            Section {
                rows(staged, area: .staged)
            } header: {
                SectionTitle(title: "Staged", count: staged.count) {
                    Button("Unstage All") { Task { await workingCopy.unstage(staged) } }
                        .disabled(staged.isEmpty)
                }
            }
            .listSectionSeparator(.hidden)
            Section {
                rows(unstaged, area: .unstaged)
            } header: {
                SectionTitle(title: "Changes", count: unstaged.count) {
                    Button("Stage All") { Task { await workingCopy.stage(unstaged) } }
                        .disabled(unstaged.isEmpty)
                }
            }
            .listSectionSeparator(.hidden)
        }
        .cardList()
        .contextMenu(forSelectionType: WorkingCopyModel.Row.self) { rows in
            menu(for: rows)
        }
        .focused($listFocused)
        .onKeyPress(.space) {
            let rows = workingCopy.selection
            Task { await workingCopy.toggleStage(rows) }
            return .handled
        }
        .overlay {
            if workingCopy.model.status?.isClean == true {
                ContentUnavailableView("No changes", systemImage: "checkmark.circle",
                                       description: Text("The working copy matches the last commit."))
            }
        }
    }

    /// Identified by area and path: a partly staged file is in two lists,
    /// and a path alone as the id made both rows look selected.
    @ViewBuilder
    private func rows(_ entries: [StatusEntry], area: WorkingCopyModel.Area) -> some View {
        if layout == .tree {
            treeRows(entries, area: area)
        } else {
            let rows = entries.map { (row: WorkingCopyModel.Row(area: area, path: $0.path), entry: $0) }
            ForEach(rows, id: \.row) { _, entry in
                changeRow(entry, area: area)
            }
        }
    }

    /// Folders have no tag, so only files can be selected; a folder's
    /// checkbox stages or unstages everything under it.
    private func treeRows(_ entries: [StatusEntry], area: WorkingCopyModel.Area) -> some View {
        let collapsed = workingCopy.collapsedFolders[area, default: []]
        let rows = FileTree.rows(entries, path: \.path, collapsed: collapsed).map { row in
            switch row {
            case .folder(let folder, _): (id: "folder:" + folder.path, row: row)
            case .file(let entry, _): (id: entry.path, row: row)
            }
        }
        return ForEach(rows, id: \.id) { _, row in
            switch row {
            case .folder(let folder, let depth):
                FolderRow(folder: folder, depth: depth, isExpanded: !collapsed.contains(folder.path)) {
                    workingCopy.collapsedFolders[area, default: []].formSymmetricDifference([folder.path])
                } accessory: {
                    if area != .conflicted {
                        StageCheckbox(area: area) { toggleStage(folder.items, area: area) }
                    }
                }
                .accessibilityAction(named: area == .staged ? Text("Unstage") : Text("Stage")) {
                    if area != .conflicted { toggleStage(folder.items, area: area) }
                }
            case .file(let entry, let depth):
                changeRow(entry, area: area, showsFolder: false)
                    .treeIndent(depth)
            }
        }
    }

    private func changeRow(_ entry: StatusEntry, area: WorkingCopyModel.Area, showsFolder: Bool = true) -> some View {
        ChangeRow(entry: entry, area: area, showsFolder: showsFolder, chip: chip(entry, area: area)) { toggleStage([entry], area: area) }
            .tag(WorkingCopyModel.Row(area: area, path: entry.path))
            .softSelection(workingCopy.selection.contains(.init(area: area, path: entry.path)))
    }

    /// How much is left in a conflicted file, or that git put a staged one
    /// together from both sides by itself.
    private func chip(_ entry: StatusEntry, area: WorkingCopyModel.Area) -> Chip? {
        switch area {
        case .conflicted:
            guard let conflict = workingCopy.conflict(at: entry.path), conflict.text != nil else { return nil }
            let left = conflict.unsettled.count
            return left == 0 ? Chip(text: Text("Ready"), color: Theme.green) : Chip(text: Text("\(left) left"), color: Theme.red)
        case .staged:
            guard let overview = workingCopy.model.conflicts, overview.mergedByGit.contains(entry.path), overview.settled[entry.path] == nil
            else { return nil }
            return Chip(text: Text("merged by git"), color: Theme.blue)
        case .unstaged: return nil
        }
    }

    private func toggleStage(_ entries: [StatusEntry], area: WorkingCopyModel.Area) {
        Task { area == .staged ? await workingCopy.unstage(entries) : await workingCopy.stage(entries) }
    }

    @ViewBuilder
    private func menu(for rows: Set<WorkingCopyModel.Row>) -> some View {
        let staged = workingCopy.selectedEntries(.staged, in: rows)
        let unstaged = workingCopy.selectedEntries(.unstaged, in: rows)
        let all = rows.compactMap(workingCopy.entry)
        let root = workingCopy.model.record.url
        if !unstaged.isEmpty {
            Button("Stage") { Task { await workingCopy.stage(unstaged) } }
        }
        if !staged.isEmpty {
            Button("Unstage") { Task { await workingCopy.unstage(staged) } }
        }
        if rows.count == 1, let row = rows.first, let conflict = workingCopy.conflict(at: row.path), row.area == .conflicted, conflict.rename == nil {
            Button("Use the File as It Is…") {
                workingCopy.selection = rows
                Task { await conflict.useFileAsItIs() }
            }
        }
        if staged.count == 1, workingCopy.model.conflicts?.settled[staged[0].path] != nil {
            Button("Reopen the Conflict") { Task { await workingCopy.model.reopenConflict(staged[0].path) } }
        }
        if !staged.isEmpty || !unstaged.isEmpty {
            switch workingCopy.stashRequest(rows.filter { $0.area != .conflicted }) {
            case .success(let request):
                Button {
                    stashName = ""
                    workingCopy.stashRequest = request
                } label: { StashText.menuTitle(request.plan) }
            case .failure(let error):
                // The reason where the item would be: a disabled menu item has no tooltip.
                Button("Stash Files (\(StashText.reason(error)))") {}.disabled(true)
            }
            Button("Discard Changes…", role: .destructive) { workingCopy.requestDiscard(rows) }
        }
        if !all.isEmpty {
            Divider()
            Button("Open") {
                all.forEach { NSWorkspace.shared.open(root.appendingPathComponent($0.path)) }
            }
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(all.map { root.appendingPathComponent($0.path) })
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(all.map { root.appendingPathComponent($0.path).path }.joined(separator: "\n"), forType: .string)
            }
            // A new file has no commits yet.
            if all.count == 1, let entry = all.first, !entry.isUntracked, entry.index != .added {
                Button("Show File History") { workingCopy.model.history.showHistory(of: entry.originalPath ?? entry.path) }
                if entry.workTree != .deleted, entry.index != .deleted, entry.index != .renamed {
                    Button("Blame") { workingCopy.model.inspection = .blame(path: entry.path, commit: nil) }
                }
            }
        }
        if unstaged.contains(where: \.isUntracked) {
            Divider()
            Button("Add to .gitignore") { Task { await workingCopy.ignore(unstaged) } }
        }
    }

    private var discardTitle: Text {
        guard let request = workingCopy.discardRequest else { return Text(verbatim: "") }
        if request.entries.count == 1 {
            return Text("Discard changes to “\((request.entries[0].path as NSString).lastPathComponent)”?")
        }
        return Text("Discard changes to \(request.entries.count) files, starting with “\((request.entries[0].path as NSString).lastPathComponent)”?")
    }
}

private struct SectionTitle<Actions: View>: View {
    let title: LocalizedStringKey
    let count: Int
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack {
            Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text)
            Text(count, format: .number).monospacedDigit().foregroundStyle(Theme.mutedText)
            Spacer()
            TextButtons { actions }
        }
        .font(.system(size: 12))
    }
}

extension SectionTitle where Actions == EmptyView {
    init(title: LocalizedStringKey, count: Int) {
        self.init(title: title, count: count) { EmptyView() }
    }
}

/// Coral words in place of bordered buttons, grey while disabled.
private struct TextButtons<Content: View>: View {
    @ViewBuilder var content: Content

    private struct Style: ButtonStyle {
        @Environment(\.isEnabled) private var isEnabled

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .fontWeight(.medium)
                .foregroundStyle(isEnabled ? Theme.accent : Theme.mutedText)
                .opacity(configuration.isPressed || !isEnabled ? 0.6 : 1)
                .contentShape(Rectangle())
        }
    }

    var body: some View { content.buttonStyle(Style()) }
}

/// Checked in Staged, unchecked in Changes: a click moves the row to the
/// other list.
private struct StageCheckbox: View {
    let area: WorkingCopyModel.Area
    let toggle: () -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { area == .staged }, set: { _ in toggle() })) { EmptyView() }
            .toggleStyle(.checkbox)
            .tint(Theme.segment)
            .labelsHidden()
            .help(area == .staged ? "Unstage" : "Stage")
    }
}

/// Checkbox, status letter, then the name and its folder dimmed (the name
/// alone in the tree, under its folder); a rename shows where it came from.
/// A file that looks like a secret is marked before it is even staged.
private struct ChangeRow: View {
    let entry: StatusEntry
    let area: WorkingCopyModel.Area
    let showsFolder: Bool
    let chip: Chip?
    let toggle: () -> Void

    var body: some View {
        let sensitive = SensitiveChangeScanner.pathRule(for: entry.path) != nil
        HStack(spacing: 6) {
            if area != .conflicted {
                StageCheckbox(area: area, toggle: toggle)
            }
            StatusLetter(change: change)
            FilePath(path: entry.path, originalPath: area == .staged ? entry.originalPath : nil, showsFolder: showsFolder)
            Spacer(minLength: 0)
            chip
            if sensitive {
                Chip(text: Text("secret"), systemImage: "lock", color: Theme.red)
                    .help("This file looks like a secret: git-rule says it must be ignored, never committed.")
            }
        }
        .frame(height: 24)
        // VoiceOver reads one element per file: what changed, where, and
        // whether it is staged, with Stage or Unstage as its action.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(StatusLetter(change: change).description) + Text(verbatim: ", " + entry.path + ", ") + stagedText
            + (chip.map { Text(verbatim: ", ") + $0.text } ?? Text(verbatim: "")))
        .accessibilityAction(named: area == .staged ? Text("Unstage") : Text("Stage")) { if area != .conflicted { toggle() } }
    }

    private var stagedText: Text {
        switch area {
        case .staged: Text("Staged")
        case .unstaged: Text("Not staged")
        case .conflicted: Text("Conflicted")
        }
    }

    private var change: FileChange {
        switch area {
        case .conflicted: .unmerged
        case .staged: entry.index
        case .unstaged: entry.isUntracked ? .untracked : entry.workTree
        }
    }
}

/// "page.tsx src/app": the name first, so a narrow list cuts the folder.
struct FilePath: View {
    let path: String
    /// Before a rename or copy.
    var originalPath: String?
    var showsFolder = true
    /// The folder under the name, not after it.
    var isStacked = false

    var body: some View {
        let folder = (path as NSString).deletingLastPathComponent
        let layout = isStacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 6))
        layout {
            Text(verbatim: (path as NSString).lastPathComponent)
                .fontWeight(.medium)
                .foregroundStyle(Theme.text)
                .truncationMode(.middle)
                .layoutPriority(1)
            if let originalPath {
                Text(verbatim: "← " + originalPath).modifier(Dimmed())
            } else if showsFolder, !folder.isEmpty {
                Text(verbatim: folder).modifier(Dimmed())
            }
        }
        .lineLimit(1)
        .help(Text(verbatim: originalPath.map { "\($0) → \(path)" } ?? path))
    }

    private struct Dimmed: ViewModifier {
        func body(content: Content) -> some View {
            content.font(.system(size: 12)).foregroundStyle(Theme.mutedText).truncationMode(.head)
        }
    }
}

/// A/M/D/R/T/C, ? for untracked, U for conflicted.
struct StatusLetter: View {
    let change: FileChange

    var body: some View {
        Text(verbatim: letter)
            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .frame(width: 14)
            .help(description)
    }

    private var letter: String {
        switch change {
        case .added: "A"
        case .modified: "M"
        case .deleted: "D"
        case .renamed: "R"
        case .copied: "C"
        case .typeChanged: "T"
        case .untracked: "?"
        case .unmerged: "U"
        case .unmodified: " "
        }
    }

    private var color: Color {
        switch change {
        case .added: Theme.green
        case .modified, .typeChanged: Theme.amber
        case .deleted, .unmerged: Theme.red
        case .renamed, .copied: Theme.blue
        case .untracked, .unmodified: Theme.mutedText
        }
    }

    var description: LocalizedStringKey {
        switch change {
        case .added: "Added"
        case .modified: "Modified"
        case .deleted: "Deleted"
        case .renamed: "Renamed"
        case .copied: "Copied"
        case .typeChanged: "Type changed"
        case .untracked: "New, not tracked yet"
        case .unmerged: "Conflicted"
        case .unmodified: "Unchanged"
        }
    }
}
