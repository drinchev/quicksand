import Foundation

/// GitHub for sandboxes: a fine-grained personal access token per repo, so
/// `gh` works inside the sandbox (PRs, CI, commits). Git itself pushes and
/// pulls over the repo's deploy key, which qs.bash owns; this token is for
/// the GitHub API only.
///
/// The tokens are the provider's only state: `_quicksand/gh-token-NAME`
/// (0600), which profile.d/60-gh-auth.sh signs `gh` in with inside the
/// sandbox and `qs memory` checks for memory-repo access. Fine-grained
/// tokens can't be created or revoked through GitHub's API, so setup is a
/// guided paste and cleanup is a reminder.
public struct GitHubProvider: CredentialProvider {
    public let name = "gh"
    /// What the token page is prefilled with; `qs memory` and
    /// profile.d/60-gh-auth.sh rely on these.
    static let permissions = "contents=read&pull_requests=write&actions=write&checks=read&statuses=read&actions_variables=read"
    static let tokensPage = "https://github.com/settings/tokens?type=beta"

    public init() {}

    /// The file a repo's token is staged in.
    static func tokenFile(_ ctx: ProviderContext, name: String) -> URL {
        ctx.privateDir.appendingPathComponent("gh-token-\(name)")
    }

    /// Owner, repo and token names end up in a URL and a file name, so only
    /// GitHub's own name characters are allowed.
    static func isPlainName(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
                || $0 == "." || $0 == "_" || $0 == "-"
        }
    }

    /// Percent-encode for a URL query value: RFC 3986 unreserved characters
    /// pass through, every other byte becomes %XX.
    static func urlEncode(_ s: String) -> String {
        var out = ""
        for byte in s.utf8 {
            let c = Character(Unicode.Scalar(byte))
            if byte < 0x80, c.isLetter || c.isNumber || ".~_-".contains(c) {
                out.append(c)
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    /// The token-creation page with name, owner, expiry and permissions
    /// filled in (GitHub can't preselect the repository itself).
    static func newTokenURL(sandbox: String, owner: String, repo: String, tokenName: String) -> String {
        "https://github.com/settings/personal-access-tokens/new"
            + "?name=\(urlEncode("qs:\(sandbox):\(tokenName)"))"
            + "&description=\(urlEncode("quicksand sandbox token for \(owner)/\(repo)"))"
            + "&target_name=\(urlEncode(owner))"
            + "&expires_in=90"
            + "&\(permissions)"
    }

    // MARK: - provision

    /// Setup behind `qs gh-auth` (and offered by `qs clone`): show the
    /// prefilled token page, read the pasted token, check it can see
    /// OWNER/REPO, and stage it as gh-token-TOKEN_NAME. Optional at every
    /// step: Enter skips, and without a terminal nothing is asked at all —
    /// a piped `qs clone` must not hang. A token that doesn't work is
    /// reported and not saved; that isn't an error.
    public func provision(_ ctx: ProviderContext, owner: String, repo: String, tokenName: String,
                          prompt: TerminalPrompt) throws {
        for (what, value) in [("owner", owner), ("repo", repo), ("token name", tokenName)] where !Self.isPlainName(value) {
            throw ProviderError("Invalid GitHub \(what) '\(value)'.")
        }
        guard prompt.isInteractive else { return }

        let ownerRepo = "\(owner)/\(repo)"
        let url = Self.newTokenURL(sandbox: ctx.sandbox, owner: owner, repo: repo, tokenName: tokenName)
        for line in [
            "",
            "Optional: set up a GitHub token so 'gh' works inside the sandbox for",
            "\(ownerRepo) (open PRs + PR comments, read commits/branches, read and",
            "re-run CI, read Actions variables).",
            "Git push/pull already works via the deploy key — press Enter to skip.",
            "",
            "1. Open this page (name, owner, expiry and permissions are prefilled):",
            "",
            "     \(url)",
            "",
            "2. Under \"Repository access\" pick \"Only select repositories\" and choose",
            "   \(ownerRepo) (GitHub can't preselect it via the link). If this sandbox",
            "   has (or will get) a shared memory repo ('qs memory'), select that",
            "   repository too so agents can open memory PRs with the same token.",
            "3. Check that \"Resource owner\" shows '\(owner)', then \"Generate token\".",
            "   (Org repos may need an owner to approve the token before it works.)",
            "4. Copy the token (starts with 'github_pat_') and paste it below.",
            "",
        ] { ctx.emit(.info(line)) }

        let token = (prompt.readSecret("Paste token (hidden), or Enter to skip: ") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            ctx.emit(.info("Skipped gh setup for \(ownerRepo)."))
            return
        }
        guard !token.contains(where: { $0.isNewline || $0.asciiValue.map { $0 < 0x20 } == true }) else {
            ctx.emit(.warning("That doesn't look like a token (it has control characters). Not saved. Retry with: qs gh-auth \(ctx.sandbox) \(ownerRepo)"))
            return
        }

        if ctx.runner.find("gh") != nil {
            ctx.emit(.info("Validating token against \(ownerRepo)..."))
            // The token goes in the environment, never the command line
            // (where other processes could see it).
            let check = ctx.runner.run("gh", ["api", "repos/\(ownerRepo)"], environment: ["GH_TOKEN": token],
                                       timeout: 60)
            guard check.succeeded else {
                ctx.emit(.warning("Token didn't validate for \(ownerRepo) — it may be wrong, lack access, or await org approval. Not saved. Retry with: qs gh-auth \(ctx.sandbox) \(ownerRepo)"))
                return
            }
        } else {
            ctx.emit(.warning("gh not on host — saving token without validation."))
        }

        do {
            try FileManager.default.createDirectory(at: ctx.privateDir, withIntermediateDirectories: true)
            try CredentialFiles.writePrivate(token + "\n", to: Self.tokenFile(ctx, name: tokenName))
        } catch {
            throw ProviderError("Couldn't save the token to \(Self.tokenFile(ctx, name: tokenName).path): \(error.localizedDescription)")
        }
        ctx.emit(.info("Token saved for \(ownerRepo) — 'gh' signs in automatically inside the sandbox."))
    }

    // MARK: - refresh

    /// Nothing to do: fine-grained tokens last (~90 days) and are staged
    /// once, at setup.
    public func refresh(_ ctx: ProviderContext) -> ProviderOutcome { .ok }

    // MARK: - cleanup

    /// At uninstall: GitHub has no API to revoke a fine-grained token, so
    /// point at the tokens page for each one still staged. The files go
    /// with `_quicksand/` right after.
    public func cleanup(_ ctx: ProviderContext) -> ProviderOutcome {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: ctx.privateDir.path)) ?? []
        for file in names.sorted() where file.hasPrefix("gh-token-") {
            var isDir: ObjCBool = false
            let path = ctx.privateDir.appendingPathComponent(file).path
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let name = String(file.dropFirst("gh-token-".count))
            ctx.emit(.warning("A fine-grained PAT was saved for '\(name)'; it can't be revoked via API. If you no longer need it, delete it at \(Self.tokensPage)"))
        }
        return .ok
    }
}
