import AppKit
import SourceDeckCore
import Foundation
import Observation

/// History of one repository: commits newest first, 200 at a
/// time, searched by message, author or path through git itself, or the
/// history of one file; the selected commit's files and the diff of one of
/// them; any branch's history, or every branch's, drawn as a graph, with
/// the upstream's commits a pull would bring above the current branch's;
/// reverting, cherry-picking or checking out a commit and resetting the
/// branch to one.
@MainActor
@Observable
final class HistoryModel {
    enum SearchScope: Hashable, CaseIterable {
        case message, author, path
    }

    /// Whose history the list shows.
    enum Revision: Hashable {
        case head
        case branch(String)
        /// Every local and remote branch and tag, and HEAD.
        case allBranches
    }

    unowned let model: RepositoryModel
    private(set) var commits: [Commit] = []
    /// Each commit's row of the graph, by SHA; empty while searching or in
    /// a file's history, where the list leaves commits out.
    private(set) var graph: [String: CommitGraph.Row] = [:]
    /// The widest row, so every row's graph takes the same width.
    private(set) var graphWidth = 0
    /// The upstream's commits HEAD doesn't have yet, listed with HEAD's
    /// once a fetch has brought them.
    private(set) var incoming: Set<String> = []
    /// Of the listed commits that carry one; "unread" until it is checked.
    private(set) var signatures: [String: CommitSignature] = [:]
    /// The key "Trust This Key…" was asked for, while its question is up.
    var pendingTrust: Signer?
    private(set) var isLoading = false
    private(set) var reachedEnd = false
    private(set) var loadError: Error?
    var search = ""
    var scope: SearchScope = .message
    var selection: String?
    private(set) var files: [CommitFileChange] = []
    /// Over all of `files`; nil when it couldn't be read.
    private(set) var lineCounts: LineCounts?
    var selectedFile: String?
    /// Folders closed in the tree layout; kept from one commit to the next.
    var collapsedFolders: Set<String> = []
    private(set) var fileDiff: DiffFile?
    /// The commit `files` belong to, and the commit and file `fileDiff`
    /// shows: until they match the selection, it is being read.
    private(set) var filesCommit: String?
    private(set) var fileDiffKey: String?
    /// The file whose history the list shows instead of every commit,
    /// followed through renames.
    private(set) var filePath: String?
    var revision: Revision = .head
    /// The commit Reset… was asked for, while its sheet is up.
    var pendingReset: Commit?
    /// Create Branch Here… and Create Tag Here…, while their alerts are up.
    var pendingBranch: Commit?
    var pendingTag: Commit?
    /// A checkout waiting on uncommitted changes: stash them first, or cancel.
    var pendingCheckout: Commit?
    /// Selected once a load brings it in (from Blame).
    @ObservationIgnored private var pendingSelection: String?
    /// The file as each commit of `filePath`'s history changed it: its name then.
    @ObservationIgnored private var fileChanges: [String: CommitFileChange] = [:]
    /// The commits already looked at for a signature, most of them without.
    @ObservationIgnored private var lookedAt: Set<String> = []
    @ObservationIgnored private var checkedWith: TrustedList?
    @ObservationIgnored private var generation = 0
    /// What `commits` were read for; nil until the first read, and once
    /// another branch's or file's are asked for.
    private var loadedQuery: Query?

    static let pageSize = 200

    /// Who signed a commit, as it says itself.
    struct Signer: Equatable {
        let key: SigningKey
        let email: String
    }

    /// Checked at once, and by how many processes: ssh-keygen runs for each
    /// commit, about 10 ms.
    static let signatureBatch = 20
    private static let signatureProcesses = 2
    /// Kept for commits no longer listed, up to so many in all.
    private static let signatureLimit = 5000

    /// What the list was read for; a change reads it from the top again.
    struct Query: Equatable {
        let search: String
        let scope: SearchScope
        let file: String?
        let revision: Revision
    }

    init(model: RepositoryModel) {
        self.model = model
    }

    private var query: Query {
        Query(search: search.trimmingCharacters(in: .whitespaces), scope: scope, file: filePath, revision: revision)
    }

    /// Nothing to show, and what is asked for isn't read yet: an empty list
    /// means nothing until then, not none.
    var isLoadingList: Bool { commits.isEmpty && loadedQuery != query }

    var selectedCommit: Commit? {
        commits.first { $0.oid == selection }
    }

    /// The first page again, as many commits as were shown (after a commit,
    /// a fetch or a new search). A new search waits for typing to pause.
    func reload() async {
        let query = query
        // Another branch or file: the old list would pass for it meanwhile.
        if let loadedQuery, loadedQuery.file != query.file || loadedQuery.revision != query.revision {
            commits = []
            reachedEnd = false
            self.loadedQuery = nil
        }
        if let loadedQuery, loadedQuery.search != query.search {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
        }
        let count = loadedQuery == query ? max(commits.count, Self.pageSize) : Self.pageSize
        await load(query, skip: 0, limit: count)
    }

    /// When the end of the list comes on screen.
    func loadMore() async {
        guard !isLoading, !reachedEnd, let loadedQuery else { return }
        await load(loadedQuery, skip: commits.count, limit: Self.pageSize)
    }

    private func load(_ query: Query, skip: Int, limit: Int) async {
        generation += 1
        let current = generation
        isLoading = true
        defer { if current == generation { isLoading = false } }
        do {
            let text = query.search.isEmpty ? nil : query.search
            let page: [Commit]
            var changes: [String: CommitFileChange] = [:]
            // A file's history is HEAD's when every branch is shown.
            let branch = if case .branch(let name) = query.revision { name } else { "HEAD" }
            // Behind its upstream, the current branch's list shows what a pull brings.
            let upstream = query.file == nil && query.revision == .head && (model.status?.head.behind ?? 0) > 0
            let incoming = upstream ? try await model.repository.incomingCommits() : []
            if let file = query.file {
                let revisions = try await model.repository.fileHistory(path: file, revision: branch, limit: limit, skip: skip)
                page = revisions.map(\.commit)
                for revision in revisions { changes[revision.id] = revision.file }
            } else {
                page = try await model.repository.log(revision: branch, allBranches: query.revision == .allBranches,
                                                      includingUpstream: upstream, path: query.scope == .path ? text : nil,
                                                      grep: query.scope == .message ? text : nil,
                                                      author: query.scope == .author ? text : nil,
                                                      limit: limit, skip: skip)
            }
            guard current == generation else { return }
            fileChanges = skip == 0 ? changes : fileChanges.merging(changes) { $1 }
            commits = skip == 0 ? page : commits + page
            self.incoming = incoming
            let rows = query.file == nil && text == nil ? CommitGraph.layout(commits) : []
            graph = Dictionary(uniqueKeysWithValues: zip(commits.map(\.oid), rows))
            graphWidth = rows.map(\.width).max() ?? 0
            if let pendingSelection, commits.contains(where: { $0.oid == pendingSelection }) {
                selection = pendingSelection
                self.pendingSelection = nil
            }
            reachedEnd = page.count < limit
            loadedQuery = query
            loadError = nil
            if let selection, !commits.contains(where: { $0.oid == selection }) { self.selection = nil }
        } catch {
            guard current == generation else { return }
            loadError = error
        }
    }

    /// After the list is on screen: first which commits are signed, one quick
    /// process a page, then what each signature says, from the top. Stopped
    /// by leaving History, and taken up again there.
    func loadSignatures() async {
        let repository = model.repository
        if model.signing.status == nil { await model.signing.refresh() }
        let status = model.signing.status
        let list = repository.trustedList(status, appFile: model.trustedKeys.file)
        if list != checkedWith {
            checkedWith = list
            signatures = signatures.mapValues { CommitSignature(state: .unread, format: $0.format) }
        }
        let oids = commits.map(\.oid)
        let new = oids.filter { !lookedAt.contains($0) }
        if !new.isEmpty {
            guard let formats = try? await repository.signatureFormats(new), !Task.isCancelled else { return }
            if lookedAt.count + new.count > Self.signatureLimit {
                lookedAt.formIntersection(oids)
                signatures = signatures.filter { lookedAt.contains($0.key) }
            }
            lookedAt.formUnion(new)
            if !formats.isEmpty { signatures.merge(formats.mapValues { CommitSignature(state: .unread, format: $0) }) { $1 } }
        }
        let waiting = oids.filter { signatures[$0]?.state == .unread }
        var batches = stride(from: 0, to: waiting.count, by: Self.signatureBatch).map { Array(waiting[$0..<min($0 + Self.signatureBatch, waiting.count)]) }[...]
        let known = signatures.mapValues(\.format)
        await withTaskGroup(of: [String: CommitSignature]?.self) { group in
            func start() {
                guard let batch = batches.popFirst() else { return }
                let formats = batch.reduce(into: [:]) { $0[$1] = known[$1] }
                group.addTask {
                    do {
                        return try await repository.checkSignatures(formats, in: batch, with: list, status: status)
                    } catch {
                        return Task.isCancelled ? nil : formats.mapValues { CommitSignature(state: .uncheckable, format: $0) }
                    }
                }
            }
            for _ in 0..<Self.signatureProcesses { start() }
            for await checked in group {
                // The list of trusted keys may have changed meanwhile.
                guard let checked, !Task.isCancelled, checkedWith == list else { continue }
                signatures.merge(checked) { $1 }
                start()
            }
        }
    }

    /// Only the app's own list is written to, not one git is set up with.
    func canTrustKey(of commit: Commit) -> Bool {
        guard let signature = signatures[commit.oid], signature.format == .ssh, signature.state == .unknownKey else { return false }
        return model.signing.status?.allowedSignersFile == nil
    }

    func askToTrustKey(of commit: Commit) async {
        guard let signer = try? await model.repository.signer(of: commit.oid),
              signer.key.fingerprint == signatures[commit.oid]?.fingerprint else { return }
        pendingTrust = Signer(key: signer.key, email: signer.email)
    }

    /// The files of the selected commit; a merge against its first parent.
    func loadFiles() async {
        guard let oid = selection else {
            files = []
            lineCounts = nil
            filesCommit = nil
            selectedFile = nil
            return
        }
        async let counts = try? model.repository.commitLineCounts(oid)
        let loaded = (try? await model.repository.commitFiles(oid)) ?? []
        let lines = await counts
        guard !Task.isCancelled, selection == oid else { return }
        files = loaded
        lineCounts = lines
        filesCommit = oid
        // In a file's history, that file, by its name at this commit.
        if let path = fileChanges[oid]?.path, loaded.contains(where: { $0.path == path }) {
            selectedFile = path
        } else if let selectedFile, !loaded.contains(where: { $0.path == selectedFile }) {
            self.selectedFile = nil
        }
    }

    var isLoadingFiles: Bool { selection != nil && selection != filesCommit }
    var isLoadingFileDiff: Bool { selectedFile != nil && !isLoadingFiles && fileDiffKey != Self.diffKey(selection, selectedFile) }

    func loadFileDiff() async {
        guard let oid = selection, let path = selectedFile, let file = files.first(where: { $0.path == path }) else {
            fileDiff = nil
            fileDiffKey = nil
            return
        }
        let diff = try? await model.repository.diff(path: file.path, originalPath: file.originalPath, area: .commit(oid),
                                                    options: model.workingCopy.diffOptions)
        guard !Task.isCancelled else { return }
        fileDiff = diff
        fileDiffKey = Self.diffKey(oid, path)
    }

    private static func diffKey(_ commit: String?, _ path: String?) -> String {
        "\(commit ?? "")\u{0}\(path ?? "")"
    }

    /// Every commit that changed `path`, from a file's menu.
    func showHistory(of path: String) {
        filePath = path
        model.tab = .history
    }

    func showAllHistory() {
        filePath = nil
    }

    /// A line's commit from Blame, in the history of its file.
    func showCommit(_ oid: String, inHistoryOf path: String) {
        showHistory(of: path)
        if commits.contains(where: { $0.oid == oid }) {
            selection = oid
        } else {
            pendingSelection = oid
        }
    }

    /// The file as `commit` left it, in the working copy and not staged.
    /// Offered only while the file has no
    /// uncommitted change, so nothing of the user's is replaced.
    func restore(_ file: CommitFileChange, from commit: Commit) async {
        let repository = model.repository
        let restored = await model.write("git restore --source=\(commit.shortOID) --worktree -- \(file.path)", logsSuccess: true) {
            try await repository.restore(file.path, from: commit.oid)
        }
        if restored { model.tab = .workingCopy }
    }

    /// A read-only copy in the temp folder, opened with its app.
    func open(_ file: CommitFileChange, at commit: Commit) async {
        let repository = model.repository
        await model.write("git cat-file blob \(commit.shortOID):\(file.path)") {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SourceDeck/\(commit.shortOID)", isDirectory: true)
            let url = folder.appendingPathComponent((file.path as NSString).lastPathComponent)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: url)
            try await repository.fileContents(file.path, at: commit.oid).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
            NSWorkspace.shared.open(url)
            return OperationOutput()
        }
    }

    /// Saved wherever the user picks.
    func save(_ file: CommitFileChange, at commit: Commit) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (file.path as NSString).lastPathComponent
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let repository = model.repository
        await model.write("git cat-file blob \(commit.shortOID):\(file.path)") {
            try await repository.fileContents(file.path, at: commit.oid).write(to: url)
            return OperationOutput()
        }
    }

    /// A branch's history, from its menu in Branches.
    func showHistory(of branch: Branch) {
        revision = branch.isHead ? .head : .branch(branch.name)
        filePath = nil
        model.tab = .history
    }

    /// Staged or modified tracked files would travel along or block the
    /// checkout, so the user is asked to stash them first, as for a branch.
    func requestCheckout(_ commit: Commit) async {
        if let status = model.status, status.stagedCount + status.unstagedCount > 0 {
            pendingCheckout = commit
            return
        }
        await checkout(commit)
    }

    func checkout(_ commit: Commit, stashingFirst: Bool = false) async {
        let repository = model.repository
        if stashingFirst {
            let stashed = await model.write("git stash push --include-untracked", logsSuccess: true) {
                try await repository.stashPush(message: "Before checking out \(commit.shortOID)")
            }
            guard stashed else { return }
        }
        await model.write("git switch --detach \(commit.shortOID)", logsSuccess: true) { try await repository.checkout(commit.oid) }
    }

    /// Committed by git with the commit's own message. A conflict stops
    /// as a cherry-pick in progress; the composer gets that message to
    /// finish it with once the conflicts are resolved.
    func cherryPick(_ commit: Commit) async {
        let repository = model.repository
        let picked = await model.write("git cherry-pick\(commit.isMerge ? " -m 1" : "") \(commit.shortOID)", logsSuccess: true) {
            try await repository.cherryPick(commit)
        }
        guard !picked, model.status?.state == .cherryPicking else { return }
        model.composer.use(commit.message)
        model.tab = .workingCopy
    }

    /// The opposite of `commit`, staged; the composer gets a message to
    /// finish in git-rule form. A conflict
    /// leaves a revert in progress, with its banner and Abort.
    func revert(_ commit: Commit) async {
        let repository = model.repository
        let reverted = await model.write("git revert --no-commit\(commit.isMerge ? " -m 1" : "") \(commit.shortOID)",
                                         logsSuccess: true) {
            try await repository.revert(commit)
        }
        guard reverted || model.status?.state == .reverting else { return }
        model.composer.use("+ Update +\n - Revert \(commit.shortOID): \(commit.title)")
        model.tab = .workingCopy
    }

    /// Moves the branch to `commit`. `.hard`
    /// stashes every change first, untracked files too, and doesn't reset
    /// when that fails. The log keeps where HEAD was.
    func reset(to commit: Commit, mode: ResetMode) async {
        let repository = model.repository
        if mode == .hard {
            let stashed = await model.write("git stash push --include-untracked", logsSuccess: true) {
                // Stored in the repository, so in English like its commits.
                try await repository.stashPush(message: "Before resetting to \(commit.shortOID)")
            }
            guard stashed else { return }
        }
        let previous = model.status?.head.oid.map { " (HEAD was \($0.prefix(7)))" } ?? ""
        await model.write("git reset --\(mode.rawValue) \(commit.shortOID)\(previous)", logsSuccess: true) {
            try await repository.reset(to: commit.oid, mode: mode)
        }
    }

    /// The commit's page on GitHub, when the remote is there.
    func webURL(of commit: Commit) -> URL? {
        model.gitHubURL?.appendingPathComponent("commit/\(commit.oid)")
    }
}
