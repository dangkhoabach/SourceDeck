import Foundation

/// How one conflict of a file is settled.
public enum ConflictChoice: Sendable, Equatable, Hashable, Codable {
    case ours, theirs
    case oursThenTheirs, theirsThenOurs
    /// Neither change: the lines both sides started from.
    case base
    /// Both changes in the same lines (`WordMerge`).
    case combined
    case edited(String)
}

/// Lines both sides changed differently, as bytes: a file is never decoded
/// and encoded again, so whatever encoding and line endings it has stay.
public struct ConflictRegion: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case bothChanged, bothAdded
        /// Deleted on that side, changed on the other.
        case deleted(ConflictStage)
        /// The sides differ in spaces, tabs or line endings alone.
        case whitespace
    }

    public let ours: Data
    /// nil when the sides have no version in common.
    public let base: Data?
    public let theirs: Data
    /// The end of the file, where the last line may have no line ending.
    public let isLast: Bool
    public let kind: Kind
    /// Both changes put together, when they touch different words.
    public let combined: Data?
    /// Whether it is all UTF-8; otherwise the text shown isn't exactly what
    /// is in the file, and typing over it would change bytes not touched.
    public let isEditable: Bool
    /// The first line of each side, counted from 1.
    public internal(set) var firstLines: [ConflictStage: Int] = [:]

    init(ours: Data, base: Data?, theirs: Data, isLast: Bool, combines: Bool = true) {
        self.ours = ours
        self.base = base
        self.theirs = theirs
        self.isLast = isLast
        kind = if Self.withoutSpaces(ours) == Self.withoutSpaces(theirs) {
            .whitespace
        } else if let base, !base.isEmpty {
            ours.isEmpty ? .deleted(.ours) : theirs.isEmpty ? .deleted(.theirs) : .bothChanged
        } else {
            .bothAdded
        }
        let texts = [ours, base ?? Data(), theirs].map(Self.text)
        isEditable = texts.allSatisfy { $0 != nil }
        if combines, base != nil, let ours = texts[0], let base = texts[1], let theirs = texts[2] {
            combined = WordMerge.combined(base: base, ours: ours, theirs: theirs).map { Data($0.utf8) }
        } else {
            combined = nil
        }
    }

    public subscript(stage: ConflictStage) -> Data? {
        switch stage {
        case .ours: ours
        case .base: base
        case .theirs: theirs
        }
    }

    /// The bytes `choice` leaves in the file.
    public func data(for choice: ConflictChoice) -> Data {
        switch choice {
        case .ours: return ours
        case .theirs: return theirs
        case .oursThenTheirs: return joined(ours, theirs)
        case .theirsThenOurs: return joined(theirs, ours)
        case .base: return base ?? Data()
        case .combined: return combined ?? Data()
        case .edited(let text):
            var data = Data(text.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\n", with: usesCRLF ? "\r\n" : "\n").utf8)
            // The lines below must not end up on its last line.
            if !isLast, let last = data.last, last != UInt8(ascii: "\n") { data.append(lineEnding) }
            return data
        }
    }

    /// `choice` as text to edit; nil when nothing is chosen yet, which starts
    /// from both.
    public func editableText(for choice: ConflictChoice?) -> String {
        String(decoding: data(for: choice ?? .oursThenTheirs), as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// The first may be a file's last line, without a line ending.
    private func joined(_ first: Data, _ second: Data) -> Data {
        let needsEnding = !first.isEmpty && !second.isEmpty && first.last != UInt8(ascii: "\n")
        return first + (needsEnding ? lineEnding : Data()) + second
    }

    private var lineEnding: Data { Data((usesCRLF ? "\r\n" : "\n").utf8) }

    /// What most of its lines end with.
    private var usesCRLF: Bool {
        var crlf = 0
        var lf = 0
        for data in [ours, theirs] {
            var previous: UInt8 = 0
            for byte in data {
                if byte == UInt8(ascii: "\n") { if previous == UInt8(ascii: "\r") { crlf += 1 } else { lf += 1 } }
                previous = byte
            }
        }
        return crlf > lf
    }

    private static func withoutSpaces(_ data: Data) -> Data {
        data.filter { ![UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"), UInt8(ascii: "\n")].contains($0) }
    }

    /// nil unless it encodes back to the same bytes.
    private static func text(_ data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
        return text.utf8.elementsEqual(data) ? text : nil
    }
}

/// A conflicted text file: what git merged by itself, and the conflicts
/// between, in order.
public struct ConflictText: Sendable, Equatable {
    enum Segment: Sendable, Equatable {
        case merged(Data)
        case conflict(Int)
    }

    let segments: [Segment]
    public internal(set) var regions: [ConflictRegion]
    /// The branches met before in more than one place, so the common version
    /// is one git merged from those, and may hold conflict markers itself.
    public let hasProvisionalBase: Bool

    /// The settled file, or nil while a conflict has no choice.
    public func result(_ choices: [Int: ConflictChoice]) -> Data? {
        var result = Data()
        for segment in segments {
            switch segment {
            case .merged(let data): result.append(data)
            case .conflict(let index):
                guard let choice = choices[index] else { return nil }
                result.append(regions[index].data(for: choice))
            }
        }
        return result
    }

    /// Whether a settled conflict would leave a line that looks like one of
    /// git's markers in the file.
    public func leavesMarkers(_ choices: [Int: ConflictChoice]) -> Bool {
        choices.contains { index, choice in ConflictReader.hasMarkers(regions[index].data(for: choice)) }
    }

    /// The merged lines next to a conflict, to read it in its place.
    public func context(of region: Int, lines count: Int = 3) -> (before: [String], after: [String]) {
        guard let position = segments.firstIndex(of: .conflict(region)) else { return ([], []) }
        var before: [Data] = []
        var after: [Data] = []
        if position > 0, case .merged(let data) = segments[position - 1] { before = ConflictReader.lastLines(count, of: data).lines() }
        if position + 1 < segments.count, case .merged(let data) = segments[position + 1] {
            after = ConflictReader.firstLines(count, of: data).lines()
        }
        // Blank lines at the outer ends show nothing but a gap.
        let isBlank = { (line: String) in line.allSatisfy(\.isWhitespace) }
        return (Array(before.map(\.displayLine).drop(while: isBlank)), Array(after.map(\.displayLine).reversed().drop(while: isBlank).reversed()))
    }
}

extension Data {
    /// Each with its line ending; the last may have none.
    func lines() -> [Data] {
        var ends: [Int] = []
        withUnsafeBytes { bytes in
            var start = 0
            while start < bytes.count {
                let ending = memchr(bytes.baseAddress! + start, 0x0A, bytes.count - start)
                start = ending.map { UnsafeRawPointer($0) - bytes.baseAddress! + 1 } ?? bytes.count
                ends.append(start)
            }
        }
        var start = startIndex
        return ends.map { end in
            defer { start = startIndex + end }
            return self[start..<(startIndex + end)]
        }
    }

    /// Without its line ending, wrong bytes replaced, as text to show.
    var displayLine: String {
        var line = self[...]
        if line.last == UInt8(ascii: "\n") { line.removeLast() }
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        return String(decoding: line, as: UTF8.self)
    }
}
