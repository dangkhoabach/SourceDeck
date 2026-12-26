import Foundation

/// Both sides' changes to the same lines, when they touch different words:
/// `price * count` made `price * quantity` on one side and `total = …` made
/// `sum = …` on the other. Only ever a suggestion, shown before it is used.
enum WordMerge {
    /// nil when the changes overlap or touch, where which comes first would
    /// be a guess, or when the lines are too long to compare quickly.
    static func combined(base: String, ours: String, theirs: String) -> String? {
        let words = WordDiff.tokens(base).map(\.text)
        guard words.contains(where: { $0.contains { !$0.isWhitespace } }),
              let mine = changes(words, WordDiff.tokens(ours).map(\.text)),
              let other = changes(words, WordDiff.tokens(theirs).map(\.text)) else { return nil }
        var all = mine
        // The same change on both sides counts once.
        for change in other where !mine.contains(change) {
            guard !mine.contains(where: { $0.range.lowerBound <= change.range.upperBound && change.range.lowerBound <= $0.range.upperBound })
            else { return nil }
            all.append(change)
        }
        return apply(all, to: words)
    }

    struct Change: Equatable {
        /// Of the base's words.
        let range: Range<Int>
        let text: String
    }

    static func apply(_ changes: [Change], to words: [Substring]) -> String {
        var text = ""
        var position = 0
        for change in changes.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            text += words[position..<change.range.lowerBound].joined() + change.text
            position = change.range.upperBound
        }
        return text + words[position...].joined()
    }

    /// What turns `old` into `new`: longest common subsequence between the
    /// words they start and end with in common.
    static func changes(_ old: [Substring], _ new: [Substring]) -> [Change]? {
        let start = zip(old, new).prefix { $0 == $1 }.count
        let end = zip(old[start...].reversed(), new[start...].reversed()).prefix { $0 == $1 }.count
        let a = Array(old[start..<(old.count - end)])
        let b = Array(new[start..<(new.count - end)])
        guard a.count * b.count <= WordDiff.maxCells else { return nil }
        // lengths[i * width + j]: LCS of a[i...] and b[j...].
        let width = b.count + 1
        var lengths = Array(repeating: 0, count: (a.count + 1) * width)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                lengths[i * width + j] = a[i] == b[j] ? lengths[(i + 1) * width + j + 1] + 1
                    : max(lengths[(i + 1) * width + j], lengths[i * width + j + 1])
            }
        }
        var changes: [Change] = []
        var (i, j, fromA, fromB) = (0, 0, 0, 0)
        func close() {
            guard fromA < i || fromB < j else { return }
            changes.append(Change(range: (start + fromA)..<(start + i), text: b[fromB..<j].joined()))
        }
        while i < a.count, j < b.count {
            if a[i] == b[j] {
                close()
                i += 1
                j += 1
                (fromA, fromB) = (i, j)
            } else if lengths[(i + 1) * width + j] >= lengths[i * width + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        (i, j) = (a.count, b.count)
        close()
        return changes
    }
}
