import SourceDeckCore
import SwiftUI

/// Files and the commit message on the left, the selected file's diff or
/// conflicts on the right; a conflict can take the whole width.
struct WorkingCopyView: View {
    let model: RepositoryModel
    @AppStorage(AppSettings.showsCommitPreviewKey) private var showsPreview = false

    /// Anything that changes what the diff shows.
    private struct DiffTrigger: Equatable {
        let repository: String
        let refreshCount: Int
        let selection: Set<WorkingCopyModel.Row>
        let options: DiffOptions
    }

    var body: some View {
        let workingCopy = model.workingCopy
        let isExpanded = workingCopy.isConflictExpanded && workingCopy.openConflict != nil
        PaneSplit(size: 290...680, idealSize: 370, otherMinSize: 342, showsFirst: !isExpanded) {
            // The composer keeps its height, enough for the open preview; the
            // file list takes the rest.
            PaneSplit(.vertical, sizedPane: .second, size: (showsPreview ? 350 : 250)...640, idealSize: 320, otherMinSize: 180) {
                ChangeListView(workingCopy: workingCopy).card()
            } second: {
                CommitComposerView(composer: model.composer).card()
            }
        } second: {
            DiffView(workingCopy: workingCopy).card()
        }
        .padding([.horizontal, .bottom], 12)
        .task(id: DiffTrigger(repository: model.id, refreshCount: model.refreshCount, selection: workingCopy.selection, options: workingCopy.diffOptions)) {
            await workingCopy.loadDiff()
        }
        .task(id: [model.id, String(model.refreshCount)]) { await model.composer.checkAmend() }
        .task(id: [model.id, String(model.refreshCount)]) { await workingCopy.loadConflicts() }
        // Escape brings the list back, as it closes a full-screen view.
        .onExitCommand {
            if let conflict = workingCopy.openConflict, conflict.editing != nil { conflict.editing = nil } else { workingCopy.isConflictExpanded = false }
        }
    }
}
