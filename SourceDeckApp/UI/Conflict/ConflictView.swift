import AppKit
import SourceDeckCore
import SwiftUI

/// A conflicted file in place of its diff: every conflict as a card with the
/// versions side by side, and "Save and Stage" once each has a choice. The
/// file on disk stays as git left it until then.
struct ConflictView: View {
    @Bindable var conflict: ConflictModel
    @Binding var isExpanded: Bool
    @Environment(\.undoManager) private var undoManager
    @State private var width: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            ConflictHeader(conflict: conflict, isExpanded: $isExpanded)
            Rectangle().fill(Theme.line).frame(height: 1)
            notices
            if let text = conflict.text {
                cards(text)
            } else {
                WholeFileConflictCard(conflict: conflict)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onChange(of: undoManager, initial: true) { conflict.undoManager = undoManager }
        .onDisappear { conflict.forgetUndo() }
        .modifier(ConflictDialogs(conflict: conflict))
    }

    private func cards(_ text: ConflictText) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(text.regions.indices, id: \.self) { index in
                        ConflictCard(conflict: conflict, text: text, index: index, columns: columns)
                            // Part of the card, so one scrolled to keeps a gap above it.
                            .padding(.top, 14)
                            .id(index)
                    }
                    if text.regions.isEmpty {
                        ContentUnavailableView("Nothing left to settle", systemImage: "checkmark.circle",
                                               description: Text("git can put both sides together. Save and stage the result."))
                            .padding(.top, 40)
                    }
                }
                .padding([.horizontal, .bottom], 14)
            }
            .onChange(of: conflict.current) { old, region in
                // A long way would lay out every card passed on it.
                withAnimation(abs(region - old) < 10 ? .easeInOut(duration: 0.2) : nil) { proxy.scrollTo(region, anchor: .top) }
            }
        }
    }

    /// Side by side while each column has room for code.
    private var columns: Int { width >= 720 ? 3 : width >= 480 ? 2 : 1 }

    @ViewBuilder
    private var notices: some View {
        if conflict.changedOutside {
            Notice(isNarrow: columns == 1, text: Text("This conflict changed outside SourceDeck, so it starts over.")) {
                Button("OK") { conflict.changedOutside = false }.glassButton()
            }
        }
        if conflict.isEditedOnDisk {
            Notice(isNarrow: columns == 1, text: conflict.isMissingOnDisk
                ? Text("This file was deleted outside SourceDeck since the conflict started. Saving here brings it back.")
                : conflict.hasMarkersOnDisk
                ? Text("This file was edited outside SourceDeck since the conflict started. Saving here replaces it and keeps a copy.")
                : Text("This file has no conflict markers any more: it was settled in an editor, or git reused an earlier resolution. Saving here replaces it and keeps a copy.")) {
                Button("Use the File as It Is") { Task { await conflict.useFileAsItIs() } }.glassButton()
            }
        }
        if conflict.text?.hasProvisionalBase == true {
            Notice(isNarrow: columns == 1, text: Text("These branches were merged into each other before, so “Before” is a version git put together itself.")) { EmptyView() }
        }
    }

    private struct Notice<Action: View>: View {
        let isNarrow: Bool
        let text: Text
        @ViewBuilder var action: Action

        var body: some View {
            // Under the text in a narrow pane, or the text is squeezed.
            let layout = isNarrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
            layout {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
                    text.font(.callout).foregroundStyle(Theme.text)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                action.buttonBorderShape(.capsule).fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Theme.amber.opacity(0.12), in: Rectangle())
        }
    }
}

/// The file and how much is left, then what acts on all of it. Two rows, so
/// both fit the narrowest pane.
private struct ConflictHeader: View {
    let conflict: ConflictModel
    @Binding var isExpanded: Bool

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                FilePath(path: conflict.path).font(.system(size: 14)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    isExpanded.toggle()
                } label: {
                    Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right").frame(height: 16)
                        .accessibilityLabel(isExpanded ? Text("Show the File List") : Text("Use the Whole Window"))
                }
                .glassButton()
                .help(isExpanded ? "Show the file list and the commit message again (⌥⌘↩)" : "Hide the file list and the commit message meanwhile (⌥⌘↩)")
                ConflictFileMenu(conflict: conflict)
            }
            if let text = conflict.text {
                HStack(spacing: 8) {
                    if conflict.unsettled.isEmpty {
                        Chip(text: Text("Nothing left to settle"), systemImage: "checkmark", color: Theme.green)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            Chip(text: Text("\(conflict.unsettled.count) conflicts left"), color: Theme.red)
                            Chip(text: Text("\(conflict.unsettled.count) left"), color: Theme.red)
                        }
                        if text.regions.count > 1 {
                            Button { conflict.move(-1) } label: { Image(systemName: "chevron.up").frame(height: 16) }
                                .glassButton()
                                .help("The open conflict before (⌥⌘↑)")
                                .accessibilityLabel(Text("Previous Conflict"))
                            Button { conflict.move(1) } label: { Image(systemName: "chevron.down").frame(height: 16) }
                                .glassButton()
                                .help("The next open conflict (⌥⌘↓)")
                                .accessibilityLabel(Text("Next Conflict"))
                        }
                    }
                    Spacer(minLength: 0)
                    Button { Task { await conflict.save() } } label: {
                        PrimaryLabel { Text("Save and Stage") }
                    }
                    .primaryButton()
                    .fixedSize()
                    .disabled(!conflict.isSettled || conflict.isSaving)
                    .help("Write the settled file and stage it (⌘S)")
                }
            }
        }
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 10)
    }
}

/// What acts on the whole file at once.
private struct ConflictFileMenu: View {
    let conflict: ConflictModel
    @State private var confirming: Confirmation?

    private enum Confirmation: Hashable {
        case rest(ConflictStage), whole(ConflictStage)
    }

    var body: some View {
        let sides = conflict.sides
        let (other, mine) = (ConflictSideLabel(sides.other, sides), ConflictSideLabel(sides.mine, sides))
        Menu {
            if let text = conflict.text {
                let simple = conflict.simple.count
                Button("Combine Both Changes Where They Fit (\(simple))") { conflict.settleSimple() }
                    .disabled(simple == 0)
                Menu("Settle the Rest With") {
                    Button(other.title) { confirming = .rest(sides.other) }
                    Button(mine.title) { confirming = .rest(sides.mine) }
                }
                .disabled(conflict.unsettled.isEmpty)
                if !text.regions.isEmpty {
                    Menu("Take the Whole File From") {
                        Button(other.title) { confirming = .whole(sides.other) }
                        Button(mine.title) { confirming = .whole(sides.mine) }
                    }
                }
                Divider()
            }
            Button("Open in the Default App") { NSWorkspace.shared.open(conflict.model.record.url.appendingPathComponent(conflict.path)) }
            Button("Use the File as It Is…") { Task { await conflict.useFileAsItIs() } }
                .disabled(conflict.rename != nil)
        } label: {
            Image(systemName: "ellipsis").frame(height: 16)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .glassButton()
        .fixedSize()
        .help("More for the whole file")
        .accessibilityLabel(Text("More for the whole file"))
        .confirmationDialog(title, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { choice in
            switch choice {
            case .rest(let stage):
                Button("Settle \(conflict.unsettled.count) Conflicts") { conflict.settleRest(stage == .ours ? .ours : .theirs) }
            case .whole(let stage):
                Button("Take the Whole File") { Task { await conflict.keep(stage) } }
            }
        } message: { choice in
            switch choice {
            case .rest: Text("Conflicts already settled stay as they are. Nothing is written until you save.")
            case .whole: Text("What the other side changed anywhere in this file is left out, also where there was no conflict. The file is staged right away.")
            }
        }
    }

    private var title: Text {
        switch confirming {
        case .rest(let stage): Text("Settle the rest with this side?") + Text(verbatim: " ") + Text(ConflictSideLabel(stage, conflict.sides).title)
        case .whole(let stage): Text("Take the whole file from this side?") + Text(verbatim: " ") + Text(ConflictSideLabel(stage, conflict.sides).title)
        case nil: Text(verbatim: "")
        }
    }
}

/// What is asked before a write that would leave markers in the file.
private struct ConflictDialogs: ViewModifier {
    @Bindable var conflict: ConflictModel

    func body(content: Content) -> some View {
        content
            .confirmationDialog("This file still has conflict markers.", isPresented: $conflict.confirmsFileAsItIs) {
                Button("Stage It Anyway", role: .destructive) { Task { await conflict.useFileAsItIs(confirmed: true) } }
            } message: {
                Text("Lines such as <<<<<<< would be committed with it. Settle the conflicts here, or finish in your editor first.")
            }
            .confirmationDialog("There is no such file on disk. Use it as deleted?", isPresented: $conflict.confirmsDeletion) {
                Button("Delete the File", role: .destructive) { Task { await conflict.useFileAsItIs(confirmed: true) } }
            } message: {
                Text("The commit will leave the file out. Settle the conflict here to keep it.")
            }
            .confirmationDialog("The result still has lines that look like conflict markers.", isPresented: $conflict.confirmsMarkers) {
                Button("Save and Stage") { Task { await conflict.save(despiteMarkers: true) } }
            } message: {
                Text("They come from a version chosen here. Look at the settled conflicts, or save if they belong in the file.")
            }
    }
}
