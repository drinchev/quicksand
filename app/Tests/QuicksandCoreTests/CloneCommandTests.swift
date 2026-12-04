import Darwin
import Foundation
import Testing
@testable import QuicksandCore

@Suite struct CloneCommandTests {
    typealias Setup = QsCommandsTests.Setup

    /// git, gh, ssh-keygen and sudo as `qs clone` uses them: `git clone`
    /// makes the directory, ssh-keygen the key pair; everything succeeds
    /// unless `failing` names it.
    func runner(failing: Set<String> = [], extra: @escaping (FakeRunner.Call) -> CommandResult? = { _ in nil })
        -> FakeRunner {
        FakeRunner(installed: ["git", "gh", "ssh-keygen", "sudo"]) { call in
            if let answer = extra(call) { return answer }
            let line = ([call.tool] + call.arguments).joined(separator: " ")
            if failing.contains(where: { line.hasPrefix($0) }) { return CommandResult(status: 1) }
            switch (call.tool, call.arguments.first) {
            case ("git", "clone"):
                try? FileManager.default.createDirectory(atPath: call.arguments[2], withIntermediateDirectories: true)
            case ("ssh-keygen", _):
                let key = call.arguments[call.arguments.firstIndex(of: "-f")! + 1]
                FileManager.default.createFile(atPath: key, contents: Data("PRIVATE\n".utf8))
                FileManager.default.createFile(atPath: key + ".pub", contents: Data("ssh-ed25519 AAAA qs\n".utf8))
            default: break
            }
            return CommandResult(status: 0)
        }
    }

    func keyPath(_ s: Setup, _ name: String) -> String {
        s.paths.privateDir("work").appendingPathComponent(".ssh/id_ed25519_\(name)").path
    }

    // MARK: - qs clone

    @Test func clonesGitHubWithADeployKey() throws {
        let s = try Setup()
        let r = runner()
        #expect(s.run(["clone", "work", "https://github.com/me/proj/"], runner: r) == 0)
        let dest = s.paths.reposDir("work").appendingPathComponent("proj").path
        let link = s.paths.sandboxHome("work").appendingPathComponent("proj").path
        let key = keyPath(s, "proj")
        let ssh = "ssh -i \(key) -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
        #expect(r.commandLines == [
            "ssh-keygen -t ed25519 -f \(key) -N  -q -C qs-deploy-proj@\(CloneCommand.hostName())",
            "gh repo deploy-key add \(key).pub -R me/proj --title qs:work:proj --allow-write",
            "git clone git@github.com:me/proj.git \(dest)",
            "git -C \(dest) config core.sshCommand \(ssh)",
            "sudo --user=qs-work /usr/bin/env ln -sfn \(dest) \(link)",
        ])
        #expect(r.calls[2].environment == ["GIT_SSH_COMMAND": ssh])
        var st = stat()
        #expect(stat(key, &st) == 0 && st.st_mode & 0o777 == 0o600)
        #expect(stat((key as NSString).deletingLastPathComponent, &st) == 0 && st.st_mode & 0o777 == 0o700)
        #expect(try String(contentsOf: s.paths.clonesManifest("work"), encoding: .utf8) == "proj\tme/proj\t\n")
        #expect(s.out.all.contains("Cloning git@github.com:me/proj.git → \(dest)"))
        #expect(Array(s.out.all.suffix(7)) == [
            "", "Cloned to:    \(dest)", "Sandbox path: \(link) (symlink)", "",
            "Enter the sandbox with:", "  qs shell  work \(link)", "  qs claude work \(link)",
        ])
        // The token offer is GitHubProvider's: without a terminal it asks
        // nothing.
        #expect(s.err.all.isEmpty)
    }

    @Test func clonesALocalRepoFromItsOriginAndAddsARemote() throws {
        let s = try Setup()
        let local = s.root.appendingPathComponent("host-repo")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let real = try #require(realpath(local.path, nil).map { p in defer { free(p) }; return String(cString: p) })
        let r = runner { call in
            switch call.arguments.dropFirst(2).first {
            case "remote" where call.arguments.count == 5:
                return CommandResult(status: 0, stdout: Data("https://example.com/x/tool.git\n".utf8))
            case "remote" where call.arguments.count == 3:
                return CommandResult(status: 0, stdout: Data("origin\nquicksand\n".utf8))
            default: return nil
            }
        }
        #expect(s.run(["clone", "work", local.path], runner: r) == 0)
        let dest = s.paths.reposDir("work").appendingPathComponent("tool").path
        #expect(r.commandLines.contains("git clone https://example.com/x/tool.git \(dest)"))
        #expect(r.commandLines.contains("git -C \(real) remote set-url quicksand \(dest)"))
        // Not GitHub: no key, no gh.
        #expect(!r.commandLines.contains { $0.hasPrefix("ssh-keygen") || $0.hasPrefix("gh ") })
        #expect(try String(contentsOf: s.paths.clonesManifest("work"), encoding: .utf8) == "tool\t\t\(real)\n")
        #expect(s.out.all.contains("Added 'quicksand' remote on \(real) → \(dest)"))
    }

    @Test func aLocalRepoNeedsAnOrigin() throws {
        let s = try Setup()
        let local = s.root.appendingPathComponent("no-origin")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        #expect(s.run(["clone", "work", local.path], runner: runner(failing: ["git -C"])) == 1)
        #expect(s.err.all.last?.hasSuffix("has no 'origin' remote — can't clone via network") == true)
    }

    @Test func printsTheKeyWhenGhCantAddIt() throws {
        let s = try Setup()
        let prompt = FakePrompt(interactive: true, answer: "")
        let r = runner(failing: ["gh repo deploy-key"])
        #expect(s.run(["clone", "work", "git@github.com:me/proj.git"], runner: r, prompt: prompt) == 0)
        #expect(s.err.all.first?.hasPrefix("WARNING: gh repo deploy-key add failed") == true)
        #expect(s.out.all.contains("  https://github.com/me/proj/settings/keys/new"))
        #expect(s.out.all.contains("ssh-ed25519 AAAA qs"))
        #expect(prompt.asked.first == "Press Enter once added, or Ctrl-C to abort... ")
    }

    @Test func reusesAnExistingKeyAndRecordsOnce() throws {
        let s = try Setup()
        _ = s.run(["clone", "work", "git@github.com:me/proj.git"], runner: runner())
        try FileManager.default.removeItem(at: s.paths.reposDir("work").appendingPathComponent("proj"))
        let r = runner()
        #expect(s.run(["clone", "work", "git@github.com:me/proj.git"], runner: r) == 0)
        #expect(!r.commandLines.contains { $0.hasPrefix("ssh-keygen") })
        #expect(try String(contentsOf: s.paths.clonesManifest("work"), encoding: .utf8) == "proj\tme/proj\t\n")
    }

    @Test func refusesWhatsAlreadyThere() throws {
        let s = try Setup()
        let dest = s.paths.reposDir("work").appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let r = runner()
        #expect(s.run(["clone", "work", "git@github.com:me/proj.git"], runner: r) == 1)
        #expect(s.err.all.last == "ERROR: Destination \(dest.path) already exists. Run 'qs uninstall work' to start over, or use a different sandbox name.")
        #expect(r.calls.isEmpty)

        try FileManager.default.removeItem(at: dest)
        let home = s.paths.sandboxHome("work")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("proj"),
                                                   withDestinationURL: s.root.appendingPathComponent("gone"))
        #expect(s.run(["clone", "work", "git@github.com:me/proj.git"], runner: r) == 1)
        #expect(s.err.all.last == "ERROR: \(home.path)/proj already exists in the sandbox home — rename it or run 'qs uninstall work'.")
    }

    @Test func stopsWhenTheCloneFails() throws {
        let s = try Setup()
        let r = runner(failing: ["git clone"])
        #expect(s.run(["clone", "work", "git@github.com:me/proj.git"], runner: r) == 1)
        #expect(!r.commandLines.contains { $0.hasPrefix("sudo") })
        // The deploy key is recorded anyway, for uninstall.
        #expect(try String(contentsOf: s.paths.clonesManifest("work"), encoding: .utf8) == "proj\tme/proj\t\n")
    }

    /// The workspace is the sandbox's: links it plants must not send the
    /// clone or the key somewhere else.
    @Test func doesntFollowLinksPlantedInTheWorkspace() throws {
        let s = try Setup()
        let elsewhere = s.root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)

        let ssh = s.paths.privateDir("work").appendingPathComponent(".ssh")
        try FileManager.default.createSymbolicLink(at: ssh, withDestinationURL: elsewhere)
        #expect(s.run(["clone", "work", "git@github.com:me/proj.git"], runner: runner()) == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        try FileManager.default.removeItem(at: ssh)

        let repos = s.paths.reposDir("work")
        try FileManager.default.createSymbolicLink(at: repos, withDestinationURL: elsewhere)
        let r = runner()
        #expect(s.run(["clone", "work", "git@github.com:me/proj.git"], runner: r) == 1)
        #expect(!r.commandLines.contains { $0.hasPrefix("git clone") })
        #expect(s.err.all.last == "ERROR: \(repos.path) isn't a directory (a link?) — remove it and run this again.")
    }

    // MARK: - qs memory

    @Test func memoryClonesWithItsOwnKeyManifestAndIdentity() throws {
        let s = try Setup()
        let tokens = s.paths.privateDir("work")
        try "bad\n".write(to: tokens.appendingPathComponent("gh-token-a"), atomically: true, encoding: .utf8)
        try "good\n".write(to: tokens.appendingPathComponent("gh-token-b"), atomically: true, encoding: .utf8)
        let r = runner { call in
            call.tool == "gh" && call.arguments.first == "api"
                ? CommandResult(status: call.environment["GH_TOKEN"] == "good" ? 0 : 1) : nil
        }
        #expect(s.run(["memory", "work", "https://github.com/me/agent-memory"], runner: r) == 0)
        let dest = s.paths.memoryDir("work").path
        let host = CloneCommand.hostName()
        #expect(r.commandLines.contains("gh repo deploy-key add \(keyPath(s, "memory")).pub -R me/agent-memory --title qs:work:memory --allow-write"))
        #expect(r.commandLines.contains("git clone git@github.com:me/agent-memory.git \(dest)"))
        #expect(r.commandLines.contains("git -C \(dest) config user.name qs-work"))
        #expect(r.commandLines.contains("git -C \(dest) config user.email qs-work@\(host)"))
        #expect(r.commandLines.contains("sudo --user=qs-work /usr/bin/env ln -sfn \(dest) \(s.paths.sandboxHome("work").path)/memory"))
        #expect(r.calls.filter { $0.tool == "gh" && $0.arguments.first == "api" }.map { $0.environment["GH_TOKEN"] }
                == ["bad", "good"])
        #expect(try String(contentsOf: s.paths.memoryManifest("work"), encoding: .utf8) == "agent-memory\tme/agent-memory\t\n")
        #expect(!FileManager.default.fileExists(atPath: s.paths.clonesManifest("work").path))
        #expect(s.out.all.contains("Sandbox gh token can access me/agent-memory — agents can open memory PRs."))
        #expect(s.out.all.last == "  Commits as:   qs-work")
        #expect(s.err.all.isEmpty)
    }

    @Test func memoryWarnsWhenNoTokenSeesTheRepo() throws {
        let s = try Setup()
        #expect(s.run(["memory", "work", "me/m"], runner: runner()) == 0)
        #expect(s.err.all.last?.hasPrefix("WARNING: The sandbox's gh token can't see me/m") == true)
    }

    @Test func memoryRefusesASecondRepo() throws {
        let s = try Setup()
        try FileManager.default.createDirectory(at: s.paths.memoryDir("work"), withIntermediateDirectories: true)
        let r = runner()
        #expect(s.run(["memory", "work", "me/m"], runner: r) == 1)
        #expect(s.err.all.last == "ERROR: \(s.paths.memoryDir("work").path) already exists — this sandbox already has a memory repo attached.")
        #expect(r.calls.isEmpty)
    }

    @Test func checksTheCommandLineBeforeBuilding() throws {
        let s = try Setup()
        let a = { (w: [String]) -> QsArguments in
            guard case .run(let a) = QsCLI.parse(w) else { fatalError() }
            return a
        }
        #expect(QsCommands.problem(a(["clone", "work", "x", "--", "y"]), paths: s.paths)
                == "qs clone doesn't accept '--' args; clone returns to the host shell")
        #expect(QsCommands.problem(a(["memory", "work", "nope"]), paths: s.paths)
                == "Couldn't parse 'nope' — expected OWNER/REPO or a github.com URL")
        #expect(QsCommands.problem(a(["memory", "work", "me/m"]), paths: s.paths) == nil)
    }

    // MARK: - Pieces

    @Test func namesRepositoriesLikeBasename() {
        #expect(CloneCommand.repoName("git@github.com:me/proj.git") == "proj")
        #expect(CloneCommand.repoName("https://example.com/a/b/") == "b")
        #expect(CloneCommand.repoName("/srv/git/thing.git") == "thing")
        for bad in ["", "/", "https://example.com/..", "x/."] { #expect(CloneCommand.repoName(bad) == nil, "\(bad)") }
    }

    @Test func convertsOnlyGitHubHTTPS() {
        #expect(CloneCommand.sshURL("https://github.com/me/proj.git") == "git@github.com:me/proj.git")
        #expect(CloneCommand.sshURL("https://github.com/me/proj/") == "git@github.com:me/proj.git")
        #expect(CloneCommand.sshURL("https://github.com/me/proj/tree/main") == nil)
        #expect(CloneCommand.sshURL("https://gitlab.com/me/proj") == nil)
    }

    /// core.sshCommand goes through a shell again, so the key path must
    /// survive it.
    @Test func quotesForTheShell() throws {
        for word in ["/plain/path_1.x", "/ws dir/.ssh/key", "it's", "$(touch x)", ""] {
            let quoted = CloneCommand.shellQuote(word)
            let echo = Process()
            echo.executableURL = URL(fileURLWithPath: "/bin/sh")
            echo.arguments = ["-c", "printf %s \(quoted)"]
            let pipe = Pipe()
            echo.standardOutput = pipe
            try echo.run()
            echo.waitUntilExit()
            #expect(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == word)
        }
        #expect(CloneCommand.shellQuote("/plain/path") == "/plain/path")
    }
}
