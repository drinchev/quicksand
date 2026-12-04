import Darwin
import Foundation

/// The `qs` commands that run in Swift once the sandbox is built: `op-auth`,
/// `gcp-auth`, `gcp-token`, `gh-auth`, `docker`, `clone`, `memory` and
/// `ssh-auth`. Building is still
/// qs.bash's (`qs.bash _ensure-built NAME`, see `LegacyCLI.ensureBuilt`);
/// the qs command runs that first, then the command here.
public enum QsCommands {
    public static let commands: Set<QsArguments.Command> = [.opAuth, .gcpAuth, .gcpToken, .ghAuth, .docker, .clone, .memory, .sshAuth]

    public static func handles(_ command: QsArguments.Command) -> Bool { commands.contains(command) }

    /// What's wrong with the command line, checked before anything is built
    /// (qs.bash checked these after building). Nil when it's fine.
    public static func problem(_ a: QsArguments, paths: QuicksandPaths) -> String? {
        if !a.passthrough.isEmpty {
            return a.command == .clone ? "qs clone doesn't accept '--' args; clone returns to the host shell"
                : "qs \(a.command.rawValue) doesn't accept '--' args"
        }
        switch a.command {
        case .memory where GitHubRepoRef.parse(a.memoryRepo) == nil:
            return CloneCommand.memoryParseProblem(a.memoryRepo)
        case .gcpAuth where a.gcpProjects.isEmpty:
            return "Specify at least one project to grant access on: qs gcp-auth \(a.sandbox) PROJECT [PROJECT ...]"
        case .ghAuth:
            if case .failure(let why) = gitHubRepo(a, paths: paths) { return why.message }
            return nil
        default:
            return nil
        }
    }

    /// The repo `qs gh-auth` sets a token up for: the one given (OWNER/REPO
    /// or a github.com URL), or the sandbox's only GitHub clone.
    static func gitHubRepo(_ a: QsArguments, paths: QuicksandPaths) -> Result<GitHubRepoRef, Failure> {
        if !a.ghAuthRepo.isEmpty {
            return GitHubRepoRef.parse(a.ghAuthRepo).map { .success($0) }
                ?? .failure(Failure("Couldn't parse '\(a.ghAuthRepo)' — expected OWNER/REPO or a github.com URL"))
        }
        return GitHubRepoRef.singleClone(manifest: paths.clonesManifest(a.sandbox)).map { .success($0) }
            ?? .failure(Failure("Specify which repo: qs gh-auth \(a.sandbox) OWNER/REPO"))
    }

    struct Failure: Error { let message: String; init(_ m: String) { message = m } }

    /// Run the command for a built sandbox. Prints like qs.bash (info to
    /// stdout, "ERROR: …" to stderr) and returns the exit status.
    /// `configDir` is the repository's config/: the `qs-docker` client
    /// `qs docker` stages and the templates `qs ssh-auth` renders.
    public static func run(_ a: QsArguments, paths: QuicksandPaths, runner: CommandRunner,
                           prompt: TerminalPrompt = HostTerminalPrompt(), configDir: URL,
                           hostUser: String, hostHome: URL,
                           out: @escaping @Sendable (String) -> Void,
                           err: @escaping @Sendable (String) -> Void) -> Int32 {
        if let problem = problem(a, paths: paths) { err("ERROR: \(problem)"); return 1 }
        let dirs = ["--sandbox", a.sandbox, "--private-dir", paths.privateDir(a.sandbox).path,
                    "--install-dir", paths.installDir.path]
        func credentials(_ args: [String]) -> Int32 {
            CredentialsCommand.run(args + dirs, runner: runner, prompt: prompt, out: out, err: err)
        }

        switch a.command {
        case .opAuth:
            return credentials(["provision", "--provider", "op"] + (a.opWrite ? ["--write"] : []))
        case .gcpAuth:
            return credentials(["provision", "--provider", "gcp"] + a.gcpProjects.flatMap { ["--project", $0] })
        case .gcpToken:
            return credentials(["mint", "--provider", "gcp"])
        case .ghAuth:
            guard case .success(let repo) = gitHubRepo(a, paths: paths) else { return 1 }
            return credentials(["provision", "--provider", "gh", "--owner", repo.owner, "--repo", repo.repo,
                                "--token-name", repo.name])
        case .docker:
            return docker(a, paths: paths, runner: runner, client: configDir.appendingPathComponent("qs-docker"),
                          hostUser: hostUser, out: out, err: err)
        case .sshAuth:
            let layout = SSHAccess.Layout(sandbox: a.sandbox, configDir: configDir, paths: paths,
                                          hostUser: hostUser, hostHome: hostHome)
            return SSHAccess(layout: layout, runner: runner, out: out, err: err).authorize(a.sshAuthArg)
        case .clone, .memory:
            let io = CloneCommand.IO(a: a, paths: paths, runner: runner, prompt: prompt, credentials: credentials,
                                     out: out, err: err)
            return a.command == .clone ? CloneCommand.clone(io) : CloneCommand.memory(io)
        default:
            err("ERROR: qs \(a.command.rawValue) isn't a Swift command yet")
            return 1
        }
    }

    // MARK: - qs docker

    /// `qs docker NAME [off]`: Docker is opt-in per sandbox. On writes the
    /// marker Quicksand.app checks (in `~/.config/quicksand`, where the
    /// sandbox can't create it) and stages the `qs-docker` client into the
    /// workspace for profile.d/63-docker-shim.sh; off removes both. The
    /// build that ran first already moved Docker set up by older builds to
    /// the marker.
    static func docker(_ a: QsArguments, paths: QuicksandPaths, runner: CommandRunner, client: URL?,
                       hostUser: String,
                       out: @escaping @Sendable (String) -> Void,
                       err: @escaping @Sendable (String) -> Void) -> Int32 {
        let marker = paths.dockerMarker(a.sandbox)
        let staged = paths.privateDir(a.sandbox).appendingPathComponent("bin/qs-docker")
        if a.dockerAction == "off" {
            unlink(marker.path)
            unlink(staged.path)
            out("Docker disabled for '\(a.sandbox)'.")
            return 0
        }

        guard let docker = runner.find("docker") else {
            err("ERROR: docker CLI not found on host — install OrbStack or Docker Desktop first.")
            return 1
        }
        guard let client, let script = try? Data(contentsOf: client) else {
            err("ERROR: the qs-docker client is missing from Quicksand.app — reinstall it (app/scripts/install.sh).")
            return 1
        }
        do {
            try FileManager.default.createDirectory(at: paths.installDir, withIntermediateDirectories: true)
            try writeFile(Data(), to: marker, mode: 0o644)
            try stage(script, to: staged, mode: 0o755)
        } catch {
            err("ERROR: Couldn't turn Docker on for '\(a.sandbox)': \(error.localizedDescription)")
            return 1
        }

        out("")
        out("Docker enabled for '\(a.sandbox)':")
        out("  Engine:  \(docker) (runs as \(hostUser); policy enforced host-side)")
        out("  Socket:  \(paths.socket(.docker).path) (served by Quicksand.app, which must be running)")
        out("  Client:  qs-docker inside the sandbox — run / build / pull / ps / logs / stop")
        out("  Policy:  mounts \(paths.workspace(a.sandbox).path) only; caps dropped; 4g/4cpu limits;")
        out("           image builds tagged under qs-\(a.sandbox)/; disable with: qs docker \(a.sandbox) off")
        return 0
    }

    /// Write `data` to `url` with `mode`, never through a symlink at `url`.
    static func writeFile(_ data: Data, to url: URL, mode: mode_t) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, mode)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fchmod(fd, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let written = data.withUnsafeBytes { data.isEmpty ? 0 : Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == data.count else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Put `data` at `url` in the workspace, which the sandbox can write:
    /// the directory must be a real one (not a link the sandbox planted to
    /// point the write elsewhere), and the file is replaced by a rename, so
    /// a link at `url` is replaced rather than followed.
    static func stage(_ data: Data, to url: URL, mode: mode_t) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var st = stat()
        guard lstat(dir.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
            throw POSIXError(.ENOTDIR)
        }
        let temp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var ok = false
        defer { if !ok { unlink(temp.path) } }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        let chmodOK = fchmod(fd, mode) == 0
        close(fd)
        guard written == data.count, chmodOK, rename(temp.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        ok = true
    }
}

/// A GitHub repository as `qs` names it: OWNER/REPO, and the name its token
/// file and clone go by.
public struct GitHubRepoRef: Equatable, Sendable {
    public var owner: String
    public var repo: String
    /// The clone's recorded name (the token file is gh-token-NAME); the
    /// repo's name unless a clone recorded another.
    public var name: String

    /// OWNER/REPO, `https://github.com/OWNER/REPO[.git]`,
    /// `git@github.com:OWNER/REPO.git` (what qs.bash's parse_github_repo took).
    public static func parse(_ text: String) -> GitHubRepoRef? {
        var s = text
        if s.hasSuffix(".git") { s.removeLast(4) }
        if s.hasSuffix("/") { s.removeLast() }
        for prefix in ["git@github.com:", "https://github.com/", "http://github.com/"] where s.hasPrefix(prefix) {
            s.removeFirst(prefix.count)
        }
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return GitHubRepoRef(owner: String(parts[0]), repo: String(parts[1]), name: String(parts[1]))
    }

    /// The sandbox's only GitHub clone, from the clones manifest (one
    /// REPO_NAME\tOWNER/REPO\tLOCAL_PATH line per clone; OWNER/REPO is
    /// empty for a non-GitHub clone). Nil with none or several.
    public static func singleClone(manifest: URL) -> GitHubRepoRef? {
        guard let text = try? String(contentsOf: manifest, encoding: .utf8) else { return nil }
        var found: [(name: String, ownerRepo: String)] = []
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 3, !fields[1].isEmpty else { continue }
            found.append((String(fields[0]), String(fields[1])))
        }
        guard found.count == 1, var ref = parse(found[0].ownerRepo) else { return nil }
        ref.name = found[0].name
        return ref
    }
}
