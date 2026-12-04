import Darwin
import Foundation

/// Inbound SSH for a sandbox (`ssh qs-NAME@host`): `qs ssh-auth`, and the
/// refresh and removal the build and uninstall ask for through the hidden
/// `qs _ssh` (see `SSHCommand`).
///
/// sshd is configured to force every session of the sandbox user through a
/// root-owned wrapper (config/qs-ssh-session) that enters sandbox-exec, and
/// to read authorized keys from a root-owned file, so nothing running inside
/// the sandbox can authorize itself or log in around the sandbox. Root's
/// files are written with `sudo -n` after one `sudo true` on the terminal
/// (where the password is asked).
public struct SSHAccess {
    /// Where everything goes. The defaults are the host's; tests point the
    /// root-owned locations at a scratch tree.
    public struct Layout: Sendable {
        public var sandbox: String
        /// The repository's config/, holding the templates.
        public var configDir: URL
        public var sshdConfig = URL(fileURLWithPath: "/etc/ssh/sshd_config")
        public var dropinDir = URL(fileURLWithPath: "/etc/ssh/sshd_config.d")
        /// Root-owned quicksand state: sandbox profiles and the ssh-qs-NAME
        /// directories.
        public var stateDir = URL(fileURLWithPath: "/var/quicksand")
        public var sshd = "/usr/sbin/sshd"
        public var workspace: URL
        public var sandboxHome: URL
        public var hostUser: String
        public var hostHome: URL

        public init(sandbox: String, configDir: URL, paths: QuicksandPaths = .host(), hostUser: String, hostHome: URL) {
            self.sandbox = sandbox
            self.configDir = configDir
            self.workspace = paths.workspace(sandbox)
            self.sandboxHome = paths.sandboxHome(sandbox)
            self.hostUser = hostUser
            self.hostHome = hostHome
        }

        public var user: String { "qs-\(sandbox)" }
        /// Sorts before the shared default rule (020-quicksand-default.conf),
        /// so a sandbox's own block wins.
        public var dropin: URL { dropinDir.appendingPathComponent("010-quicksand-\(user).conf") }
        public var sshdDir: URL { stateDir.appendingPathComponent("ssh-\(user)") }
        public var authorizedKeys: URL { sshdDir.appendingPathComponent("authorized_keys") }
        public var session: URL { sshdDir.appendingPathComponent("session") }
        public var zdotdir: URL { sshdDir.appendingPathComponent("zdotdir") }
        public var sandboxProfile: URL { stateDir.appendingPathComponent("sandbox-\(user).sb") }
        var sessionTemplate: URL { configDir.appendingPathComponent("qs-ssh-session") }
        var dropinTemplate: URL { configDir.appendingPathComponent("sshd-quicksand.conf.tmpl") }
    }

    public let layout: Layout
    let runner: CommandRunner
    let out: @Sendable (String) -> Void
    let err: @Sendable (String) -> Void

    public init(layout: Layout, runner: CommandRunner,
                out: @escaping @Sendable (String) -> Void, err: @escaping @Sendable (String) -> Void) {
        self.layout = layout
        self.runner = runner
        self.out = out
        self.err = err
    }

    /// Stop with this exit status; the reason is already printed.
    struct Stop: Error { let status: Int32 }

    func abort(_ message: String) -> Stop { err("ERROR: \(message)"); return Stop(status: 1) }
    func warn(_ message: String) { err("WARNING: \(message)") }

    static let accessGroups = ["com.apple.access_ssh", "com.apple.access_ssh-disabled"]

    // MARK: - qs ssh-auth

    /// `qs ssh-auth NAME [KEY.pub | 'KEY LINE' | off]`. Each run adds the
    /// given key; with none, a first run authorizes the host user's own key
    /// and later runs just refresh. `off` revokes everything.
    public func authorize(_ argument: String) -> Int32 {
        do {
            if argument == "off" {
                try sudoOnTerminal("Password required to remove SSH access to the sandbox: ")
                remove()
                out("SSH access disabled for '\(layout.sandbox)': keys revoked, sshd configuration removed.")
                out("Sessions that are already open stay open until they exit.")
                return 0
            }

            // Settle which keys to authorize before changing anything.
            var source = argument
            if source.isEmpty, keyCount() == 0 {
                let ssh = layout.hostHome.appendingPathComponent(".ssh")
                source = ["id_ed25519.pub", "id_ecdsa.pub", "id_rsa.pub"].map { ssh.appendingPathComponent($0).path }
                    .first(where: Self.isFile) ?? ""
                if source.isEmpty {
                    throw abort("No public key to authorize: none given, and no ~/.ssh/id_*.pub on this Mac. Pass one: qs ssh-auth \(layout.sandbox) KEY.pub")
                }
            }
            let keys = source.isEmpty ? [] : try readKeys(source)

            try sudoOnTerminal("Password required to configure SSH access to the sandbox: ")
            try install()
            if !keys.isEmpty { try append(keys) }

            out("")
            out("SSH access enabled for '\(layout.sandbox)':")
            out("  Connect:   ssh \(layout.user)@\(localHostName()).local   (from this Mac: ssh \(layout.user)@localhost)")
            out("  Keys:      \(keyCount()) authorized, in \(layout.authorizedKeys.path) (root-owned)")
            out("             add another with: qs ssh-auth \(layout.sandbox) KEY.pub")
            out("  Sessions:  forced into sandbox-exec with the 'qs shell' environment and")
            out("             profile.d hooks — logins, 'ssh host cmd', scp and sftp alike")
            out("  Disable:   qs ssh-auth \(layout.sandbox) off")
            if !runner.run("launchctl", ["print", "system/com.openssh.sshd"], timeout: 30).succeeded {
                warn("Remote Login is off on this Mac, so nothing is listening for SSH yet. Turn it on in System Settings > General > Sharing > Remote Login (or: sudo systemsetup -setremotelogin on).")
            }
            return 0
        } catch let stop as Stop {
            return stop.status
        } catch {
            return abort(error.localizedDescription).status
        }
    }

    // MARK: - Install, refresh, remove

    /// Install (or refresh) SSH access: the root-owned session wrapper, an
    /// empty root-owned ZDOTDIR, the authorized-keys file (created empty,
    /// existing keys kept), and the sshd `Match User` drop-in that ties them
    /// together. The drop-in goes in last and is checked twice: sshd must
    /// accept the whole configuration, and the settings it would apply to
    /// this user must be ours (an earlier Match block elsewhere could shadow
    /// them). Either failure removes the drop-in again. macOS starts sshd
    /// per connection, so there is nothing to reload.
    func install() throws {
        let l = layout
        let dropinDir = l.dropinDir.path
        guard includesDropins() else {
            throw abort("\(l.sshdConfig.path) doesn't include \(dropinDir)/ — add 'Include \(dropinDir)/*' as its first line, then re-run.")
        }

        let session = try render(l.sessionTemplate), dropin = try render(l.dropinTemplate)
        let tmp = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let sessionFile = tmp.appendingPathComponent("session"), dropinFile = tmp.appendingPathComponent("dropin")
        try session.write(to: sessionFile, atomically: false, encoding: .utf8)
        try dropin.write(to: dropinFile, atomically: false, encoding: .utf8)

        // Explicit modes throughout: sshd's StrictModes rejects a key file
        // with a group/world-writable ancestor, and the wrapper must be
        // world-executable but writable by nobody.
        try sudo(["/bin/mkdir", "-p", l.zdotdir.path])
        try sudo(["/bin/chmod", "0755", l.stateDir.path, l.sshdDir.path, l.zdotdir.path])
        try sudo(["/usr/bin/install", "-m", "0555", sessionFile.path, l.session.path])
        if !Self.isFile(l.authorizedKeys.path) {
            try sudo(["/usr/bin/install", "-m", "0644", "/dev/null", l.authorizedKeys.path])
        }
        try sudo(["/bin/chmod", "0644", l.authorizedKeys.path])
        try sudo(["/usr/bin/install", "-m", "0644", dropinFile.path, l.dropin.path])

        let check = runner.run("sudo", ["-n", l.sshd, "-t", "-f", l.sshdConfig.path], timeout: 60)
        if !check.succeeded {
            let why = (check.stdoutText + check.stderrText).trimmingCharacters(in: .newlines)
            throw rollback("sshd rejected its configuration with the quicksand drop-in in place: \(why).")
        }

        let effective = runner.run("sudo", ["-n", l.sshd, "-T", "-f", l.sshdConfig.path,
                                            "-C", "user=\(l.user),host=localhost,addr=127.0.0.1"], timeout: 60)
        let lines = Set(effective.stdoutText.split(separator: "\n").map { $0.lowercased() })
        for want in ["forcecommand \(l.session.path)", "authorizedkeysfile \(l.authorizedKeys.path)",
                     "setenv ZDOTDIR=\(l.zdotdir.path)", "passwordauthentication no",
                     "kbdinteractiveauthentication no", "permituserrc no", "permituserenvironment no",
                     "allowagentforwarding no"] where !lines.contains(want.lowercased()) {
            throw rollback("sshd would not apply '\(want)' to \(l.user) — another setting in \(l.sshdConfig.path) or \(dropinDir)/ takes precedence (inspect with: sudo sshd -T -C user=\(l.user),host=localhost,addr=127.0.0.1).")
        }

        // With Remote Login limited to "only these users", macOS gates sshd
        // on this group (renamed *-disabled while Remote Login is off); with
        // "all users" neither exists and there is nothing to join.
        for group in Self.accessGroups where runner.run("dscl", [".", "-read", "/Groups/\(group)"], timeout: 30).succeeded {
            try sudo(["dseditgroup", "-o", "edit", "-a", l.user, "-t", "user", group])
        }
    }

    /// Undo SSH access: the sshd Match block first (which alone ends
    /// access), then the keys and wrapper, then the Remote Login group
    /// membership. Best-effort, and fine for a sandbox that never had it.
    public func remove() {
        _ = runner.run("sudo", ["-n", "/bin/rm", "-f", layout.dropin.path], timeout: 60)
        _ = runner.run("sudo", ["-n", "/bin/rm", "-rf", layout.sshdDir.path], timeout: 60)
        for group in Self.accessGroups {
            _ = runner.run("sudo", ["-n", "dseditgroup", "-o", "edit", "-d", layout.user, "-t", "user", group], timeout: 30)
        }
    }

    /// The host's sshd must never be left with a broken configuration, nor
    /// the sandbox user with a half-applied one.
    func rollback(_ message: String) -> Stop {
        _ = runner.run("sudo", ["-n", "/bin/rm", "-f", layout.dropin.path], timeout: 60)
        return abort("\(message) The sshd drop-in was removed again, so SSH access to '\(layout.sandbox)' is off.")
    }

    func includesDropins() -> Bool {
        guard let text = try? String(contentsOf: layout.sshdConfig, encoding: .utf8) else { return false }
        let dir = layout.dropinDir.path + "/"
        return text.split(separator: "\n").contains { line in
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            return words.first == "Include" && words.count > 1 && line.contains(dir)
        }
    }

    /// A template with this sandbox's identifiers and root-owned paths.
    func render(_ template: URL) throws -> String {
        let l = layout
        var text = try String(contentsOf: template, encoding: .utf8)
        for (token, value) in [("@SANDBOX_NAME@", l.sandbox), ("@QUICKSAND_USER@", l.user),
                               ("@QUICKSAND_USER_HOME@", l.sandboxHome.path),
                               ("@SHARED_WORKSPACE@", l.workspace.path), ("@SANDBOX_PROFILE@", l.sandboxProfile.path),
                               ("@HOST_USER@", l.hostUser), ("@AUTHORIZED_KEYS@", l.authorizedKeys.path),
                               ("@SESSION_COMMAND@", l.session.path), ("@ZDOTDIR@", l.zdotdir.path)] {
            text = text.replacingOccurrences(of: token, with: value)
        }
        return text
    }

    // MARK: - Keys

    /// A public key line and its `ssh-keygen -l` fingerprint.
    struct Key { var line: String; var fingerprint: String; var blob: String }

    static let keyPattern = try! NSRegularExpression(pattern: "^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\\.com|sk-ecdsa-sha2-nistp256@openssh\\.com) [A-Za-z0-9+/]+=*( .*)?$")

    /// The keys in `source` — a .pub file, or a literal key line — each one
    /// checked. Only bare `TYPE BASE64 [comment]` lines pass: no
    /// authorized_keys options, and never a private key. What doesn't pass
    /// is not echoed back (it may be key material).
    func readKeys(_ source: String) throws -> [Key] {
        let isFile = Self.isFile(source)
        let text = isFile ? ((try? String(contentsOfFile: source, encoding: .utf8)) ?? "") : source
        var keys: [Key] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = Substring(raw)
            if line.hasSuffix("\r") { line.removeLast() }
            while let c = line.first, c == " " || c == "\t" { line.removeFirst() }
            if line.isEmpty || line.hasPrefix("#") { continue }
            let s = String(line)
            let matches = Self.keyPattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
            guard matches, let fingerprint = fingerprint(s) else {
                if isFile {
                    throw abort("\(source) is not an OpenSSH public key file — pass the .pub file (lines like 'ssh-ed25519 AAAA... comment'), never a private key.")
                }
                throw abort("Expected a public key file or a quoted public key line ('ssh-ed25519 AAAA... comment'); the argument given is neither.")
            }
            keys.append(Key(line: s, fingerprint: fingerprint, blob: String(s.split(separator: " ")[1])))
        }
        if keys.isEmpty { throw abort("No public keys found in \(source).") }
        return keys
    }

    /// `ssh-keygen -l` of one key line; nil when ssh-keygen rejects it.
    func fingerprint(_ line: String) -> String? {
        guard let dir = try? Self.temporaryDirectory() else { return nil }
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("key.pub")
        guard (try? (line + "\n").write(to: file, atomically: false, encoding: .utf8)) != nil else { return nil }
        let result = runner.run("ssh-keygen", ["-l", "-f", file.path], timeout: 30)
        guard result.succeeded else { return nil }
        return result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: file.path, with: "-")
    }

    /// Add `keys` to the root-owned authorized-keys file, skipping keys
    /// already there (compared by key blob, so a changed comment is no new
    /// key).
    func append(_ keys: [Key]) throws {
        var text = (try? String(contentsOf: layout.authorizedKeys, encoding: .utf8)) ?? ""
        var blobs = Set(text.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            return fields.count > 1 ? String(fields[1]) : nil
        })
        var added = false
        for key in keys {
            if blobs.contains(key.blob) {
                out("  Already authorized: \(key.fingerprint)")
                continue
            }
            if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
            text += key.line + "\n"
            blobs.insert(key.blob)
            added = true
            out("  Authorized: \(key.fingerprint)")
        }
        guard added else { return }
        let tmp = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = tmp.appendingPathComponent("authorized_keys")
        try text.write(to: file, atomically: false, encoding: .utf8)
        try sudo(["/usr/bin/install", "-m", "0644", file.path, layout.authorizedKeys.path])
    }

    /// The keys currently authorized.
    func keyCount() -> Int {
        guard let text = try? String(contentsOf: layout.authorizedKeys, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").filter { line in
            let t = line.drop(while: { $0 == " " || $0 == "\t" })
            return !t.isEmpty && !t.hasPrefix("#")
        }.count
    }

    // MARK: - Pieces

    /// `sudo` on the terminal, so it can ask for the password; the steps
    /// after it run with `sudo -n`.
    func sudoOnTerminal(_ prompt: String) throws {
        let status = runner.runAttached("sudo", ["-p\(prompt)", "true"])
        if status != 0 { throw Stop(status: status) }
    }

    func sudo(_ command: [String]) throws {
        let result = runner.run("sudo", ["-n"] + command, timeout: 60)
        guard result.succeeded else {
            throw abort("sudo \(command.joined(separator: " ")) failed: \(result.stderrSummary)")
        }
    }

    /// `scutil --get LocalHostName`, else the short host name.
    func localHostName() -> String {
        let scutil = runner.run("scutil", ["--get", "LocalHostName"], timeout: 30)
        let name = scutil.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        if scutil.succeeded, !name.isEmpty { return name }
        return String(CloneCommand.hostName().split(separator: ".").first ?? "localhost")
    }

    /// A regular file at `path`, following links (`[[ -f ]]`).
    static func isFile(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
    }

    static func temporaryDirectory() throws -> URL {
        var template = Array((NSTemporaryDirectory() + "qs-ssh.XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return URL(fileURLWithPath: String(cString: made))
    }
}

/// `qs _ssh …`: how qs.bash's build and uninstall reach `SSHAccess`
/// (hidden: not in --help; called through QS_SWIFT_BIN), and how the tests
/// run it against a scratch tree.
///
///   qs _ssh install|remove --sandbox NAME --config-dir DIR [overrides]
///   qs _ssh authorize [KEY|off] --sandbox NAME --config-dir DIR [overrides]
///
/// Overrides (tests): --sshd-config FILE --dropin-dir DIR --state-dir DIR
/// --sshd PATH --workspace DIR --sandbox-home DIR --host-user NAME
/// --host-home DIR.
public enum SSHCommand {
    public static let name = "_ssh"
    static let usage = "usage: qs _ssh {install|remove|authorize [KEY|off]} --sandbox NAME --config-dir DIR"

    public static func run(_ arguments: [String], runner: CommandRunner, environment: [String: String],
                           out: @escaping @Sendable (String) -> Void,
                           err: @escaping @Sendable (String) -> Void) -> Int32 {
        var rest = arguments[...]
        guard let verb = rest.popFirst(), ["install", "remove", "authorize"].contains(verb) else {
            err("ERROR: \(usage)"); return 2
        }
        var key = ""
        if verb == "authorize", let next = rest.first, !next.hasPrefix("--") { key = next; rest.removeFirst() }
        var values: [String: String] = [:]
        let flags: Set<String> = ["--sandbox", "--config-dir", "--sshd-config", "--dropin-dir", "--state-dir", "--sshd",
                                  "--workspace", "--sandbox-home", "--host-user", "--host-home"]
        while let flag = rest.popFirst() {
            guard flags.contains(flag), let value = rest.popFirst() else { err("ERROR: \(usage)"); return 2 }
            values[flag] = value
        }
        let sandbox = values["--sandbox"] ?? ""
        if let problem = QsCLI.nameProblem(sandbox) { err("ERROR: \(problem)"); return 2 }
        guard let configDir = values["--config-dir"] else { err("ERROR: \(usage)"); return 2 }

        let url = { (flag: String) in values[flag].map { URL(fileURLWithPath: $0) } }
        var layout = SSHAccess.Layout(
            sandbox: sandbox, configDir: URL(fileURLWithPath: configDir),
            hostUser: values["--host-user"] ?? environment["USER"] ?? NSUserName(),
            hostHome: url("--host-home") ?? URL(fileURLWithPath: environment["HOME"] ?? NSHomeDirectory()))
        if let u = url("--sshd-config") { layout.sshdConfig = u }
        if let u = url("--dropin-dir") { layout.dropinDir = u }
        if let u = url("--state-dir") { layout.stateDir = u }
        if let u = url("--workspace") { layout.workspace = u }
        if let u = url("--sandbox-home") { layout.sandboxHome = u }
        if let s = values["--sshd"] { layout.sshd = s }

        let access = SSHAccess(layout: layout, runner: runner, out: out, err: err)
        switch verb {
        case "authorize":
            return access.authorize(key)
        case "remove":
            // sudo on the terminal first: removal must not fail quietly for
            // want of a password.
            do { try access.sudoOnTerminal("Password required to remove SSH access to the sandbox: ") } catch {
                return (error as? SSHAccess.Stop)?.status ?? 1
            }
            access.remove()
            return 0
        default:
            do { try access.sudoOnTerminal("Password required to configure SSH access to the sandbox: "); try access.install(); return 0 } catch let stop as SSHAccess.Stop { return stop.status } catch {
                err("ERROR: \(error.localizedDescription)"); return 1
            }
        }
    }
}
