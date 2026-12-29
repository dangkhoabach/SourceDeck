import AppKit
import SourceDeckCore
import Foundation
import Observation

/// One repository of the list: its last known state, the remote operation
/// running on it, if any, and every write the app makes in it.
@MainActor
@Observable
final class RepositoryModel: Identifiable {
    /// ⌘1 / ⌘2 / ⌘3.
    enum Tab: Hashable, CaseIterable {
        case workingCopy, history, branches
    }

    enum Inspection: Identifiable {
        /// Who last changed each line: in the working copy, or at a commit.
        case blame(path: String, commit: Commit?)
        /// What a stash holds, untracked files too.
        case stash(Stash)
        /// A commit's version of a file against the working copy.
        case compare(CommitFileChange, commit: Commit)

        var id: String {
            switch self {
            case .blame(let path, let commit): "blame \(commit?.oid ?? "") \(path)"
            case .stash(let stash): "stash \(stash.ref) \(stash.date.timeIntervalSince1970)"
            case .compare(let file, let commit): "compare \(commit.oid) \(file.path)"
            }
        }
    }

    /// Something just done that one click takes back.
    enum Notice {
        case stashed(SelectedStash)
        case stashedLines(LineStash)
        case dropped(Stash)
    }

    enum RemoteOperation {
        case fetch, pull, push

        var command: String {
            switch self {
            case .fetch: "git fetch --prune"
            case .pull: "git pull"
            case .push: "git push"
            }
        }
    }

    private(set) var record: RepositoryRecord
    /// The record's picture, read once each time it changes.
    private(set) var avatarImage: NSImage?
    let repository: GitRepository
    private(set) var status: RepositoryStatus?
    /// While something is in progress or a file has conflicts.
    private(set) var conflicts: ConflictOverview?
    private(set) var lastCommit: Commit?
    private(set) var gitHubURL: URL?
    /// "github.com", or whichever host `origin` is on.
    private(set) var remoteHost: String?
    /// There is an `origin` to publish a branch to.
    private(set) var hasRemote = false
    /// Why the last refresh failed: folder moved or deleted, not a repository.
    private(set) var refreshError: Error?
    private(set) var isRefreshing = false
    private(set) var runningOperation: RemoteOperation?
    /// When the work tree last fetched or pulled, from anywhere: what the
    /// ahead and behind counts are as fresh as.
    private(set) var lastFetch: Date?
    /// The last failed write or remote operation, until the next one succeeds.
    private(set) var operationError: Error?
    /// Until it is closed or something else is written.
    private(set) var notice: Notice?
    /// The languages of the files at HEAD, as GitHub counts them; nil until
    /// first read. Read again only when HEAD moves.
    private(set) var languages: [LanguageShare]?
    var isReadingLanguages: Bool { status != nil && languages == nil }
    /// Counts finished refreshes, so a diff on screen reloads even when the
    /// status reads the same (a file edited again stays "M").
    private(set) var refreshCount = 0
    /// A branch with no upstream, waiting for the user to confirm its first
    /// push.
    var pendingPublish: String?
    /// git stopped for an account: the Sign In sheet shown for it.
    var pendingSignIn: RemoteSignIn.Request?
    /// A sheet to look at something in, over any tab.
    var inspection: Inspection?
    var tab: Tab = .workingCopy
    @ObservationIgnored private var remoteLoaded = false
    /// The last background fetch tried, failed or not, so one failing
    /// offline doesn't run again on every return to the app.
    @ObservationIgnored private var lastFetchAttempt: Date?
    @ObservationIgnored private var refreshAgain = false
    /// The HEAD `languages` was read at ("" before the first commit).
    @ObservationIgnored private var languagesHead: String?
    @ObservationIgnored private var languagesTask: Task<Void, Never>?
    @ObservationIgnored private var writesInFlight = 0
    /// Stashes of chosen files, or their undoing, running now and finished.
    /// A status read during one has other files' staged changes set aside.
    @ObservationIgnored private var stashing = (running: 0, finished: 0)
    /// It failed, and would again: not tried at every refresh.
    @ObservationIgnored private var cannotRestoreStaging = false
    @ObservationIgnored private var waitingForRefresh: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var watchFilter: WatchFilter?
    @ObservationIgnored private var watchRefresh: Task<Void, Never>?
    @ObservationIgnored private var lastWatchRefresh = ContinuousClock.now - .seconds(1)
    @ObservationIgnored private let log: OperationLog
    @ObservationIgnored let drafts: CommitDraftStore
    @ObservationIgnored let signIn: RemoteSignIn?
    @ObservationIgnored let conflictStore: ConflictStore
    let trustedKeys: TrustedKeys
    /// The remote operation that last failed for want of an account, run
    /// again by "Sign In…" on the banner.
    @ObservationIgnored private var failedForAccount: (operation: RemoteOperation, setUpstream: String?)?
    /// Kept per repository, so the selection and the half-written message
    /// are still there after looking at another one.
    @ObservationIgnored private(set) lazy var workingCopy = WorkingCopyModel(model: self)
    @ObservationIgnored private(set) lazy var history = HistoryModel(model: self)
    @ObservationIgnored private(set) lazy var branches = BranchesModel(model: self)
    @ObservationIgnored private(set) lazy var signing = SigningModel(model: self)
    @ObservationIgnored private var openedComposer: CommitComposer?

    /// Made the first time the repository is shown, reading its draft then.
    var composer: CommitComposer {
        if let openedComposer { return openedComposer }
        let composer = CommitComposer(model: self)
        openedComposer = composer
        return composer
    }

    /// The record's id, which never changes; readable from any isolation
    /// as `Identifiable` requires.
    nonisolated let id: String
    var folderExists: Bool { FileManager.default.fileExists(atPath: record.path) }

    init(record: RepositoryRecord, git: GitProcess, log: OperationLog, drafts: CommitDraftStore, signIn: RemoteSignIn? = nil,
         conflictStore: ConflictStore = .production, trustedKeys: TrustedKeys = .production) {
        self.record = record
        avatarImage = record.avatar.flatMap(NSImage.init(data:))
        id = record.id
        repository = GitRepository(root: record.url, git: git)
        self.log = log
        self.drafts = drafts
        self.signIn = signIn
        self.conflictStore = conflictStore
        self.trustedKeys = trustedKeys
    }

    func update(_ record: RepositoryRecord) {
        if record.avatar != self.record.avatar { avatarImage = record.avatar.flatMap(NSImage.init(data:)) }
        self.record = record
    }

    /// Status and last commit, read together (~25 ms). Asked for
    /// while one is running, it runs once more after it instead of in
    /// parallel — the running one may have read the state before the change
    /// that prompted the new request.
    /// Either way the status is current when it returns.
    func refresh() async {
        if isRefreshing {
            refreshAgain = true
            await withCheckedContinuation { waitingForRefresh.append($0) }
            return
        }
        isRefreshing = true
        repeat {
            refreshAgain = false
            await load()
        } while refreshAgain
        isRefreshing = false
        refreshCount += 1
        updateLanguages()
        let waiting = waitingForRefresh
        waitingForRefresh = []
        for one in waiting { one.resume() }
    }

    /// In the background, at most one at a time (0.1 to 0.6 s on the
    /// author's repositories). A failed read keeps the last languages, or
    /// shows none, until HEAD moves again.
    private func updateLanguages() {
        guard let head = status?.head, languagesTask == nil, languagesHead != (head.oid ?? "") else { return }
        languagesHead = head.oid ?? ""
        languagesTask = Task {
            languages = (try? await repository.languageStats()) ?? languages ?? []
            languagesTask = nil
            // HEAD may have moved while it was read.
            updateLanguages()
        }
    }

    private func load() async {
        guard folderExists else {
            status = nil
            conflicts = nil
            refreshError = CocoaError(.fileNoSuchFile)
            return
        }
        do {
            await restoreInterruptedStash()
            let finished = stashing.finished
            async let commits = repository.log(limit: 1)
            let status = try await repository.status()
            // The write itself refreshes when it ends.
            guard stashing == (0, finished) else { return }
            // Together, so a conflict is never on screen without its sides.
            conflicts = await readConflicts(status)
            self.status = status
            lastCommit = try await commits.first
            lastFetch = await repository.lastFetchDate()
            refreshError = nil
            if !remoteLoaded {
                let remote = try? await repository.remoteURL()
                gitHubURL = remote?.gitHubWebURL
                remoteHost = remote?.host
                hasRemote = remote != nil
                // Without one, asked again: it may be added any time.
                remoteLoaded = hasRemote
            }
        } catch {
            refreshError = error
        }
    }

    /// What a stash had set aside when the app or git ended in the middle of
    /// it is staged again, before the status is read.
    private func restoreInterruptedStash() async {
        let journal = conflictStore.stagingJournal(repository: id), command = "git update-index --index-info"
        guard !cannotRestoreStaging, stashing.running == 0, FileManager.default.fileExists(atPath: journal.path) else { return }
        do {
            guard try await repository.restoreInterruptedStash(journal: journal) else { return }
            log.finish(log.start(repository: record.name, command: command), output: OperationOutput(stdout: String(localized: "Stashing files was interrupted. What was staged is staged again.", bundle: AppLocale.bundle)))
        } catch {
            cannotRestoreStaging = true
            log.fail(log.start(repository: record.name, command: command), error: error)
        }
    }

    /// The names of the two sides, what is settled already and what git put
    /// together by itself. When nothing is in progress the drafts go: there
    /// is no conflict left they could belong to.
    private func readConflicts(_ status: RepositoryStatus) async -> ConflictOverview? {
        guard status.hasConflicts || (status.state != .normal && status.state != .bisecting) else {
            conflictStore.removeDrafts(repository: id)
            return nil
        }
        guard let sides = try? await repository.conflictSides(branch: status.head.branch) else { return conflicts }
        async let settled = repository.settledConflicts()
        async let merged = repository.filesMergedByGit(sides)
        async let renames = repository.renameConflicts(status.entries, sides: sides)
        return ConflictOverview(sides: sides, settled: (try? await settled) ?? [:], mergedByGit: (try? await merged) ?? [],
                                renames: (try? await renames) ?? [])
    }

    /// The last keystrokes, which the composer saves half a second late.
    func saveDraft() {
        openedComposer?.saveNow()
    }

    func dismissOperationError() {
        operationError = nil
    }

    func dismissNotice() {
        notice = nil
    }

    // MARK: - Stashing and taking it back

    /// Exactly these files, their staged and unstaged changes alike.
    func stash(_ files: [String], message: String) async {
        var made: SelectedStash?
        await write("git stash push -- \(WorkingCopyModel.list(files))", logsSuccess: true) { [repository] in
            let stash = try await settingStagedAside { try await repository.stashSelected(Set(files), message: message, journal: $0) }
            made = stash
            return OperationOutput(stdout: stash.oid)
        }
        if let made { notice = .stashed(made) }
    }

    /// Lines of an unstaged diff, or the whole hunk with `lines` nil.
    func stash(lines: Set<Int>?, hunk: Int, of file: DiffFile, message: String) async {
        var made: LineStash?
        let place = lines.map { "\($0.count) lines" } ?? "hunk \(hunk + 1)"
        await write("git stash store; git apply --reverse (\(file.path), \(place))", logsSuccess: true) { [repository] in
            let stash = try await repository.stashLines(of: file, hunk: hunk, lines: lines, message: message)
            made = stash
            return OperationOutput(stdout: stash.oid)
        }
        if let made { notice = .stashedLines(made) }
    }

    func drop(_ stash: Stash) async {
        let dropped = await write("git stash drop \(stash.ref)", logsSuccess: true) { [repository] in try await repository.stashDrop(stash) }
        if dropped { notice = .dropped(stash) }
    }

    /// "Undo" or "Put Back". It can be tried again when it fails, say because
    /// one of the files was edited meanwhile.
    func undoNotice() async {
        guard let undone = notice else { return }
        let succeeded = switch undone {
        case .stashed(let stash):
            await write("git stash pop \(stash.oid.prefix(7))", logsSuccess: true) { [repository] in
                try await settingStagedAside { try await repository.undoStash(stash, journal: $0) }
                return OperationOutput()
            }
        case .stashedLines(let stash):
            await write("git apply; git stash drop \(stash.oid.prefix(7))", logsSuccess: true) { [repository] in
                try await repository.undoStash(stash)
                return OperationOutput()
            }
        case .dropped(let stash):
            await write("git stash store \(stash.oid.prefix(7))", logsSuccess: true) { [repository] in
                try await repository.stashStore(stash)
                return OperationOutput()
            }
        }
        if !succeeded, operationError as? StashError != .stashNotFound { notice = undone }
    }

    /// For a write that moves other files' staged changes out of the way for
    /// a moment: no status read meanwhile is shown.
    private func settingStagedAside<T>(_ body: (_ journal: URL) async throws -> T) async throws -> T {
        stashing.running += 1
        defer { stashing = (stashing.running - 1, stashing.finished + 1) }
        return try await body(conflictStore.stagingJournal(repository: id))
    }

    /// - Parameters:
    ///   - setUpstream: for a push, the branch to publish when it has no
    ///     upstream yet.
    ///   - interactive: the user asked for it, so a missing account opens
    ///     the Sign In sheet. Fetch All, Pull All, Push All and the
    ///     automatic fetch only leave the banner, with its "Sign In…".
    ///   - pullMode: for a pull, the one chosen in Settings unless Pull All
    ///     asks for fast-forward only.
    /// - Returns: whether it ran and succeeded, before any sign-in; false
    ///   too when another remote operation was running.
    @discardableResult
    func run(_ operation: RemoteOperation, setUpstream: String? = nil, interactive: Bool = true,
             pullMode: PullMode = AppSettings.pullMode) async -> Bool {
        guard runningOperation == nil else { return false }
        runningOperation = operation
        let succeeded = await write(operation.command, logsSuccess: true, keepsNotice: operation == .fetch) { [repository] in
            switch operation {
            case .fetch: try await repository.fetch()
            case .pull: try await repository.pull(mode: pullMode)
            case .push: try await repository.push(setUpstream: setUpstream)
            }
        }
        runningOperation = nil
        failedForAccount = (operationError as? GitCommandError)?.needsSignIn == true ? (operation, setUpstream) : nil
        if interactive { await askToSignIn() }
        return succeeded
    }

    /// Opens the Sign In sheet for the operation that failed for want of an
    /// account; signed in, it runs again. Nothing happens for other errors.
    func askToSignIn() async {
        guard pendingSignIn == nil, let failed = failedForAccount, let error = operationError, let signIn else { return }
        pendingSignIn = await signIn.request(for: error, in: record.url) { [weak self] in
            guard let self else { return nil }
            await run(failed.operation, setUpstream: failed.setUpstream, interactive: false)
            return operationError
        }
    }

    var nextSteps: [NextStep] { status?.nextSteps(hasRemote: hasRemote) ?? [] }

    /// The group it is listed in; nil until its status is first read. A
    /// repository that can't be read, or whose last operation failed, needs
    /// the user whatever its status says.
    var attention: Attention? {
        if refreshError != nil || operationError != nil { return .needsYou }
        return status.map { Attention(status: $0, hasRemote: hasRemote) }
    }

    /// What Pull All takes: a branch that only has to catch up with its
    /// upstream, with nothing half done.
    var canFastForward: Bool {
        guard let status else { return false }
        return status.head.upstream != nil && status.head.behind > 0 && status.head.ahead == 0
            && status.state == .normal && !status.hasConflicts
    }

    /// What Push All takes: commits the upstream doesn't have, and none it
    /// has that are missing here, with nothing half done. A push goes to the
    /// branch of the same name on origin, so one that follows another branch
    /// is left out.
    var canPush: Bool {
        guard let status, let branch = status.head.branch else { return false }
        return status.head.upstream == "origin/\(branch)" && status.head.ahead > 0 && status.head.behind == 0
            && status.state == .normal && !status.hasConflicts
    }

    /// Its status read anew, once no remote operation runs on it: most often
    /// the automatic fetch, which may also start during the read.
    func settle() async {
        repeat {
            while runningOperation != nil || isRefreshing, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            await refresh()
        } while runningOperation != nil && !Task.isCancelled
    }

    /// How old a fetch can be before the repository on screen fetches again.
    static let staleFetch: TimeInterval = 5 * 60

    /// Fetched in the background if its branch has an upstream and neither a
    /// fetch, from here or anywhere else, nor a try at one came within `age`
    /// (5 minutes for the repository on screen, the Settings interval for
    /// the automatic fetch), so the counts to pull and push are worth
    /// reading. Never asks to sign in.
    func fetchIfStale(olderThan age: TimeInterval = staleFetch) async {
        guard status?.head.upstream != nil, runningOperation == nil else { return }
        let last = [lastFetch, lastFetchAttempt].compactMap { $0 }.max()
        guard last.map({ Date.now.timeIntervalSince($0) > age }) ?? true else { return }
        lastFetchAttempt = .now
        await run(.fetch, interactive: false)
    }

    /// Push, asking first when the branch was never published.
    func push() async {
        if let head = status?.head, head.upstream == nil, let branch = head.branch, !head.isUnborn {
            pendingPublish = branch
            return
        }
        await run(.push)
    }

    /// Throws the merge, rebase or other operation half done away.
    func abortInProgress() async {
        let command = "git " + (status?.state.abortArguments ?? []).joined(separator: " ")
        await write(command, logsSuccess: true) { [repository] in try await repository.abortInProgress() }
    }

    /// Replays the rest of a rebase. Stopping at the next commit's conflicts
    /// is how it goes on, not a failure.
    func continueInProgress() async {
        let command = "git " + (status?.state.continueArguments ?? []).joined(separator: " ")
        await write(command, logsSuccess: true) { [repository] in try await repository.continueInProgress() }
        if (operationError as? GitCommandError)?.kind == .conflict, status?.hasConflicts == true { operationError = nil }
        if let next = status?.entries.first(where: \.isConflict) { workingCopy.selection = [.init(area: .conflicted, path: next.path)] }
    }

    /// Back to the conflict a file had, with the choices made for it. The
    /// file as it is now is kept, unless it is just as the app settled it.
    func reopenConflict(_ path: String) async {
        guard let stages = conflicts?.settled[path] else { return }
        var draft = conflictStore.draft(path, stages, repository: id) ?? .init()
        var copy: String?
        let settled = draft.settled
        await write("git checkout -m -- \(path)", logsSuccess: true) { [repository] in
            let output = try await repository.reopenConflict(path, stages: stages) {
                try await MainActor.run {
                    if let settled, ConflictStore.digest(of: self.record.url.appendingPathComponent(path)) == settled { return }
                    copy = try self.keepCopy(of: path)
                }
            }
            return OperationOutput(stdout: [output.stdout, copy ?? ""].filter { !$0.isEmpty }.joined(separator: "\n"), stderr: output.stderr)
        }
        guard status?.entries.first(where: { $0.path == path })?.conflict == stages else { return }
        draft.settled = nil
        draft.reopened = ConflictStore.digest(of: record.url.appendingPathComponent(path))
        conflictStore.save(draft, path, stages, repository: id)
        tab = .workingCopy
        workingCopy.selection = [.init(area: .conflicted, path: path)]
    }

    /// Before a file is replaced by a version that doesn't have what is in it.
    /// - Returns: what the log says about it; nil when there is no file.
    func keepCopy(of path: String) throws -> String? {
        try conflictStore.backUp(path, in: record.url, repository: id).map {
            String(localized: "A copy of the file was kept before it was replaced.", bundle: AppLocale.bundle) + " " + $0.path
        }
    }

    /// Runs one write, then refreshes; the watcher stays quiet meanwhile,
    /// since that refresh shows the result. A failure goes to
    /// the log and the banner; a success only goes to the log when its
    /// output matters (`logsSuccess`: commit hooks, push, discards).
    /// `keepsNotice`: for a fetch, which runs by itself and changes no file.
    /// - Returns: whether it succeeded.
    @discardableResult
    func write(_ command: String, logsSuccess: Bool = false, keepsNotice: Bool = false, _ body: () async throws -> OperationOutput) async -> Bool {
        writesInFlight += 1
        if !keepsNotice { notice = nil }
        let started = Date()
        let entry = logsSuccess ? log.start(repository: record.name, command: command) : nil
        var succeeded = false
        do {
            let output = try await body()
            if let entry { log.finish(entry, output: output) }
            operationError = nil
            succeeded = true
        } catch {
            log.fail(entry ?? log.start(repository: record.name, command: command, started: started), error: error)
            operationError = error
        }
        writesInFlight -= 1
        await refresh()
        return succeeded
    }

    // MARK: - Watching the folder

    /// Refreshes on changes made outside the app while this repository is
    /// on screen, until the calling task is cancelled.
    func watchFileSystem() async {
        guard let gitDirectory = try? await repository.gitDirectory() else { return }
        let ignored = (try? await repository.ignoredDirectories()) ?? []
        watchFilter = WatchFilter(root: record.path, gitDirectory: gitDirectory.path, ignoredDirectories: ignored)
        // A linked work tree keeps its git directory elsewhere; watch that too.
        let inside = gitDirectory.path.hasPrefix(record.path + "/")
        for await batch in RepositoryWatcher.events(paths: inside ? [record.path] : [record.path, gitDirectory.path]) {
            if watchFilter?.isRelevant(batch) == true { scheduleWatchRefresh() }
        }
        watchRefresh?.cancel()
        watchRefresh = nil
        watchFilter = nil
    }

    /// 0.4 s after the first change, so an editor's save (temp file,
    /// rename) is read once, and at most once a second during a storm.
    /// Also called by the list's watch over every git directory, so a
    /// repository not on screen follows a fetch or commit made elsewhere.
    func scheduleWatchRefresh() {
        guard watchRefresh == nil else { return }
        let delay = max(.milliseconds(400), lastWatchRefresh + .seconds(1) - .now)
        watchRefresh = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            watchRefresh = nil
            // A write running now refreshes when it ends.
            guard writesInFlight == 0 else { return }
            lastWatchRefresh = .now
            await refresh()
            // A build may have just made a new ignored folder. Only the
            // repository on screen watches its work tree.
            if watchFilter != nil, let ignored = try? await repository.ignoredDirectories() {
                watchFilter?.update(ignoredDirectories: ignored)
            }
        }
    }
}
