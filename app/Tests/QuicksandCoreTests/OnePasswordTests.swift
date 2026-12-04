import Darwin
import Foundation
import Testing
@testable import QuicksandCore

/// Answers `op` calls from a script of handlers and records each call.
final class FakeRunner: CommandRunner, @unchecked Sendable {
    struct Call: Equatable {
        var tool: String
        var arguments: [String]
        var environment: [String: String]
    }

    let environment: [String: String]
    var installed: Set<String>
    var handler: (Call) -> CommandResult
    private let lock = NSLock()
    private var log: [Call] = []

    init(installed: Set<String> = ["op"], environment: [String: String] = [:],
         handler: @escaping (Call) -> CommandResult = { _ in CommandResult(status: 0) }) {
        self.installed = installed
        self.environment = environment
        self.handler = handler
    }

    var calls: [Call] { lock.withLock { log } }
    var commandLines: [String] { calls.map { ([$0.tool] + $0.arguments).joined(separator: " ") } }

    func find(_ tool: String) -> String? { installed.contains(tool) ? "/fake/\(tool)" : nil }

    func run(_ tool: String, _ arguments: [String], environment: [String: String],
             timeout: TimeInterval) -> CommandResult {
        let call = Call(tool: tool, arguments: arguments, environment: environment)
        lock.withLock { log.append(call) }
        return handler(call)
    }

    /// Attached runs go through the same handler; only the status counts.
    func runAttached(_ tool: String, _ arguments: [String], environment: [String: String]) -> Int32 {
        guard installed.contains(tool) else { return 127 }
        return run(tool, arguments, environment: environment, timeout: 0).status
    }
}

func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, stdout: Data(out.utf8)) }
func fail(_ err: String = "", status: Int32 = 1) -> CommandResult { CommandResult(status: status, stderr: Data(err.utf8)) }

@Suite struct OnePasswordTests {
    final class Setup {
        let root: URL
        let said = Collected()
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("qs-op-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("install"), withIntermediateDirectories: true)
        }
        var install: URL { root.appendingPathComponent("install") }
        var priv: URL { root.appendingPathComponent("priv") }
        var manifest: URL { install.appendingPathComponent("op-work") }
        var token: URL { priv.appendingPathComponent("op-token") }

        func context(_ runner: FakeRunner) -> ProviderContext {
            ProviderContext(sandbox: "work", privateDir: priv, installDir: install, runner: runner,
                            deadline: Date().addingTimeInterval(30), emit: { [said] in said.add($0.rendered) })
        }
        func provisioned() throws {
            try "qs-work\tquicksand-service-account\tqs-work\n".write(to: manifest, atomically: true, encoding: .utf8)
        }
    }

    /// The whole provisioning flow: signed in, vault absent, account minted.
    func provisionRunner() -> FakeRunner {
        FakeRunner { call in
            switch Array(call.arguments.prefix(2)) {
            case ["vault", "get"]: return fail()
            case ["service-account", "create"]: return ok("ops_fake-token\n")
            default: return ok()
            }
        }
    }

    @Test func provisionCreatesTheVaultAScopedAccountAndTheManifest() throws {
        let s = try Setup()
        let runner = provisionRunner()
        try OnePasswordProvider().provision(s.context(runner), write: false)
        #expect(runner.commandLines == [
            "op whoami",
            "op vault get qs-work",
            "op vault create qs-work",
            "op service-account create qs-work --expires-in 90d --vault qs-work:read_items --raw",
            "op item delete quicksand-service-account --vault qs-work",
            "op item create --category Password --title quicksand-service-account --vault qs-work password=ops_fake-token",
        ])
        #expect(try String(contentsOf: s.manifest, encoding: .utf8) == "qs-work\tquicksand-service-account\tqs-work\n")
        #expect(s.said.all.contains("Creating 1Password vault 'qs-work'..."))
        #expect(s.said.all.last == "(read-only; pass --write to let the sandbox store secrets back)")
    }

    @Test func provisionWithWriteGrantsWriteItems() throws {
        let s = try Setup()
        let runner = provisionRunner()
        try OnePasswordProvider().provision(s.context(runner), write: true)
        #expect(runner.commandLines.contains { $0.contains("--vault qs-work:read_items,write_items") })
        #expect(!s.said.all.contains { $0.contains("pass --write") })
    }

    @Test func provisionReusesAnExistingVault() throws {
        let s = try Setup()
        let runner = FakeRunner { call in
            call.arguments.starts(with: ["service-account", "create"]) ? ok("ops_fake-token") : ok()
        }
        try OnePasswordProvider().provision(s.context(runner), write: false)
        #expect(s.said.all.contains("1Password vault 'qs-work' already exists."))
        #expect(!runner.commandLines.contains("op vault create qs-work"))
    }

    @Test func provisionStopsWithAReasonItCantGetPast() throws {
        let s = try Setup()
        #expect(throws: ProviderError("op (1Password CLI) not found on host — install it first: https://1password.com/downloads/command-line/")) {
            try OnePasswordProvider().provision(s.context(FakeRunner(installed: [])), write: false)
        }
        #expect(throws: ProviderError("Not signed in to 1Password on the host — run 'op signin' (or unlock the desktop app with CLI integration on) first.")) {
            try OnePasswordProvider().provision(s.context(FakeRunner { _ in fail() }), write: false)
        }
        let taken = FakeRunner { call in call.arguments.starts(with: ["service-account"]) ? fail() : ok() }
        #expect(throws: ProviderError("Failed to create the service account (one named 'qs-work' may already exist — revoke it in 1Password, then retry).")) {
            try OnePasswordProvider().provision(s.context(taken), write: false)
        }
        let empty = FakeRunner { _ in ok() }
        #expect(throws: ProviderError("1Password returned an empty service-account token.")) {
            try OnePasswordProvider().provision(s.context(empty), write: false)
        }
        #expect(!FileManager.default.fileExists(atPath: s.manifest.path))
    }

    @Test func refreshStagesTheTokenOwnerOnly() throws {
        let s = try Setup()
        try s.provisioned()
        let old = umask(0)
        defer { umask(old) }
        let runner = FakeRunner { _ in ok("ops_staged-token\n") }
        #expect(OnePasswordProvider().refresh(s.context(runner)) == .ok)
        #expect(runner.commandLines == ["op read op://qs-work/quicksand-service-account/password"])
        #expect(try String(contentsOf: s.token, encoding: .utf8) == "ops_staged-token\n")
        var st = stat()
        stat(s.token.path, &st)
        #expect(st.st_mode & 0o777 == 0o600)
        #expect(s.said.all.isEmpty)
    }

    @Test func refreshDoesNothingForASandboxWithout1Password() throws {
        let s = try Setup()
        let runner = FakeRunner()
        #expect(OnePasswordProvider().refresh(s.context(runner)) == .ok)
        #expect(runner.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: s.token.path))
    }

    @Test func refreshWarnsButGoesOnWhenTheVaultIsLocked() throws {
        let s = try Setup()
        try s.provisioned()
        let runner = FakeRunner { _ in fail("[ERROR] 2026/11/18 connecting to desktop app: not running\n") }
        #expect(OnePasswordProvider().refresh(s.context(runner)) == .ok)
        #expect(s.said.all == ["WARNING: Could not read the 1Password token for 'work' (op said: [ERROR] 2026/11/18 connecting to desktop app: not running) — unlock 1Password or re-run 'qs op-auth work'. Continuing without it."])
        #expect(!FileManager.default.fileExists(atPath: s.token.path))
    }

    @Test func refreshRetriesWithTheAppIntegrationStated() throws {
        let s = try Setup()
        try s.provisioned()
        // op as it behaves when macOS hides 1Password's settings file from it.
        let runner = FakeRunner { call in
            call.environment["OP_BIOMETRIC_UNLOCK_ENABLED"] == "true" ? ok("ops_via-env")
                : fail("No accounts configured for use with 1Password CLI.")
        }
        #expect(OnePasswordProvider().refresh(s.context(runner)) == .ok)
        #expect(runner.calls.count == 2)
        #expect(runner.calls[0].environment.isEmpty)
        #expect(try String(contentsOf: s.token, encoding: .utf8) == "ops_via-env\n")
        #expect(s.said.all.isEmpty)

        // Already stated by the caller: no second try.
        let s2 = try Setup()
        try s2.provisioned()
        let stated = FakeRunner(environment: ["OP_BIOMETRIC_UNLOCK_ENABLED": "true"]) { _ in fail("locked") }
        _ = OnePasswordProvider().refresh(s2.context(stated))
        #expect(stated.calls.count == 1)
    }

    @Test func refreshReportsATimeout() throws {
        let s = try Setup()
        try s.provisioned()
        let runner = FakeRunner { _ in CommandResult(status: 124, timedOut: true) }
        #expect(OnePasswordProvider().refresh(s.context(runner)) == .timedOut)
        #expect(runner.calls.count == 1)
    }

    @Test func refreshWithoutOpOnTheHostWarns() throws {
        let s = try Setup()
        try s.provisioned()
        #expect(OnePasswordProvider().refresh(s.context(FakeRunner(installed: []))) == .ok)
        #expect(s.said.all == ["WARNING: op (1Password CLI) not on host — can't load the token for 'work'. Continuing without it."])
    }

    @Test func cleanupDeletesTheTokenItemAndRemindsAboutTheAccount() throws {
        let s = try Setup()
        try s.provisioned()
        let runner = FakeRunner()
        #expect(OnePasswordProvider().cleanup(s.context(runner)) == .ok)
        #expect(runner.commandLines == ["op item delete quicksand-service-account --vault qs-work"])
        #expect(s.said.all == [
            "Removed the stored token item from vault 'qs-work'.",
            "WARNING: Revoke the service account 'qs-work' in 1Password (no CLI to do it):",
            "WARNING:   https://my.1password.com → Developer → Service Accounts → qs-work → Revoke Token",
            "Left 1Password vault 'qs-work' and its secrets intact.",
        ])
        #expect(!FileManager.default.fileExists(atPath: s.manifest.path))
    }

    @Test func readsTheManifestLikeBash() throws {
        let s = try Setup()
        try "qs-work\t\tquicksand-service-account\tqs-work".write(to: s.manifest, atomically: true, encoding: .utf8)
        let m = try #require(OnePasswordProvider().readManifest(s.context(FakeRunner())))
        #expect(m.vault == "qs-work" && m.item == "quicksand-service-account" && m.account == "qs-work")
    }

    @Test func summarisesOpsErrorOnOneLine() {
        #expect(OnePasswordProvider.summary(of: Data("a\tb\n\nc  d\ne\nf\n".utf8)) == "a b c d")
        #expect(OnePasswordProvider.summary(of: Data(String(repeating: "é", count: 200).utf8)).utf8.count <= 300)
    }
}

@Suite struct CredentialsCommandTests {
    func run(_ args: [String], runner: FakeRunner = FakeRunner(),
             providers: [CredentialProvider] = CredentialProviders.all) -> (status: Int32, out: [String], err: [String]) {
        let out = Collected(), err = Collected()
        let status = CredentialsCommand.run(args, runner: runner, providers: providers,
                                            out: { out.add($0) }, err: { err.add($0) })
        return (status, out.all, err.all)
    }

    var dirs: [String] { ["--sandbox", "work", "--private-dir", "/tmp/qs-cc-priv", "--install-dir", "/tmp/qs-cc-\(UUID().uuidString)"] }

    @Test func provisionPrintsLikeQsAndFailsWithAnError() {
        let r = run(["provision", "--provider", "op"] + dirs, runner: FakeRunner(installed: []))
        #expect(r.status == 1)
        #expect(r.err == ["ERROR: op (1Password CLI) not found on host — install it first: https://1password.com/downloads/command-line/"])
    }

    @Test func refreshRunsEveryProviderAndNeverFails() {
        let slow = StubProvider(name: "op", says: ["Refreshing...", "WARNING: locked"], outcome: .timedOut)
        let r = run(["refresh"] + dirs, providers: [slow])
        #expect(r.status == 0)
        #expect(r.out == ["Refreshing..."])
        #expect(r.err.first == "WARNING: locked")
        #expect(r.err.last?.hasPrefix("WARNING: the op credential refresh gave up after 120s") == true)
        #expect(slow.seen.first?.sandbox == "work")
    }

    @Test func refusesWhatQsBashWouldNeverSend() {
        #expect(run([]).status == 2)
        #expect(run(["frobnicate"] + dirs).status == 2)
        #expect(run(["refresh", "--sandbox", "bad/name", "--private-dir", "/a", "--install-dir", "/b"]).status == 2)
        #expect(run(["refresh", "--sandbox", "work", "--private-dir", "rel", "--install-dir", "/b"]).status == 2)
        #expect(run(["provision", "--provider", "gh"] + dirs).status == 2)
        #expect(run(["refresh", "--bogus"] + dirs).status == 2)
    }
}
