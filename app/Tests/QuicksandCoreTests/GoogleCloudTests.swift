import Darwin
import Foundation
import Testing
@testable import QuicksandCore

@Suite struct GoogleCloudTests {
    static let sa = "qs-work@owner-proj.iam.gserviceaccount.com"

    final class Setup {
        let root: URL
        let said = Collected()
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("qs-gcp-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("install"), withIntermediateDirectories: true)
        }
        var install: URL { root.appendingPathComponent("install") }
        var priv: URL { root.appendingPathComponent("priv") }
        var manifest: URL { install.appendingPathComponent("gcp-work") }
        var account: URL { install.appendingPathComponent("gcp-work.account") }
        func staged(_ name: String) -> URL { priv.appendingPathComponent(name) }
        func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

        func context(_ runner: FakeRunner, sandbox: String = "work") -> ProviderContext {
            ProviderContext(sandbox: sandbox, privateDir: priv, installDir: install, runner: runner,
                            deadline: Date().addingTimeInterval(30), emit: { [said] in said.add($0.rendered) })
        }
        func recorded(_ text: String = "owner-proj\t\(GoogleCloudTests.sa)\n") throws {
            try text.write(to: account, atomically: true, encoding: .utf8)
        }
        func stage(_ name: String, _ text: String, age: TimeInterval = 0) throws {
            try FileManager.default.createDirectory(at: priv, withIntermediateDirectories: true)
            try text.write(to: staged(name), atomically: true, encoding: .utf8)
            if age > 0 {
                try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)],
                                                      ofItemAtPath: staged(name).path)
            }
        }
    }

    /// gcloud for the whole provisioning flow: account absent → created,
    /// grants succeed, you're signed in, the token mints.
    func gcloud(describe: Bool = false, grant: @escaping (String) -> Bool = { _ in true },
                environment: [String: String] = [:]) -> FakeRunner {
        FakeRunner(installed: ["gcloud"], environment: environment) { call in
            let a = call.arguments
            if a.prefix(2) == ["projects", "add-iam-policy-binding"] { return grant(a[2] + " " + a[4]) ? ok() : fail() }
            switch Array(a.prefix(3)) {
            case ["config", "get-value", "project"]: return ok("owner-proj\n")
            case ["iam", "service-accounts", "describe"]: return describe ? ok() : fail()
            default: break
            }
            switch Array(a.prefix(2)) {
            case ["auth", "list"]: return ok("you@example.com\n")
            case ["auth", "print-access-token"]: return ok("ya29.fake-token\n")
            default: return ok()
            }
        }
    }

    // MARK: - Names

    @Test func serviceAccountIDsFollowGCPsRules() throws {
        #expect(try GoogleCloudProvider.serviceAccountID("My_Work") == "qs-my-work")
        #expect(throws: ProviderError.self) { try GoogleCloudProvider.serviceAccountID("ab") }
        #expect(throws: ProviderError.self) { try GoogleCloudProvider.serviceAccountID(String(repeating: "a", count: 28)) }
        #expect(throws: ProviderError.self) { try GoogleCloudProvider.serviceAccountID("work-") }
    }

    @Test func projectsMustLookLikeProjects() {
        #expect(GoogleCloudProvider.isTargetProject("metadata-dev-4d18"))
        #expect(GoogleCloudProvider.isTargetProject("example.com:legacy"))
        #expect(!GoogleCloudProvider.isTargetProject("--impersonate-service-account=x"))
        #expect(!GoogleCloudProvider.isTargetProject("Proj"))
        #expect(!GoogleCloudProvider.isProjectID("example.com:legacy"))
    }

    // MARK: - provision

    @Test func provisionCreatesTheAccountGrantsRolesAndMintsTheFirstToken() throws {
        let s = try Setup()
        let runner = gcloud()
        let prompt = FakePrompt(answers: [""])
        try GoogleCloudProvider().provision(s.context(runner), projects: ["metadata-dev-4d18", "shared-fad1"],
                                            prompt: prompt)

        #expect(prompt.asked == ["Service-account owner project [owner-proj]: "])
        let sa = Self.sa
        #expect(runner.commandLines == [
            "gcloud config get-value project",
            "gcloud iam service-accounts describe \(sa) --project=owner-proj",
            "gcloud iam service-accounts create qs-work --project=owner-proj --display-name=Quicksand sandbox: work",
            "gcloud projects add-iam-policy-binding metadata-dev-4d18 --member=serviceAccount:\(sa) --role=roles/viewer --condition=None",
            "gcloud projects add-iam-policy-binding metadata-dev-4d18 --member=serviceAccount:\(sa) --role=roles/artifactregistry.reader --condition=None",
            "gcloud projects add-iam-policy-binding shared-fad1 --member=serviceAccount:\(sa) --role=roles/viewer --condition=None",
            "gcloud projects add-iam-policy-binding shared-fad1 --member=serviceAccount:\(sa) --role=roles/artifactregistry.reader --condition=None",
            "gcloud auth list --filter=status:ACTIVE --format=value(account)",
            "gcloud iam service-accounts add-iam-policy-binding \(sa) --member=user:you@example.com --role=roles/iam.serviceAccountTokenCreator --project=owner-proj",
            "gcloud auth print-access-token --impersonate-service-account=\(sa)",
        ])
        #expect(s.read(s.manifest) == [
            "owner-proj\t\(sa)\tmetadata-dev-4d18\troles/viewer",
            "owner-proj\t\(sa)\tmetadata-dev-4d18\troles/artifactregistry.reader",
            "owner-proj\t\(sa)\tshared-fad1\troles/viewer",
            "owner-proj\t\(sa)\tshared-fad1\troles/artifactregistry.reader",
        ].map { $0 + "\n" }.joined())
        #expect(s.read(s.account) == "owner-proj\t\(sa)\n")
        #expect(s.read(s.staged("gcp-token")) == "ya29.fake-token\n")
        #expect(s.read(s.staged("gcp-project")) == "metadata-dev-4d18\n")
        #expect(s.read(s.staged("gcp-sa")) == "\(sa)\n")
        var st = stat()
        #expect(stat(s.staged("gcp-token").path, &st) == 0 && st.st_mode & 0o777 == 0o600)
        #expect(s.said.all.last == "Service account ready — gcloud/gsutil run as \(sa) inside the sandbox (default project metadata-dev-4d18).")
    }

    @Test func provisionTakesTheOwnerYouTypeAndHonoursQS_GCP_ROLES() throws {
        let s = try Setup()
        let runner = gcloud(describe: true, environment: ["QS_GCP_ROLES": "roles/storage.admin, ,roles/run.viewer"])
        try GoogleCloudProvider().provision(s.context(runner), projects: ["target-proj"],
                                            prompt: FakePrompt(answers: ["  other-proj "]))
        let sa = "qs-work@other-proj.iam.gserviceaccount.com"
        #expect(s.said.all.contains("Service account \(sa) already exists."))
        #expect(!runner.commandLines.contains { $0.contains("service-accounts create") })
        #expect(s.read(s.manifest) == "other-proj\t\(sa)\ttarget-proj\troles/storage.admin\nother-proj\t\(sa)\ttarget-proj\troles/run.viewer\n")
    }

    @Test func provisionWarnsAboutARoleItCantGrantAndRecordsTheRest() throws {
        let s = try Setup()
        let runner = gcloud(grant: { $0 != "target-proj --role=roles/viewer" })
        try GoogleCloudProvider().provision(s.context(runner), projects: ["target-proj"], prompt: FakePrompt(answers: [""]))
        #expect(s.said.all.contains("WARNING: Failed to grant roles/viewer on target-proj — you may lack setIamPolicy there. Continuing; the token is still minted."))
        #expect(s.read(s.manifest) == "owner-proj\t\(Self.sa)\ttarget-proj\troles/artifactregistry.reader\n")
        #expect(s.read(s.account) == "owner-proj\t\(Self.sa)\n")
    }

    @Test func reprovisioningDoesntRecordAGrantTwice() throws {
        let s = try Setup()
        for _ in 0..<2 {
            try GoogleCloudProvider().provision(s.context(gcloud()), projects: ["target-proj"], prompt: FakePrompt(answers: [""]))
        }
        #expect(s.read(s.manifest)?.split(separator: "\n").count == 2)
    }

    @Test func provisionStopsWithAReasonItCantGetPast() throws {
        let s = try Setup()
        func reason(_ runner: FakeRunner, projects: [String] = ["target-proj"],
                    prompt: FakePrompt = FakePrompt(answers: [""])) -> String? {
            do { try GoogleCloudProvider().provision(s.context(runner), projects: projects, prompt: prompt); return nil }
            catch { return (error as? ProviderError)?.message }
        }
        #expect(reason(FakeRunner(installed: [])) == "gcloud not found on host — install the Google Cloud SDK and run 'gcloud auth login' first.")
        #expect(reason(gcloud(), projects: []) == "Specify at least one project to grant access on: qs gcp-auth work PROJECT [PROJECT ...]")
        #expect(reason(gcloud(), projects: ["-x"]) == "Invalid GCP project '-x'.")
        #expect(reason(gcloud(), prompt: FakePrompt(interactive: false, answers: [])) == "qs gcp-auth needs an interactive terminal to confirm the owner project.")
        #expect(reason(gcloud(), prompt: FakePrompt(answers: ["Bad Proj"])) == "Invalid owner project 'Bad Proj'.")
        let unset = FakeRunner(installed: ["gcloud"]) { $0.arguments.first == "config" ? ok("(unset)\n") : ok() }
        #expect(reason(unset, prompt: FakePrompt(answers: [nil])) == "Owner project required.")
        let signedOut = FakeRunner(installed: ["gcloud"]) { call in
            call.arguments.prefix(2) == ["auth", "list"] ? ok("") : (call.arguments.first == "config" ? ok("owner-proj") : ok())
        }
        #expect(reason(signedOut) == "No active gcloud account on host — run 'gcloud auth login' first.")
        #expect(!FileManager.default.fileExists(atPath: s.account.path))
    }

    @Test func provisionAsksWithoutADefaultWhenGcloudHasNoProject() throws {
        let s = try Setup()
        let runner = FakeRunner(installed: ["gcloud"]) { call in
            switch Array(call.arguments.prefix(2)) {
            case ["config", "get-value"]: return ok("(unset)\n")
            case ["auth", "list"]: return ok("ci@robots.iam.gserviceaccount.com\n")
            case ["auth", "print-access-token"]: return ok("ya29.t\n")
            default: return ok()
            }
        }
        let prompt = FakePrompt(answers: ["owner-proj"])
        try GoogleCloudProvider().provision(s.context(runner), projects: ["target-proj"], prompt: prompt)
        #expect(prompt.asked == ["Service-account owner project: "])
        // A service-account identity is a serviceAccount: member.
        #expect(runner.commandLines.contains { $0.contains("--member=serviceAccount:ci@robots.iam.gserviceaccount.com --role=roles/iam.serviceAccountTokenCreator") })
    }

    // MARK: - refresh

    @Test func refreshMintsWhenTheTokenIsMissingOrStale() throws {
        for age: TimeInterval? in [nil, 51 * 60] {
            let s = try Setup()
            try s.recorded()
            if let age { try s.stage("gcp-token", "ya29.old\n", age: age) }
            let runner = gcloud()
            #expect(GoogleCloudProvider().refresh(s.context(runner)) == .ok)
            #expect(runner.commandLines == ["gcloud auth print-access-token --impersonate-service-account=\(Self.sa)"])
            #expect(s.read(s.staged("gcp-token")) == "ya29.fake-token\n")
            #expect(s.read(s.staged("gcp-sa")) == "\(Self.sa)\n")
        }
    }

    @Test func refreshLeavesAFreshTokenAlone() throws {
        let s = try Setup()
        try s.recorded()
        try s.stage("gcp-token", "ya29.existing\n", age: 10 * 60)
        let runner = gcloud()
        #expect(GoogleCloudProvider().refresh(s.context(runner)) == .ok)
        #expect(runner.calls.isEmpty)
        #expect(s.read(s.staged("gcp-token")) == "ya29.existing\n")
    }

    @Test func refreshDoesNothingForASandboxWithoutGCP() throws {
        let s = try Setup()
        let runner = gcloud()
        #expect(GoogleCloudProvider().refresh(s.context(runner)) == .ok)
        #expect(runner.calls.isEmpty && s.said.all.isEmpty)
    }

    /// The point of the host-side record: what the sandbox writes into its
    /// workspace never picks the account the host impersonates.
    @Test func refreshNeverImpersonatesAnAccountTheSandboxWroteIn() throws {
        let s = try Setup()
        try s.recorded()
        try s.stage("gcp-sa", "prod-admin@victim-proj.iam.gserviceaccount.com\n", age: 0)
        let runner = gcloud()
        _ = GoogleCloudProvider().refresh(s.context(runner))
        #expect(runner.commandLines == ["gcloud auth print-access-token --impersonate-service-account=\(Self.sa)"])
        #expect(s.read(s.staged("gcp-sa")) == "\(Self.sa)\n")
    }

    @Test func refreshWithOnlyTheSandboxsFileAsksForASetupAgain() throws {
        let s = try Setup()
        try s.stage("gcp-sa", "prod-admin@victim-proj.iam.gserviceaccount.com\n")
        let runner = gcloud()
        #expect(GoogleCloudProvider().refresh(s.context(runner)) == .ok)
        #expect(runner.calls.isEmpty)
        #expect(s.said.all == ["WARNING: GCP for 'work' isn't recorded on the host (it was set up by an older qs) — re-run 'qs gcp-auth work PROJECT' to keep its token refreshed."])
    }

    @Test func hostRecordsOnlyCountForThisSandboxsOwnAccount() throws {
        let s = try Setup()
        // An account record naming someone else's account is ignored...
        try s.recorded("owner-proj\tprod-admin@owner-proj.iam.gserviceaccount.com\n")
        #expect(GoogleCloudProvider().hostAccount(s.context(gcloud())) == nil)
        // ...and builds before the .account record fall back to the role
        // manifest, newest line first.
        try FileManager.default.removeItem(at: s.account)
        try "old-proj\tqs-work@old-proj.iam.gserviceaccount.com\tt\troles/viewer\nowner-proj\t\(Self.sa)\tt\troles/viewer\n"
            .write(to: s.manifest, atomically: true, encoding: .utf8)
        #expect(GoogleCloudProvider().hostAccount(s.context(gcloud())) == Self.sa)
    }

    @Test func refreshWarnsButGoesOnWhenMintingFails() throws {
        let s = try Setup()
        try s.recorded()
        let runner = FakeRunner(installed: ["gcloud"]) { _ in fail("ERROR: Reauthentication required.\n") }
        #expect(GoogleCloudProvider().refresh(s.context(runner)) == .ok)
        #expect(s.said.all.last == "WARNING: Could not mint a GCP token for \(Self.sa) (gcloud said: ERROR: Reauthentication required.) — confirm the host has roles/iam.serviceAccountTokenCreator on it, and that 'gcloud auth login' is current.")
        #expect(!FileManager.default.fileExists(atPath: s.staged("gcp-token").path))
    }

    @Test func refreshReportsATimeoutAndAMissingGcloud() throws {
        let s = try Setup()
        try s.recorded()
        let slow = FakeRunner(installed: ["gcloud"]) { _ in CommandResult(status: 124, timedOut: true) }
        #expect(GoogleCloudProvider().refresh(s.context(slow)) == .timedOut)
        #expect(GoogleCloudProvider().refresh(s.context(FakeRunner(installed: []))) == .ok)
        #expect(s.said.all.last?.hasPrefix("WARNING: gcloud not on the host PATH") == true)
    }

    @Test func aTokenWithControlCharactersIsNotStaged() throws {
        let s = try Setup()
        try s.recorded()
        let runner = FakeRunner(installed: ["gcloud"]) { _ in ok("ya29\u{1b}[2J\n") }
        _ = GoogleCloudProvider().refresh(s.context(runner))
        #expect(!FileManager.default.fileExists(atPath: s.staged("gcp-token").path))
    }

    // MARK: - mint (qs gcp-token)

    @Test func mintNeedsARecordedAccount() throws {
        let s = try Setup()
        #expect(throws: ProviderError("No GCP service account recorded for 'work' — run: qs gcp-auth work TARGET_PROJECT")) {
            try GoogleCloudProvider().mintNow(s.context(gcloud()))
        }
        try s.recorded()
        try s.stage("gcp-token", "ya29.existing\n")
        try GoogleCloudProvider().mintNow(s.context(gcloud()))
        // Even a fresh token is replaced: you asked.
        #expect(s.read(s.staged("gcp-token")) == "ya29.fake-token\n")
        #expect(s.said.all.last == "Token written (valid ~1h) — refresh with: qs gcp-token work")
    }

    // MARK: - cleanup

    @Test func cleanupRemovesEveryGrantThenTheAccount() throws {
        let s = try Setup()
        try "owner-proj\t\(Self.sa)\ta-proj\troles/viewer\nowner-proj\t\(Self.sa)\tb-proj\troles/viewer\n"
            .write(to: s.manifest, atomically: true, encoding: .utf8)
        try s.recorded()
        let runner = FakeRunner(installed: ["gcloud"]) { $0.arguments.contains("b-proj") ? fail() : ok() }
        #expect(GoogleCloudProvider().cleanup(s.context(runner)) == .ok)
        #expect(runner.commandLines == [
            "gcloud projects remove-iam-policy-binding a-proj --member=serviceAccount:\(Self.sa) --role=roles/viewer --condition=None",
            "gcloud projects remove-iam-policy-binding b-proj --member=serviceAccount:\(Self.sa) --role=roles/viewer --condition=None",
            "gcloud iam service-accounts delete \(Self.sa) --project=owner-proj --quiet",
        ])
        #expect(s.said.all == [
            "Removed roles/viewer on a-proj from \(Self.sa)",
            "WARNING: Could not remove roles/viewer on b-proj from \(Self.sa) — remove it by hand if it remains.",
            "Deleted service account \(Self.sa)",
        ])
        #expect(!FileManager.default.fileExists(atPath: s.manifest.path))
        #expect(!FileManager.default.fileExists(atPath: s.account.path))
    }

    @Test func cleanupDeletesAnAccountThatGotNoRoles() throws {
        let s = try Setup()
        try s.recorded()
        let runner = gcloud()
        _ = GoogleCloudProvider().cleanup(s.context(runner))
        #expect(runner.commandLines == ["gcloud iam service-accounts delete \(Self.sa) --project=owner-proj --quiet"])
    }

    @Test func cleanupWithoutGcloudKeepsTheRecordsAndSaysWhatsLeft() throws {
        let s = try Setup()
        try s.recorded()
        #expect(GoogleCloudProvider().cleanup(s.context(FakeRunner(installed: []))) == .ok)
        #expect(s.said.all.first?.hasPrefix("WARNING: gcloud not on host — remove the service account(s)") == true)
        #expect(FileManager.default.fileExists(atPath: s.account.path))
    }

    @Test func cleanupOfASandboxWithoutGCPIsSilent() throws {
        let s = try Setup()
        let runner = gcloud()
        #expect(GoogleCloudProvider().cleanup(s.context(runner)) == .ok)
        #expect(runner.calls.isEmpty && s.said.all.isEmpty)
    }

    // MARK: - The command

    func command(_ args: [String], _ s: Setup, runner: FakeRunner, prompt: FakePrompt = FakePrompt(answers: [""]))
        -> (status: Int32, out: [String], err: [String]) {
        let out = Collected(), err = Collected()
        let status = CredentialsCommand.run(
            args + ["--sandbox", "work", "--private-dir", s.priv.path, "--install-dir", s.install.path],
            runner: runner, prompt: prompt, out: { out.add($0) }, err: { err.add($0) })
        return (status, out.all, err.all)
    }

    @Test func theCommandProvisionsEveryProjectGiven() throws {
        let s = try Setup()
        let r = command(["provision", "--provider", "gcp", "--project", "a-proj1", "--project", "b-proj1"], s, runner: gcloud())
        #expect(r.status == 0)
        #expect(s.read(s.staged("gcp-project")) == "a-proj1\n")
        #expect(s.read(s.manifest)?.contains("b-proj1") == true)
    }

    @Test func theCommandMintsAndFailsWithAnError() throws {
        let s = try Setup()
        var r = command(["mint", "--provider", "gcp"], s, runner: gcloud())
        #expect(r.status == 1)
        #expect(r.err == ["ERROR: No GCP service account recorded for 'work' — run: qs gcp-auth work TARGET_PROJECT"])
        try s.recorded()
        r = command(["mint", "--provider", "gcp"], s, runner: gcloud())
        #expect(r.status == 0)
        #expect(command(["mint", "--provider", "op"], s, runner: gcloud()).status == 2)
    }

    @Test func allProvidersAreSwiftInNameOrder() {
        #expect(CredentialProviders.all.map(\.name) == ["gcp", "gh", "op"])
    }
}
