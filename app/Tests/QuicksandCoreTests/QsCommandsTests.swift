import Darwin
import Foundation
import Testing
@testable import QuicksandCore

@Suite struct QsCommandsTests {
    final class Setup {
        let root: URL
        let paths: QuicksandPaths
        let client: URL
        let out = Collected(), err = Collected()
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("qs-cmd-\(UUID().uuidString)")
            paths = QuicksandPaths(usersDir: root.appendingPathComponent("Users"),
                                   sharedDir: root.appendingPathComponent("Shared"),
                                   installDir: root.appendingPathComponent("config"),
                                   socketDir: root.appendingPathComponent("sockets"))
            try FileManager.default.createDirectory(at: paths.privateDir("work"), withIntermediateDirectories: true)
            client = root.appendingPathComponent("config/qs-docker")
            try FileManager.default.createDirectory(at: client.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/bash\necho client\n".write(to: client, atomically: true, encoding: .utf8)
        }
        var marker: URL { paths.dockerMarker("work") }
        var staged: URL { paths.privateDir("work").appendingPathComponent("bin/qs-docker") }

        func run(_ words: [String], runner: FakeRunner = FakeRunner(installed: ["docker"]),
                 prompt: FakePrompt = FakePrompt(interactive: false, answers: [])) -> Int32 {
            guard case .run(let a) = QsCLI.parse(words) else { Issue.record("didn't parse \(words)"); return -1 }
            return QsCommands.run(a, paths: paths, runner: runner, prompt: prompt,
                                  configDir: client.deletingLastPathComponent(), hostUser: "you",
                                  hostHome: root.appendingPathComponent("hosthome"), out: { [out] in out.add($0) }, err: { [err] in err.add($0) })
        }
    }

    func args(_ words: [String]) -> QsArguments {
        guard case .run(let a) = QsCLI.parse(words) else { fatalError("didn't parse \(words)") }
        return a
    }

    // MARK: - Which commands, and the checks before building

    @Test func handlesTheSwiftCommandsOnly() {
        #expect(QsArguments.Command.allCases.filter(QsCommands.handles).map(\.rawValue).sorted()
                == ["clone", "docker", "gcp-auth", "gcp-token", "gh-auth", "memory", "op-auth", "ssh-auth"])
    }

    @Test func refusesBadCommandLinesBeforeBuilding() throws {
        let s = try Setup()
        #expect(QsCommands.problem(args(["docker", "work", "--", "x"]), paths: s.paths) == "qs docker doesn't accept '--' args")
        #expect(QsCommands.problem(args(["gcp-auth", "work"]), paths: s.paths)
                == "Specify at least one project to grant access on: qs gcp-auth work PROJECT [PROJECT ...]")
        #expect(QsCommands.problem(args(["gh-auth", "work", "not-a-repo"]), paths: s.paths)
                == "Couldn't parse 'not-a-repo' — expected OWNER/REPO or a github.com URL")
        #expect(QsCommands.problem(args(["gh-auth", "work"]), paths: s.paths) == "Specify which repo: qs gh-auth work OWNER/REPO")
        #expect(QsCommands.problem(args(["gcp-auth", "work", "p1"]), paths: s.paths) == nil)
        #expect(QsCommands.problem(args(["op-auth", "work"]), paths: s.paths) == nil)
    }

    // MARK: - GitHub repos

    @Test func parsesRepoReferencesLikeQsBash() {
        for text in ["octo/Hi", "https://github.com/octo/Hi.git", "https://github.com/octo/Hi",
                     "https://github.com/octo/Hi/", "git@github.com:octo/Hi.git", "http://github.com/octo/Hi"] {
            #expect(GitHubRepoRef.parse(text) == GitHubRepoRef(owner: "octo", repo: "Hi", name: "Hi"), "\(text)")
        }
        for text in ["not-a-repo", "a/b/c", "/b", "a/", "https://gitlab.com/a/b"] {
            #expect(GitHubRepoRef.parse(text) == nil, "\(text)")
        }
    }

    @Test func findsTheOnlyGitHubClone() throws {
        let s = try Setup()
        let manifest = s.paths.clonesManifest("work")
        try FileManager.default.createDirectory(at: s.paths.installDir, withIntermediateDirectories: true)
        try "proj\tme/proj-repo\t\nlocal\t\t/some/path\n".write(to: manifest, atomically: true, encoding: .utf8)
        // The token file goes by the clone's recorded name.
        #expect(GitHubRepoRef.singleClone(manifest: manifest) == GitHubRepoRef(owner: "me", repo: "proj-repo", name: "proj"))
        try "a\tme/a\t\nb\tme/b\t\n".write(to: manifest, atomically: true, encoding: .utf8)
        #expect(GitHubRepoRef.singleClone(manifest: manifest) == nil)
        try "local\t\t/some/path\n".write(to: manifest, atomically: true, encoding: .utf8)
        #expect(GitHubRepoRef.singleClone(manifest: manifest) == nil)
    }

    // MARK: - The credential commands reach their providers

    @Test func credentialCommandsGoToTheirProviders() throws {
        let s = try Setup()
        #expect(s.run(["op-auth", "work"], runner: FakeRunner(installed: [])) == 1)
        #expect(s.err.all.last == "ERROR: op (1Password CLI) not found on host — install it first: https://1password.com/downloads/command-line/")
        #expect(s.run(["gcp-token", "work"], runner: FakeRunner(installed: ["gcloud"])) == 1)
        #expect(s.err.all.last == "ERROR: No GCP service account recorded for 'work' — run: qs gcp-auth work TARGET_PROJECT")
        #expect(s.run(["gcp-auth", "work", "target-proj"], runner: FakeRunner(installed: ["gcloud"])) == 1)
        #expect(s.err.all.last == "ERROR: qs gcp-auth needs an interactive terminal to confirm the owner project.")
    }

    @Test func ghAuthAsksAboutTheResolvedRepo() throws {
        let s = try Setup()
        try FileManager.default.createDirectory(at: s.paths.installDir, withIntermediateDirectories: true)
        try "proj\tme/proj-repo\t\n".write(to: s.paths.clonesManifest("work"), atomically: true, encoding: .utf8)
        let prompt = FakePrompt(answers: ["github_pat_abc"])
        #expect(s.run(["gh-auth", "work"], runner: FakeRunner(installed: []), prompt: prompt) == 0)
        #expect(s.out.all.contains { $0.contains("target_name=me") })
        let token = s.paths.privateDir("work").appendingPathComponent("gh-token-proj")
        #expect(try String(contentsOf: token, encoding: .utf8) == "github_pat_abc\n")
    }

    // MARK: - qs docker

    @Test func dockerOnWritesTheMarkerAndStagesTheClient() throws {
        let s = try Setup()
        #expect(s.run(["docker", "work"]) == 0)
        var st = stat()
        #expect(stat(s.marker.path, &st) == 0 && st.st_mode & 0o777 == 0o644 && st.st_size == 0)
        #expect(stat(s.staged.path, &st) == 0 && st.st_mode & 0o777 == 0o755)
        #expect(try String(contentsOf: s.staged, encoding: .utf8) == "#!/bin/bash\necho client\n")
        #expect(s.out.all[1] == "Docker enabled for 'work':")
        #expect(s.out.all[2] == "  Engine:  /fake/docker (runs as you; policy enforced host-side)")
        #expect(s.out.all[3] == "  Socket:  \(s.paths.socket(.docker).path) (served by Quicksand.app, which must be running)")
        // Running it again just refreshes it.
        #expect(s.run(["docker", "work"]) == 0)
    }

    @Test func dockerOffRemovesBoth() throws {
        let s = try Setup()
        _ = s.run(["docker", "work"])
        #expect(s.run(["docker", "work", "off"]) == 0)
        #expect(!FileManager.default.fileExists(atPath: s.marker.path))
        #expect(!FileManager.default.fileExists(atPath: s.staged.path))
        #expect(s.out.all.last == "Docker disabled for 'work'.")
        // Off when it was never on is fine too.
        #expect(s.run(["docker", "work", "off"]) == 0)
    }

    @Test func dockerNeedsTheDockerCLI() throws {
        let s = try Setup()
        #expect(s.run(["docker", "work"], runner: FakeRunner(installed: [])) == 1)
        #expect(s.err.all == ["ERROR: docker CLI not found on host — install OrbStack or Docker Desktop first."])
        #expect(!FileManager.default.fileExists(atPath: s.marker.path))
    }

    /// The workspace is the sandbox's to write: a link it plants must not
    /// send the client somewhere else.
    @Test func dockerDoesntFollowLinksPlantedInTheWorkspace() throws {
        let s = try Setup()
        let elsewhere = s.root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let victim = elsewhere.appendingPathComponent("victim")
        try "precious\n".write(to: victim, atomically: true, encoding: .utf8)

        // A link at the client's own path is replaced, not followed...
        try FileManager.default.createDirectory(at: s.staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: s.staged, withDestinationURL: victim)
        #expect(s.run(["docker", "work"]) == 0)
        #expect(try String(contentsOf: victim, encoding: .utf8) == "precious\n")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: s.staged.path)) == nil)

        // ...and a linked bin/ directory is refused.
        let bin = s.staged.deletingLastPathComponent()
        try FileManager.default.removeItem(at: bin)
        try FileManager.default.createSymbolicLink(at: bin, withDestinationURL: elsewhere)
        #expect(s.run(["docker", "work"]) == 1)
        #expect(!FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("qs-docker").path))
    }

    // MARK: - Building through qs.bash

    @Test func buildsWithTheSameOptions() {
        #expect(LegacyCLI.ensureBuiltArguments(args(["docker", "work"])) == ["_ensure-built", "work"])
        #expect(LegacyCLI.ensureBuiltArguments(args(["-r", "-n", "-x", "-vv", "gh-auth", "work"]))
                == ["_ensure-built", "work", "--rebuild", "--no-build", "--no-sandbox", "-v", "-v"])
    }

    @Test func runsQsBashAndReportsItsStatus() throws {
        let s = try Setup()
        let log = s.root.appendingPathComponent("log")
        let fake = s.root.appendingPathComponent("fake-qs.bash")
        try """
        printf '%s\\n' "$*" "args=${QUICKSAND_ARGS-unset} verbose=${QS_VERBOSE-unset}" > '\(log.path)'
        exit 3
        """.write(to: fake, atomically: true, encoding: .utf8)
        let status = LegacyCLI.ensureBuilt(args(["-v", "docker", "work"]), script: fake,
                                           environment: ["PATH": "/usr/bin:/bin", "QUICKSAND_ARGS": "-r", "QS_VERBOSE": "1"])
        #expect(status == 3)
        #expect(try String(contentsOf: log, encoding: .utf8) == "_ensure-built work -v\nargs=unset verbose=unset\n")
    }
}
