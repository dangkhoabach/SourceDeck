import SourceDeckCore
import SwiftUI

/// One repository: its working copy, history or branches,
/// with Fetch, Pull and Push on the toolbar. Watches the folder
/// while it is on screen, whichever tab is shown.
struct RepositoryView: View {
    let model: RepositoryModel
    @Binding var showsLog: Bool

    var body: some View {
        VStack(spacing: 0) {
            if model.folderExists {
                RepositoryInfoLine(model: model)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
            if let error = model.operationError {
                GitErrorBanner(error: error, signIn: { Task { await model.askToSignIn() } },
                               showLog: { showsLog = true }, dismiss: model.dismissOperationError)
                    .padding([.horizontal, .bottom], 12)
            }
            if let notice = model.notice {
                NoticeStrip(notice: notice, undo: { Task { await model.undoNotice() } }, dismiss: model.dismissNotice)
                    .padding([.horizontal, .bottom], 12)
            }
            if !model.folderExists {
                ContentUnavailableView {
                    Label("The folder was moved or deleted", systemImage: "folder.badge.questionmark")
                } description: {
                    Text(model.record.path)
                }
            } else if let status = model.status {
                if status.state != .normal || status.hasConflicts {
                    InProgressBanner(model: model, status: status)
                        .padding([.horizontal, .bottom], 12)
                }
                switch model.tab {
                case .workingCopy: WorkingCopyView(model: model)
                case .history: HistoryView(history: model.history)
                case .branches: BranchesView(branches: model.branches)
                }
            } else if let error = model.refreshError {
                GitErrorBanner(error: error).padding(12)
                Spacer(minLength: 0)
            } else {
                RepositorySkeleton(tab: model.tab)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(model.record.name)
        .navigationSubtitle(model.status?.head.summary ?? "")
        // Command-click on the title shows where the folder is.
        .navigationDocument(model.record.url)
        .toolbar { toolbar }
        .remoteDialogs(for: model)
        .sheet(item: Bindable(model).inspection) { inspection in
            Group {
                switch inspection {
                case .blame(let path, let commit):
                    BlameSheet(model: model, path: path, commit: commit)
                case .stash(let stash):
                    ChangesSheet(model: model, title: Text(verbatim: stash.message), appliesFiles: true) { [repository = model.repository] in
                        let files = try await repository.stashFiles(stash)
                        let untracked = GitRepository.untrackedRevision(of: stash)
                        return files.tracked.map { .init(file: $0, area: .commit(stash.oid)) }
                            + files.untracked.map { .init(file: $0, area: .commit(untracked)) }
                    }
                case .compare(let file, let commit):
                    ChangesSheet(model: model, title: Text("\(file.path): \(commit.shortOID) → Working Copy")) {
                        [.init(file: file, area: .workingCopy(since: commit.oid))]
                    }
                }
            }
            .sheetStyle()
        }
        .task(id: model.id) { await model.watchFileSystem() }
        .task(id: model.id) { await model.signing.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.signing.refresh() }
        }
        .sheet(isPresented: Bindable(model.signing).isPresented) {
            SigningSheet(signing: model.signing).sheetStyle()
        }
        // Once its status is read, so its upstream is known.
        .task(id: model.status == nil ? nil : model.id) { await model.fetchIfStale() }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("View", selection: Bindable(model).tab) {
                Text("Working Copy").tag(RepositoryModel.Tab.workingCopy)
                Text("History").tag(RepositoryModel.Tab.history)
                Text("Branches").tag(RepositoryModel.Tab.branches)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("Working Copy (⌘1), History (⌘2), Branches (⌘3)")
        }
        ToolbarItemGroup {
            Button {
                Task { await model.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r")
            .help("Read the repository's status again (⌘R)")
            operationButton(.fetch)
            // The one the branch needs next is the main button instead.
            if mainOperation != .pull { operationButton(.pull) }
            if mainOperation != .push { operationButton(.push) }
            Menu {
                OpenInMenuItems(model: model)
            } label: {
                Label("Open In", systemImage: "arrow.up.forward.app")
            }
            .help("Open the repository in Finder, a terminal, an editor or on GitHub")
            LogButton(showsLog: $showsLog)
        }
        if let mainOperation {
            let item = ToolbarItem(placement: .primaryAction) { operationButton(mainOperation, isMain: true).primaryButton() }
            // In a narrow window the others go into the ">>" menu first. Not in
            // the SDK of Xcode 26.
            #if compiler(>=6.4)
            if #available(macOS 26.1, *) { item.visibilityPriority(.high) } else { item }
            #else
            item
            #endif
        }
    }

    /// What brings the branch and its upstream level: the pull first, as a
    /// push is refused before it.
    private var mainOperation: RepositoryModel.RemoteOperation? {
        for step in model.nextSteps {
            switch step {
            case .pull: return .pull
            case .push, .publish: return .push
            case .resolve, .finish, .commit: break
            }
        }
        return nil
    }

    /// The first status read, in the cards of the tab it opens on. Nothing
    /// is selected yet, so only the list has rows on their way.
    private struct RepositorySkeleton: View {
        let tab: RepositoryModel.Tab

        var body: some View {
            HStack(spacing: 12) {
                switch tab {
                case .workingCopy:
                    VStack(spacing: 12) {
                        // Under the filter field.
                        SkeletonRows(count: 8).padding(.top, 44).card()
                        Color.clear.frame(height: 320).card()
                    }
                    .frame(width: 370)
                    Color.clear.card()
                case .history:
                    // Under the search field.
                    SkeletonRows(count: 12, icon: 52, secondLine: true).padding(.top, 36)
                    Color.clear.frame(width: 440).card()
                case .branches:
                    // Under the buttons.
                    SkeletonRows(count: 6).padding(.top, 52).card()
                }
            }
            .padding([.horizontal, .bottom], 12)
        }
    }

    /// The main one is written out, with how many commits it would bring
    /// or send; the others are icons.
    private func operationButton(_ operation: RepositoryModel.RemoteOperation, isMain: Bool = false) -> some View {
        let head = model.status?.head
        let (title, icon, key, help): (Text, String, KeyEquivalent, LocalizedStringKey) = switch operation {
        case .fetch:
            (Text("Fetch"), "arrow.down.circle", "f", "Download new commits from the remote without changing your files (⇧⌘F)")
        case .pull:
            (isMain ? Text("Pull \(head?.behind ?? 0)") : Text("Pull"), "arrow.down.to.line", "l",
             "Bring the remote's new commits into this branch (⇧⌘L)")
        case .push:
            (!isMain ? Text("Push") : head?.upstream == nil ? Text("Publish") : Text("Push \(head?.ahead ?? 0)"), "arrow.up.circle", "p",
             "Send this branch's new commits to the remote (⇧⌘P)")
        }
        // Pull and push need a branch; git's own message for a detached HEAD says little.
        let isDetached = operation != .fetch && head?.isDetached == true
        return Button {
            Task { if operation == .push { await model.push() } else { await model.run(operation) } }
        } label: {
            if model.runningOperation == operation {
                ProgressView().controlSize(.small)
            } else if isMain {
                PrimaryLabel { Label { title } icon: { Image(systemName: icon) }.labelStyle(.titleAndIcon) }
            } else {
                Label { title } icon: { Image(systemName: icon) }
            }
        }
        .keyboardShortcut(key, modifiers: [.command, .shift])
        .disabled(model.runningOperation != nil || model.status == nil || isDetached)
        .help(isDetached ? "HEAD isn't on a branch. Switch to a branch in Branches first." : help)
    }
}

extension View {
    /// What a remote operation of `model` may ask for: publishing a branch
    /// that has no upstream, or an account.
    func remoteDialogs(for model: RepositoryModel?) -> some View {
        confirmationDialog("Publish “\(model?.pendingPublish ?? "")” to origin?",
                           isPresented: Binding(get: { model?.pendingPublish != nil }, set: { if !$0 { model?.pendingPublish = nil } })) {
            Button("Publish") {
                if let model, let branch = model.pendingPublish { Task { await model.run(.push, setUpstream: branch) } }
            }
        } message: {
            Text("The branch has no upstream yet. It will be pushed to origin and tracked from now on.")
        }
        .sheet(item: Binding(get: { model?.pendingSignIn }, set: { model?.pendingSignIn = $0 })) { request in
            if let signIn = model?.signIn {
                SignInSheet(request: request, signIn: signIn).sheetStyle()
            }
        }
    }
}
