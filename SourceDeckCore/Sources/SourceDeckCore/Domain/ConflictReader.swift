import Foundation

/// Splits a conflicted file into what git merged and what is left.
///
/// git finds the conflicts, never the app: `git merge-file` runs on the three
/// versions in the index, and its output is read as bytes. Its markers are
/// made longer than any run of the same character in the file, so nothing in
/// the file is ever taken for one.
enum ConflictReader {
    /// Longer than every run of a marker character that starts a line.
    static func markerSize(for versions: [Data]) -> Int {
        var longest = 6
        for version in versions {
            version.withUnsafeBytes { bytes in
                var start = 0
                while start < bytes.count {
                    var end = start
                    if "<|=>".utf8.contains(bytes[start]) {
                        while end < bytes.count, bytes[end] == bytes[start] { end += 1 }
                        longest = max(longest, end - start)
                    }
                    guard let next = nextLine(bytes, after: end) else { return }
                    start = next
                }
            }
        }
        return longest + 1
    }

    /// nil when the markers don't pair up: not output of `git merge-file`.
    static func split(_ output: Data, markerSize: Int, ours: Data, base: Data?, theirs: Data) -> ConflictText? {
        var pieces: [(merged: Data?, sides: (ours: Data, base: Data, theirs: Data)?)] = []
        let isComplete = output.withUnsafeBytes { bytes in
            func isMarker(_ character: UInt8, at start: Int) -> Bool {
                guard start + markerSize <= bytes.count, bytes[start] == character else { return false }
                return bytes[start..<(start + markerSize)].allSatisfy { $0 == character }
            }
            func piece(_ range: Range<Int>) -> Data { output[(output.startIndex + range.lowerBound)..<(output.startIndex + range.upperBound)] }
            enum Part { case merged, ours, base, theirs }
            var part = Part.merged
            var (line, start) = (0, 0)
            var mine = 0..<0
            var common = 0..<0
            while line < bytes.count {
                let next = nextLine(bytes, after: line) ?? bytes.count
                switch part {
                case .merged where isMarker(UInt8(ascii: "<"), at: line):
                    if line > start { pieces.append((piece(start..<line), nil)) }
                    (part, start) = (.ours, next)
                case .ours where isMarker(UInt8(ascii: "|"), at: line):
                    mine = start..<line
                    (part, start) = (.base, next)
                case .base where isMarker(UInt8(ascii: "="), at: line):
                    common = start..<line
                    (part, start) = (.theirs, next)
                case .theirs where isMarker(UInt8(ascii: ">"), at: line):
                    pieces.append((nil, (piece(mine), piece(common), piece(start..<line))))
                    (part, start) = (.merged, next)
                default: break
                }
                line = next
            }
            if part == .merged, start < bytes.count { pieces.append((piece(start..<bytes.count), nil)) }
            return part == .merged
        }
        guard isComplete else { return nil }
        let isProvisional = base.map { hasMarkers($0) && $0.range(of: Data("<<< Temporary merge branch ".utf8)) != nil } ?? false
        var segments: [ConflictText.Segment] = []
        var regions: [ConflictRegion] = []
        for (index, piece) in pieces.enumerated() {
            if let merged = piece.merged {
                segments.append(.merged(merged))
            } else if var sides = piece.sides {
                let isLast = index == pieces.count - 1
                if isLast {
                    // git ends every side with a line ending, also where the
                    // file has none: these are the file's own last lines.
                    sides.ours = lastLines(lineCount(sides.ours), of: ours)
                    sides.base = lastLines(lineCount(sides.base), of: base ?? Data())
                    sides.theirs = lastLines(lineCount(sides.theirs), of: theirs)
                }
                segments.append(.conflict(regions.count))
                regions.append(ConflictRegion(ours: Data(sides.ours), base: base == nil ? nil : Data(sides.base), theirs: Data(sides.theirs),
                                              isLast: isLast, combines: !isProvisional))
            }
        }
        return ConflictText(segments: segments, regions: regions, hasProvisionalBase: isProvisional)
    }

    /// Lines git itself writes around a conflict, seven characters or more.
    static func hasMarkers(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var start = 0
            while start < bytes.count {
                if "<|>".utf8.contains(bytes[start]) {
                    var end = start
                    while end < bytes.count, bytes[end] == bytes[start] { end += 1 }
                    if end - start >= 7, end < bytes.count, bytes[end] == UInt8(ascii: " ") { return true }
                }
                guard let next = nextLine(bytes, after: start) else { return false }
                start = next
            }
            return false
        }
    }

    /// As git decides it: a zero byte near the start.
    static func isBinary(_ data: Data) -> Bool {
        data.prefix(8000).contains(0)
    }

    static func lineCount(_ data: Data) -> Int {
        data.count { $0 == UInt8(ascii: "\n") } + (data.isEmpty || data.last == UInt8(ascii: "\n") ? 0 : 1)
    }

    static func lastLines(_ count: Int, of data: Data) -> Data {
        guard count > 0, !data.isEmpty else { return Data() }
        var left = count
        var start = data.endIndex - 1
        while start > data.startIndex {
            if data[start - 1] == UInt8(ascii: "\n") {
                left -= 1
                if left == 0 { break }
            }
            start -= 1
        }
        return data[start...]
    }

    static func firstLines(_ count: Int, of data: Data) -> Data {
        var end = data.startIndex
        for _ in 0..<count {
            guard let ending = data[end...].firstIndex(of: UInt8(ascii: "\n")) else { return data }
            end = ending + 1
        }
        return data[..<end]
    }

    private static func nextLine(_ bytes: UnsafeRawBufferPointer, after position: Int) -> Int? {
        guard position < bytes.count, let base = bytes.baseAddress,
              let ending = memchr(base + position, 0x0A, bytes.count - position) else { return nil }
        return UnsafeRawPointer(ending) - base + 1
    }

    // MARK: - Line numbers

    /// One change of a side: lines of the base, and what they became.
    struct Change: Equatable {
        let base: Range<Int>
        let side: Range<Int>
    }

    /// The hunks of a `git diff -U0`, counted from 0. By unicode scalars: to
    /// Swift "\r\n" is one character, so splitting at "\n" misses the lines
    /// of a CRLF file.
    static func changes(fromPatch patch: Data) -> [Change] {
        patch.lines().compactMap { line in
            guard line.starts(with: "@@ -".utf8) else { return nil }
            let fields = line.displayLine.split(separator: " ")
            guard fields.count > 2, let base = range(fields[1]), let side = range(fields[2]) else { return nil }
            return Change(base: base, side: side)
        }
    }

    /// "-3,2" → 2..<4. With no lines, the number is of the line before.
    private static func range(_ field: Substring) -> Range<Int>? {
        let numbers = field.dropFirst().split(separator: ",").compactMap { Int($0) }
        guard let first = numbers.first else { return nil }
        let count = numbers.count > 1 ? numbers[1] : 1
        let start = count == 0 ? first : first - 1
        return start..<(start + count)
    }

    /// Where each conflict starts in each version, from the two diffs git
    /// merged: changes that overlap or touch are one conflict, as in its own
    /// merge. Left out unless the lines there are the conflict's.
    static func number(_ text: inout ConflictText, ours: Data, base: Data?, theirs: Data, oursChanges: [Change], theirsChanges: [Change]) {
        let mine = ours.lines()
        let other = theirs.lines()
        let blocks = blocks(oursChanges, theirsChanges).filter { block in
            guard block.ours.upperBound <= mine.count, block.theirs.upperBound <= other.count else { return true }
            return !mine[block.ours].elementsEqual(other[block.theirs])
        }
        guard blocks.count == text.regions.count else { return }
        var numbered = text.regions
        for (index, block) in blocks.enumerated() {
            let sides = (numbered[index].ours.lines(), numbered[index].theirs.lines())
            // git left out the lines both sides start with.
            guard block.ours.upperBound <= mine.count, block.theirs.upperBound <= other.count else { return }
            let skipped = zip(mine[block.ours], other[block.theirs]).prefix { $0 == $1 }.count
            let starts = (block.ours.lowerBound + skipped, block.theirs.lowerBound + skipped)
            guard mine[starts.0...].starts(with: sides.0), other[starts.1...].starts(with: sides.1) else { return }
            numbered[index].firstLines = [.ours: starts.0 + 1, .theirs: starts.1 + 1]
            if base != nil { numbered[index].firstLines[.base] = block.base.lowerBound + 1 }
        }
        text.regions = numbered
    }

    private struct Block {
        let ours: Range<Int>
        let base: Range<Int>
        let theirs: Range<Int>
    }

    private static func blocks(_ ours: [Change], _ theirs: [Change]) -> [Block] {
        var blocks: [Block] = []
        var (i, j) = (0, 0)
        // How far each side's line numbers are past the base's.
        var (offsetOurs, offsetTheirs) = (0, 0)
        func offset(_ change: Change) -> Int { change.side.upperBound - change.base.upperBound }
        while i < ours.count, j < theirs.count {
            if ours[i].base.upperBound < theirs[j].base.lowerBound {
                offsetOurs = offset(ours[i])
                i += 1
                continue
            }
            if theirs[j].base.upperBound < ours[i].base.lowerBound {
                offsetTheirs = offset(theirs[j])
                j += 1
                continue
            }
            let start = min(ours[i].base.lowerBound, theirs[j].base.lowerBound)
            let before = (offsetOurs, offsetTheirs)
            var end = start
            var grew = true
            while grew {
                grew = false
                while i < ours.count, ours[i].base.lowerBound <= max(end, start) {
                    end = max(end, ours[i].base.upperBound)
                    offsetOurs = offset(ours[i])
                    i += 1
                    grew = true
                }
                while j < theirs.count, theirs[j].base.lowerBound <= max(end, start) {
                    end = max(end, theirs[j].base.upperBound)
                    offsetTheirs = offset(theirs[j])
                    j += 1
                    grew = true
                }
            }
            blocks.append(Block(ours: (start + before.0)..<(end + offsetOurs), base: start..<end,
                                theirs: (start + before.1)..<(end + offsetTheirs)))
        }
        return blocks
    }
}
