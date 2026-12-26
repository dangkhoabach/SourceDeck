import SourceDeckCore
import SwiftUI

/// What each side of a conflict is called, by what git was doing, never by
/// git's "ours" and "theirs": a rebase swaps those. Coral is always this
/// Mac's work and blue the other side, each with its own icon and words.
struct ConflictSideLabel {
    let title: LocalizedStringKey
    /// A branch, or a commit.
    let name: String?
    let icon: String
    let color: Color
    /// On the button that takes this side's lines.
    let use: LocalizedStringKey

    init(_ stage: ConflictStage, _ sides: ConflictSides) {
        if stage == .base {
            self.init(title: "Before", name: nil, icon: "clock.arrow.circlepath", color: Theme.mutedText, use: "Keep It as Before")
        } else if stage == sides.mine {
            let (title, use): (LocalizedStringKey, LocalizedStringKey) = switch sides.operation {
            case .merge(fromRemote: true): ("On this Mac", "Use This Mac's")
            case .merge, .cherryPick, .revert: ("Current branch", "Use the Current Branch's")
            case .rebase: ("Your commit", "Use Your Commit's")
            case .stash: ("From the stash", "Use the Stash's")
            }
            self.init(title: title, name: sides.mineName, icon: sides.operation == .stash ? "tray" : "laptopcomputer", color: Theme.accent, use: use)
        } else {
            let (title, icon, use): (LocalizedStringKey, String, LocalizedStringKey) = switch sides.operation {
            case .merge(fromRemote: true), .rebase(ontoRemote: true, _): ("On the remote", "cloud", "Use the Remote's")
            case .merge: ("Being merged in", "arrow.triangle.merge", "Use the Merged Branch's")
            case .rebase: ("Rebasing onto", "arrow.triangle.branch", "Use the New Base's")
            case .cherryPick: ("Picked commit", "smallcircle.filled.circle", "Use the Picked Commit's")
            case .revert: ("Without the commit", "arrow.uturn.backward", "Use It Without the Commit")
            case .stash: ("In the folder now", "folder", "Use the Folder's")
            }
            self.init(title: title, name: sides.otherName, icon: icon, color: Theme.blue, use: use)
        }
    }

    private init(title: LocalizedStringKey, name: String?, icon: String, color: Color, use: LocalizedStringKey) {
        self.title = title
        self.name = name
        self.icon = icon
        self.color = color
        self.use = use
    }

    /// Under "Before": which version that is.
    static func base(_ sides: ConflictSides, isProvisional: Bool) -> LocalizedStringKey {
        if isProvisional { return "put together by git, may hold conflict markers" }
        return switch sides.operation {
        case .merge: "what both started from"
        case .rebase: "what your commit started from"
        case .cherryPick: "the commit's parent"
        case .revert: "the commit being reverted"
        case .stash: "where the stash was made"
        }
    }
}

/// The side's icon and title, and its branch or commit after or under it.
struct ConflictSideTitle: View {
    let stage: ConflictStage
    let sides: ConflictSides
    var isProvisional = false

    var body: some View {
        let label = ConflictSideLabel(stage, sides)
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                Image(systemName: label.icon).imageScale(.small)
                Text(label.title).fontWeight(.semibold)
            }
            .foregroundStyle(label.color)
            Group {
                if stage == .base {
                    Text(ConflictSideLabel.base(sides, isProvisional: isProvisional))
                } else if case .rebase(_, let replayed) = sides.operation, stage == sides.other, replayed > 0 {
                    Text("\(label.name ?? "") + \(replayed) already replayed")
                } else {
                    Text(verbatim: label.name ?? " ")
                }
            }
            .foregroundStyle(Theme.mutedText)
            .truncationMode(.middle)
            .help(label.name ?? "")
        }
        .font(.system(size: 12))
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

extension ConflictRegion.Kind {
    func description(_ sides: ConflictSides) -> LocalizedStringKey {
        switch self {
        case .bothChanged: "Both sides changed the same lines"
        case .bothAdded: "Both sides added lines in the same place"
        case .deleted: "One side deleted lines the other changed"
        case .whitespace: "Only spaces or line endings differ"
        }
    }
}
