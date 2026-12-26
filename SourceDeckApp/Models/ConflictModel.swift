import SourceDeckCore
import Foundation
import Observation

/// What the operation in progress is, seen from its conflicts. Read with
/// the status while there is one.
struct ConflictOverview: Equatable {
    let sides: ConflictSides
    /// Settled since it began, which can be opened again.
    var settled: [String: ConflictStages] = [:]
    /// Changed on both sides and put together by git alone.
    var mergedByGit: Set<String> = []
    var renames: [RenameConflict] = []
}

/// One conflicted file: its versions, the choice made for each conflict, and
/// the write once none is left. Nothing in the repository changes before
/// that; the choices are kept as a draft meanwhile.
@MainActor
@Observable
final class ConflictModel {
    let path: String
    let stages: ConflictStages
    /// Whose work each side is. A fetch may give the other one a new name.
    var sides: ConflictSides
    let content: ConflictContent
    /// The file has two new names; the conflict is over which.
    let rename: RenameConflict?
    /// What the side that didn't delete the file changed in it.
    let change: DiffFile?

    private(set) var choices: [Int: ConflictChoice] = [:]
    /// The conflict the keyboard acts on.
    var current = 0
    /// The conflict being edited by hand, and its text so far.
    var editing: (region: Int, text: String)?
    /// The file on disk isn't what git left there.
    private(set) var isEditedOnDisk = false
    private(set) var hasMarkersOnDisk = true
    private(set) var isMissingOnDisk = false
    /// Another tool changed the conflict while choices were being made.
    var changedOutside = false
    private(set) var isSaving = false
    /// The result has lines like git's markers in it: asked about first.
    var confirmsMarkers = false
    /// The file on disk still has markers: asked about before it is used.
    var confirmsFileAsItIs = false
    /// There is no file on disk: using it as it is deletes it.
    var confirmsDeletion = false

    @ObservationIgnored unowned let model: RepositoryModel
    /// The window's, so ⌘Z takes back a choice. It doesn't keep the conflict
    /// alive, so the view drops its steps when it goes (`forgetUndo`).
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored private var reopened: String?
    /// For the log: where the files replaced by a write went.
    @ObservationIgnored private var copies: [String] = []
    @ObservationIgnored private let fingerprint: String

    private var store: ConflictStore { model.conflictStore }

    init(model: RepositoryModel, path: String, stages: ConflictStages, sides: ConflictSides, rename: RenameConflict?) async throws {
        self.model = model
        self.path = path
        self.stages = stages
        self.sides = sides
        self.rename = rename
        let repository = model.repository
        content = rename == nil ? try await repository.conflictContent(path: path, stages: stages)
            : .whole(WholeFileConflict(reason: .renamed, sizes: [:]))
        var change: DiffFile?
        if case .whole(let whole) = content, case .deleted = whole.reason, let base = stages.base, let side = stages.ours ?? stages.theirs {
            change = try await repository.conflictDiff(from: base, to: side, path: path)
        }
        self.change = change
        if case .text(let text) = content {
            fingerprint = ConflictStore.digest(text.regions.reduce(into: Data()) { $0 += $1.ours + [0] + $1.theirs + [0] })
        } else {
            fingerprint = ""
        }
        if let draft = model.conflictStore.draft(path, stages, repository: model.id) {
            if draft.conflicts == fingerprint { choices = draft.choices }
            reopened = draft.reopened
        }
        current = unsettled.first ?? 0
        await readDisk()
    }

    var text: ConflictText? {
        if case .text(let text) = content { text } else { nil }
    }

    /// The conflicts with no choice yet, in order.
    var unsettled: [Int] { text?.regions.indices.filter { choices[$0] == nil } ?? [] }

    /// Those both changes fit together in.
    var simple: [Int] { unsettled.filter { text?.regions[$0].combined != nil } }

    /// Every conflict of the text has a choice, and none is being typed.
    var isSettled: Bool { text != nil && unsettled.isEmpty && editing == nil }

    /// Whether the file on disk is still what git left, read again after
    /// every refresh.
    func readDisk() async {
        guard rename == nil else { return }
        let (repository, root) = (model.repository, model.record.url)
        var isEdited = (try? await repository.fileOnDisk(path)) == .edited
        if isEdited, let reopened, ConflictStore.digest(of: root.appendingPathComponent(path)) == reopened { isEdited = false }
        let isMissing = isEdited && !Self.exists(root.appendingPathComponent(path))
        let hasMarkers = isEdited ? (try? await repository.hasConflictMarkers(path)) ?? true : true
        if isEditedOnDisk != isEdited { isEditedOnDisk = isEdited }
        if hasMarkersOnDisk != hasMarkers { hasMarkersOnDisk = hasMarkers }
        if isMissingOnDisk != isMissing { isMissingOnDisk = isMissing }
    }

    /// Also for a link to nowhere.
    private static func exists(_ file: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: file.path)) != nil
    }

    // MARK: - Choosing

    func choose(_ choice: ConflictChoice, for region: Int) {
        var new = choices
        new[region] = choice
        set(new)
    }

    /// Back to no choice.
    func clear(_ region: Int) {
        var new = choices
        new[region] = nil
        set(new)
        current = region
    }

    /// The same side for every conflict still open.
    func settleRest(_ choice: ConflictChoice) {
        set(choices.merging(unsettled.map { ($0, choice) }) { old, _ in old })
    }

    /// Both changes, wherever they fit together.
    func settleSimple() {
        set(choices.merging(simple.map { ($0, .combined) }) { old, _ in old })
    }

    /// From the keyboard: the current conflict, then on to the next open one.
    func chooseCurrent(_ choice: ConflictChoice) {
        guard let region = text?.regions[safe: current], editing == nil else { return }
        if choice == .combined, region.combined == nil { return }
        choose(choice, for: current)
        move(1)
    }

    /// To the next open conflict, or the one before, going round at the end.
    func move(_ step: Int) {
        let open = unsettled
        guard let first = open.first, let last = open.last else { return }
        current = step > 0 ? open.first { $0 > current } ?? first : open.last { $0 < current } ?? last
    }

    func edit(_ region: Int) {
        guard let text, text.regions[region].isEditable else { return }
        current = region
        editing = (region, text.regions[region].editableText(for: choices[region]))
    }

    func finishEditing() {
        guard let editing else { return }
        self.editing = nil
        choose(.edited(editing.text), for: editing.region)
    }

    private func set(_ new: [Int: ConflictChoice]) {
        let old = choices
        guard new != old else { return }
        undoManager?.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.set(old) }
        }
        choices = new
        saveDraft()
    }

    func forgetUndo() {
        undoManager?.removeAllActions(withTarget: self)
    }

    private func saveDraft() {
        store.save(.init(choices: choices, conflicts: fingerprint, reopened: reopened), path, stages, repository: model.id)
    }

    // MARK: - Writing

    /// The settled file, staged.
    func save(despiteMarkers: Bool = false) async {
        guard isSettled, let text, let result = text.result(choices) else { return }
        if !despiteMarkers, text.leavesMarkers(choices) {
            confirmsMarkers = true
            return
        }
        await write(text.regions.count) { [stages, path, repository = model.repository] in
            try await repository.settleConflict(path: path, stages: stages, contents: result, beforeReplacing: $0)
        }
    }

    /// One version of the whole file, with its deletion if it was deleted.
    func keep(_ stage: ConflictStage) async {
        await write { [stages, path, repository = model.repository] in
            try await repository.settleConflict(path: path, stages: stages, keeping: stage, beforeReplacing: $0)
        }
    }

    /// This Mac's under the file's name, the other next to it.
    func keepBoth() async {
        await write { [stages, sides, path, repository = model.repository] in
            try await repository.settleConflict(path: path, stages: stages, keeping: sides.mine, other: sides.other, beforeReplacing: $0)
        }
    }

    /// One of the two new names, or both when nil.
    func keepName(_ stage: ConflictStage?) async {
        guard let rename else { return }
        await write { [sides, repository = model.repository] in
            try await repository.settleRename(rename, sides: sides, keeping: stage, beforeReplacing: $0)
        }
    }

    /// The file as another program left it; asks first while it has markers,
    /// or when there is none.
    func useFileAsItIs(confirmed: Bool = false) async {
        let model = model
        defer { withExtendedLifetime(model) {} }
        if !confirmed, !Self.exists(model.record.url.appendingPathComponent(path)) {
            confirmsDeletion = true
            return
        }
        if !confirmed, (try? await model.repository.hasConflictMarkers(path)) != false {
            confirmsFileAsItIs = true
            return
        }
        await write(replaces: false) { [path, repository = model.repository] _ in try await repository.markSettled(path) }
    }

    /// Every write: a file edited elsewhere is copied away first, and the log
    /// says which version went in, so it can be found again.
    private func write(_ count: Int? = nil, replaces: Bool = true,
                       _ body: @escaping (@escaping GitRepository.BeforeReplacing) async throws -> OperationOutput) async {
        guard !isSaving else { return }
        // Held until the end: the repository can be removed meanwhile.
        let model = model
        isSaving = true
        defer { isSaving = false }
        let command = count.map { String(localized: "Settle \(path) (conflicts: \($0))", bundle: AppLocale.bundle) }
            ?? String(localized: "Settle \(path)", bundle: AppLocale.bundle)
        copies = []
        let succeeded = await model.write(command, logsSuccess: true) {
            let output = try await body { try await self.keepCopies() }
            return OperationOutput(stdout: ([output.stdout] + copies).filter { !$0.isEmpty }.joined(separator: "\n"), stderr: output.stderr)
        }
        if succeeded {
            if replaces, rename == nil {
                var draft = store.draft(path, stages, repository: model.id) ?? .init()
                draft.settled = ConflictStore.digest(of: model.record.url.appendingPathComponent(path))
                store.save(draft, path, stages, repository: model.id)
            }
            forgetUndo()
            model.workingCopy.didSettle(self)
        }
    }

    /// Of the files that aren't as git, or the app, left them.
    private func keepCopies() async throws {
        for path in rename?.paths ?? [path] where try await model.repository.fileOnDisk(path) != .untouched {
            if let reopened, ConflictStore.digest(of: model.record.url.appendingPathComponent(path)) == reopened { continue }
            if let copy = try model.keepCopy(of: path) { copies.append(copy) }
        }
    }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
