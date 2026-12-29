import Foundation
import Testing
@testable import SourceDeckCore

@Suite struct GitProcessTests {
    private let git = GitProcess(environment: GitEnvironment())
    private let temp = URL(fileURLWithPath: NSTemporaryDirectory())

    @Test func versionOfTheInstalledGitIsSupported() async throws {
        let version = try #require(try await git.version())
        #expect(version.isSupported)
    }

    @Test func nonZeroExitComesBackAsAResultNotAnError() async throws {
        let dir = temp.appendingPathComponent("not-a-repo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = try await git.run(["rev-parse", "--git-dir"], in: dir, readOnly: true)
        #expect(result.exitCode == 128)
        #expect(result.stderr.contains("not a git repository"))
    }

    @Test func aFinishedCommandLetsGoOfItsPipesBeforeTheTimeout() async throws {
        weak var finished: Process?
        func run() async throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            finished = process
            _ = try await ProcessRunner.run(process, stdin: nil, timeout: .seconds(30))
        }
        try await run()
        for _ in 0..<50 where finished != nil { try await Task.sleep(for: .milliseconds(100)) }
        #expect(finished == nil)
    }

    @Test func stdinReachesGit() async throws {
        let result = try await git.run(["hash-object", "--stdin"], in: temp, stdin: Data("hello\n".utf8), readOnly: true)
        #expect(result.succeeded)
        // `printf 'hello\n' | git hash-object --stdin`
        #expect(result.stdoutText == "ce013625030ba8dba906f756967f9e9ca394464a\n")
    }

    @Test func readOnlyCommandsSkipOptionalLocksAndNothingEverPrompts() {
        let env = GitEnvironment(path: "/usr/bin:/bin", home: "/Users/x", sshAuthSock: nil)
        let read = env.variables(readOnly: true)
        let write = env.variables(readOnly: false)
        #expect(read["GIT_OPTIONAL_LOCKS"] == "0")
        #expect(write["GIT_OPTIONAL_LOCKS"] == nil)
        for vars in [read, write] {
            #expect(vars["GIT_TERMINAL_PROMPT"] == "0")
            #expect(vars["GIT_EDITOR"] == "true")
            #expect(vars["PATH"] == "/usr/bin:/bin")
            #expect(vars["SSH_AUTH_SOCK"] == nil)
        }
    }
}

@Suite struct ProcessRunnerTests {
    private func shell(_ script: String) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        return p
    }

    @Test func largeOutputOnBothStreamsDoesNotDeadlock() async throws {
        // 2 MB on stdout and on stderr, far past the 64 KB pipe buffer.
        let output = try await ProcessRunner.run(
            shell("head -c 2000000 /dev/zero | tr '\\0' a; head -c 2000000 /dev/zero | tr '\\0' b >&2"),
            stdin: nil, timeout: .seconds(20))
        #expect(output.exitCode == 0)
        #expect(output.stdout.count == 2_000_000)
        #expect(output.stderr.count == 2_000_000)
    }

    @Test func timeoutTerminatesTheProcess() async throws {
        let start = ContinuousClock.now
        await #expect(throws: GitError.timedOut(.milliseconds(300))) {
            try await ProcessRunner.run(shell("sleep 10"), stdin: nil, timeout: .milliseconds(300))
        }
        #expect(ContinuousClock.now - start < .seconds(3))
    }

    /// A hook, ssh or the program that signs: whatever the command started
    /// holds its output pipes open, and is stopped with it.
    @Test(arguments: [true, false])
    func whatTheProcessStartedIsStoppedToo(byTimeout: Bool) async throws {
        let marker = "3\(Int.random(in: 10_000...99_999))"
        let start = ContinuousClock.now
        let task = Task { try await ProcessRunner.run(shell("sleep \(marker); true"), stdin: nil, timeout: byTimeout ? .milliseconds(300) : .seconds(30)) }
        if !byTimeout {
            try await Task.sleep(for: .milliseconds(300))
            task.cancel()
        }
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(3))
        let left = try await ProcessRunner.run(shell("ps -Ao command | grep -c '^sleep \(marker)'"), stdin: nil, timeout: .seconds(10))
        #expect(String(decoding: left.stdout, as: UTF8.self) == "0\n")
    }

    @Test func timeoutStillFiresWhileManyProcessesRun() async throws {
        // 80 running processes used to hold 160 dispatch threads in blocking
        // reads, past the 64 the global queues allow, so this timer waited
        // for them to exit.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<80 {
                group.addTask { _ = try await ProcessRunner.run(self.shell("sleep 2"), stdin: nil, timeout: .seconds(20)) }
            }
            try await Task.sleep(for: .milliseconds(300))
            let start = ContinuousClock.now
            await #expect(throws: GitError.timedOut(.milliseconds(300))) {
                try await ProcessRunner.run(shell("sleep 10"), stdin: nil, timeout: .milliseconds(300))
            }
            #expect(ContinuousClock.now - start < .seconds(1))
            try await group.waitForAll()
        }
    }

    @Test func cancellationTerminatesTheProcess() async throws {
        let start = ContinuousClock.now
        let task = Task { try await ProcessRunner.run(shell("sleep 10"), stdin: nil, timeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(3))
    }

    @Test func stdinTheProcessNeverReadsDoesNotKillTheApp() async throws {
        // `true` exits at once; writing 1 MB into its closed pipe would raise
        // SIGPIPE without F_SETNOSIGPIPE.
        let output = try await ProcessRunner.run(shell("true"), stdin: Data(count: 1_000_000), timeout: .seconds(10))
        #expect(output.exitCode == 0)
    }

    @Test func missingExecutableIsALaunchFailure() async throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/nonexistent/git")
        await #expect {
            try await ProcessRunner.run(p, stdin: nil, timeout: .seconds(5))
        } throws: { error in
            if case GitError.launchFailed(path: "/nonexistent/git", reason: _) = error { return true }
            return false
        }
    }
}

@Suite struct GitEnvironmentTests {
    @Test func markedPathIsReadBetweenMarkersAndMustContainUsrBin() {
        let m = GitEnvironment.pathMarker
        #expect(GitEnvironment.parseMarkedPath("banner\n\(m)/a/bin:/usr/bin:/bin\(m)") == "/a/bin:/usr/bin:/bin")
        #expect(GitEnvironment.parseMarkedPath("\(m)/a/bin\(m)") == nil)
        #expect(GitEnvironment.parseMarkedPath("no markers at all") == nil)
    }

    @Test func loginShellPathResolvesOnThisMac() async {
        let env = await GitEnvironment.resolve()
        #expect(env.pathSource == .loginShell)
        #expect(env.path.split(separator: ":").contains("/usr/bin"))
    }

    /// A shell whose profile names an agent, standing in for the real one.
    private func shell(settingAgent line: String, in folder: URL) throws -> String {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let shell = folder.appendingPathComponent("shell")
        // Called as: shell -l -i +m -c <command>.
        try Data("#!/bin/sh\n\(line)\nexec /bin/sh -c \"$5\"\n".utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        return shell.path
    }

    @Test func theAgentTheProfileNamesIsUsed() async throws {
        let box = try await SigningSandbox()
        try await box.startAgent()
        let shell = try shell(settingAgent: "export SSH_AUTH_SOCK='\(box.socket)'", in: box.home)
        #expect(await GitEnvironment.resolve(shell: shell).sshAuthSock == box.socket)

        // Often a link that stays the same, to a socket that doesn't.
        let link = box.home.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: box.socket)
        let linked = try self.shell(settingAgent: "export SSH_AUTH_SOCK='\(link)'", in: box.home)
        #expect(await GitEnvironment.resolve(shell: linked).sshAuthSock == link)

        // Another app's folder, which this one may not look into.
        let closed = box.home.appendingPathComponent("closed")
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path) }
        let hidden = try self.shell(settingAgent: "export SSH_AUTH_SOCK='\(closed.path)/agent'", in: box.home)
        #expect(await GitEnvironment.resolve(shell: hidden).sshAuthSock == closed.path + "/agent")
    }

    /// One that isn't there, and one the profile starts anew for each shell.
    @Test func anAgentWithoutAnyKeyDoesNotReplaceTheAppsOwn() async throws {
        let box = try await SigningSandbox(), own = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
        for line in ["export SSH_AUTH_SOCK=/nonexistent/agent", "unset SSH_AUTH_SOCK",
                     "eval $(/usr/bin/ssh-agent -a '\(box.socket)') >/dev/null; echo $SSH_AGENT_PID > '\(box.home.path)/pid'"] {
            let environment = await GitEnvironment.resolve(shell: try shell(settingAgent: line, in: box.home))
            #expect(environment.pathSource == .loginShell)
            #expect(environment.sshAuthSock == own)
        }
        let pid = try #require(Int32(try String(contentsOf: box.home.appendingPathComponent("pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(FileManager.default.fileExists(atPath: box.socket))
        kill(pid, SIGTERM)
    }

    @Test func theFolderOfGPGsKeysTheProfileNamesIsUsed() async throws {
        let box = try await SigningSandbox()
        let moved = await GitEnvironment.resolve(shell: try shell(settingAgent: "export GNUPGHOME='/a folder/gnupg'", in: box.home))
        #expect(moved.variables(readOnly: false)["GNUPGHOME"] == "/a folder/gnupg")
        let usual = await GitEnvironment.resolve(shell: try shell(settingAgent: "unset GNUPGHOME", in: box.home))
        #expect(usual.variables(readOnly: false)["GNUPGHOME"] == nil)
    }

    @Test func brokenShellFallsBackToTheFixedPath() async {
        let env = await GitEnvironment.resolve(shell: "/nonexistent/shell")
        #expect(env.pathSource == .fallback)
        #expect(env.path == GitEnvironment.fallbackPath)
    }

    @Test func versionParsing() {
        #expect(GitVersion(parsing: "git version 2.54.0 (Apple Git-157)") == GitVersion(major: 2, minor: 54, patch: 0))
        #expect(GitVersion(parsing: "git version 2.39\n") == GitVersion(major: 2, minor: 39, patch: 0))
        #expect(GitVersion(parsing: "nope") == nil)
        #expect(GitVersion(major: 2, minor: 29, patch: 9).isSupported == false)
        #expect(GitVersion(major: 2, minor: 30, patch: 0).isSupported)
    }
}
