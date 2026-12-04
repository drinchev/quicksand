import Foundation

/// Google Cloud for sandboxes: a service account per sandbox
/// (`qs-NAME@OWNER.iam.gserviceaccount.com`) with read roles on the projects
/// you name, which your own gcloud identity impersonates to mint the
/// sandbox ~1 h access tokens. Downloadable service-account keys are blocked
/// by the org policy, so a short-lived token is all the sandbox ever holds.
///
/// Host-side records (in `~/.config/quicksand`, out of the sandbox's reach):
/// - `gcp-NAME`: one line per role granted, for cleanup:
///   OWNER_PROJECT\tSA_EMAIL\tTARGET_PROJECT\tROLE.
/// - `gcp-NAME.account`: OWNER_PROJECT\tSA_EMAIL — the account refresh and
///   `qs gcp-token` impersonate. Sandbox names have no '.', so this can't be
///   another sandbox's manifest.
///
/// Staged into the workspace (`_quicksand/`), for the sandbox:
/// `gcp-token` (0600), which profile.d/61-gcp-auth.sh points gcloud at;
/// `gcp-project`, the default project; and `gcp-sa`, the account's address.
/// The sandbox can write those files, so the host never reads which account
/// to impersonate from them: a sandbox that rewrote `gcp-sa` would
/// otherwise get a token for any account your identity can impersonate.
public struct GoogleCloudProvider: CredentialProvider {
    public let name = "gcp"
    static let defaultRoles = ["roles/viewer", "roles/artifactregistry.reader"]
    /// A token younger than this is left alone at refresh (they last ~1 h).
    static let freshFor: TimeInterval = 50 * 60
    /// Each gcloud call while provisioning; the person may have spent a
    /// while at the owner-project question first.
    static let provisionCallTimeout: TimeInterval = 120

    public init() {}

    // MARK: - Names and records

    func manifest(_ ctx: ProviderContext) -> URL { ctx.installDir.appendingPathComponent("gcp-\(ctx.sandbox)") }
    func accountRecord(_ ctx: ProviderContext) -> URL { ctx.installDir.appendingPathComponent("gcp-\(ctx.sandbox).account") }
    func staged(_ ctx: ProviderContext, _ file: String) -> URL { ctx.privateDir.appendingPathComponent(file) }

    /// The service account's ID for a sandbox. GCP IDs are stricter than
    /// sandbox names (lowercase, digits, hyphens, 6–30 characters, starting
    /// with a letter and ending alphanumeric): lowercase, map '_' to '-',
    /// and check.
    static func serviceAccountID(_ sandbox: String) throws -> String {
        let id = "qs-" + sandbox.lowercased().replacingOccurrences(of: "_", with: "-")
        guard isProjectID(id) else {
            throw ProviderError("Can't derive a valid GCP service-account id from '\(sandbox)' (got '\(id)'). GCP requires 6–30 chars [a-z0-9-], starting with a letter and ending alphanumeric — try a longer sandbox name.")
        }
        return id
    }

    /// GCP's project-ID (and service-account-ID) form: 6–30 of [a-z0-9-],
    /// starting with a letter and ending alphanumeric.
    static func isProjectID(_ s: String) -> Bool {
        let chars = Array(s.unicodeScalars)
        guard (6...30).contains(chars.count), let first = chars.first, let last = chars.last else { return false }
        func lower(_ c: Unicode.Scalar) -> Bool { ("a"..."z").contains(c) }
        func digit(_ c: Unicode.Scalar) -> Bool { ("0"..."9").contains(c) }
        return lower(first) && (lower(last) || digit(last))
            && chars.allSatisfy { lower($0) || digit($0) || $0 == "-" }
    }

    /// A project to grant roles on: a project ID, or a legacy domain-scoped
    /// one (`example.com:project`). Never starts with '-', so it can't be
    /// read as a gcloud flag.
    static func isTargetProject(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, ("a"..."z").contains(first), s.count <= 100 else { return false }
        return s.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "." || $0 == ":"
        }
    }

    static func email(id: String, owner: String) -> String { "\(id)@\(owner).iam.gserviceaccount.com" }

    /// Tab-separated lines, read like bash's `IFS=$'\t' read` (runs of tabs
    /// are one separator).
    static func records(_ url: URL) -> [[String]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
    }

    /// The account to impersonate for this sandbox, from the host-side
    /// records only, and only if it's this sandbox's own
    /// `qs-NAME@OWNER.iam.gserviceaccount.com`. Sandboxes set up before the
    /// `.account` record existed fall back to the role manifest's newest
    /// matching line.
    func hostAccount(_ ctx: ProviderContext) -> String? {
        guard let id = try? Self.serviceAccountID(ctx.sandbox) else { return nil }
        let candidates = Self.records(accountRecord(ctx)) + Self.records(manifest(ctx)).reversed()
        for fields in candidates where fields.count >= 2 {
            let (owner, sa) = (fields[0], fields[1])
            if Self.isProjectID(owner), sa == Self.email(id: id, owner: owner) { return sa }
        }
        return nil
    }

    // MARK: - Minting

    enum Minted { case ok, failed(String), timedOut }

    /// Mint a ~1 h token by impersonating `sa` and stage it as `gcp-token`.
    func mint(_ ctx: ProviderContext, _ sa: String, timeout: TimeInterval) -> Minted {
        let result = ctx.runner.run("gcloud", ["auth", "print-access-token", "--impersonate-service-account=\(sa)"],
                                    timeout: timeout)
        if result.timedOut { return .timedOut }
        let token = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded, !token.isEmpty, !token.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            let said = result.stderrSummary
            return .failed("Could not mint a GCP token for \(sa)" + (said.isEmpty ? "" : " (gcloud said: \(said))")
                           + " — confirm the host has roles/iam.serviceAccountTokenCreator on it, and that 'gcloud auth login' is current.")
        }
        do {
            try FileManager.default.createDirectory(at: ctx.privateDir, withIntermediateDirectories: true)
            try CredentialFiles.writePrivate(token + "\n", to: staged(ctx, "gcp-token"))
        } catch {
            return .failed("Could not stage the GCP token for '\(ctx.sandbox)': \(error.localizedDescription)")
        }
        return .ok
    }

    /// Note the account in the workspace for the sandbox's benefit (it's
    /// never read back by the host).
    func stageAccount(_ ctx: ProviderContext, _ sa: String) {
        let file = staged(ctx, "gcp-sa")
        guard (try? String(contentsOf: file, encoding: .utf8)) != sa + "\n" else { return }
        try? FileManager.default.createDirectory(at: ctx.privateDir, withIntermediateDirectories: true)
        try? CredentialFiles.writePrivate(sa + "\n", to: file)
    }

    // MARK: - provision

    /// Setup behind `qs gcp-auth NAME PROJECT…`, with your own gcloud
    /// identity: ask which project owns the service account (default: your
    /// gcloud project), create the account (or reuse it), grant the roles
    /// (`QS_GCP_ROLES`, comma-separated, overrides the defaults) on every
    /// PROJECT, let your identity impersonate it, and mint the first token.
    /// The first PROJECT becomes the sandbox's default. A role that can't be
    /// granted is a warning; everything else that fails stops here.
    public func provision(_ ctx: ProviderContext, projects: [String], prompt: TerminalPrompt) throws {
        guard !projects.isEmpty else {
            throw ProviderError("Specify at least one project to grant access on: qs gcp-auth \(ctx.sandbox) PROJECT [PROJECT ...]")
        }
        for p in projects where !Self.isTargetProject(p) { throw ProviderError("Invalid GCP project '\(p)'.") }
        guard ctx.runner.find("gcloud") != nil else {
            throw ProviderError("gcloud not found on host — install the Google Cloud SDK and run 'gcloud auth login' first.")
        }
        let id = try Self.serviceAccountID(ctx.sandbox)
        guard prompt.isInteractive else {
            throw ProviderError("qs gcp-auth needs an interactive terminal to confirm the owner project.")
        }
        let run = { (args: [String]) in ctx.runner.run("gcloud", args, timeout: Self.provisionCallTimeout) }

        var fallback = run(["config", "get-value", "project"]).stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        if fallback == "(unset)" || !Self.isProjectID(fallback) { fallback = "" }
        let asked = prompt.readLine(fallback.isEmpty ? "Service-account owner project: "
                                                     : "Service-account owner project [\(fallback)]: ")
        var owner = (asked ?? "").trimmingCharacters(in: .whitespaces)
        if owner.isEmpty { owner = fallback }
        guard !owner.isEmpty else { throw ProviderError("Owner project required.") }
        guard Self.isProjectID(owner) else { throw ProviderError("Invalid owner project '\(owner)'.") }

        let sa = Self.email(id: id, owner: owner)
        let roles = (ctx.runner.environment["QS_GCP_ROLES"].map {
            $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultRoles

        // 1. The service account (idempotent across re-runs).
        if run(["iam", "service-accounts", "describe", sa, "--project=\(owner)"]).succeeded {
            ctx.emit(.info("Service account \(sa) already exists."))
        } else {
            ctx.emit(.info("Creating service account \(sa)..."))
            guard run(["iam", "service-accounts", "create", id, "--project=\(owner)",
                       "--display-name=Quicksand sandbox: \(ctx.sandbox)"]).succeeded else {
                throw ProviderError("Failed to create service account \(id) in \(owner)")
            }
        }

        // 2. Each role on every project, recorded for cleanup. Several
        //    projects let one account read e.g. the sandbox's own project
        //    and a shared Artifact Registry project.
        try? FileManager.default.createDirectory(at: ctx.installDir, withIntermediateDirectories: true)
        var recorded = Set(Self.records(manifest(ctx)).map { $0.joined(separator: "\t") })
        for project in projects {
            for role in roles {
                ctx.emit(.info("Granting \(role) on \(project) to \(sa)..."))
                guard run(["projects", "add-iam-policy-binding", project, "--member=serviceAccount:\(sa)",
                           "--role=\(role)", "--condition=None"]).succeeded else {
                    ctx.emit(.warning("Failed to grant \(role) on \(project) — you may lack setIamPolicy there. Continuing; the token is still minted."))
                    continue
                }
                let entry = [owner, sa, project, role].joined(separator: "\t")
                if recorded.insert(entry).inserted { try? Self.append(entry + "\n", to: manifest(ctx)) }
            }
        }

        // 3. Let your active identity impersonate the account.
        let you = run(["auth", "list", "--filter=status:ACTIVE", "--format=value(account)"]).stdoutText
            .split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !you.isEmpty else { throw ProviderError("No active gcloud account on host — run 'gcloud auth login' first.") }
        let member = you.hasSuffix(".gserviceaccount.com") ? "serviceAccount:\(you)" : "user:\(you)"
        ctx.emit(.info("Allowing \(you) to impersonate \(sa)..."))
        guard run(["iam", "service-accounts", "add-iam-policy-binding", sa, "--member=\(member)",
                   "--role=roles/iam.serviceAccountTokenCreator", "--project=\(owner)"]).succeeded else {
            throw ProviderError("Failed to grant token-creator on \(sa) to \(you)")
        }

        // 4. Record the account host-side, stage what the sandbox reads,
        //    and mint the first token.
        do {
            try "\(owner)\t\(sa)\n".write(to: accountRecord(ctx), atomically: true, encoding: .utf8)
            try FileManager.default.createDirectory(at: ctx.privateDir, withIntermediateDirectories: true)
            try CredentialFiles.writePrivate(projects[0] + "\n", to: staged(ctx, "gcp-project"))
        } catch {
            throw ProviderError("Couldn't record the service account: \(error.localizedDescription)")
        }
        stageAccount(ctx, sa)
        ctx.emit(.info("Minting access token for \(sa) (impersonation)..."))
        switch mint(ctx, sa, timeout: Self.provisionCallTimeout) {
        case .ok: break
        case .failed(let why): throw ProviderError(why)
        case .timedOut: throw ProviderError("Minting the initial access token for \(sa) timed out.")
        }
        ctx.emit(.info("Token written (valid ~1h) — refresh with: qs gcp-token \(ctx.sandbox)"))
        ctx.emit(.info("Service account ready — gcloud/gsutil run as \(sa) inside the sandbox (default project \(projects[0]))."))
    }

    static func append(_ text: String, to url: URL) throws {
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        } else {
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - mint (qs gcp-token)

    /// `qs gcp-token`: mint a fresh token for the recorded account, without
    /// touching roles.
    public func mintNow(_ ctx: ProviderContext) throws {
        guard ctx.runner.find("gcloud") != nil else {
            throw ProviderError("gcloud not found on host — install the Google Cloud SDK and run 'gcloud auth login' first.")
        }
        guard let sa = hostAccount(ctx) else {
            throw ProviderError("No GCP service account recorded for '\(ctx.sandbox)' — run: qs gcp-auth \(ctx.sandbox) TARGET_PROJECT")
        }
        stageAccount(ctx, sa)
        ctx.emit(.info("Minting access token for \(sa) (impersonation)..."))
        switch mint(ctx, sa, timeout: ctx.remaining) {
        case .ok: ctx.emit(.info("Token written (valid ~1h) — refresh with: qs gcp-token \(ctx.sandbox)"))
        case .failed(let why): throw ProviderError(why)
        case .timedOut: throw ProviderError("gcloud didn't answer in time minting a token for \(sa).")
        }
    }

    // MARK: - refresh

    /// Before each session and on `qs-auth-refresh`: mint a new token unless
    /// the staged one is under 50 minutes old. Best-effort — a lapsed gcloud
    /// login must not block entering the sandbox; the old token works until
    /// it expires.
    public func refresh(_ ctx: ProviderContext) -> ProviderOutcome {
        guard let sa = hostAccount(ctx) else {
            if FileManager.default.fileExists(atPath: staged(ctx, "gcp-sa").path) {
                ctx.emit(.warning("GCP for '\(ctx.sandbox)' isn't recorded on the host (it was set up by an older qs) — re-run 'qs gcp-auth \(ctx.sandbox) PROJECT' to keep its token refreshed."))
            }
            return .ok
        }
        guard ctx.runner.find("gcloud") != nil else {
            ctx.emit(.warning("gcloud not on the host PATH — can't refresh the GCP token for '\(ctx.sandbox)'. Continuing with the one already staged, if any."))
            return .ok
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: staged(ctx, "gcp-token").path),
           attrs[.type] as? FileAttributeType == .typeRegular,
           let modified = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < Self.freshFor {
            return .ok
        }
        stageAccount(ctx, sa)
        ctx.emit(.info("Refreshing GCP access token for \(sa)..."))
        switch mint(ctx, sa, timeout: ctx.remaining) {
        case .ok: return .ok
        case .timedOut: return .timedOut
        case .failed(let why):
            ctx.emit(.warning(why))
            return .ok
        }
    }

    // MARK: - cleanup

    /// Undo `provision` at uninstall, best-effort: remove every recorded
    /// role, then delete the service account(s).
    public func cleanup(_ ctx: ProviderContext) -> ProviderOutcome {
        let grants = Self.records(manifest(ctx)).filter { $0.count >= 4 }
        let accounts = Self.records(accountRecord(ctx)).filter { $0.count >= 2 }
        let hadRecords = FileManager.default.fileExists(atPath: manifest(ctx).path)
            || FileManager.default.fileExists(atPath: accountRecord(ctx).path)
        guard hadRecords else { return .ok }
        guard ctx.runner.find("gcloud") != nil else {
            ctx.emit(.warning("gcloud not on host — remove the service account(s) recorded in \(manifest(ctx).path) by hand."))
            return .ok
        }

        var outcome = ProviderOutcome.ok
        func run(_ args: [String]) -> Bool {
            let r = ctx.runner.run("gcloud", args, timeout: ctx.remaining)
            if r.timedOut { outcome = .timedOut }
            return r.succeeded
        }
        var owned: [(owner: String, sa: String)] = []
        func own(_ owner: String, _ sa: String) {
            if !owned.contains(where: { $0 == (owner, sa) }) { owned.append((owner, sa)) }
        }
        for g in grants {
            let (owner, sa, project, role) = (g[0], g[1], g[2], g[3])
            if run(["projects", "remove-iam-policy-binding", project, "--member=serviceAccount:\(sa)",
                    "--role=\(role)", "--condition=None"]) {
                ctx.emit(.info("Removed \(role) on \(project) from \(sa)"))
            } else {
                ctx.emit(.warning("Could not remove \(role) on \(project) from \(sa) — remove it by hand if it remains."))
            }
            own(owner, sa)
        }
        for a in accounts { own(a[0], a[1]) }
        for (owner, sa) in owned {
            if run(["iam", "service-accounts", "delete", sa, "--project=\(owner)", "--quiet"]) {
                ctx.emit(.info("Deleted service account \(sa)"))
            } else {
                ctx.emit(.warning("Could not delete service account \(sa) from \(owner) — delete it by hand if it remains."))
            }
        }
        try? FileManager.default.removeItem(at: manifest(ctx))
        try? FileManager.default.removeItem(at: accountRecord(ctx))
        return outcome
    }
}
