import AppKit
import SourceDeckCore
import SwiftUI

/// The selected file's diff: line numbers, colours, changed
/// words, and Stage, Unstage or Discard on each hunk or on the lines picked
/// in its gutter. Context and whitespace are chosen above it. A conflicted
/// file shows its conflicts instead.
struct DiffView: View {
    @Bindable var workingCopy: WorkingCopyModel
    @State private var discarding: (file: DiffFile, hunk: Int, lines: Set<Int>?)?
    @State private var stashing: (file: DiffFile, hunk: Int, lines: Set<Int>?)?
    @State private var stashName = ""

    var body: some View {
        if case .conflict(let conflict) = workingCopy.diff, !workingCopy.isLoadingDiff {
            ConflictView(conflict: conflict, isExpanded: $workingCopy.isConflictExpanded).id(ObjectIdentifier(conflict))
        } else {
            diffView
        }
    }

    private var diffView: some View {
        VStack(spacing: 0) {
            DiffHeader(path: (workingCopy.isLoadingDiff ? workingCopy.selection.first : workingCopy.diffRow)?.path,
                       counts: lineCounts, options: $workingCopy.diffOptions)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .confirmationDialog(discarding?.lines == nil ? "Discard this hunk?" : "Discard the selected lines?",
                            isPresented: Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } })) {
            Button("Discard", role: .destructive) {
                guard let discarding else { return }
                Task {
                    if let lines = discarding.lines {
                        await workingCopy.apply(lines: lines, hunk: discarding.hunk, of: discarding.file, mode: .discard)
                    } else {
                        await workingCopy.apply(hunk: discarding.hunk, of: discarding.file, mode: .discard)
                    }
                }
            }
        } message: {
            Text("Their changes in the working copy are lost. This can't be undone.")
        }
        .alert(stashing?.lines.map { Text("Stash \($0.count) lines") } ?? Text("Stash this hunk"),
               isPresented: Binding(get: { stashing != nil }, set: { if !$0 { stashing = nil } })) {
            TextField(stashing.map { LineStash.defaultName($0.file, hunk: $0.hunk, lines: $0.lines) } ?? "", text: $stashName)
            Button("Stash") {
                guard let stashing else { return }
                Task { await workingCopy.stash(lines: stashing.lines, hunk: stashing.hunk, of: stashing.file, name: stashName) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only these lines are put aside. The rest of the file stays as it is.")
        }
    }

    private var lineCounts: LineCounts? {
        guard !workingCopy.isLoadingDiff, case .file(let file, _, _) = workingCopy.diff else { return nil }
        return file.lineCounts
    }

    @ViewBuilder
    private var content: some View {
        if workingCopy.isLoadingDiff {
            SkeletonCode()
        } else {
            diffContent
        }
    }

    @ViewBuilder
    private var diffContent: some View {
        switch workingCopy.diff {
        case .none:
            ContentUnavailableView("No file selected", systemImage: "doc.text.magnifyingglass",
                                   description: Text("Select a file to see its changes."))
        case .several(let count):
            ContentUnavailableView("\(count) files selected", systemImage: "doc.on.doc")
        case .conflict:
            // `ConflictView`, with a header of its own.
            EmptyView()
        case .tooLarge(let path):
            TooLargeView(url: workingCopy.model.record.url.appendingPathComponent(path))
        case .unchanged:
            ContentUnavailableView("No changes left", systemImage: "checkmark.circle",
                                   description: Text("The change was undone meanwhile."))
        case .failed(let error):
            GitErrorBanner(error: error).padding(12).frame(maxHeight: .infinity, alignment: .top)
        case .file(let file, let area, let isUntracked):
            DiffFileView(file: file, root: workingCopy.model.record.url,
                         actions: actions(area: area, isUntracked: isUntracked))
                .id(workingCopy.diffRow)
        }
    }

    /// Patches are only built from a diff that is exactly the file, so
    /// not with whitespace ignored; a new file is staged whole.
    private func actions(area: WorkingCopyModel.Area, isUntracked: Bool) -> HunkActions? {
        guard !workingCopy.diffOptions.ignoresWhitespace, !isUntracked else { return nil }
        let offered: [HunkAction] = switch area {
        case .staged: [.apply(.unstage)]
        case .unstaged: [.apply(.discard), .stash, .apply(.stage)]
        case .conflicted: []
        }
        guard !offered.isEmpty else { return nil }
        return HunkActions(offered: offered, selectedLines: workingCopy.selectedLines,
                           toggleLine: { workingCopy.toggleLine($0, hunk: $1) },
                           perform: { action, file, hunk, lines in
                               switch action {
                               case .stash:
                                   stashName = ""
                                   stashing = (file, hunk, lines)
                               case .apply(.discard): discarding = (file, hunk, lines)
                               case .apply(let mode):
                                   Task {
                                       if let lines {
                                           await workingCopy.apply(lines: lines, hunk: hunk, of: file, mode: mode)
                                       } else {
                                           await workingCopy.apply(hunk: hunk, of: file, mode: mode)
                                       }
                                   }
                               }
                           })
    }
}

/// Above a diff: the file, the lines added and removed, and how to show it.
struct DiffHeader: View {
    /// While another file is read, its name already.
    let path: String?
    let counts: LineCounts?
    @Binding var options: DiffOptions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(isCompact: false)
            row(isCompact: true)
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .frame(height: 48)
    }

    private func row(isCompact: Bool) -> some View {
        HStack(spacing: 10) {
            // The folder goes under the name when one line would cut either.
            ViewThatFits(in: .horizontal) {
                file(isStacked: false)
                file(isStacked: true)
            }
            // The same room asked for whatever the name, so the controls
            // keep their form from file to file.
            .frame(minWidth: 0, idealWidth: 160, maxWidth: .infinity, alignment: .leading)
            DiffOptionsControls(options: $options, isCompact: isCompact)
        }
    }

    private func file(isStacked: Bool) -> some View {
        HStack(spacing: 10) {
            if let path {
                FilePath(path: path, isStacked: isStacked).font(.system(size: 14)).textSelection(.enabled)
                if let counts { LineCountChips(counts: counts) }
            }
        }
    }
}

struct LineCountChips: View {
    let counts: LineCounts

    var body: some View {
        HStack(spacing: 6) {
            if counts.added > 0 { Chip(text: Text(verbatim: "+\(counts.added)"), color: Theme.green) }
            if counts.removed > 0 { Chip(text: Text(verbatim: "−\(counts.removed)"), color: Theme.red) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(counts.added) lines added, \(counts.removed) removed"))
    }
}

/// "Ignore Whitespace" and the context menu, shared by the working copy
/// and History.
struct DiffOptionsControls: View {
    @Binding var options: DiffOptions
    /// In a narrow pane: Ignore Whitespace as an icon.
    var isCompact = false

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                Picker("Context", selection: $options.context) {
                    Text("3 lines").tag(3)
                    Text("10 lines").tag(10)
                    Text("Whole file").tag(DiffOptions.wholeFile)
                }
                .pickerStyle(.inline)
            } label: {
                switch options.context {
                case DiffOptions.wholeFile: Text("Whole file")
                case 10: Text("10 lines")
                default: Text("3 lines")
                }
            }
            .menuStyle(.button)
            .glassButton()
            .fixedSize()
            .help("Unchanged lines shown around each change")
            .accessibilityLabel(Text("Context"))
            Toggle(isOn: $options.ignoresWhitespace) {
                if isCompact {
                    Image(systemName: "space").frame(height: 16).accessibilityLabel(Text("Ignore Whitespace"))
                } else {
                    Text("Ignore Whitespace")
                }
            }
                .toggleStyle(.button)
                .glassButton()
                .fixedSize()
                .help("Hide changes that only add or remove spaces. Hunk buttons are off meanwhile: what is shown isn't exactly what is in the file.")
        }
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
    }
}

enum HunkAction: Hashable {
    case apply(PatchMode), stash
}

/// What the hunks of the diff on screen offer: whole hunks, or the lines
/// picked in a hunk's gutter. nil for a read-only diff.
struct HunkActions {
    /// In button order: Discard, Stash and Stage for Changes, Unstage for Staged.
    let offered: [HunkAction]
    let selectedLines: [Int: Set<Int>]
    let toggleLine: (_ line: Int, _ hunk: Int) -> Void
    /// `lines` nil: the whole hunk.
    let perform: (_ action: HunkAction, _ file: DiffFile, _ hunk: Int, _ lines: Set<Int>?) -> Void
}

/// One file's diff, or why it can't be shown.
struct DiffFileView: View {
    let file: DiffFile
    let root: URL
    let actions: HunkActions?

    var body: some View {
        if file.isBinary {
            ContentUnavailableView("Binary file", systemImage: "doc.zipper",
                                   description: Text("The file changed, but it isn't text to compare."))
        } else if file.isTooLarge {
            TooLargeView(url: root.appendingPathComponent(file.path))
        } else if file.hunks.isEmpty {
            // A mode change or an empty file: only the header says what changed.
            ScrollView {
                Text(verbatim: file.headerLines.dropFirst().joined(separator: "\n"))
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        } else {
            DiffLines(file: file, actions: actions)
        }
    }
}

/// Every hunk header and line as one flat lazy list, so a long diff only
/// lays out what is on screen.
private struct DiffLines: View {
    let file: DiffFile
    let actions: HunkActions?

    private enum Item {
        case header(Int)
        /// The line, and the one it replaced or was replaced by, for word highlights.
        case line(hunk: Int, index: Int, partner: DiffLine?)
    }

    var body: some View {
        let items = file.hunks.enumerated().flatMap { hunkIndex, hunk in
            let pairs = WordDiff.pairs(in: hunk)
            return [Item.header(hunkIndex)] + hunk.lines.indices.map { index in
                Item.line(hunk: hunkIndex, index: index, partner: pairs[index].map { hunk.lines[$0] })
            }
        }
        let numberWidth = CGFloat(String(Self.largestLine(file)).count) * 8 + 10
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(items.indices, id: \.self) { position in
                    switch items[position] {
                    case .header(let index):
                        HunkHeader(file: file, index: index, actions: actions)
                    case .line(let hunk, let index, let partner):
                        let line = file.hunks[hunk].lines[index]
                        let pickable = actions != nil && line.kind != .context && line.kind != .noNewlineMarker
                            && PatchBuilder.supportsLineSelection(file, hunk: hunk)
                        DiffLineRow(line: line, partner: partner, numberWidth: numberWidth,
                                    isPicked: actions?.selectedLines[hunk]?.contains(index) == true,
                                    pick: pickable ? { actions?.toggleLine(index, hunk) } : nil)
                    }
                }
            }
            .font(.system(size: 12.5, design: .monospaced))
        }
    }

    private static func largestLine(_ file: DiffFile) -> Int {
        guard let last = file.hunks.last else { return 0 }
        return max(last.oldStart + last.oldCount, last.newStart + last.newCount)
    }
}

private struct HunkHeader: View {
    let file: DiffFile
    let index: Int
    let actions: HunkActions?

    var body: some View {
        let hunk = file.hunks[index]
        let picked = actions?.selectedLines[index] ?? []
        HStack(spacing: 8) {
            // A deletion at the end has no lines in the new file: the old ones.
            let (start, count) = hunk.newCount > 0 ? (hunk.newStart, hunk.newCount) : (hunk.oldStart, hunk.oldCount)
            (Text("Lines \(start)–\(start + max(count, 1) - 1)") + Text(verbatim: hunk.section.isEmpty ? "" : " · \(hunk.section)"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.mutedText)
                .lineLimit(1)
                .help(Text(verbatim: "@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@ \(hunk.section)"))
            Spacer(minLength: 0)
            if let actions {
                ViewThatFits(in: .horizontal) {
                    buttons(actions, picked, isShort: false)
                    buttons(actions, picked, isShort: true)
                }
                .layoutPriority(1)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .background(Theme.strip, in: Rectangle())
    }

    /// - Parameter isShort: only the main button says how many lines.
    private func buttons(_ actions: HunkActions, _ picked: Set<Int>, isShort: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(actions.offered, id: \.self) { action in
                // With lines picked, what the picking was for stands out.
                let isMain = !picked.isEmpty && [.apply(.stage), .apply(.unstage)].contains(action)
                let title = title(action, lines: isShort && !isMain ? 0 : picked.count)
                let button = Button {
                    actions.perform(action, file, index, picked.isEmpty ? nil : picked)
                } label: {
                    if isMain { PrimaryLabel { title } } else { title }
                }
                if isMain { button.primaryButton() } else { button.glassButton() }
            }
        }
        .fixedSize()
    }

    private func title(_ action: HunkAction, lines: Int) -> Text {
        switch (action, lines) {
        case (.apply(.stage), 0): Text("Stage")
        case (.apply(.unstage), 0): Text("Unstage")
        case (.apply(.discard), 0): Text("Discard…")
        case (.stash, 0): Text("Stash…")
        case (.apply(.stage), 1): Text("Stage 1 line")
        case (.apply(.unstage), 1): Text("Unstage 1 line")
        case (.apply(.discard), 1): Text("Discard 1 line…")
        case (.stash, 1): Text("Stash 1 line…")
        case (.apply(.stage), _): Text("Stage \(lines) lines")
        case (.apply(.unstage), _): Text("Unstage \(lines) lines")
        case (.apply(.discard), _): Text("Discard \(lines) lines…")
        case (.stash, _): Text("Stash \(lines) lines…")
        }
    }
}

/// Numbers and sign form the gutter; clicking it picks an added or
/// removed line. Words that differ from the paired line are marked.
private struct DiffLineRow: View {
    let line: DiffLine
    let partner: DiffLine?
    let numberWidth: CGFloat
    let isPicked: Bool
    let pick: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            gutter
            if line.kind == .noNewlineMarker {
                Text("No newline at end of file").italic().foregroundStyle(.secondary)
            } else {
                Text(text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3.5)
        // A shape of its own: a bare colour takes on the card's round corners.
        .background(background, in: Rectangle())
        .overlay {
            if isPicked { Rectangle().strokeBorder(tint.opacity(0.5)).allowsHitTesting(false) }
        }
    }

    @ViewBuilder
    private var gutter: some View {
        let content = HStack(spacing: 0) {
            number(line.oldLine)
            number(line.newLine)
            Text(verbatim: sign)
                .fontWeight(.bold)
                .foregroundStyle(tint)
                .frame(width: 24)
        }
        if let pick {
            Button(action: pick) { content.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .help("Pick this line to stage, unstage or discard it alone")
                .accessibilityAddTraits(isPicked ? .isSelected : [])
        } else {
            content
        }
    }

    private func number(_ value: Int?) -> some View {
        Text(verbatim: value.map(String.init) ?? "")
            .foregroundStyle(Theme.mutedText)
            .frame(width: numberWidth, alignment: .trailing)
            .padding(.trailing, 4)
    }

    /// The line with the words its pair doesn't have set on a stronger tint.
    private var text: AttributedString {
        // An empty Text is laid out taller than a line of text.
        var text = AttributedString(line.displayText.isEmpty ? " " : line.displayText)
        guard let partner, line.kind == .added || line.kind == .removed,
              let changes = line.kind == .removed ? WordDiff.changes(old: line.displayText, new: partner.displayText)
                                                    : WordDiff.changes(old: partner.displayText, new: line.displayText) else { return text }
        for range in line.kind == .removed ? changes.old : changes.new {
            let start = text.index(text.startIndex, offsetByCharacters: range.lowerBound)
            let end = text.index(start, offsetByCharacters: range.count)
            text[start..<end].backgroundColor = tint.opacity(0.3)
        }
        return text
    }

    private var sign: String {
        switch line.kind {
        case .added: "+"
        case .removed: "−"
        case .context, .noNewlineMarker: " "
        }
    }

    private var tint: Color {
        line.kind == .added ? Theme.green : line.kind == .removed ? Theme.red : Theme.mutedText
    }

    private var background: Color {
        line.kind == .added || line.kind == .removed ? tint.opacity(isPicked ? 0.28 : 0.13) : .clear
    }
}

/// Over the viewer's limit: the editor is the place to read it.
private struct TooLargeView: View {
    let url: URL

    var body: some View {
        ContentUnavailableView {
            Label("Too large to show", systemImage: "doc.text")
        } description: {
            Text("Over 2 MB or 20,000 changed lines. Open it in an editor to read it.")
        } actions: {
            Button("Open") { NSWorkspace.shared.open(url) }
        }
    }
}
