import Darwin
import Foundation

/// `qs clone NAME URL_OR_PATH` and `qs memory NAME OWNER/REPO`: put a git
/// repository in the sandbox's workspace, with its own deploy key for
/// GitHub, and link it into the sandbox home.
///
/// The workspace is the sandbox's to write, and this runs as the host user,
/// so nothing here follows a link the sandbox could have planted: the
/// directories a clone or key goes into must be real ones.
enum CloneCommand {
    /// Where a clone goes and how it's recorded. `qs memory` uses its own
    /// key name and manifest, so gh-auth's clone detection and uninstall's
    /// clone cleanup don't see it.
    struct Plan {
        var source: String
        /// Nil: `repos/REPO_NAME` in the workspace.
        var destination: URL?
        /// Nil: the repo's name.
        var keyName: String?
        var manifest: URL
        var offerToken: Bool
    }

    struct Cloned { var destination: URL; var link: URL; var ownerRepo: String }

    /// Stop with this exit status; the reason is already printed.
    struct Stop: Error { let status: Int32 }

    struct IO {
        let a: QsArguments
        let paths: QuicksandPaths
        let runner: CommandRunner
        let prompt: TerminalPrompt
        let credentials: ([String]) -> Int32
        let out: @Sendable (String) -> Void
        let err: @Sendable (String) -> Void

        func abort(_ message: String) -> Stop { err("ERROR: \(message)"); return Stop(status: 1) }
        func warn(_ message: String) { err("WARNING: \(message)") }
        func debug(_ message: String) { if a.verbose >= 2 { out(message) } }
        /// A step that must work, as under qs.bash's `set -e`.
        func must(_ status: Int32) throws { if status != 0 { throw Stop(status: status) } }
        func git(_ args: [String]) -> CommandResult { runner.run("git", args, timeout: 60) }
        var sandboxUser: String { "qs-\(a.sandbox)" }
    }

    // MARK: - qs clone

    static func clone(_ io: IO) -> Int32 {
        let manifest = io.paths.clonesManifest(io.a.sandbox)
        let plan = Plan(source: io.a.cloneSource, destination: nil, keyName: nil, manifest: manifest, offerToken: true)
        do {
            let cloned = try run(plan, io)
            io.out("")
            io.out("Cloned to:    \(cloned.destination.path)")
            io.out("Sandbox path: \(cloned.link.path) (symlink)")
            io.out("")
            io.out("Enter the sandbox with:")
            io.out("  qs shell  \(io.a.sandbox) \(cloned.link.path)")
            io.out("  qs claude \(io.a.sandbox) \(cloned.link.path)")
            return 0
        } catch let stop as Stop {
            return stop.status
        } catch {
            return io.abort(error.localizedDescription).status
        }
    }

    // MARK: - qs memory

    /// Attach a shared memory repo: clone OWNER/REPO to the workspace's
    /// memory/ with a read-write deploy key and a per-sandbox commit
    /// identity. Knowledge crosses the sandbox boundary only through PRs
    /// the host user merges.
    static func memory(_ io: IO) -> Int32 {
        guard let repo = GitHubRepoRef.parse(io.a.memoryRepo) else {
            return io.abort(memoryParseProblem(io.a.memoryRepo)).status
        }
        let ownerRepo = "\(repo.owner)/\(repo.repo)"
        let memoryDir = io.paths.memoryDir(io.a.sandbox)
        if exists(memoryDir) {
            return io.abort("\(memoryDir.path) already exists — this sandbox already has a memory repo attached.").status
        }
        let plan = Plan(source: "git@github.com:\(ownerRepo).git", destination: memoryDir, keyName: "memory",
                        manifest: io.paths.memoryManifest(io.a.sandbox), offerToken: false)
        do {
            let cloned = try run(plan, io)
            // Repo-local identity: memory commits show their sandbox of
            // origin while work repos keep the host identity.
            let dest = cloned.destination.path
            try io.must(io.git(["-C", dest, "config", "user.name", io.sandboxUser]).status)
            try io.must(io.git(["-C", dest, "config", "user.email", "\(io.sandboxUser)@\(hostName())"]).status)
        } catch let stop as Stop {
            return stop.status
        } catch {
            return io.abort(error.localizedDescription).status
        }

        // Opening memory PRs needs the sandbox gh token to cover this repo
        // too (fine-grained tokens can select several repositories); git
        // push and pull use the deploy key either way.
        if tokenCanSee(ownerRepo, io) {
            io.out("Sandbox gh token can access \(ownerRepo) — agents can open memory PRs.")
        } else {
            io.warn("The sandbox's gh token can't see \(ownerRepo), so agents can't open memory PRs yet. Add \(ownerRepo) to the token's repository access at https://github.com/settings/personal-access-tokens or re-run 'qs gh-auth \(io.a.sandbox)' selecting both repos.")
        }
        io.out("")
        io.out("Memory repo attached:")
        io.out("  Clone:        \(memoryDir.path)")
        io.out("  Sandbox path: \(io.paths.sandboxHome(io.a.sandbox).appendingPathComponent("memory").path) (symlink)")
        io.out("  Commits as:   \(io.sandboxUser)")
        return 0
    }

    static func memoryParseProblem(_ text: String) -> String {
        "Couldn't parse '\(text)' — expected OWNER/REPO or a github.com URL"
    }

    static func tokenCanSee(_ ownerRepo: String, _ io: IO) -> Bool {
        guard io.runner.find("gh") != nil else { return false }
        let dir = io.paths.privateDir(io.a.sandbox)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix("gh-token-") }.sorted()
        for name in names {
            let file = dir.appendingPathComponent(name)
            guard isRegularFile(file), let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            var token = Substring(text)
            while token.last == "\n" { token.removeLast() }
            let result = io.runner.run("gh", ["api", "repos/\(ownerRepo)"], environment: ["GH_TOKEN": String(token)],
                                       timeout: 30)
            if result.succeeded { return true }
        }
        return false
    }

    // MARK: - The clone itself

    /// Clone `plan.source` (a URL, or a local repository, cloned from its
    /// origin) into the workspace. For GitHub SSH URLs, generate a deploy
    /// key and register it with `gh` (or print it to add by hand); for a
    /// local repository, add a `quicksand` remote on it pointing at the
    /// sandbox copy.
    static func run(_ plan: Plan, _ io: IO) throws -> Cloned {
        var localRepo = "", url = plan.source
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: plan.source, isDirectory: &isDir), isDir.boolValue {
            localRepo = realpath(plan.source, nil).map { p in defer { free(p) }; return String(cString: p) }
                ?? plan.source
            let origin = io.git(["-C", localRepo, "remote", "get-url", "origin"])
            url = origin.succeeded ? origin.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            if url.isEmpty { throw io.abort("Local repo \(localRepo) has no 'origin' remote — can't clone via network") }
        }

        // HTTPS GitHub URLs become SSH ones, so the deploy key works.
        if let ssh = sshURL(url) {
            url = ssh
            io.debug("Converted to SSH URL: \(url)")
        }

        guard let repoName = repoName(url) else { throw io.abort("Could not determine repo name from \(url)") }
        let keyName = plan.keyName ?? repoName
        let destination = plan.destination ?? io.paths.reposDir(io.a.sandbox).appendingPathComponent(repoName)
        let link = io.paths.sandboxHome(io.a.sandbox).appendingPathComponent(destination.lastPathComponent)
        if exists(destination) {
            throw io.abort("Destination \(destination.path) already exists. Run 'qs uninstall \(io.a.sandbox)' to start over, or use a different sandbox name.")
        }
        if exists(link) {
            throw io.abort("\(link.path) already exists in the sandbox home — rename it or run 'qs uninstall \(io.a.sandbox)'.")
        }

        var sshCommand: String?
        var ownerRepo = ""
        if let (owner, repo) = gitHubSSH(url) {
            ownerRepo = "\(owner)/\(repo)"
            sshCommand = try deployKey(ownerRepo: ownerRepo, keyName: keyName, io)
            // Offer a repo-scoped gh token (API only; git stays on the key).
            if plan.offerToken {
                _ = io.credentials(["provision", "--provider", "gh", "--owner", owner, "--repo", repo,
                                    "--token-name", repoName])
            }
        } else {
            io.debug("Non-GitHub URL; skipping deploy-key generation")
        }

        // Recorded before the clone, so a failed clone still leaves a
        // record of the deploy key registered above for uninstall.
        try record(manifest: plan.manifest, fields: [repoName, ownerRepo, localRepo], installDir: io.paths.installDir)

        io.out("Cloning \(url) → \(destination.path)")
        try realDirectory(destination.deletingLastPathComponent(), io)
        if let sshCommand {
            try io.must(io.runner.runAttached("git", ["clone", url, destination.path],
                                              environment: ["GIT_SSH_COMMAND": sshCommand]))
            try io.must(io.git(["-C", destination.path, "config", "core.sshCommand", sshCommand]).status)
        } else {
            try io.must(io.runner.runAttached("git", ["clone", url, destination.path]))
        }

        if !localRepo.isEmpty {
            let remotes = io.git(["-C", localRepo, "remote"]).stdoutText.split(separator: "\n")
            let verb = remotes.contains("quicksand") ? "set-url" : "add"
            try io.must(io.git(["-C", localRepo, "remote", verb, "quicksand", destination.path]).status)
            io.out("Added 'quicksand' remote on \(localRepo) → \(destination.path)")
        }

        // Link the clone into the sandbox home so the in-sandbox path is
        // short (~/repo). The home is the sandbox user's (0750), so the
        // link is made as that user, through its NOPASSWD sudoers entry.
        try io.must(io.runner.runAttached("sudo", ["--user=\(io.sandboxUser)", "/usr/bin/env", "ln", "-sfn",
                                                   destination.path, link.path]))
        return Cloned(destination: destination, link: link, ownerRepo: ownerRepo)
    }

    /// Make (or reuse) the deploy key for `ownerRepo` and register it;
    /// returns the ssh command git uses with it.
    static func deployKey(ownerRepo: String, keyName: String, _ io: IO) throws -> String {
        let sshDir = io.paths.privateDir(io.a.sandbox).appendingPathComponent(".ssh")
        let key = sshDir.appendingPathComponent("id_ed25519_\(keyName)")
        let pub = sshDir.appendingPathComponent("id_ed25519_\(keyName).pub")
        try realDirectory(sshDir, io)
        guard chmod(sshDir.path, 0o700) == 0 else { throw io.abort("Couldn't chmod \(sshDir.path)") }

        if !exists(key) {
            io.out("Generating deploy key for \(ownerRepo)...")
            try io.must(io.runner.runAttached("ssh-keygen", ["-t", "ed25519", "-f", key.path, "-N", "", "-q",
                                                             "-C", "qs-deploy-\(keyName)@\(hostName())"]))
        }
        // A link here would make the chmod (and git) use another file.
        guard isRegularFile(key), chmod(key.path, 0o600) == 0 else {
            throw io.abort("\(key.path) isn't a regular file — remove it and run this again.")
        }

        var uploaded = false
        if io.runner.find("gh") != nil {
            io.out("Registering deploy key with \(ownerRepo) (write access)...")
            let added = io.runner.run("gh", ["repo", "deploy-key", "add", pub.path, "-R", ownerRepo,
                                             "--title", "qs:\(io.a.sandbox):\(keyName)", "--allow-write"],
                                      timeout: 60)
            if added.succeeded {
                uploaded = true
            } else {
                io.warn("gh repo deploy-key add failed — gh may not be authenticated, you may lack admin on the repo, or a key with this title already exists.")
            }
        }
        if !uploaded {
            io.out("")
            io.out("Add this public key as a deploy key (with write access) at:")
            io.out("  https://github.com/\(ownerRepo)/settings/keys/new")
            io.out("")
            var text = (try? String(contentsOf: pub, encoding: .utf8)) ?? ""
            if text.hasSuffix("\n") { text.removeLast() }
            io.out(text)
            io.out("")
            if io.prompt.isInteractive {
                _ = io.prompt.readLine("Press Enter once added, or Ctrl-C to abort... ")
            }
        }
        // The path is quoted: a shell parses this again, from
        // GIT_SSH_COMMAND and from core.sshCommand.
        return "ssh -i \(shellQuote(key.path)) -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
    }

    // MARK: - Pieces

    /// `https://github.com/OWNER/REPO[/][.git]` as `git@github.com:OWNER/REPO.git`.
    static func sshURL(_ url: String) -> String? {
        let prefix = "https://github.com/"
        guard url.hasPrefix(prefix) else { return nil }
        var rest = String(url.dropFirst(prefix.count))
        if rest.hasSuffix("/") { rest.removeLast() }
        if rest.hasSuffix(".git") { rest.removeLast(4) }
        let parts = rest.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return "git@github.com:\(parts[0])/\(parts[1]).git"
    }

    /// OWNER and REPO of `git@github.com:OWNER/REPO.git`.
    static func gitHubSSH(_ url: String) -> (String, String)? {
        let prefix = "git@github.com:"
        guard url.hasPrefix(prefix), url.hasSuffix(".git") else { return nil }
        let middle = url.dropFirst(prefix.count).dropLast(4)
        let parts = middle.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    /// The directory name a clone of `url` gets: its last path component
    /// without `.git` (`basename URL .git`). Nil when that's no usable name.
    static func repoName(_ url: String) -> String? {
        var s = Substring(url)
        while s.count > 1, s.hasSuffix("/") { s.removeLast() }
        var name = String(s.split(separator: "/", omittingEmptySubsequences: false).last ?? "")
        if name.hasSuffix(".git"), name != ".git" { name.removeLast(4) }
        guard !name.isEmpty, name != ".", name != "..", name != "/" else { return nil }
        return name
    }

    /// `s` as one word for sh: unchanged when it's plain, else single-quoted.
    static func shellQuote(_ s: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./-+@%=:,")
        if !s.isEmpty, s.unicodeScalars.allSatisfy(plain.contains) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Append REPO_NAME\tOWNER/REPO\tLOCAL_PATH to the manifest, unless
    /// it's already there (uninstall reads it to clean up).
    static func record(manifest: URL, fields: [String], installDir: URL) throws {
        let entry = fields.joined(separator: "\t")
        try FileManager.default.createDirectory(at: installDir, withIntermediateDirectories: true)
        let existing = (try? String(contentsOf: manifest, encoding: .utf8)) ?? ""
        if existing.split(separator: "\n", omittingEmptySubsequences: false).contains(Substring(entry)) { return }
        let fd = open(manifest.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let line = Data((entry + "\n").utf8)
        let written = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == line.count else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Create `dir` if needed and make sure it's a real directory, not a
    /// link the sandbox planted to send the write somewhere else.
    static func realDirectory(_ dir: URL, _ io: IO) throws {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var st = stat()
        guard lstat(dir.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
            throw io.abort("\(dir.path) isn't a directory (a link?) — remove it and run this again.")
        }
    }

    /// Something (even a dangling link) is at `url`.
    static func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    static func isRegularFile(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
    }

    /// What `hostname` prints.
    static func hostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "localhost" }
        return String(cString: buffer)
    }
}
