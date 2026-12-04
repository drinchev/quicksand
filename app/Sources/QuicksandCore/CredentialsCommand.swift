import Foundation

/// `qs _credentials …`: how qs.bash runs the credential providers (hidden: not in --help; qs.bash calls it through QS_SWIFT_BIN,
/// which the qs command sets before handing a command to qs.bash).
///
///   qs _credentials refresh|cleanup --sandbox NAME --private-dir DIR --install-dir DIR
///   qs _credentials provision --provider op [--write] --sandbox NAME --private-dir DIR --install-dir DIR
///   qs _credentials provision --provider gh --owner OWNER --repo REPO [--token-name NAME] --sandbox …
///   qs _credentials provision --provider gcp --project P [--project P …] --sandbox …
///   qs _credentials mint --provider gcp --sandbox …
///
/// refresh and cleanup run every Swift provider and are best-effort (exit 0;
/// problems are warnings). provision and mint exit 1 with "ERROR: …" when it can't
/// finish, like qs.bash's abort.
public enum CredentialsCommand {
    public static let name = "_credentials"
    static let usage = "usage: qs _credentials {refresh|cleanup|provision --provider op [--write]|provision --provider gh --owner OWNER --repo REPO [--token-name NAME]|provision --provider gcp --project P...|mint --provider gcp} --sandbox NAME --private-dir DIR --install-dir DIR"

    public static func run(_ arguments: [String], runner: CommandRunner,
                           providers: [CredentialProvider] = CredentialProviders.all,
                           prompt: TerminalPrompt = HostTerminalPrompt(),
                           timeout: TimeInterval? = nil,
                           out: @escaping @Sendable (String) -> Void,
                           err: @escaping @Sendable (String) -> Void) -> Int32 {
        var rest = arguments[...]
        guard let verb = rest.popFirst(), ["refresh", "cleanup", "provision", "mint"].contains(verb) else {
            err("ERROR: \(usage)"); return 2
        }
        var sandbox = "", privateDir = "", installDir = "", provider = "", write = false
        var owner = "", repo = "", tokenName = "", projects: [String] = []
        while let flag = rest.popFirst() {
            switch flag {
            case "--write": write = true
            case "--sandbox", "--private-dir", "--install-dir", "--provider", "--owner", "--repo", "--token-name", "--project":
                guard let value = rest.popFirst() else { err("ERROR: \(usage)"); return 2 }
                switch flag {
                case "--sandbox": sandbox = value
                case "--private-dir": privateDir = value
                case "--install-dir": installDir = value
                case "--owner": owner = value
                case "--repo": repo = value
                case "--token-name": tokenName = value
                case "--project": projects.append(value)
                default: provider = value
                }
            default:
                err("ERROR: \(usage)"); return 2
            }
        }
        if let problem = QsCLI.nameProblem(sandbox) { err("ERROR: \(problem)"); return 2 }
        guard privateDir.hasPrefix("/"), installDir.hasPrefix("/") else { err("ERROR: \(usage)"); return 2 }

        let limit = timeout ?? (verb == "provision" ? 600 : 120)
        func failed(_ e: Error) -> Int32 {
            err("ERROR: \((e as? ProviderError)?.message ?? "\(e)")"); return 1
        }
        let emit: @Sendable (ProviderMessage) -> Void = { m in
            m.level == .warning ? err(m.rendered) : out(m.rendered)
        }
        func context() -> ProviderContext {
            ProviderContext(sandbox: sandbox, privateDir: URL(fileURLWithPath: privateDir),
                            installDir: URL(fileURLWithPath: installDir), runner: runner,
                            deadline: Date().addingTimeInterval(limit), emit: emit)
        }

        if verb == "mint" {
            guard provider == "gcp" else { err("ERROR: \(usage)"); return 2 }
            do { try GoogleCloudProvider().mintNow(context()); return 0 } catch { return failed(error) }
        }

        if verb == "provision" {
            do {
                switch provider {
                case "gcp":
                    try GoogleCloudProvider().provision(context(), projects: projects, prompt: prompt)
                case "op":
                    try OnePasswordProvider().provision(context(), write: write)
                case "gh":
                    guard !owner.isEmpty, !repo.isEmpty else { err("ERROR: \(usage)"); return 2 }
                    try GitHubProvider().provision(context(), owner: owner, repo: repo,
                                                   tokenName: tokenName.isEmpty ? repo : tokenName, prompt: prompt)
                default:
                    err("ERROR: provision: unknown provider '\(provider)'"); return 2
                }
                return 0
            } catch {
                return failed(error)
            }
        }

        for p in providers where provider.isEmpty || p.name == provider {
            let outcome = verb == "refresh" ? p.refresh(context()) : p.cleanup(context())
            if outcome == .timedOut {
                err("WARNING: the \(p.name) credential \(verb) gave up after \(Int(limit))s — it may be waiting for you to approve or unlock something.")
            }
        }
        return 0
    }
}
