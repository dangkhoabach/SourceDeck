import AppKit
import SourceDeckCore
import SwiftUI

/// Dashboard, then the repositories by what is left to do, in the user's
/// order inside each group (drag to reorder), with Settings pinned under
/// them as in the author's other apps. Dropping folders from Finder adds
/// them.
struct RepositorySidebar: View {
    @Bindable var list: RepositoryList
    @State private var renaming: RepositoryModel?
    @State private var draftName = ""
    @State private var removing: RepositoryModel?

    var body: some View {
        List(selection: $list.selection) {
            DashboardRow(needsYou: list.models(.needsYou).count, isSelected: list.selection == .dashboard)
                .tag(RepositoryList.Selection.dashboard)
                .softSelection(list.selection == .dashboard, inset: 8)
            group("Needs you", .needsYou)
            group("Ready to sync", .readyToSync)
            group("In sync", .inSync)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.sidebar)
        .dropDestination(for: URL.self) { urls, _ in
            Task { await list.add(urls) }
            return !urls.isEmpty
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    AddMenuButton(list: list)
                        .fixedSize()
                    Spacer()
                }
                .padding(10)
                // Settings is its own window here, so the row never shows as selected.
                SidebarSettingsRow(isSelected: false) { WindowPresenter.showSettings() }
            }
            // The list runs on under an inset: it would show through the text.
            .background(Theme.sidebar)
        }
        .alert("Rename Repository", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $draftName)
            Button("Rename") { if let renaming { list.rename(renaming, to: draftName) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Leave it empty to use the folder name.")
        }
        .confirmationDialog("Remove “\(removing?.record.name ?? "")” from the list?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) { if let removing { list.remove(removing) } }
        } message: {
            Text("The folder and its files stay on disk.")
        }
    }

    @ViewBuilder
    private func group(_ title: LocalizedStringKey, _ attention: Attention) -> some View {
        let models = list.models(attention)
        if !models.isEmpty {
            Section {
                ForEach(models) { model in
                    let isSelected = list.selection == .repository(model.id)
                    RepositoryRow(model: model, isSelected: isSelected)
                        .tag(RepositoryList.Selection.repository(model.id))
                        .softSelection(isSelected, inset: 8)
                        .contextMenu {
                            OpenInMenuItems(model: model)
                            Divider()
                            Button("Rename…") {
                                draftName = model.record.name
                                renaming = model
                            }
                            AvatarMenuItems(list: list, model: model)
                            Button("Remove from List…", role: .destructive) { removing = model }
                        }
                }
                .onMove { list.move(models, fromOffsets: $0, toOffset: $1) }
            } header: {
                Text(title).foregroundStyle(Theme.mutedText)
            }
        }
    }
}

/// "+ Add" under the list, an AppKit button that opens its menu itself.
///
/// With a second display to the left (this Mac: the built-in screen at
/// x −1800), macOS 27 places a menu whose left edge comes within about 11 pt
/// of the screen's left edge on the other display's coordinates: it answers
/// the mouse by the button but is drawn 1800 pt to the right. A window at
/// full width puts this button at x = 10, so the menu is moved right when it
/// would start that close to the edge. SwiftUI's `Menu` and a pull-down
/// `NSPopUpButton` both failed there.
private struct AddMenuButton: NSViewRepresentable {
    let list: RepositoryList

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.open(_:)))
        button.isBordered = false
        button.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        return button
    }

    /// Titles are set on every update, so a language change in Settings shows here.
    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.list = list
        button.title = String(localized: "Add", bundle: AppLocale.bundle)
        button.toolTip = String(localized: "Clone a repository, add one from disk or scan a folder for repositories", bundle: AppLocale.bundle)
    }

    func makeCoordinator() -> Coordinator { Coordinator(list: list) }

    @MainActor
    final class Coordinator: NSObject {
        var list: RepositoryList
        /// The menu's left edge stays at least this far from its screen's left edge.
        static let edgeMargin: CGFloat = 20

        init(list: RepositoryList) { self.list = list }

        @objc func open(_ sender: NSButton) {
            let menu = NSMenu()
            for (name, action) in [
                (String(localized: "Clone Repository…", bundle: AppLocale.bundle), #selector(clone)),
                (String(localized: "Add Repository…", bundle: AppLocale.bundle), #selector(add)),
                (String(localized: "Scan Folder…", bundle: AppLocale.bundle), #selector(scan)),
            ] {
                let item = NSMenuItem(title: name, action: action, keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
            var shift: CGFloat = 0
            if let window = sender.window, let screen = window.screen {
                let left = window.convertToScreen(sender.convert(sender.bounds, to: nil)).minX
                shift = max(0, screen.frame.minX + Self.edgeMargin - left)
            }
            // Under the button; AppKit moves it above when there's no room.
            menu.popUp(positioning: nil, at: NSPoint(x: shift, y: sender.isFlipped ? sender.bounds.height + 4 : -4), in: sender)
        }

        @objc func clone() { list.isCloneSheetPresented = true }
        @objc func add() { list.chooseFoldersToAdd() }
        @objc func scan() { list.isScanSheetPresented = true }
    }
}

/// Dashboard, with how many repositories need the user.
private struct DashboardRow: View {
    let needsYou: Int
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.grid.2x2").foregroundStyle(Theme.accent).frame(width: 20)
            Text("Dashboard").fontWeight(isSelected ? .semibold : .regular).foregroundStyle(Theme.text)
            Spacer(minLength: 4)
            if needsYou > 0 {
                Text(needsYou, format: .number)
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel(needsYou == 1 ? Text("1 repository needs you") : Text("\(needsYou) repositories need you"))
            }
        }
        .frame(height: 24)
    }
}

/// Picture, name and the one thing to know: conflicts, files to commit, or
/// commits to pull or push. The tooltip has the branch and the rest. One
/// height whatever it shows, as the list keeps a row's first height.
private struct RepositoryRow: View {
    let model: RepositoryModel
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            RepositoryAvatar(model: model, size: 20)
            Text(model.record.name)
                .fontWeight(isSelected ? .semibold : .regular)
                .foregroundStyle(isSelected ? Theme.text : Theme.secondaryText)
                .lineLimit(1)
            Spacer(minLength: 4)
            if model.runningOperation != nil {
                ProgressView().controlSize(.mini)
            } else if model.refreshError != nil || model.operationError != nil {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.red)
                    .accessibilityLabel(Text("The last operation failed"))
            }
            if let status = model.status {
                note(status)
                    .font(.system(size: 11.5, weight: model.attention == .needsYou ? .semibold : .regular))
                    .monospacedDigit()
                    .lineLimit(1)
                    // A narrow sidebar shortens the name, never the count.
                    .fixedSize()
            } else if model.refreshError == nil {
                SkeletonBlock(width: 18, height: 8).skeleton()
            }
        }
        .frame(height: 24)
        .help(Text(verbatim: summary))
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text(verbatim: summary))
    }

    private func note(_ status: RepositoryStatus) -> some View {
        HStack(spacing: 6) {
            if status.head.behind > 0 { Text(verbatim: "↓\(status.head.behind)").foregroundStyle(Theme.mutedText) }
            if status.head.ahead > 0 { Text(verbatim: "↑\(status.head.ahead)").foregroundStyle(Theme.mutedText) }
            if status.hasConflicts {
                Text("conflict").foregroundStyle(Theme.red)
            } else if let state = StateBadge.text(status.state) {
                Text(state).foregroundStyle(Theme.red)
            } else if !status.isClean {
                Text(status.entries.count, format: .number)
                    .foregroundStyle(model.attention == .needsYou ? Theme.amber : Theme.mutedText)
            }
        }
    }

    private var summary: String {
        guard let status = model.status else { return model.record.path }
        return [status.head.summary, status.isClean ? nil : status.changeSummary].compactMap { $0 }.joined(separator: "\n")
    }
}
