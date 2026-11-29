import Darwin
import Foundation

/// 1Password for sandboxes: a vault per sandbox (`qs-NAME`), a service
/// account scoped to just that vault, and its token staged into the
/// workspace for each session.
///
/// The token is never kept in the sandbox between sessions. `refresh` reads
/// it from your host 1Password into `_quicksand/op-token` (0600), which
/// profile.d/62-op-auth.sh exports as OP_SERVICE_ACCOUNT_TOKEN, and
/// logout.d/15-op-token.sh deletes it when the last session ends — so
/// rotating it in 1Password propagates on the next launch.
///
/// Host-side record (`~/.config/quicksand/op-NAME`), written by `provision`
/// and read by `refresh` and `cleanup`, one tab-separated line:
/// VAULT\tTOKEN_ITEM_TITLE\tSERVICE_ACCOUNT_NAME.
public struct OnePasswordProvider: CredentialProvider {
    public let name = "op"
    static let item = "quicksand-service-account"

    public init() {}

    func manifest(_ ctx: ProviderContext) -> URL {
        ctx.installDir.appendingPathComponent("op-\(ctx.sandbox)")
    }

    /// The manifest's fields. Read like bash's `IFS=$'\t' read`: runs of tabs
    /// count as one separator.
    func readManifest(_ ctx: ProviderContext) -> (vault: String, item: String, account: String)? {
        guard let text = try? String(contentsOf: manifest(ctx), encoding: .utf8) else { return nil }
        let first = text.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let fields = first.split(separator: "\t").map(String.init)
        func field(_ i: Int) -> String { i < fields.count ? fields[i] : "" }
        return (field(0), field(1), field(2))
    }

    // MARK: - provision

    /// Setup behind `qs op-auth`, with your own (signed-in) 1Password: create
    /// the vault (idempotent), a service account scoped to it (read-only;
    /// `write` adds write_items), store the account's token in the vault,
    /// and record the manifest. 1Password shows a token only once, so running
    /// this again mints a new service account; the old one has to be revoked
    /// in the 1Password UI (there's no CLI for it).
    public func provision(_ ctx: ProviderContext, write: Bool) throws {
        let perms = write ? "read_items,write_items" : "read_items"
        let run = { (args: [String]) in ctx.runner.run("op", args, timeout: ctx.remaining) }

        guard ctx.runner.find("op") != nil else {
            throw ProviderError("op (1Password CLI) not found on host — install it first: https://1password.com/downloads/command-line/")
        }
        guard run(["whoami"]).succeeded else {
            throw ProviderError("Not signed in to 1Password on the host — run 'op signin' (or unlock the desktop app with CLI integration on) first.")
        }

        let vault = "qs-\(ctx.sandbox)", account = "qs-\(ctx.sandbox)", item = Self.item

        if run(["vault", "get", vault]).succeeded {
            ctx.emit(.info("1Password vault '\(vault)' already exists."))
        } else {
            ctx.emit(.info("Creating 1Password vault '\(vault)'..."))
            guard run(["vault", "create", vault]).succeeded else {
                throw ProviderError("Failed to create vault '\(vault)'.")
            }
        }

        ctx.emit(.info("Creating service account '\(account)' scoped to '\(vault)' (\(perms), expires 90d)..."))
        let created = run(["service-account", "create", account, "--expires-in", "90d",
                           "--vault", "\(vault):\(perms)", "--raw"])
        guard created.succeeded else {
            throw ProviderError("Failed to create the service account (one named '\(account)' may already exist — revoke it in 1Password, then retry).")
        }
        let token = created.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw ProviderError("1Password returned an empty service-account token.") }

        // Store the token in the vault so launches can re-read it with your
        // host identity; replace any earlier one.
        _ = run(["item", "delete", item, "--vault", vault])
        guard run(["item", "create", "--category", "Password", "--title", item, "--vault", vault,
                   "password=\(token)"]).succeeded else {
            throw ProviderError("Created the service account but failed to store its token in '\(vault)'.")
        }

        try? FileManager.default.createDirectory(at: ctx.installDir, withIntermediateDirectories: true)
        do {
            try "\(vault)\t\(item)\t\(account)\n".write(to: manifest(ctx), atomically: true, encoding: .utf8)
        } catch {
            throw ProviderError("Couldn't record \(manifest(ctx).path): \(error.localizedDescription)")
        }

        ctx.emit(.info(""))
        ctx.emit(.info("Done. Add secrets to vault '\(vault)' in 1Password; the sandbox reads them with:"))
        ctx.emit(.info("  op read \"op://\(vault)/<item>/<field>\""))
        ctx.emit(.info("  op run  --env-file=<file> -- <command>"))
        if !write { ctx.emit(.info("(read-only; pass --write to let the sandbox store secrets back)")) }
    }

    // MARK: - refresh

    /// Stage the service-account token for this session, read with your host
    /// 1Password. Best-effort: no `op` or a locked vault is a warning, and the
    /// session simply has no 1Password token.
    public func refresh(_ ctx: ProviderContext) -> ProviderOutcome {
        guard let m = readManifest(ctx) else { return .ok }
        guard ctx.runner.find("op") != nil else {
            ctx.emit(.warning("op (1Password CLI) not on host — can't load the token for '\(ctx.sandbox)'. Continuing without it."))
            return .ok
        }
        guard !m.vault.isEmpty, !m.item.isEmpty else { return .ok }

        let ref = "op://\(m.vault)/\(m.item)/password"
        var result = ctx.runner.run("op", ["read", ref], timeout: ctx.remaining)
        if result.timedOut { return .timedOut }
        // op learns that 1Password's app integration is on from a settings
        // file in 1Password's Group Container. macOS 27 blocks that read for
        // processes whose responsible app lacks the "data from other apps"
        // permission — a terminal usually has it, Quicksand.app may not — and
        // op then reports "No accounts configured". Stating it through the
        // environment skips the file; op still has to be authorized by the
        // app.
        if Self.token(result) == nil, ctx.runner.environment["OP_BIOMETRIC_UNLOCK_ENABLED"] == nil {
            result = ctx.runner.run("op", ["read", ref], environment: ["OP_BIOMETRIC_UNLOCK_ENABLED": "true"],
                                    timeout: ctx.remaining)
            if result.timedOut { return .timedOut }
        }
        guard let token = Self.token(result) else {
            // op's own words: "locked" and "no desktop app to ask" need
            // different fixes, and from the broker nobody sees its stderr.
            // It carries no secret; the token only ever goes to stdout.
            let said = Self.summary(of: result.stderr)
            ctx.emit(.warning("Could not read the 1Password token for '\(ctx.sandbox)'"
                              + (said.isEmpty ? "" : " (op said: \(said))")
                              + " — unlock 1Password or re-run 'qs op-auth \(ctx.sandbox)'. Continuing without it."))
            return .ok
        }

        do {
            try FileManager.default.createDirectory(at: ctx.privateDir, withIntermediateDirectories: true)
            try Self.writePrivate(token + "\n", to: ctx.privateDir.appendingPathComponent("op-token"))
        } catch {
            ctx.emit(.warning("Could not stage the 1Password token for '\(ctx.sandbox)': \(error.localizedDescription). Continuing without it."))
        }
        return .ok
    }

    /// The token `op read` printed (trailing newlines dropped), or nil.
    static func token(_ result: CommandResult) -> String? {
        guard result.status == 0 else { return nil }
        var text = result.stdoutText
        while text.hasSuffix("\n") || text.hasSuffix("\r") { text.removeLast() }
        return text.isEmpty ? nil : text
    }

    /// op's first three stderr lines on one line, at most 300 bytes.
    static func summary(of stderr: Data) -> String {
        let lines = String(decoding: stderr, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        var text = lines.prefix(3).joined(separator: " ").replacingOccurrences(of: "\t", with: " ")
        while text.contains("  ") { text = text.replacingOccurrences(of: "  ", with: " ") }
        var bytes = Data(text.utf8.prefix(300))
        for _ in 0..<3 where String(data: bytes, encoding: .utf8) == nil && !bytes.isEmpty { bytes.removeLast() }
        text = String(decoding: bytes, as: UTF8.self)
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// Write `text` to `url` readable by its owner only, whatever the umask.
    static func writePrivate(_ text: String, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fchmod(fd, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let data = Data(text.utf8)
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == data.count else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    // MARK: - cleanup

    /// Undo `provision` at uninstall, best-effort: delete the stored token
    /// item and remind you to revoke the service account (1Password has no
    /// CLI for that). The vault and its secrets are left intact.
    public func cleanup(_ ctx: ProviderContext) -> ProviderOutcome {
        guard let m = readManifest(ctx) else { return .ok }
        var outcome = ProviderOutcome.ok
        if ctx.runner.find("op") != nil, !m.item.isEmpty, !m.vault.isEmpty {
            let deleted = ctx.runner.run("op", ["item", "delete", m.item, "--vault", m.vault], timeout: ctx.remaining)
            if deleted.timedOut { outcome = .timedOut }
            if deleted.succeeded { ctx.emit(.info("Removed the stored token item from vault '\(m.vault)'.")) }
        }
        if !m.account.isEmpty {
            ctx.emit(.warning("Revoke the service account '\(m.account)' in 1Password (no CLI to do it):"))
            ctx.emit(.warning("  https://my.1password.com → Developer → Service Accounts → \(m.account) → Revoke Token"))
        }
        if !m.vault.isEmpty { ctx.emit(.info("Left 1Password vault '\(m.vault)' and its secrets intact.")) }
        try? FileManager.default.removeItem(at: manifest(ctx))
        return outcome
    }
}
