import AppKit
import SourceDeckCore
import SwiftUI

/// Commits newest first, 200 at a time, with search by message,
/// author or path, or one file's history, of HEAD or another branch; the
/// selected commit on the right.
struct HistoryView: View {
    @Bindable var history: HistoryModel
    @FocusState private var searchFocused: Bool
    /// The branch goes under the search field.
    @State private var isNarrow = false
    @State private var newName = ""
    @AppStorage(AppSettings.showsSignaturesKey) private var showsSignatures = true

    /// Anything that changes the list: a commit, a fetch, a new search.
    private struct ReloadKey: Equatable {
        let head: String?
        let upstream: String?
        let ahead: Int
        let behind: Int
        let search: String
        let scope: HistoryModel.SearchScope
        let file: String?
        let revision: HistoryModel.Revision
    }

    /// Anything that leaves signatures to look for, or to check again.
    private struct SignatureKey: Equatable {
        let isOn: Bool
        let first: String?
        let last: String?
        let count: Int
        let trusted: AllowedSigners
        let ownList: String?
    }

    var body: some View {
        let head = history.model.status?.head
        PaneSplit(sizedPane: .second, size: 324...760, idealSize: 440, otherMinSize: 320) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    if let path = history.filePath {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                        Text("History of \(path)")
                            .lineLimit(1)
                            .truncationMode(.head)
                            .help(path)
                        Spacer(minLength: 0)
                        Button("Show All History", systemImage: "xmark.circle.fill") { history.showAllHistory() }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Show All History")
                    } else {
                        NativeSearchField(text: $history.search, placeholder: String(localized: "Search history", bundle: AppLocale.bundle))
                            .focused($searchFocused)
                        Picker("Search in", selection: $history.scope) {
                            Text("Message").tag(HistoryModel.SearchScope.message)
                            Text("Author").tag(HistoryModel.SearchScope.author)
                            Text("Path").tag(HistoryModel.SearchScope.path)
                        }
                        .labelsHidden()
                        .buttonBorderShape(.capsule)
                        .tint(nil as Color?)
                        .fixedSize()
                        .help("Where to look: commit messages, author names and emails, or a file or folder path")
                        if !isNarrow {
                            fileHistoryButton
                            branchPicker
                        }
                    }
                }
                .frame(minHeight: 28)
                .padding(.leading, 4)
                // The room there is, not what a long branch name asks for.
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: Bool.self) { $0.size.width < 440 } action: { isNarrow = $0 }
                if isNarrow, history.filePath == nil {
                    HStack(spacing: 6) {
                        branchPicker
                        Spacer(minLength: 0)
                        fileHistoryButton
                    }
                    .padding(.leading, 4)
                    .padding(.top, 6)
                }
                list.padding(.top, 8)
            }
        } second: {
            CommitDetailView(history: history)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .card()
        }
        .padding([.horizontal, .bottom], 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Button("Find") { searchFocused = true }
                .keyboardShortcut("f")
                .hidden()
        }
        .task(id: ReloadKey(head: head?.oid, upstream: head?.upstream, ahead: head?.ahead ?? 0, behind: head?.behind ?? 0,
                            search: history.search, scope: history.scope, file: history.filePath, revision: history.revision)) {
            await history.reload()
        }
        .task(id: SignatureKey(isOn: showsSignatures, first: history.commits.first?.oid, last: history.commits.last?.oid, count: history.commits.count,
                               trusted: history.model.trustedKeys.signers, ownList: history.model.signing.status?.allowedSignersFile)) {
            if showsSignatures, !history.commits.isEmpty { await history.loadSignatures() }
        }
        .task(id: history.selection) { await history.loadFiles() }
        .task(id: history.model.refreshCount) { await history.model.branches.load() }
        .sheet(item: $history.pendingReset) { commit in
            ResetSheet(history: history, commit: commit).sheetStyle()
        }
        .alert("Create Branch", isPresented: present(\.pendingBranch), presenting: history.pendingBranch) { commit in
            TextField("Name", text: $newName)
            Button("Create") { Task { await history.model.branches.create(newName, at: commit) } }
            Button("Cancel", role: .cancel) {}
        } message: { commit in
            Text("Created at \(commit.shortOID) and switched to. Your changes come along.")
        }
        .sheet(item: $history.pendingTag) { commit in
            TagSheet(branches: history.model.branches, commit: commit, title: Text("Create Tag"),
                     explanation: Text("Tags \(commit.shortOID). With a message, the tag is annotated.")).sheetStyle()
        }
        .alert("You have uncommitted changes", isPresented: present(\.pendingCheckout), presenting: history.pendingCheckout) { commit in
            Button("Stash and Check Out") { Task { await history.checkout(commit, stashingFirst: true) } }
            Button("Cancel", role: .cancel) {}
        } message: { commit in
            Text("Stash them before checking out \(commit.shortOID), or commit them first.")
        }
        .onChange(of: history.pendingBranch?.oid) { newName = "" }
    }

    private var fileHistoryButton: some View {
        Button("File History…", systemImage: "clock.arrow.circlepath", action: chooseFile)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Choose a file to see every commit that changed it")
    }

    /// Whose history: HEAD's, every branch's, or any local or remote branch's.
    private var branchPicker: some View {
        let branches = history.model.branches
        let head = history.model.status?.head.branch ?? "HEAD"
        let name: String? = switch history.revision {
        case .head: head
        case .allBranches: nil
        case .branch(let name): name
        }
        let purpose = Text("Whose history: the current branch's, every branch's, or another branch's")
        return Menu {
            Picker("Branch", selection: $history.revision) {
                Text(verbatim: head).tag(HistoryModel.Revision.head)
                Text("All Branches").tag(HistoryModel.Revision.allBranches)
                Divider()
                ForEach(branches.local.filter { !$0.isHead }) { Text(verbatim: $0.name).tag(HistoryModel.Revision.branch($0.name)) }
                Divider()
                ForEach(branches.remote) { Text(verbatim: $0.name).tag(HistoryModel.Revision.branch($0.name)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label {
                name.map { Text(verbatim: Self.shortened($0)) } ?? Text("All Branches")
            } icon: {
                Image(systemName: "arrow.triangle.branch")
            }
            .labelStyle(.titleAndIcon)
            .lineLimit(1)
        }
        .menuStyle(.button)
        .glassButton()
        .buttonBorderShape(.capsule)
        .fixedSize()
        .accessibilityLabel(Text("Branch"))
        .accessibilityValue(name.map { Text(verbatim: $0) } ?? Text("All Branches"))
        // The label cuts a long name.
        .help(name.map { Text(verbatim: $0 + "\n") + purpose } ?? purpose)
    }

    /// A long name keeps its ends: a menu button is as wide as its label.
    private static func shortened(_ name: String) -> String {
        name.count > 18 ? "\(name.prefix(8))…\(name.suffix(9))" : name
    }

    private func present(_ keyPath: ReferenceWritableKeyPath<HistoryModel, Commit?>) -> Binding<Bool> {
        Binding(get: { history[keyPath: keyPath] != nil }, set: { if !$0 { history[keyPath: keyPath] = nil } })
    }

    /// Any file of the repository, for its history.
    private func chooseFile() {
        let root = history.model.record.url.resolvingSymlinksInPath()
        let panel = NSOpenPanel()
        panel.directoryURL = root
        panel.canChooseDirectories = false
        panel.message = String(localized: "Choose a file to see every commit that changed it", bundle: AppLocale.bundle)
        guard panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath() else { return }
        guard url.path.hasPrefix(root.path + "/") else { return NSSound.beep() }
        history.showHistory(of: String(url.path.dropFirst(root.path.count + 1)))
    }

    private var list: some View {
        List(selection: $history.selection) {
            ForEach(history.commits, id: \.listKey) { commit in
                CommitRow(commit: commit, graph: history.graph[commit.oid], graphWidth: history.graphWidth,
                          isIncoming: history.incoming.contains(commit.oid), isNarrow: isNarrow, isSelected: history.selection == commit.oid,
                          signatures: showsSignatures ? history : nil)
                    .tag(commit.oid)
                    .softSelection(history.selection == commit.oid)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .contextMenu { CommitMenuItems(history: history, commit: commit) }
            }
            if !history.commits.isEmpty, !history.reachedEnd {
                SkeletonRows(count: 2, icon: 52, secondLine: true, fills: false)
                    // Reaching the end of the list reads the next 200.
                    .onAppear { Task { await history.loadMore() } }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .overlay {
            if let error = history.loadError {
                GitErrorBanner(error: error).padding(12).frame(maxHeight: .infinity, alignment: .top)
            } else if history.isLoadingList {
                SkeletonRows(count: 12, icon: 52, secondLine: true)
            } else if history.commits.isEmpty {
                if history.filePath != nil {
                    ContentUnavailableView("No commits changed this file", systemImage: "clock",
                                           description: Text("It isn't in the history of this branch yet."))
                } else if history.search.isEmpty {
                    ContentUnavailableView("No commits yet", systemImage: "clock",
                                           description: Text("The first commit will show up here."))
                } else {
                    ContentUnavailableView.search(text: history.search)
                }
            }
        }
    }
}

private extension Commit {
    /// The row's identity in the list: the commit and whether it shows refs.
    /// In a split view the list measures a row it adds once and keeps that
    /// height, so a commit that gains or loses its refs line is a new row there.
    var listKey: String { "\(oid)-\(decorations.isEmpty ? "plain" : "refs")" }
}

/// Looks its commit up by itself: results come in ten times a second, and
/// read by the list they had it compare every row it has each time.
private struct CommitSignatureMark: View {
    let history: HistoryModel
    let oid: String

    var body: some View {
        if let signature = history.signatures[oid] { SignatureMark(state: signature.state) }
    }
}

/// Title, then keyword, SHA and author; refs and when on the right. A merge
/// is marked, and so is a commit a pull would bring. The graph on its left,
/// when the list has one.
private struct CommitRow: View {
    let commit: Commit
    let graph: CommitGraph.Row?
    let graphWidth: Int
    let isIncoming: Bool
    /// The title gets the date's place, and the lanes come closer.
    let isNarrow: Bool
    let isSelected: Bool
    /// nil when signatures aren't shown.
    let signatures: HistoryModel?

    static let height: CGFloat = 52

    var body: some View {
        HStack(spacing: isNarrow ? 6 : 10) {
            if let graph {
                GraphCell(row: graph, lanes: graphWidth, isNarrow: isNarrow, isSelected: isSelected,
                          isHead: commit.decorations.contains { $0.kind == .head || $0.kind == .detachedHead })
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: commit.headline)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Theme.text)
                HStack(spacing: 5) {
                    if let signatures { CommitSignatureMark(history: signatures, oid: commit.oid) }
                    if commit.isMerge {
                        Image(systemName: "arrow.triangle.merge")
                            .foregroundStyle(Theme.purple)
                            .help("Merge commit")
                    }
                    if isIncoming {
                        Image(systemName: "arrow.down.circle")
                            .foregroundStyle(Theme.accent)
                            .help("On the remote, not in this branch yet: Pull brings it")
                    }
                    if isNarrow {
                        date
                        Text(verbatim: "·")
                    }
                    Text(verbatim: [commit.keyword, commit.shortOID, commit.authorName].compactMap { $0 }.joined(separator: " · "))
                }
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(Theme.mutedText)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            refs
            if !isNarrow { date }
        }
        .padding(.leading, graph == nil ? 12 : 6)
        .padding(.trailing, 12)
        .frame(height: Self.height)
    }

    private var date: some View {
        Text(commit.commitDate, format: .relative(presentation: .named))
            .font(.system(size: 12))
            .foregroundStyle(Theme.mutedText)
            .fixedSize()
    }

    /// As many as leave the title some room; the rest are counted, and
    /// named in the tooltip.
    @ViewBuilder
    private var refs: some View {
        let decorations = commit.decorations
        if !decorations.isEmpty {
            ViewThatFits(in: .horizontal) {
                ForEach((0...min(3, decorations.count)).reversed(), id: \.self) { count in
                    HStack(spacing: 5) {
                        ForEach(decorations.prefix(count), id: \.self) { RefChip(ref: $0) }
                        if count < decorations.count {
                            Chip(text: Text(verbatim: "+\(decorations.count - count)"), color: Theme.mutedText)
                        }
                    }
                }
            }
            .help(Text(verbatim: decorations.map(\.name).joined(separator: "\n")))
        }
    }
}

/// A commit's row of the graph: the lines from the row above, the commit's
/// dot, and the lines down to its parents. HEAD's dot is hollow, the
/// selected one's larger.
private struct GraphCell: View {
    let row: CommitGraph.Row
    let lanes: Int
    let isNarrow: Bool
    let isSelected: Bool
    let isHead: Bool

    /// Wider than this, the lanes on the right are cut off.
    private static let maxLanes = 8
    /// How far the lines reach past the row, across any spacing between
    /// rows, so they join the next row's.
    private static let overhang: CGFloat = 4
    nonisolated private static let colors = [Theme.accent, Theme.blue, Theme.purple, Theme.green, Theme.amber, Theme.teal, Theme.red]

    var body: some View {
        // Side by side, a few lanes have room; many come closer.
        let isSparse = lanes <= 3 && !isNarrow
        let lane: CGFloat = isSparse ? 20 : isNarrow && lanes > 3 ? 11 : 14
        Canvas { context, size in
            let top = Self.overhang, bottom = size.height - Self.overhang, dot = size.height / 2
            func x(_ index: Int) -> CGFloat { (CGFloat(index) + 0.5) * lane }
            func color(_ index: Int) -> GraphicsContext.Shading { .color(Self.colors[index % Self.colors.count]) }
            for line in row.lines {
                let (from, to) = line.half == .upper ? (top, dot) : (dot, bottom)
                let start = CGPoint(x: x(line.from), y: from), end = CGPoint(x: x(line.to), y: to)
                var path = Path()
                // Straight past the row's edge, where the next row's line runs too.
                if line.half == .upper { path.move(to: CGPoint(x: start.x, y: 0)); path.addLine(to: start) } else { path.move(to: start) }
                let middle = (from + to) / 2
                path.addCurve(to: end, control1: CGPoint(x: start.x, y: middle), control2: CGPoint(x: end.x, y: middle))
                if line.half == .lower { path.addLine(to: CGPoint(x: end.x, y: size.height)) }
                context.stroke(path, with: color(line.color), lineWidth: 2.5)
            }
            let radius: CGFloat = (isSelected ? 7 : 5.5) - (isSparse ? 0 : 1)
            let circle = Path(ellipseIn: CGRect(x: x(row.lane) - radius, y: dot - radius, width: radius * 2, height: radius * 2))
            context.fill(circle, with: color(row.color))
            if isHead {
                let hole = circle.applying(CGAffineTransform(translationX: -x(row.lane), y: -dot)
                    .concatenating(CGAffineTransform(scaleX: 0.55, y: 0.55))
                    .concatenating(CGAffineTransform(translationX: x(row.lane), y: dot)))
                context.fill(hole, with: .color(Theme.window))
            }
        }
        .frame(width: CGFloat(min(lanes, Self.maxLanes)) * lane + 4)
        .clipped()
        .padding(.vertical, -Self.overhang)
        .accessibilityHidden(true)
    }
}

/// The checked-out branch with a checkmark, other local branches, remote
/// branches with a cloud, tags with a tag.
struct RefChip: View {
    let ref: CommitRef

    var body: some View {
        let (icon, color): (String, Color) = switch ref.kind {
        case .head: ("checkmark", Theme.accent)
        case .detachedHead: ("smallcircle.filled.circle", Theme.accent)
        case .local: ("arrow.triangle.branch", Theme.accent)
        case .remote: ("cloud", Theme.mutedText)
        case .tag: ("tag", Theme.amber)
        }
        Chip(text: Text(verbatim: ref.name), systemImage: icon, color: color)
    }
}

/// Copy SHA, copy message, open on GitHub, reuse the message; check it
/// out, branch or tag it; cherry-pick it from another branch, revert it,
/// reset the branch to it. A commit a pull would bring is neither picked
/// nor reverted.
struct CommitMenuItems: View {
    let history: HistoryModel
    let commit: Commit

    var body: some View {
        Button("Copy SHA") { Self.copy(commit.oid) }
        Button("Copy Message") { Self.copy(commit.message) }
        if let url = history.webURL(of: commit) {
            Link("Open on GitHub", destination: url)
        }
        Divider()
        Button("Use This Message") {
            history.model.composer.use(commit.message)
            history.model.tab = .workingCopy
        }
        if let status = history.model.status {
            let busy = status.state != .normal
            let blocked = busy || status.stagedCount > 0
            let reason: LocalizedStringKey? = busy ? "Finish or abort what is in progress first."
                : status.stagedCount > 0 ? "Commit or unstage the staged changes first." : nil
            Divider()
            if status.head.oid != commit.oid {
                Button("Check Out This Commit") { Task { await history.requestCheckout(commit) } }
                    .disabled(busy)
                    .help("Move HEAD to this commit, on no branch")
            }
            Button("Create Branch Here…") { history.pendingBranch = commit }
                .disabled(busy)
            Button("Create Tag Here…") { history.pendingTag = commit }
            Divider()
            if history.revision != .head, let branch = status.head.branch {
                Button("Cherry-pick into “\(branch)”") { Task { await history.cherryPick(commit) } }
                    .disabled(blocked)
                    .help(reason ?? "Commit this commit's changes again on the current branch, with its message")
            }
            // In another branch's history, or every branch's, a commit is
            // picked, not reverted; one a pull would bring is neither. Staged
            // changes would end up in the revert's commit.
            if history.revision == .head, !history.incoming.contains(commit.oid) {
                Button("Revert Commit") { Task { await history.revert(commit) } }
                    .disabled(blocked)
                    .help(reason ?? "Stage the opposite of this commit's changes, to commit from Working Copy")
            }
            if status.head.oid != commit.oid {
                Group {
                    if let branch = status.head.branch {
                        Button("Reset “\(branch)” to Here…") { history.pendingReset = commit }
                    } else {
                        Button("Reset HEAD to Here…") { history.pendingReset = commit }
                    }
                }
                .disabled(busy)
            }
        }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
