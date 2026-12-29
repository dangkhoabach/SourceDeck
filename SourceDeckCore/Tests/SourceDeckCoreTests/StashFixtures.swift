import Foundation
@testable import SourceDeckCore

/// All that a stash may change, as git and the disk have it.
struct RepositorySnapshot: Equatable {
    /// `git status`, line by line, without the branch.
    var status: [String]
    /// Path to mode and contents.
    var files: [String: String]
    /// `git ls-files --stage`.
    var index: [String]
}

extension TempRepository {
    /// Outside the repository, as the app's is.
    var journal: URL { url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + "-journal/stash.json") }

    func removeJournal() { try? FileManager.default.removeItem(at: journal.deletingLastPathComponent()) }

    func stash(_ paths: String..., message: String = "") async throws -> SelectedStash {
        try await repository.stashSelected(Set(paths), message: message, journal: journal)
    }

    func snapshot() async throws -> RepositorySnapshot {
        RepositorySnapshot(status: try await run("status", "--porcelain=v2", "-z", "--untracked-files=all").split(separator: "\0").map(String.init),
                           files: files(), index: try await run("ls-files", "--stage", "-z").split(separator: "\0").map(String.init))
    }

    /// Every file and link outside .git.
    func files() -> [String: String] {
        var files: [String: String] = [:]
        let paths = FileManager.default.enumerator(atPath: url.path)
        while let path = paths?.nextObject() as? String {
            if path == ".git" { paths?.skipDescendants(); continue }
            let file = url.appendingPathComponent(path).path
            var info = stat()
            guard lstat(file, &info) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFLNK: files[path] = "link " + ((try? FileManager.default.destinationOfSymbolicLink(atPath: file)) ?? "")
            case S_IFREG: files[path] = (info.st_mode & 0o111 != 0 ? "x " : "- ") + (FileManager.default.contents(atPath: file)?.base64EncodedString() ?? "")
            default: continue
            }
        }
        return files
    }

    /// What a stash holds, asked in another way than the app does: the
    /// working copy's part, the staged part and the untracked files.
    func stashedPaths(_ oid: String) async throws -> Set<String> {
        var paths: Set<String> = []
        for other in [oid, "\(oid)^2"] {
            paths.formUnion(try await run("diff-tree", "-r", "-z", "--no-renames", "--name-only", "\(oid)^1", other).split(separator: "\0").map(String.init))
        }
        if try await run("rev-list", "--parents", "--max-count=1", oid).split(separator: " ").count == 4 {
            paths.formUnion(try await run("ls-tree", "-r", "-z", "--name-only", "\(oid)^3").split(separator: "\0").map(String.init))
        }
        return paths
    }

    /// Numbered files at the top and in a folder, committed.
    static func withFiles(_ count: Int = 6, config: [String: String] = [:], attributes: String? = nil) async throws -> TempRepository {
        let repo = try await TempRepository()
        for (key, value) in config { try await repo.run("config", key, value) }
        if let attributes { try repo.write(".gitattributes", attributes) }
        for i in 0..<count {
            try repo.write("f\(i).txt", numbered(20))
            try repo.write("sub\(i % 2)/g\(i).txt", numbered(20))
        }
        try await repo.commitAll("base")
        return repo
    }

    func edit(_ path: String, line: Int, _ text: String = "edited") throws {
        try write(path, try read(path).replacingOccurrences(of: "line \(line)\n", with: "\(text)\n"))
    }

    /// f0 has staged and unstaged changes and is the one to stash; so has
    /// f1, and f2 is staged: both must come through untouched.
    func mixChanges() async throws {
        for path in ["f0.txt", "f1.txt", "f2.txt"] { try edit(path, line: 3) }
        try await run("add", "f0.txt", "f1.txt", "f2.txt")
        for path in ["f0.txt", "f1.txt"] { try edit(path, line: 15) }
    }
}

/// A repository with changes of every kind, by a seed.
struct RandomChanges {
    static let names = ["a.txt", "b.txt", "c.txt", "dir/d.txt", "dir/e.txt", "dir/sub/f.txt", "g h.txt", "*.txt", ":(exclude)x", "[ab].txt",
                        "-dash.txt", "tên việt.txt", "quo\"te.txt", "new\nline.txt", "bin.dat", "run.sh", "?.md", "back\\slash"]

    enum Change: CaseIterable {
        case none, staged, edited, stagedAndEdited, stagedAndTakenBack, deleted, stagedDeletion, removedFromGit
        case renamed, renamedAndEdited, renamedAndDeleted, executable, stagedExecutable, link, stagedLink, folder, stagedFolder
    }

    let repo: TempRepository
    var random: SeededGenerator
    /// For the message of a failing case.
    var made: [String] = []

    /// - Parameter base: a repository with `names` committed; it is copied.
    init(seed: UInt64, base: TempRepository) async throws {
        random = SeededGenerator(state: seed)
        repo = try TempRepository(copying: base)
        try await change()
    }

    private mutating func edit(_ path: String) throws {
        if path == "bin.dat" { return try repo.write(path, Self.bytes(&random)) }
        var lines = try repo.read(path).components(separatedBy: "\n")
        lines[Int.random(in: 0..<max(1, lines.count - 1), using: &random)] = "edit \(random.next())"
        try repo.write(path, lines.joined(separator: "\n"))
    }

    static func bytes(_ random: inout SeededGenerator) -> Data { Data((0..<300).map { _ in UInt8.random(in: 0...255, using: &random) }) }

    private mutating func change() async throws {
        let fm = FileManager.default
        // Rare, as git refuses the whole stash when it touches one of them.
        let swapped = Int.random(in: 0..<8, using: &random) == 0 ? Self.names.randomElement(using: &random) : nil
        var toStage: [String] = [], toUntrack: [String] = [], after: [(inout RandomChanges) throws -> Void] = []
        for path in Self.names {
            let changes = Change.allCases.filter { ($0 == .folder || $0 == .stagedFolder) == (path == swapped) }
            // Many files unchanged or staged and edited: those are the point.
            let change = Int.random(in: 0..<5, using: &random) == 0 && path != swapped
                ? (Bool.random(using: &random) ? .none : .stagedAndEdited) : changes.randomElement(using: &random)!
            let file = repo.url.appendingPathComponent(path)
            let isAlso = Bool.random(using: &random)
            made.append("\(path): \(change)")
            switch change {
            case .none: continue
            case .staged, .stagedAndEdited, .stagedAndTakenBack:
                let before = try repo.data(path)
                try edit(path)
                toStage.append(path)
                if change == .stagedAndEdited { after.append { try $0.edit(path) } }
                if change == .stagedAndTakenBack { after.append { try $0.repo.write(path, before) } }
            case .edited: try edit(path)
            case .deleted: try fm.removeItem(at: file)
            case .stagedDeletion:
                try fm.removeItem(at: file)
                toStage.append(path)
            case .removedFromGit:
                toUntrack.append(path)
                if isAlso { after.append { try $0.edit(path) } }
            case .renamed, .renamedAndEdited, .renamedAndDeleted:
                let new = "moved\(Int.random(in: 0..<99, using: &random))/\((path as NSString).lastPathComponent)"
                let destination = repo.url.appendingPathComponent(new)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: file, to: destination)
                toStage += [path, new]
                if change == .renamedAndEdited { after.append { try $0.edit(new) } }
                if change == .renamedAndDeleted { after.append { _ in try fm.removeItem(at: destination) } }
            case .executable: try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            case .stagedExecutable:
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
                toStage.append(path)
            case .link, .stagedLink:
                try fm.removeItem(at: file)
                try fm.createSymbolicLink(atPath: file.path, withDestinationPath: "a.txt")
                if change == .stagedLink { toStage.append(path) }
            case .folder, .stagedFolder:
                try fm.removeItem(at: file)
                try repo.write("\(path)/in.txt", "inside\n")
                if change == .stagedFolder { toStage.append(path) }
            }
        }
        for i in 0..<Int.random(in: 0..<6, using: &random) {
            let path = ["n\(i).txt", "newdir/n\(i).txt", "*n\(i)", "deep/er/n\(i)"].randomElement(using: &random)!
            let kind = ["untracked", "untracked", "new", "new, edited", "new, deleted"].randomElement(using: &random)!
            made.append("\(path): \(kind)")
            try repo.write(path, "new \(random.next())\nline\n")
            if kind != "untracked" { toStage.append(path) }
            if kind == "new, edited" { after.append { try $0.edit(path) } }
            if kind == "new, deleted" { after.append { try fm.removeItem(at: $0.repo.url.appendingPathComponent(path)) } }
        }
        func git(_ arguments: [String], _ paths: [String]) async throws {
            if !paths.isEmpty { try await repo.run(["--literal-pathspecs"] + arguments + ["--"] + paths) }
        }
        try await git(["rm", "-q", "--cached"], toUntrack)
        try await git(["add", "-A"], toStage)
        for edit in after { try edit(&self) }
    }
}
