import Foundation

/// A line of one version of a conflict, ready to show.
public struct ConflictLine: Sendable, Equatable {
    /// In that version of the file; nil when it isn't known.
    public let number: Int?
    public let text: String
    /// Not in the version it is compared with.
    public let isChanged: Bool
    /// Character offsets of the words that differ from the line it replaced.
    public let changedWords: [Range<Int>]
}

extension ConflictRegion {
    /// The lines of one side against the common version, or against the
    /// other side when there is none. In a conflict of spaces alone, spaces,
    /// tabs and line endings are drawn.
    public func lines(_ stage: ConflictStage) -> [ConflictLine] {
        let own = (self[stage] ?? Data()).lines()
        let compared: Data? = switch stage {
        case .base: nil
        case .ours: base?.isEmpty == false ? base : theirs
        case .theirs: base?.isEmpty == false ? base : ours
        }
        let old = compared?.lines() ?? own
        let pairs = Self.pairs(old: old, new: own)
        return own.enumerated().map { index, line in
            let isChanged = compared != nil && pairs.changed.contains(index)
            var words: [Range<Int>] = []
            if isChanged, kind != .whitespace, let partner = pairs.partners[index] {
                words = WordDiff.changes(old: old[partner].displayLine, new: line.displayLine)?.new ?? []
            }
            return ConflictLine(number: firstLines[stage].map { $0 + index }, text: kind == .whitespace ? line.visibleSpaces : line.displayLine,
                                isChanged: isChanged, changedWords: words)
        }
    }

    /// The new lines that aren't in the old ones, and for each the line it
    /// replaced: a run of removed lines pairs up with the run added there.
    private static func pairs(old: [Data], new: [Data]) -> (changed: Set<Int>, partners: [Int: Int]) {
        // Two long and different sides: comparing them would take a while,
        // and highlights would say little.
        guard old.count * new.count <= 250_000 else { return (Set(new.indices), [:]) }
        var removed = Set<Int>()
        var changed = Set<Int>()
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): changed.insert(offset)
            }
        }
        var partners: [Int: Int] = [:]
        var (i, j) = (0, 0)
        while i < old.count || j < new.count {
            let (startI, startJ) = (i, j)
            while removed.contains(i) { i += 1 }
            while changed.contains(j) { j += 1 }
            for (a, b) in zip(startI..<i, startJ..<j) { partners[b] = a }
            i += 1
            j += 1
        }
        return (changed, partners)
    }
}

extension ConflictText {
    /// The lines a choice leaves, to show in place of the conflict.
    public func settledLines(_ region: Int, _ choice: ConflictChoice) -> [String] {
        regions[region].data(for: choice).lines().map(\.displayLine)
    }
}

extension Data {
    /// "··a→b␍␊": what can't be seen, made visible.
    fileprivate var visibleSpaces: String {
        let shown = displayLine.map { $0 == " " ? "·" : $0 == "\t" ? "→" : String($0) }.joined()
        let ending = suffix(2).elementsEqual("\r\n".utf8) ? "␍␊" : last == UInt8(ascii: "\n") ? "␊" : ""
        return shown + ending
    }
}
