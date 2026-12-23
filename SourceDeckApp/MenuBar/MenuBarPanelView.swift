import SourceDeckCore
import SwiftUI

/// The menu bar panel, laid out as in the author's other menu bar apps: a
/// header, the repositories with something left to do, the next thing to do,
/// and a footer with the app-level actions. A repository opens in the main
/// window.
struct MenuBarPanelView: View {
    static let width: CGFloat = 360
    /// Past this many, the rest are counted, not listed.
    static let listedLimit = 8

    @AppStorage(AppLocale.key) private var languageRaw = AppLocale.systemDefault.rawValue

    var body: some View {
        // The panel is not part of a SwiftUI scene, so the in-app language is
        // applied here rather than inherited.
        MenuBarPanelContent()
            .environment(\.locale, (AppLocale(rawValue: languageRaw) ?? .systemDefault).locale)
            .tint(Theme.accent)
            .frame(width: Self.width)
            .background(Theme.sidebar)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                StatusBarController.shared.fitPanel(height: height)
            }
            .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct MenuBarPanelContent: View {
    private var list: RepositoryList? { AppServices.shared.repositories }

    var body: some View {
        let needsYou = list?.models(.needsYou) ?? [], ready = list?.models(.readyToSync) ?? []
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: "SourceDeck").font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.text)
                Spacer()
                if !needsYou.isEmpty {
                    Chip(text: needsYou.count == 1 ? Text("1 needs you") : Text("\(needsYou.count) need you"), color: Theme.amber)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 12)
            VStack(spacing: 12) {
                if let list, !list.models.isEmpty {
                    repositories(needsYou + ready, of: list)
                    actions(needsYou + ready, of: list)
                } else {
                    Label("No repositories yet", systemImage: "folder")
                        .foregroundStyle(Theme.mutedText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
            Rectangle().fill(Theme.line).frame(height: 1)
            footer
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func repositories(_ models: [RepositoryModel], of list: RepositoryList) -> some View {
        let listed = models.prefix(MenuBarPanelView.listedLimit)
        if !listed.isEmpty {
            VStack(spacing: 0) {
                ForEach(listed) { model in
                    if model.id != listed.first?.id { Rectangle().fill(Theme.line).frame(height: 1) }
                    PanelRow(model: model)
                }
            }
            .card()
        }
        let rest = Array(models.dropFirst(MenuBarPanelView.listedLimit)) + list.models(.inSync)
        if !rest.isEmpty {
            // Still one click away, by name.
            Menu {
                ForEach(rest) { model in
                    Button { open(model) } label: { Text(verbatim: model.record.name) }
                }
            } label: {
                Group {
                    if models.count > listed.count {
                        Text("And \(rest.count) more")
                    } else if rest.contains(where: { $0.attention == nil }) {
                        Text("Reading the repositories…")
                    } else if rest.count == 1 {
                        Text("\(rest[0].record.name) has nothing to do.")
                    } else if rest.count == 2 {
                        Text("\(rest[0].record.name) and \(rest[1].record.name) have nothing to do.")
                    } else {
                        Text("\(rest[0].record.name), \(rest[1].record.name) and \(rest.count - 2) more have nothing to do.")
                    }
                }
                .lineLimit(1)
                .foregroundStyle(Theme.mutedText)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .help("Open one of them")
        }
    }

    /// Fetch, and what most needs doing: a commit first, or the pulls.
    private func actions(_ models: [RepositoryModel], of list: RepositoryList) -> some View {
        HStack(spacing: 8) {
            Button { Task { await list.fetchAll() } } label: {
                Group {
                    if list.isFetchingAll {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Fetch All", systemImage: "arrow.down.circle")
                    }
                }
                .frame(minWidth: 90)
            }
            .glassButton()
            .fixedSize()
            .disabled(list.isFetchingAll || list.isPullingAll)
            let pullable = list.pullableCount
            if let model = models.first(where: { model in model.nextSteps.contains { if case .commit = $0 { true } else { false } } }) {
                Button {
                    list.openWorkingCopy(model)
                    open(model)
                } label: {
                    PrimaryLabel {
                        Text("Commit \(model.record.name)").lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity)
                    }
                }
                .primaryButton()
                .help("Open the working copy of \(model.record.name)")
            } else if pullable > 0 {
                Button { Task { await list.pullAll() } } label: {
                    PrimaryLabel { (pullable == 1 ? Text("Pull 1 repo") : Text("Pull \(pullable) repos")).frame(maxWidth: .infinity) }
                }
                .primaryButton()
                .disabled(list.isFetchingAll || list.isPullingAll)
            }
        }
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .font(.system(size: 13, weight: .medium))
    }

    private func open(_ model: RepositoryModel) {
        StatusBarController.shared.closePanel()
        WindowPresenter.show(repositoryID: model.id)
    }

    private var footer: some View {
        HStack(spacing: 2) {
            footerButton("Show SourceDeck", systemImage: "macwindow") { WindowPresenter.showMainWindow() }
            footerButton("Settings…", systemImage: "gearshape") { WindowPresenter.showSettings() }
            footerButton("Check for Updates…", systemImage: "arrow.triangle.2.circlepath") { AppUpdater.checkForUpdates() }
            Spacer()
            footerButton("Quit SourceDeck", systemImage: "power") { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func footerButton(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13))
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.secondaryText)
        .help(title)
        .accessibilityLabel(title)
    }
}

/// One repository: its picture, name and branch, its rail, and the pull or
/// push it is one click from, or why it needs more than that.
private struct PanelRow: View {
    let model: RepositoryModel
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Button {
                StatusBarController.shared.closePanel()
                WindowPresenter.show(repositoryID: model.id)
            } label: {
                HStack(spacing: 10) {
                    RepositoryAvatar(model: model, size: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: model.record.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Theme.text)
                        if let head = model.status?.head {
                            BranchLabel(head: head).font(.system(size: 12)).foregroundStyle(Theme.mutedText)
                        }
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    if let status = model.status {
                        CommitRail(status: status, lastFetch: model.lastFetch, isCompact: true).frame(width: 84)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            trailing.frame(width: 70, alignment: .trailing)
        }
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .frame(height: 52)
        .background(isHovered ? Theme.selection.opacity(0.5) : .clear, in: Rectangle())
        .onHover { isHovered = $0 }
    }

    @ViewBuilder
    private var trailing: some View {
        if model.runningOperation != nil {
            ProgressView().controlSize(.small)
        } else if model.refreshError != nil || model.operationError != nil {
            Chip(text: Text("failed"), color: Theme.red)
        } else if let status = model.status {
            switch model.nextSteps.first {
            case .resolve: Chip(text: Text("conflict"), color: Theme.red)
            case .finish: Chip(text: Text("half done"), color: Theme.red).help(StateBadge.text(status.state) ?? "")
            case .commit(let count):
                Chip(text: Text(count, format: .number), color: Theme.amber).help(Text(verbatim: status.changeSummary))
            case .pull: button("Pull") { await model.run(.pull, interactive: false) }
            case .push: button("Push") { await model.run(.push, interactive: false) }
            case .publish:
                button("Publish") {
                    // Asked about first, in the window.
                    StatusBarController.shared.closePanel()
                    WindowPresenter.show(repositoryID: model.id)
                    await model.push()
                }
            case nil: EmptyView()
            }
        }
    }

    private func button(_ title: LocalizedStringKey, _ action: @escaping () async -> Void) -> some View {
        Button(title) { Task { await action() } }
            .glassButton()
            .buttonBorderShape(.capsule)
            .font(.system(size: 12, weight: .medium))
    }
}
