import Foundation

/// `qs _credentials …`: how qs.bash runs the credential providers that are
/// in Swift (hidden: not in --help; qs.bash calls it through QS_SWIFT_BIN,
/// which the qs command sets before handing a command to qs.bash).
///
///   qs _credentials refresh|cleanup --sandbox NAME --private-dir DIR --install-dir DIR
///   qs _credentials provision --provider op [--write] --sandbox NAME --private-dir DIR --install-dir DIR
///   qs _credentials provision --provider gh --owner OWNER --repo REPO [--token-name NAME] --sandbox …
///
/// refresh and cleanup run every Swift provider and are best-effort (exit 0;
/// problems are warnings). provision exits 1 with "ERROR: …" when it can't
/// finish, like qs.bash's abort.
public enum CredentialsCommand {
    public static let name = "_credentials"
    static let usage = "usage: qs _credentials {refresh|cleanup|provision --provider op [--write]|provision --provider gh --owner OWNER --repo REPO [--token-name NAME]} --sandbox NAME --private-dir DIR --install-dir DIR"

    public static func run(_ arguments: [String], runner: CommandRunner,
                           providers: [CredentialProvider] = CredentialProviders.all,
                           prompt: SecretPrompt = TerminalSecretPrompt(),
                           timeout: TimeInterval? = nil,
                           out: @escaping @Sendable (String) -> Void,
                           err: @escaping @Sendable (String) -> Void) -> Int32 {
        var rest = arguments[...]
        guard let verb = rest.popFirst(), ["refresh", "cleanup", "provision"].contains(verb) else {
            err("ERROR: \(usage)"); return 2
        }
        var sandbox = "", privateDir = "", installDir = "", provider = "", write = false
        var owner = "", repo = "", tokenName = ""
        while let flag = rest.popFirst() {
            switch flag {
            case "--write": write = true
            case "--sandbox", "--private-dir", "--install-dir", "--provider", "--owner", "--repo", "--token-name":
                guard let value = rest.popFirst() else { err("ERROR: \(usage)"); return 2 }
                switch flag {
                case "--sandbox": sandbox = value
                case "--private-dir": privateDir = value
                case "--install-dir": installDir = value
                case "--owner": owner = value
                case "--repo": repo = value
                case "--token-name": tokenName = value
                default: provider = value
                }
            default:
                err("ERROR: \(usage)"); return 2
            }
        }
        if let problem = QsCLI.nameProblem(sandbox) { err("ERROR: \(problem)"); return 2 }
        guard privateDir.hasPrefix("/"), installDir.hasPrefix("/") else { err("ERROR: \(usage)"); return 2 }

        let limit = timeout ?? (verb == "provision" ? 600 : 120)
        let emit: @Sendable (ProviderMessage) -> Void = { m in
            m.level == .warning ? err(m.rendered) : out(m.rendered)
        }
        func context() -> ProviderContext {
            ProviderContext(sandbox: sandbox, privateDir: URL(fileURLWithPath: privateDir),
                            installDir: URL(fileURLWithPath: installDir), runner: runner,
                            deadline: Date().addingTimeInterval(limit), emit: emit)
        }

        if verb == "provision" {
            do {
                switch provider {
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
            } catch let e as ProviderError {
                err("ERROR: \(e.message)"); return 1
            } catch {
                err("ERROR: \(error)"); return 1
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
