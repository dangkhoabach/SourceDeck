import SourceDeckCore
import SwiftUI

/// One conflict: the versions side by side with a button under each, or,
/// once settled, the lines that stay and a way back.
struct ConflictCard: View {
    let conflict: ConflictModel
    let text: ConflictText
    let index: Int
    /// 3: Before too; 2: the sides, Before folded above; 1: one under the other.
    let columns: Int
    @State private var showsBase = false

    private var region: ConflictRegion { text.regions[index] }
    private var isCurrent: Bool { conflict.current == index && text.regions.count > 1 }

    var body: some View {
        let choice = conflict.choices[index]
        let isEditing = conflict.editing?.region == index
        VStack(alignment: .leading, spacing: 0) {
            title(choice)
            let context = text.context(of: index)
            ContextLines(lines: context.before)
            if isEditing {
                ConflictEditor(conflict: conflict)
            } else if let choice {
                SettledLines(lines: text.settledLines(index, choice))
            } else {
                versions
                if let combined = region.combined { Suggestion(lines: combined.linesToShow) { conflict.choose(.combined, for: index) } }
            }
            ContextLines(lines: context.after)
            if !isEditing, choice == nil { actions }
        }
        .font(.system(size: 12.5, design: .monospaced))
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(isCurrent && choice == nil ? Theme.accent : Theme.line, lineWidth: isCurrent && choice == nil ? 1.5 : 1)
            .allowsHitTesting(false))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Conflict \(index + 1) of \(text.regions.count)") + Text(verbatim: ", ")
            + (choice == nil ? Text("not settled") : Text("settled")))
    }

    // MARK: - Title

    private func title(_ choice: ConflictChoice?) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                name
                Spacer(minLength: 0)
                if let choice { settled(choice) }
            }
            // A narrow pane: the way back goes under the name.
            VStack(alignment: .leading, spacing: 6) {
                name
                if let choice { HStack(spacing: 8) { settled(choice) } }
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12))
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(minHeight: 46)
        .background(Theme.strip, in: Rectangle())
    }

    private var name: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Text("Conflict \(index + 1) of \(text.regions.count)").fontWeight(.semibold).foregroundStyle(Theme.text)
                if let line = region.firstLines[conflict.sides.mine] ?? region.firstLines[conflict.sides.other] {
                    Text("line \(line)").foregroundStyle(Theme.mutedText)
                }
            }
            Text(region.kind.description(conflict.sides)).foregroundStyle(Theme.mutedText)
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private func settled(_ choice: ConflictChoice) -> some View {
        Chip(text: chip(choice), systemImage: "checkmark", color: Theme.green).fixedSize()
        if region.isEditable, conflict.editing == nil {
            Button("Edit…") { conflict.edit(index) }.glassButton().fixedSize()
        }
        Button("Undo") { conflict.clear(index) }.glassButton().fixedSize()
            .disabled(conflict.editing != nil)
    }

    private func chip(_ choice: ConflictChoice) -> Text {
        switch choice {
        case .ours: Text(ConflictSideLabel(.ours, conflict.sides).title)
        case .theirs: Text(ConflictSideLabel(.theirs, conflict.sides).title)
        case .oursThenTheirs, .theirsThenOurs: Text("Both sides")
        case .base: Text("As before")
        case .combined: Text("Combined")
        case .edited: Text("Edited")
        }
    }

    // MARK: - The versions

    @ViewBuilder
    private var versions: some View {
        let sides = conflict.sides
        let shown: [ConflictStage] = columns == 3 && region.base != nil ? [.base, sides.other, sides.mine] : [sides.other, sides.mine]
        VStack(alignment: .leading, spacing: 0) {
            if region.base == nil {
                Text("No common version: both sides added this.")
                    .font(.system(size: 12)).foregroundStyle(Theme.mutedText)
                    .padding(.horizontal, 14).padding(.vertical, 6)
            } else if columns < 3 {
                foldedBase
            }
            if columns == 1 {
                ForEach(shown, id: \.self) { stage in
                    line(.horizontal)
                    column(stage)
                }
            } else {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(shown, id: \.self) { stage in
                        if stage != shown.first { line(.vertical) }
                        column(stage)
                    }
                }
                // As tall as the longest side, so the lines between run through.
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .overlay(alignment: .top) { line(.horizontal) }
        .overlay(alignment: .bottom) { line(.horizontal) }
    }

    private func line(_ axis: Axis) -> some View {
        Rectangle().fill(Theme.line).frame(width: axis == .vertical ? 1 : nil, height: axis == .horizontal ? 1 : nil)
    }

    private var foldedBase: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                showsBase.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").imageScale(.small).rotationEffect(.degrees(showsBase ? 90 : 0))
                    ConflictSideTitle(stage: .base, sides: conflict.sides, isProvisional: text.hasProvisionalBase)
                }
                .foregroundStyle(Theme.mutedText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showsBase ? Text("Shown") : Text("Hidden"))
            if showsBase { VersionLines(region: region, stage: .base, color: Theme.mutedText).equatable() }
            if columns > 1 { line(.horizontal) }
        }
    }

    private func column(_ stage: ConflictStage) -> some View {
        let label = ConflictSideLabel(stage, conflict.sides)
        return VStack(alignment: .leading, spacing: 0) {
            ConflictSideTitle(stage: stage, sides: conflict.sides, isProvisional: text.hasProvisionalBase)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            VersionLines(region: region, stage: stage, color: label.color).equatable()
            Spacer(minLength: 0)
            if stage != .base {
                Button { conflict.choose(stage == .ours ? .ours : .theirs, for: index) } label: {
                    Text(label.use).lineLimit(1).truncationMode(.middle).foregroundStyle(label.color).frame(maxWidth: .infinity)
                }
                .glassButton()
                .buttonBorderShape(.capsule)
                .font(.system(size: 12, weight: .semibold))
                .padding(10)
                .accessibilityHint(Text("Conflict \(index + 1) of \(text.regions.count)"))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
    }

    // MARK: - Other ways

    private var actions: some View {
        let (other, mine) = (ConflictSideLabel(conflict.sides.other, conflict.sides), ConflictSideLabel(conflict.sides.mine, conflict.sides))
        let otherFirst: ConflictChoice = conflict.sides.other == .ours ? .oursThenTheirs : .theirsThenOurs
        let mineFirst: ConflictChoice = conflict.sides.other == .ours ? .theirsThenOurs : .oursThenTheirs
        return HStack(spacing: 8) {
            Menu {
                Button { conflict.choose(otherFirst, for: index) } label: { Text(other.title) + Text(verbatim: " → ") + Text(mine.title) }
                Button { conflict.choose(mineFirst, for: index) } label: { Text(mine.title) + Text(verbatim: " → ") + Text(other.title) }
            } label: {
                Text("Use Both")
            }
            .menuStyle(.button)
            .fixedSize()
            .help("Both sides' lines, one after the other")
            if region.base != nil, !text.hasProvisionalBase {
                Button { conflict.choose(.base, for: index) } label: {
                    ViewThatFits(in: .horizontal) {
                        Text("Keep It as Before").fixedSize()
                        Text("As before").fixedSize()
                    }
                }
                .help("Neither change: the lines both sides started from")
            }
            if region.isEditable {
                Button("Edit…") { conflict.edit(index) }
                    .disabled(conflict.editing != nil)
                    .help("Type the lines yourself (⌥⌘E)")
            }
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .font(.system(size: 12, weight: .medium))
        .glassButton()
        .buttonBorderShape(.capsule)
        .padding(10)
    }
}

/// Lines git merged around a conflict, dimmed.
private struct ContextLines: View {
    let lines: [String]

    var body: some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(lines.indices, id: \.self) { index in
                    Text(verbatim: lines[index].isEmpty ? " " : lines[index]).lineLimit(1).padding(.vertical, 2)
                }
            }
            .foregroundStyle(Theme.mutedText)
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The lines of one version, changed ones tinted; a long one folded in the
/// middle. Equal ones aren't worked out again: comparing the lines word by
/// word on every key typed in the editor would show.
private struct VersionLines: View, @MainActor Equatable {
    let region: ConflictRegion
    let stage: ConflictStage
    let color: Color
    /// Lines shown past the first ones.
    @State private var extra = 0

    static let limit = 40
    static let ends = 10
    /// At a time: thousands of rows at once would hold up the window.
    static let step = 500

    static func == (a: VersionLines, b: VersionLines) -> Bool {
        a.stage == b.stage && a.color == b.color && a.region == b.region
    }

    var body: some View {
        let lines = region.lines(stage)
        let shown = Self.ends + extra
        let left = lines.count - shown - Self.ends
        let isFolded = lines.count > Self.limit && left > 0
        let width = CGFloat(String(lines.last?.number ?? 0).count) * 8 + 8
        VStack(alignment: .leading, spacing: 0) {
            if lines.isEmpty {
                Text("No lines").italic().foregroundStyle(Theme.mutedText).padding(.horizontal, 12).padding(.vertical, 3)
            }
            ForEach(isFolded ? 0..<shown : lines.indices, id: \.self) { row(lines[$0], numberWidth: width) }
            if isFolded {
                Button { extra += Self.step } label: {
                    Text("Show \(min(left, Self.step)) more lines").foregroundStyle(Theme.accent).frame(maxWidth: .infinity).padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                ForEach((lines.count - Self.ends)..<lines.count, id: \.self) { row(lines[$0], numberWidth: width) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ line: ConflictLine, numberWidth: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let number = line.number {
                Text(verbatim: String(number)).foregroundStyle(Theme.mutedText).frame(width: numberWidth, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            Text(marked(line)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.leading, line.number == nil ? 12 : 4)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .background(line.isChanged ? color.opacity(0.1) : .clear, in: Rectangle())
    }

    private func marked(_ line: ConflictLine) -> AttributedString {
        // An empty Text is laid out taller than a line of text.
        var text = AttributedString(line.text.isEmpty ? " " : line.text)
        for range in line.changedWords {
            let start = text.index(text.startIndex, offsetByCharacters: range.lowerBound)
            text[start..<text.index(start, offsetByCharacters: range.count)].backgroundColor = color.opacity(0.28)
        }
        return text
    }
}

/// Both changes in the same lines, shown before they are used.
private struct Suggestion: View {
    let lines: [String]
    let use: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    title
                    Spacer(minLength: 0)
                    button
                }
                VStack(alignment: .leading, spacing: 6) {
                    title
                    button
                }
            }
            .font(.system(size: 12))
            PlainLines(lines: lines)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Theme.green.opacity(0.08), in: Rectangle())
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        .accessibilityElement(children: .contain)
    }

    private var title: some View {
        HStack(spacing: 8) {
            Image(systemName: "wand.and.stars").foregroundStyle(Theme.green)
            Text("Both changes fit together").fontWeight(.semibold).foregroundStyle(Theme.text).lineLimit(1)
        }
    }

    private var button: some View {
        Button("Combine Both Changes", action: use)
            .glassButton()
            .buttonBorderShape(.capsule)
            .fixedSize()
            .help("Check that the result still makes sense (⌥⌘K)")
    }
}

/// What stays in the file.
private struct SettledLines: View {
    let lines: [String]

    var body: some View {
        PlainLines(lines: lines)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.green.opacity(0.12), in: Rectangle())
    }
}

private struct PlainLines: View {
    let lines: [String]
    @State private var shown = VersionLines.ends * 2

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if lines.isEmpty { Text("No lines").italic().foregroundStyle(Theme.mutedText) }
            ForEach(lines.indices.prefix(shown), id: \.self) { index in
                Text(verbatim: lines[index].isEmpty ? " " : lines[index])
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)
            }
            if lines.count > shown {
                Button("Show \(min(lines.count - shown, VersionLines.step)) more lines") { shown += VersionLines.step }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.accent).padding(.vertical, 4)
            }
        }
    }
}

extension Data {
    fileprivate var linesToShow: [String] {
        String(decoding: self, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init).dropLast(last == UInt8(ascii: "\n") ? 1 : 0)
    }
}
