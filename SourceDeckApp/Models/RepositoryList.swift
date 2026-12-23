import AppKit
import SourceDeckCore
import Observation

/// The repositories in the sidebar, in the user's order, kept in step with
/// the database, plus what the sidebar has selected.
@MainActor
@Observable
final class RepositoryList {
    enum Selection: Hashable {
        case dashboard
        case repository(String)
    }

    /// What Pull All or Push All did, by repository name. The card of one
    /// that failed says why.
    struct SyncSummary: Equatable {
        enum Operation { case pull, push }

        let operation: Operation
        var done: [String] = []
        /// Pull: not only behind (commits of its own, something half done, or
        /// another remote operation running). Push: no longer what the user
        /// looked at.
        var skipped: [String] = []
        /// git refused, or the remote couldn't be reached.
        var failed: [String] = []
    }

    /// A repository Push All would push, with what it would send.
    struct PushCandidate: Identifiable {
        let model: RepositoryModel
        /// The newest ones, HEAD first; never empty.
        let commits: [Commit]
        /// How many more there are.
        let olderCount: Int

        var id: String { model.id }
    }

    private(set) var models: [RepositoryModel] = []
    var selection: Selection? = .dashboard {
        didSet {
            if case .repository(let id) = selection {
                UserDefaults.standard.set(id, forKey: AppSettings.lastSelectedRepositoryKey)
            }
        }
    }
    private(set) var isFetchingAll = false
    private(set) var isPullingAll = false
    private(set) var isPushingAll = false
    var isSyncingAll: Bool { isFetchingAll || isPullingAll || isPushingAll }
    /// What the last Pull All or Push All did, filled as each repository
    /// finishes.
    private(set) var syncSummary: SyncSummary?
    /// Folder names that were added but aren't git repositories.
    var rejectedFolders: [String] = []
    var isScanSheetPresented = false
    var isCloneSheetPresented = false
    let log = OperationLog()

    @ObservationIgnored let store: RepositoryStore
    @ObservationIgnored let drafts: CommitDraftStore
    @ObservationIgnored let git: GitProcess
    @ObservationIgnored let signIn: RemoteSignIn
    @ObservationIgnored private var autoFetchTask: Task<Void, Never>?
    @ObservationIgnored private let network = NetworkMonitor()
    @ObservationIgnored private var gitWatchTask: Task<Void, Never>?

    /// At most this many git processes at once (12
    /// repositories refresh in 87 ms).
    static let concurrency = 4

    init(database: AppDatabase, git: GitProcess) {
        store = RepositoryStore(dbQueue: database.dbQueue)
        drafts = CommitDraftStore(dbQueue: database.dbQueue)
        self.git = git
        signIn = RemoteSignIn(git: git, log: log)
        if let id = UserDefaults.standard.string(forKey: AppSettings.lastSelectedRepositoryKey) {
            selection = .repository(id)
        }
        Task { await observeRecords() }
        scheduleAutoFetch(minutes: AppSettings.autoFetchMinutes)
        signIn.onSignedIn = { [weak self] host in
            guard let self else { return }
            Task { await fetchWaiting(forAccountOn: host) }
        }
    }

    var selectedModel: RepositoryModel? {
        guard case .repository(let id) = selection else { return nil }
        return models.first { $0.id == id }
    }

    func model(id: String) -> RepositoryModel? {
        models.first { $0.id == id }
    }

    /// The repositories of one group, in the user's order. One not read yet
    /// waits in the last.
    func models(_ attention: Attention) -> [RepositoryModel] {
        models.filter { ($0.attention ?? .inSync) == attention }
    }

    /// Opens a repository on its Working Copy, to commit or resolve there.
    func openWorkingCopy(_ model: RepositoryModel) {
        model.tab = .workingCopy
        selection = .repository(model.id)
    }

    /// A card's button: the page to commit or resolve on, or the same pull
    /// and push as the repository's toolbar.
    func perform(_ step: NextStep, on model: RepositoryModel) async {
        switch step {
        case .resolve, .finish, .commit: openWorkingCopy(model)
        case .pull: await model.run(.pull)
        case .push, .publish: await model.push()
        }
    }

    // MARK: - Keeping in step with the database

    private func observeRecords() async {
        do {
            for try await records in store.updates() {
                apply(records)
            }
        } catch {
            // The observation only ends with the database itself.
        }
    }

    /// Existing models are kept (with their state); new records get a model
    /// that refreshes itself at once.
    private func apply(_ records: [RepositoryRecord]) {
        let listed = Set(models.map(\.id))
        var existing = Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0) })
        models = records.map { record in
            if let model = existing.removeValue(forKey: record.id) {
                model.update(record)
                return model
            }
            let model = RepositoryModel(record: record, git: git, log: log, drafts: drafts, signIn: signIn)
            Task { await model.refresh() }
            return model
        }
        if case .repository(let id) = selection, !models.contains(where: { $0.id == id }) {
            selection = .dashboard
        }
        // Renamed or moved in the list: the same git directories.
        if Set(models.map(\.id)) != listed { watchGitDirectories() }
    }

    /// One FSEvents stream over every listed repository's git directory, so
    /// a fetch, pull, commit or checkout made in Terminal or an editor shows
    /// within a second in the sidebar, the Dashboard and the menu bar, for
    /// repositories not on screen too. Only `.git`: a build in a work tree
    /// would wake them all. Started again when the list changes.
    private func watchGitDirectories() {
        gitWatchTask?.cancel()
        let models = self.models
        gitWatchTask = Task {
            var byDirectory: [String: RepositoryModel] = [:]
            for model in models {
                if let directory = try? await model.repository.gitDirectory() { byDirectory[directory.path] = model }
            }
            guard !byDirectory.isEmpty, !Task.isCancelled else { return }
            let directories = Array(byDirectory.keys)
            for await batch in RepositoryWatcher.events(paths: directories) {
                for directory in WatchFilter.changedGitDirectories(in: batch, among: directories) {
                    byDirectory[directory]?.scheduleWatchRefresh()
                }
            }
        }
    }

    // MARK: - Adding and arranging

    /// A folder anywhere inside a work tree adds the work tree. Adding one
    /// that is already listed selects it (`select`: the last one added).
    func add(_ urls: [URL], select: Bool = true) async {
        var lastID: String?
        var rejected: [String] = []
        for url in urls {
            do {
                let repository = try await GitRepository.open(url, git: git)
                lastID = try store.add(path: repository.root.path).id
            } catch {
                rejected.append(url.lastPathComponent)
            }
        }
        rejectedFolders = rejected
        if select, let lastID { selection = .repository(lastID) }
    }

    func chooseFoldersToAdd() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Add")
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await add(urls) }
    }

    /// Clones into `destination`, logs it like a push, then lists and
    /// selects the new repository. Cancelling the task stops git, which
    /// removes the folder it made.
    func clone(_ url: String, into destination: URL) async throws {
        let entry = log.start(repository: destination.lastPathComponent, command: "git clone \(url) \(destination.path)")
        do {
            log.finish(entry, output: try await GitRepository.clone(url, into: destination, git: git))
        } catch {
            log.fail(entry, error: error)
            throw error
        }
        await add([destination])
    }

    func rename(_ model: RepositoryModel, to name: String) {
        try? store.rename(id: model.id, to: name)
    }

    /// Only the entry goes; the folder on disk is not touched.
    /// A square PNG, or nil for the initials.
    func setAvatar(_ model: RepositoryModel, to png: Data?) {
        try? store.setAvatar(id: model.id, to: png)
    }

    func remove(_ model: RepositoryModel) {
        try? store.remove(id: model.id)
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        try? store.move(fromOffsets: source, toOffset: destination)
    }

    /// A drag inside one group, as `onMove` gives it: moved among the
    /// group's own, wherever the others are between them.
    func move(_ group: [RepositoryModel], fromOffsets source: IndexSet, toOffset destination: Int) {
        func index(_ model: RepositoryModel) -> Int { models.firstIndex { $0.id == model.id } ?? models.count }
        let target = destination < group.count ? index(group[destination]) : (group.last.map(index) ?? 0) + 1
        move(fromOffsets: IndexSet(source.map { index(group[$0]) }), toOffset: target)
    }

    // MARK: - Every repository at once

    func saveDrafts() {
        models.forEach { $0.saveDraft() }
    }

    func refreshAll() async {
        await forEachModel { await $0.refresh() }
    }

    /// Never opens the Sign In sheet: a repository that needs an account
    /// keeps its banner, with "Sign In…".
    func fetchAll() async {
        guard !isFetchingAll else { return }
        isFetchingAll = true
        defer { isFetchingAll = false }
        await forEachModel { await $0.run(.fetch, interactive: false) }
    }

    /// The repositories Pull All would fast-forward now.
    var pullableCount: Int { models.count { $0.canFastForward } }

    /// Fast-forwards every repository that is only behind its remote,
    /// whatever pull mode Settings has: a rebase is never started on many
    /// repositories at once. A repository with commits of its own or
    /// something half done is left alone, and git refuses by itself where
    /// a file being edited would be overwritten. Never opens the Sign In
    /// sheet, like Fetch All.
    func pullAll() async {
        guard !isPullingAll else { return }
        isPullingAll = true
        defer { isPullingAll = false }
        let behind = models.filter { ($0.status?.head.behind ?? 0) > 0 }
        syncSummary = behind.isEmpty ? nil : SyncSummary(operation: .pull)
        await forEachModel(in: behind) { model in
            let name = model.record.name
            // Read at its turn: it may have changed while it waited.
            if model.runningOperation != nil || !model.canFastForward {
                self.syncSummary?.skipped.append(name)
            } else if await model.run(.pull, interactive: false, pullMode: .fastForwardOnly) {
                self.syncSummary?.done.append(name)
            } else {
                self.syncSummary?.failed.append(name)
            }
        }
    }

    /// The repositories Push All would offer now.
    var pushable: [RepositoryModel] { models.filter(\.canPush) }

    /// Those with something to push that Push All leaves alone.
    var pushedOneByOne: [RepositoryModel] {
        models.filter { !$0.canPush && (($0.status?.head.ahead ?? 0) > 0 || $0.nextSteps.contains(.publish)) }
    }

    /// What Push All would send, to look at first. A repository whose
    /// commits can't be read is left out.
    func pushCandidates(commitLimit: Int = 10) async -> [PushCandidate] {
        var candidates: [PushCandidate] = []
        for model in pushable {
            guard let ahead = model.status?.head.ahead,
                  let commits = try? await model.repository.log(revision: "@{upstream}..HEAD", limit: commitLimit),
                  !commits.isEmpty else { continue }
            candidates.append(PushCandidate(model: model, commits: commits, olderCount: max(ahead - commits.count, 0)))
        }
        return candidates
    }

    /// Pushes the repositories the user looked at and kept. One that has
    /// changed since is skipped: nothing goes out that wasn't shown. Never
    /// opens the Sign In sheet, like Fetch All.
    func pushAll(_ candidates: [PushCandidate]) async {
        guard !isPushingAll, !candidates.isEmpty else { return }
        isPushingAll = true
        defer { isPushingAll = false }
        syncSummary = SyncSummary(operation: .push)
        let shown = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0.commits[0].oid) })
        await forEachModel(in: candidates.map(\.model)) { model in
            let name = model.record.name
            await model.settle()
            if !model.canPush || model.status?.head.oid != shown[model.id] {
                self.syncSummary?.skipped.append(name)
            } else if await model.run(.push, interactive: false) {
                self.syncSummary?.done.append(name)
            } else {
                self.syncSummary?.failed.append(name)
            }
        }
    }

    func dismissSyncSummary() {
        syncSummary = nil
    }

    /// Once an account for `host` is saved, the other repositories that
    /// failed for want of it fetch again, so their banners go.
    func fetchWaiting(forAccountOn host: String) async {
        let waiting = models.filter { model in
            guard let url = (model.operationError as? GitCommandError)?.credentialURL else { return false }
            return RemoteSignIn.host(of: url) == host
        }
        // Usually one or two repositories: one after another is enough.
        for model in waiting { await model.run(.fetch, interactive: false) }
    }

    /// The automatic fetch, as SourceTree does it: every repository whose
    /// last fetch, from here or from anywhere else, is older than `minutes`,
    /// whether it was opened or not. Nothing when it is off (0), offline or
    /// in Low Power Mode.
    func fetchStale(minutes: Int = AppSettings.autoFetchMinutes) async {
        guard minutes > 0, network.isOnline, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        await forEachModel { await $0.fetchIfStale(olderThan: TimeInterval(minutes * 60)) }
    }

    /// Back in the app, or the menu bar panel opened: what changed on disk
    /// shows at once, then what is out of date fetches, the repository on
    /// screen first.
    func catchUp() async {
        await refreshAll()
        await selectedModel?.fetchIfStale()
        await fetchStale()
    }

    /// 0 turns it off. Restarted whenever Settings changes the interval.
    /// Checks every minute, so a repository fetches about `minutes` after
    /// its last fetch, wherever that was made, and soon after launch.
    func scheduleAutoFetch(minutes: Int) {
        autoFetchTask?.cancel()
        guard minutes > 0 else { return }
        autoFetchTask = Task { [weak self] in
            // Time to read the repositories' statuses after launch.
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled, self != nil {
                await self?.fetchStale()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// - Parameter models: every repository unless given.
    private func forEachModel(in models: [RepositoryModel]? = nil,
                              _ body: @escaping @MainActor @Sendable (RepositoryModel) async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            var pending = (models ?? self.models).makeIterator()
            for _ in 0..<Self.concurrency {
                guard let model = pending.next() else { break }
                group.addTask { await body(model) }
            }
            while await group.next() != nil {
                if let model = pending.next() { group.addTask { await body(model) } }
            }
        }
    }
}
