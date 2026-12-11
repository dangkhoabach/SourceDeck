import Foundation

/// One language of the Languages bar: how many bytes of the files at HEAD
/// are in it.
public struct LanguageShare: Sendable, Equatable, Identifiable {
    public let name: String
    /// "#3178c6", or nil for a language GitHub gives no colour.
    public let color: String?
    public let bytes: Int

    public var id: String { name }
}

/// A slice of the Languages bar.
public struct LanguageSlice: Sendable, Equatable, Identifiable {
    /// nil for "Other".
    public let name: String?
    public let color: String?
    /// Of all counted bytes, 0 to 1.
    public let fraction: Double

    public var id: String { name ?? "" }

    /// Below this share a language goes into "Other", as on GitHub.
    public static let otherBelow = 0.01

    /// Every language of 1% or more, largest first, then the rest as one
    /// "Other" slice; a single small language keeps its own name.
    public static func slices(of shares: [LanguageShare]) -> [LanguageSlice] {
        let total = Double(shares.reduce(0) { $0 + $1.bytes })
        guard total > 0 else { return [] }
        let all = shares.map { LanguageSlice(name: $0.name, color: $0.color, fraction: Double($0.bytes) / total) }
        let small = all.filter { $0.fraction < otherBelow }
        guard small.count > 1 else { return all }
        return all.filter { $0.fraction >= otherBelow }
            + [LanguageSlice(name: nil, color: nil, fraction: small.reduce(0) { $0 + $1.fraction })]
    }
}

extension GitRepository {
    /// Files larger than this aren't read: no shebang, heuristics or
    /// generated check by content for them.
    static let languageReadLimit = 1024 * 1024
    /// Blobs read per `cat-file` run, so a large repository's output never
    /// sits in memory all at once.
    static let languageBatchBytes = 16 * 1024 * 1024

    /// The languages of the files at HEAD as GitHub counts them, largest
    /// first: bytes per language, leaving out vendored, documentation and
    /// generated files, and data and prose (JSON, Markdown).
    /// `.gitattributes` is read from the work tree (`check-attr --source`
    /// needs git 2.40). Empty before the first commit.
    public nonisolated func languageStats() async throws -> [LanguageShare] {
        let detector = LanguageDetector.shared
        guard try await read(["rev-parse", "--verify", "--quiet", "HEAD"], allowed: [0, 1]).succeeded else { return [] }
        let files = TreeEntry.parse(try await read(["ls-tree", "-r", "-l", "-z", "--full-tree", "HEAD"]).stdout)
            .filter { $0.isFile && $0.size > 0 }
        let attributes = files.contains { LanguageDetector.basename($0.path) == ".gitattributes" }
            ? try await checkAttributes(files.map(\.path)) : [:]
        let kept = files.filter { !detector.isExcluded(path: $0.path, attributes: attributes[$0.path] ?? [:]) }
        let wanted = kept.filter {
            $0.size <= Self.languageReadLimit && detector.needsContent(path: $0.path, attributes: attributes[$0.path] ?? [:])
        }
        let contents = try await blobs(wanted)

        var totals: [LinguistLanguage: Int] = [:]
        var ambiguous: [(verdict: LanguageDetector.Verdict, size: Int)] = []
        for file in kept {
            let verdict = detector.classify(path: file.path, attributes: attributes[file.path] ?? [:], content: contents[file.oid])
            if verdict.candidates.count > 1 {
                ambiguous.append((verdict, file.size))
            } else if let language = verdict.candidates.first, verdict.detectable ?? language.countsByDefault {
                totals[language, default: 0] += file.size
            }
        }
        // Where GitHub's classifier would decide, the language the
        // repository already has most of; the first one on a tie.
        let settled = totals
        for (verdict, size) in ambiguous {
            guard let language = verdict.candidates.max(by: { settled[$0, default: 0] < settled[$1, default: 0] }),
                  verdict.detectable ?? language.countsByDefault else { continue }
            totals[language, default: 0] += size
        }
        var groups: [LinguistLanguage: Int] = [:]
        for (language, bytes) in totals { groups[detector.group(of: language), default: 0] += bytes }
        return groups.map { LanguageShare(name: $0.key.name, color: $0.key.color, bytes: $0.value) }
            .sorted { ($0.bytes, $1.name) > ($1.bytes, $0.name) }
    }

    /// The linguist attributes set for each path; unspecified ones are left out.
    private nonisolated func checkAttributes(_ paths: [String]) async throws -> [String: [String: String]] {
        let input = Data(paths.map { $0 + "\0" }.joined().utf8)
        let fields = try await read(["check-attr", "-z", "--stdin"] + LanguageDetector.attributes, stdin: input)
            .stdout.nullSeparatedFields()
        var attributes: [String: [String: String]] = [:]
        for index in stride(from: 0, to: fields.count - 2, by: 3) where fields[index + 2] != "unspecified" {
            attributes[fields[index], default: [:]][fields[index + 1]] = fields[index + 2]
        }
        return attributes
    }

    /// The first 128 KB of each blob, by object id.
    private nonisolated func blobs(_ files: [TreeEntry]) async throws -> [String: Data] {
        var contents: [String: Data] = [:]
        var batch: [String] = []
        var batchBytes = 0
        func flush() async throws {
            guard !batch.isEmpty else { return }
            let input = Data(batch.map { $0 + "\n" }.joined().utf8)
            let output = try await read(["cat-file", "--batch"], stdin: input).stdout
            contents.merge(BatchOutput.parse(output, limit: LanguageDetector.contentLimit)) { first, _ in first }
            batch = []
            batchBytes = 0
        }
        var seen: Set<String> = []
        for file in files where seen.insert(file.oid).inserted {
            if batchBytes + file.size > Self.languageBatchBytes { try await flush() }
            batch.append(file.oid)
            batchBytes += file.size
        }
        try await flush()
        return contents
    }

    private nonisolated func read(_ arguments: [String], stdin: Data? = nil, allowed: Set<Int32> = [0]) async throws -> GitResult {
        let result = try await git.run(arguments, in: root, stdin: stdin, readOnly: true)
        guard allowed.contains(result.exitCode) else { throw GitCommandError(arguments: arguments, result: result) }
        return result
    }
}

/// A line of `git ls-tree -r -l -z`: "<mode> <type> <oid> <size>\t<path>".
struct TreeEntry: Equatable {
    let mode: String
    let oid: String
    let size: Int
    let path: String

    /// Not a symlink (120000) or a submodule (160000).
    var isFile: Bool { mode == "100644" || mode == "100755" }

    static func parse(_ output: Data) -> [TreeEntry] {
        output.nullSeparatedFields().compactMap { field in
            guard let tab = field.firstIndex(of: "\t") else { return nil }
            let parts = field[..<tab].split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 4 else { return nil }
            return TreeEntry(mode: String(parts[0]), oid: String(parts[2]), size: Int(parts[3]) ?? 0,
                             path: String(field[field.index(after: tab)...]))
        }
    }
}

/// `git cat-file --batch`: "<oid> blob <size>\n<bytes>\n" per object, or
/// "<oid> missing\n".
enum BatchOutput {
    static func parse(_ output: Data, limit: Int) -> [String: Data] {
        var contents: [String: Data] = [:]
        var index = output.startIndex
        while let newline = output[index...].firstIndex(of: UInt8(ascii: "\n")) {
            let header = String(decoding: output[index..<newline], as: UTF8.self).split(separator: " ")
            index = output.index(after: newline)
            guard header.count == 3, let size = Int(header[2]), output.distance(from: index, to: output.endIndex) >= size else { continue }
            let end = output.index(index, offsetBy: size)
            contents[String(header[0])] = Data(output[index..<output.index(index, offsetBy: min(size, limit))])
            index = min(output.index(after: end), output.endIndex)  // the "\n" after the bytes
        }
        return contents
    }
}
