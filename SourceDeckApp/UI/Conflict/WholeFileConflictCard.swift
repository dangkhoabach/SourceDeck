import SourceDeckCore
import SwiftUI

/// A conflict that isn't in the lines: a file deleted, renamed or replaced
/// on one side, or one git can't merge as text. One version of the whole
/// file or the other, staged right away.
struct WholeFileConflictCard: View {
    let conflict: ConflictModel

    var body: some View {
        if case .whole(let whole) = conflict.content {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 14) {
                    Label { explanation(whole.reason).foregroundStyle(Theme.text) } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
                    }
                    .font(.system(size: 13))
                    choices(whole)
                }
                .disabled(conflict.isSaving)
                .padding(16)
                if let change = conflict.change, !change.hunks.isEmpty {
                    Text("What it changed").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.mutedText)
                        .padding(.horizontal, 16).padding(.bottom, 6)
                    DiffFileView(file: change, root: conflict.model.record.url, actions: nil)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func explanation(_ reason: WholeFileConflict.Reason) -> Text {
        switch reason {
        case .renamed: Text("“\(conflict.rename?.base ?? "")” got a new name on both sides, not the same one.")
        case .binary: Text("This file isn't text git can merge line by line. Choose one version.")
        case .tooLarge: Text("This file is over 50 MB. Choose one version, or settle it in an editor.")
        case .link: Text("This is a link, and each side points it somewhere else. Choose one.")
        case .mode: Text("Both sides added the same file, but only one made it executable.")
        case .deleted: Text("One side deleted this file, the other changed it.")
        case .single: Text("Only one side has a file here: the other has a folder or something else in its place, so git moved this one aside.")
        case .submodule: Text("Both sides moved this submodule to another commit. Check out the right one in Terminal, then use it as it is.")
        }
    }

    @ViewBuilder
    private func choices(_ whole: WholeFileConflict) -> some View {
        let sides = conflict.sides
        switch whole.reason {
        case .renamed:
            tiles {
                ForEach([sides.other, sides.mine], id: \.self) { stage in
                    tile(stage, name: (stage == .ours ? conflict.rename?.ours : conflict.rename?.theirs) ?? "", button: "Keep This Name") {
                        await conflict.keepName(stage)
                    }
                }
            }
            Button("Keep Both Files") { Task { await conflict.keepName(nil) } }.glassButton().buttonBorderShape(.capsule)
        case .binary, .tooLarge, .link, .mode:
            tiles {
                ForEach([sides.other, sides.mine], id: \.self) { stage in
                    tile(stage, name: detail(stage, whole), button: "Use This One") { await conflict.keep(stage) }
                }
            }
            if whole.reason == .binary || whole.reason == .tooLarge {
                Button("Keep Both Files") { Task { await conflict.keepBoth() } }.glassButton().buttonBorderShape(.capsule)
                    .help("The other side's is saved next to it, with “(other)” in its name")
            }
        case .deleted(let deleter):
            tiles {
                ForEach([sides.other, sides.mine], id: \.self) { stage in
                    if stage == deleter {
                        tile(stage, name: String(localized: "Deleted it", bundle: AppLocale.bundle), button: "Delete the File") { await conflict.keep(stage) }
                    } else {
                        tile(stage, name: detail(stage, whole), button: "Keep the File") { await conflict.keep(stage) }
                    }
                }
            }
        case .single(let stage):
            HStack(spacing: 8) {
                Button("Keep the File") { Task { await conflict.keep(stage) } }
                Button("Delete the File") { Task { await conflict.keep(stage == .ours ? .theirs : .ours) } }
            }
            .glassButton()
            .buttonBorderShape(.capsule)
        case .submodule:
            Button("Use It as It Is") { Task { await conflict.useFileAsItIs(confirmed: true) } }.glassButton().buttonBorderShape(.capsule)
        }
    }

    /// "48 KB", and whether that side changed it at all.
    private func detail(_ stage: ConflictStage, _ whole: WholeFileConflict) -> String {
        if whole.reason == .mode {
            return conflict.stages[stage]?.isExecutable == true ? String(localized: "Executable", bundle: AppLocale.bundle)
                : String(localized: "Not executable", bundle: AppLocale.bundle)
        }
        let size = Int64(whole.sizes[stage] ?? 0).formatted(.byteCount(style: .file).locale(AppLocale.current.locale))
        return conflict.stages.base.map { conflict.stages[stage]?.oid == $0.oid } == true
            ? String(localized: "\(size), not changed", bundle: AppLocale.bundle) : size
    }

    /// Next to each other, or under when there is no room.
    private func tiles(@ViewBuilder _ content: () -> some View) -> some View {
        let content = content()
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) { content }
            VStack(spacing: 12) { content }
        }
    }

    private func tile(_ stage: ConflictStage, name: String, button: LocalizedStringKey, action: @escaping () async -> Void) -> some View {
        let label = ConflictSideLabel(stage, conflict.sides)
        return VStack(alignment: .leading, spacing: 10) {
            ConflictSideTitle(stage: stage, sides: conflict.sides)
            Text(verbatim: name).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Button { Task { await action() } } label: {
                Text(button).fontWeight(.semibold).foregroundStyle(label.color).frame(maxWidth: .infinity)
            }
            .glassButton()
            .buttonBorderShape(.capsule)
        }
        .padding(14)
        .frame(minWidth: 200, maxWidth: .infinity, alignment: .topLeading)
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(label.color.opacity(0.35)))
        .accessibilityElement(children: .contain)
    }
}
