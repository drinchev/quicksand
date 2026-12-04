import Darwin
import Foundation
import Testing
@testable import QuicksandCore

/// Answers questions from a script and records each prompt.
final class FakePrompt: TerminalPrompt, @unchecked Sendable {
    let isInteractive: Bool
    private var answers: [String?]
    private(set) var asked: [String] = []
    /// `answer` for every question, or `answers` in order (nil once they
    /// run out, like end of input).
    init(interactive: Bool = true, answer: String?) {
        self.isInteractive = interactive
        self.answers = [answer]
        self.repeats = true
    }
    init(interactive: Bool = true, answers: [String?]) {
        self.isInteractive = interactive
        self.answers = answers
        self.repeats = false
    }
    private let repeats: Bool
    private func next(_ prompt: String) -> String? {
        asked.append(prompt)
        if repeats { return answers[0] }
        return answers.isEmpty ? nil : answers.removeFirst()
    }
    func readLine(_ prompt: String) -> String? { next(prompt) }
    func readSecret(_ prompt: String) -> String? { next(prompt) }
}

@Suite struct GitHubTests {
    final class Setup {
        let root: URL
        let said = Collected()
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("qs-gh-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        var priv: URL { root.appendingPathComponent("priv") }
        var token: URL { priv.appendingPathComponent("gh-token-Hi") }

        func context(_ runner: FakeRunner) -> ProviderContext {
            ProviderContext(sandbox: "demo", privateDir: priv, installDir: root, runner: runner,
                            deadline: Date().addingTimeInterval(30), emit: { [said] in said.add($0.rendered) })
        }
        func provision(_ runner: FakeRunner, _ prompt: FakePrompt, tokenName: String = "Hi") throws {
            try GitHubProvider().provision(context(runner), owner: "octo", repo: "Hi", tokenName: tokenName, prompt: prompt)
        }
    }

    @Test func urlEncodeLeavesOnlyUnreservedCharacters() {
        #expect(GitHubProvider.urlEncode("qs:demo:my repo") == "qs%3Ademo%3Amy%20repo")
        #expect(GitHubProvider.urlEncode("a.b~c_d-e") == "a.b~c_d-e")
        #expect(GitHubProvider.urlEncode("é/&") == "%C3%A9%2F%26")
    }

    @Test func theTokenPageIsPrefilled() {
        #expect(GitHubProvider.newTokenURL(sandbox: "demo", owner: "octo", repo: "Hi", tokenName: "Hi")
            == "https://github.com/settings/personal-access-tokens/new?name=qs%3Ademo%3AHi"
            + "&description=quicksand%20sandbox%20token%20for%20octo%2FHi&target_name=octo&expires_in=90"
            + "&contents=read&pull_requests=write&actions=write&checks=read&statuses=read&actions_variables=read")
    }

    @Test func aValidatedTokenIsSavedOwnerOnly() throws {
        let s = try Setup()
        let runner = FakeRunner(installed: ["gh"]) { _ in ok() }
        let prompt = FakePrompt(answer: "  github_pat_abc  ")
        try s.provision(runner, prompt)

        #expect(prompt.asked == ["Paste token (hidden), or Enter to skip: "])
        // Checked against the repo, with the token in the environment only.
        #expect(runner.calls == [.init(tool: "gh", arguments: ["api", "repos/octo/Hi"],
                                       environment: ["GH_TOKEN": "github_pat_abc"])])
        #expect(try String(contentsOf: s.token, encoding: .utf8) == "github_pat_abc\n")
        var st = stat()
        #expect(stat(s.token.path, &st) == 0 && st.st_mode & 0o777 == 0o600)
        #expect(s.said.all.contains { $0.contains("https://github.com/settings/personal-access-tokens/new?") })
        #expect(s.said.all.last == "Token saved for octo/Hi — 'gh' signs in automatically inside the sandbox.")
    }

    @Test func aTokenThatDoesntValidateIsNotSaved() throws {
        let s = try Setup()
        let runner = FakeRunner(installed: ["gh"]) { _ in fail("HTTP 404") }
        try s.provision(runner, FakePrompt(answer: "github_pat_wrong"))
        #expect(!FileManager.default.fileExists(atPath: s.token.path))
        #expect(s.said.all.last?.hasPrefix("WARNING: Token didn't validate for octo/Hi") == true)
        #expect(s.said.all.last?.hasSuffix("Retry with: qs gh-auth demo octo/Hi") == true)
    }

    @Test func withoutGhTheTokenIsSavedUnchecked() throws {
        let s = try Setup()
        let runner = FakeRunner(installed: [])
        try s.provision(runner, FakePrompt(answer: "github_pat_abc"))
        #expect(runner.calls.isEmpty)
        #expect(s.said.all.contains("WARNING: gh not on host — saving token without validation."))
        #expect(FileManager.default.fileExists(atPath: s.token.path))
    }

    @Test func enterOrEndOfInputSkips() throws {
        for answer in ["", "   ", nil] as [String?] {
            let s = try Setup()
            let runner = FakeRunner(installed: ["gh"])
            try s.provision(runner, FakePrompt(answer: answer))
            #expect(runner.calls.isEmpty)
            #expect(s.said.all.last == "Skipped gh setup for octo/Hi.")
            #expect(!FileManager.default.fileExists(atPath: s.priv.path))
        }
    }

    @Test func withoutATerminalNothingIsAskedOrSaid() throws {
        let s = try Setup()
        let prompt = FakePrompt(interactive: false, answer: "github_pat_abc")
        try s.provision(FakeRunner(installed: ["gh"]), prompt)
        #expect(prompt.asked.isEmpty)
        #expect(s.said.all.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: s.priv.path))
    }

    @Test func aTokenWithControlCharactersIsRefused() throws {
        let s = try Setup()
        let runner = FakeRunner(installed: ["gh"])
        try s.provision(runner, FakePrompt(answer: "github_pat_\u{1b}[2Jabc"))
        #expect(runner.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: s.token.path))
    }

    @Test func namesThatCouldEscapeTheFileOrURLAreRefused() throws {
        let s = try Setup()
        for bad in ["../x", "a/b", "", "a b", "a&b=c"] {
            #expect(throws: ProviderError.self) {
                try s.provision(FakeRunner(), FakePrompt(answer: "github_pat_abc"), tokenName: bad)
            }
        }
        #expect(throws: ProviderError.self) {
            try GitHubProvider().provision(s.context(FakeRunner()), owner: "oc/to", repo: "Hi", tokenName: "Hi",
                                           prompt: FakePrompt(answer: nil))
        }
        // GitHub allows these.
        try s.provision(FakeRunner(), FakePrompt(answer: nil), tokenName: ".github")
    }

    @Test func refreshHasNothingToDo() throws {
        let s = try Setup()
        let runner = FakeRunner()
        #expect(GitHubProvider().refresh(s.context(runner)) == .ok)
        #expect(runner.calls.isEmpty && s.said.all.isEmpty)
    }

    @Test func cleanupRemindsAboutEachStagedToken() throws {
        let s = try Setup()
        try FileManager.default.createDirectory(at: s.priv.appendingPathComponent("gh-token-dir"), withIntermediateDirectories: true)
        for name in ["gh-token-b", "gh-token-a", "op-token"] {
            FileManager.default.createFile(atPath: s.priv.appendingPathComponent(name).path, contents: Data())
        }
        #expect(GitHubProvider().cleanup(s.context(FakeRunner())) == .ok)
        #expect(s.said.all == ["a", "b"].map {
            "WARNING: A fine-grained PAT was saved for '\($0)'; it can't be revoked via API. If you no longer need it, delete it at https://github.com/settings/tokens?type=beta"
        })
    }

    @Test func cleanupOfAnUnsetSandboxIsSilent() throws {
        let s = try Setup()
        #expect(GitHubProvider().cleanup(s.context(FakeRunner())) == .ok)
        #expect(s.said.all.isEmpty)
    }

    @Test func theCommandProvisionsGitHubWithTheRepoAsTheDefaultName() throws {
        let s = try Setup()
        let out = Collected(), err = Collected()
        let status = CredentialsCommand.run(
            ["provision", "--provider", "gh", "--owner", "octo", "--repo", "Hi",
             "--sandbox", "demo", "--private-dir", s.priv.path, "--install-dir", s.root.path],
            runner: FakeRunner(installed: ["gh"]), prompt: FakePrompt(answer: "github_pat_abc"),
            out: { out.add($0) }, err: { err.add($0) })
        #expect(status == 0)
        #expect(err.all.isEmpty)
        #expect(FileManager.default.fileExists(atPath: s.token.path))
    }

    @Test func theCommandFailsOnABadName() throws {
        let s = try Setup()
        let err = Collected()
        let status = CredentialsCommand.run(
            ["provision", "--provider", "gh", "--owner", "octo", "--repo", "Hi", "--token-name", "../x",
             "--sandbox", "demo", "--private-dir", s.priv.path, "--install-dir", s.root.path],
            runner: FakeRunner(), prompt: FakePrompt(answer: nil), out: { _ in }, err: { err.add($0) })
        #expect(status == 1)
        #expect(err.all == ["ERROR: Invalid GitHub token name '../x'."])
    }

    @Test func gitHubIsAmongTheProviders() {
        #expect(CredentialProviders.all.contains { $0.name == "gh" })
    }
}
