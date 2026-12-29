import SourceDeckCore
import SwiftUI

/// The words around stashing chosen files: the menu item, the question for a
/// name, and why a file stays or nothing can be stashed.
enum StashText {
    static func menuTitle(_ plan: StashPlan) -> Text {
        plan.files.count == 1 ? Text("Stash “\(name(plan.files[0]))”…") : Text("Stash \(plan.files.count) Files…")
    }

    static func title(_ plan: StashPlan) -> Text {
        plan.files.count == 1 ? Text("Stash “\(name(plan.files[0]))”") : Text("Stash \(plan.files.count) Files")
    }

    /// Only what applies to these files.
    static func explanation(_ request: WorkingCopyModel.StashRequest) -> String {
        var lines = [request.plan.files.count == 1
            ? String(localized: "Only this file is put aside. Everything else stays as it is, staged or not.", bundle: AppLocale.bundle)
            : String(localized: "Only these files are put aside. Everything else stays as it is, staged or not.", bundle: AppLocale.bundle)]
        if request.hasBothParts {
            lines.append(String(localized: "Both the staged and the unstaged part of a file go into the stash.", bundle: AppLocale.bundle))
        }
        if request.hasStagedRename {
            lines.append(String(localized: "A staged rename comes back as a deleted file and a new file.", bundle: AppLocale.bundle))
        }
        let excluded = request.plan.excluded
        if !excluded.isEmpty {
            let more = excluded.count > 3 ? " (+\(excluded.count - 3))" : ""
            lines.append(String(localized: "Left out: \(excluded.prefix(3).map(reason).joined(separator: "; ") + more).", bundle: AppLocale.bundle))
        }
        return lines.joined(separator: "\n\n")
    }

    /// Short, for between brackets, and with what to do about it.
    static func reason(_ error: Error) -> String {
        switch error {
        case StashPlan.Block.conflicts: String(localized: "resolve the conflicts first", bundle: AppLocale.bundle)
        case StashPlan.Block.noCommit: String(localized: "make a first commit first", bundle: AppLocale.bundle)
        case StashPlan.Block.intentToAdd(let path):
            String(localized: "stage or unstage “\(name(path))” first", bundle: AppLocale.bundle)
        case StashPlan.Block.fileAndFolder(let path):
            String(localized: "commit or discard “\(name(path))” first: it is a file and a folder", bundle: AppLocale.bundle)
        case StashPlan.Block.nothingToStash(let excluded?): reason(excluded)
        default: String(localized: "no changes", bundle: AppLocale.bundle)
        }
    }

    static func reason(_ excluded: StashPlan.Excluded) -> String {
        let name = name(excluded.path)
        return switch excluded.reason {
        case .submodule: String(localized: "“\(name)” is a submodule", bundle: AppLocale.bundle)
        case .nestedRepository: String(localized: "“\(name)” is a repository of its own", bundle: AppLocale.bundle)
        case .stillOnDisk: String(localized: "“\(name)” was removed or renamed in git but is still on disk", bundle: AppLocale.bundle)
        case .deletedAfterStaging: String(localized: "“\(name)” was staged and then deleted", bundle: AppLocale.bundle)
        }
    }

    private static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
}

/// Something was just done, and one click takes it back: the place and shape
/// of the error banner, in neutral colours.
struct NoticeStrip: View {
    let notice: RepositoryModel.Notice
    let undo: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(Theme.mutedText)
            text.foregroundStyle(Theme.text).lineLimit(2).truncationMode(.middle)
            Spacer(minLength: 0)
            Button(action: undo) {
                switch notice {
                case .stashed, .stashedLines: Text("Undo")
                case .dropped: Text("Put Back")
                }
            }
            .glassButton()
            .buttonBorderShape(.capsule)
            .fixedSize()
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Dismiss")
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .background(Theme.strip, in: RoundedRectangle(cornerRadius: 12))
    }

    private var icon: String {
        switch notice {
        case .stashed, .stashedLines: "tray.and.arrow.down"
        case .dropped: "trash"
        }
    }

    private var text: Text {
        switch notice {
        case .stashed(let stash):
            stash.plan.files.count == 1 ? Text("1 file is in the stash “\(stash.name)”.")
                : Text("\(stash.plan.files.count) files are in the stash “\(stash.name)”.")
        case .stashedLines(let stash): Text("The lines are in the stash “\(stash.name)”.")
        case .dropped(let stash): Text("Dropped the stash “\(stash.message)”.")
        }
    }
}
