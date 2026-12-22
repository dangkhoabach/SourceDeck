import SourceDeckCore
import SwiftUI

/// Every repository on one screen, by what is left to do: those that need
/// the user, those one step from done, and the rest. One button each to
/// fetch and to pull them all.
struct DashboardView: View {
    let list: RepositoryList
    @Binding var showsLog: Bool
    @State private var search = ""
    @State private var aborting: RepositoryModel?

    var body: some View {
        let needsYou = matching(.needsYou), ready = matching(.readyToSync), inSync = matching(.inSync)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let summary = list.pullAllSummary, !list.isPullingAll {
                    PullAllBanner(summary: summary) { list.dismissPullAllSummary() }
                }
                if !list.models.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            headline
                            Spacer(minLength: 12)
                            RailLegend()
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            headline
                            RailLegend()
                        }
                    }
                }
                if !needsYou.isEmpty { cards(needsYou, minimum: 290, isUrgent: true) }
                if !ready.isEmpty {
                    section("Ready to sync", detail: "one step each") { cards(ready, minimum: 236, isUrgent: false) }
                }
                if !inSync.isEmpty { section("In sync") { rows(inSync) } }
            }
            // Without cards nothing else fills the width, and the text over an
            // empty list would wrap into a narrow column.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        // The title bar is clear: without this, what scrolls under it runs
        // through the title.
        .overlay(alignment: .top) {
            Color.clear.frame(height: 0).background(Theme.window, ignoresSafeAreaEdges: .top)
        }
        .overlay {
            if list.models.isEmpty {
                ContentUnavailableView {
                    Label("No repositories yet", systemImage: "arrow.triangle.branch")
                } description: {
                    Text("Add a repository, scan a folder for them, or drop folders on the sidebar.")
                } actions: {
                    Button("Add Repository…") { list.chooseFoldersToAdd() }
                    Button("Scan Folder…") { list.isScanSheetPresented = true }
                }
            } else if needsYou.isEmpty, ready.isEmpty, inSync.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .navigationTitle(String(localized: "Dashboard", bundle: AppLocale.bundle))
        .searchable(text: $search, placement: .toolbar, prompt: Text("Find a repository"))
        .toolbar {
            ToolbarItemGroup {
                Button {
                    Task { await list.refreshAll() }
                } label: {
                    Label("Refresh All", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r")
                .help("Read the status of every repository again (⌘R)")
                Button {
                    Task { await list.fetchAll() }
                } label: {
                    if list.isFetchingAll {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Fetch All", systemImage: "arrow.down.circle")
                    }
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(list.isFetchingAll || list.isPullingAll || list.models.isEmpty)
                .help("Fetch every repository from its remote (⇧⌘F)")
                LogButton(showsLog: $showsLog)
            }
            ToolbarItem(placement: .primaryAction) { pullAllButton }
        }
        .remoteDialogs(for: list.models.first { $0.pendingPublish != nil || $0.pendingSignIn != nil })
        .abortConfirmation(isPresented: Binding(get: { aborting != nil }, set: { if !$0 { aborting = nil } }), of: aborting)
    }

    private func matching(_ attention: Attention) -> [RepositoryModel] {
        let models = list.models(attention)
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? models : models.filter { $0.record.name.localizedCaseInsensitiveContains(text) }
    }

    /// Of every repository, whatever is searched for.
    private var headline: some View {
        let needsYou = list.models(.needsYou).count
        let title: LocalizedStringKey = if needsYou == 1 {
            "1 repository needs you"
        } else if needsYou > 1 {
            "\(needsYou) repositories need you"
        } else if list.models.contains(where: { $0.attention == nil }) {
            "Reading the repositories…"
        } else {
            list.models(.readyToSync).isEmpty ? "Everything is in sync" : "Nothing urgent"
        }
        return Text(title)
            .font(.system(size: 26, weight: .bold))
            .foregroundStyle(Theme.text)
            .lineLimit(1)
            .fixedSize()
            .accessibilityAddTraits(.isHeader)
    }

    private func section(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil,
                         @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(Theme.mutedText) }
            }
            content()
        }
    }

    private func cards(_ models: [RepositoryModel], minimum: CGFloat, isUrgent: Bool) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum, maximum: 520), spacing: 14, alignment: .top)], spacing: 14) {
            ForEach(models) { model in
                RepositoryCard(list: list, model: model, isUrgent: isUrgent) { aborting = model }
                    .contextMenu { menu(model) }
            }
        }
    }

    private func rows(_ models: [RepositoryModel]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(models) { model in
                if model.id != models.first?.id { Rectangle().fill(Theme.line).frame(height: 1) }
                Button {
                    list.selection = .repository(model.id)
                } label: {
                    InSyncRow(model: model)
                }
                .buttonStyle(.plain)
                .contextMenu { menu(model) }
            }
        }
        .card()
    }

    @ViewBuilder
    private func menu(_ model: RepositoryModel) -> some View {
        OpenInMenuItems(model: model)
        Divider()
        AvatarMenuItems(list: list, model: model)
    }

    /// The Dashboard's main button while a pull would bring something:
    /// "Pull 2 repos". Without anything to pull, a plain icon.
    @ViewBuilder
    private var pullAllButton: some View {
        let count = list.pullableCount
        let button = Button {
            Task { await list.pullAll() }
        } label: {
            if list.isPullingAll {
                ProgressView().controlSize(.small)
            } else if count > 0 {
                PrimaryLabel {
                    Label { count == 1 ? Text("Pull 1 repo") : Text("Pull \(count) repos") } icon: { Image(systemName: "arrow.down.to.line") }
                        .labelStyle(.titleAndIcon)
                }
            } else {
                Label("Pull All", systemImage: "arrow.down.to.line")
            }
        }
        .keyboardShortcut("l", modifiers: [.command, .shift])
        .disabled(list.isPullingAll || list.isFetchingAll || count == 0)
        .help("Fast-forward every repository that is only behind its remote (⇧⌘L)")
        if count > 0 { button.primaryButton() } else { button }
    }
}

/// What the last Pull All did, until dismissed; each count's tooltip names
/// its repositories.
struct PullAllBanner: View {
    let summary: RepositoryList.PullAllSummary
    let dismiss: () -> Void

    var body: some View {
        let incomplete = !summary.skipped.isEmpty || !summary.failed.isEmpty
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: incomplete ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(incomplete ? Theme.amber : Theme.green)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 12) {
                    count("Pulled: \(summary.pulled.count)", of: summary.pulled)
                    count("Skipped: \(summary.skipped.count)", of: summary.skipped)
                    count("Failed: \(summary.failed.count)", of: summary.failed)
                }
                .fontWeight(.medium)
                if incomplete {
                    Text("A skipped repository has commits of its own or something half done. A failed one says why on its card.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Dismiss")
        }
        .padding(10)
        .background((incomplete ? Theme.amber : Theme.green).opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func count(_ title: LocalizedStringKey, of names: [String]) -> some View {
        if !names.isEmpty { Text(title).help(Text(verbatim: names.joined(separator: ", "))) }
    }
}
