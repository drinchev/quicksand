import Darwin
import Foundation

/// The bash `qs` (`qs.bash`) that the Swift `qs` hands every command to while
/// commands move into Swift one at a time.
public enum LegacyCLI {
    public static let scriptName = "qs.bash"
    /// Where `bundle.sh` puts `qs.bash` and the directories it reads
    /// (profile.d/, logout.d/, config/), relative to Contents/.
    public static let bundledDir = "Resources/quicksand"
    /// The interpreter `qs.bash` is written for (its shebang).
    public static let bash = "/bin/bash"

    /// Find `qs.bash`, in order:
    /// 1. `QS_BASH`, when set (tests, development);
    /// 2. inside the app: `Contents/Resources/quicksand/qs.bash`, next to
    ///    `Contents/MacOS/qs`;
    /// 3. a checkout: the nearest directory above the executable that holds
    ///    `qs.bash` and `profile.d/` (for `app/.build/debug/qs`).
    ///
    /// `executable` must already have its symlinks resolved, so a
    /// `/usr/local/bin/qs` link finds the app it points into.
    public static func locateScript(environment: [String: String], executable: URL?,
                                    isFile: (String) -> Bool = isRegularFile,
                                    isDirectory: (String) -> Bool = isDirectory) -> URL? {
        if let override = environment["QS_BASH"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        guard let executable else { return nil }
        let binDir = executable.deletingLastPathComponent()

        let bundled = binDir.deletingLastPathComponent()
            .appendingPathComponent(bundledDir).appendingPathComponent(scriptName)
        if isFile(bundled.path) { return bundled.standardizedFileURL }

        var dir = binDir
        while dir.path != "/" {
            let script = dir.appendingPathComponent(scriptName)
            if isFile(script.path) && isDirectory(dir.appendingPathComponent("profile.d").path) {
                return script.standardizedFileURL
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    /// The argv to exec: bash, the script, then the user's arguments as given.
    public static func arguments(script: URL, passing args: [String]) -> [String] {
        [bash, script.path] + args
    }

    /// This process's executable with symlinks resolved, or nil.
    public static func currentExecutable() -> URL? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buf = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buf, &size) == 0 else { return nil }
        guard let resolved = realpath(buf, nil) else { return nil }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }

    public static func isRegularFile(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    public static func isDirectory(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }
}

// MARK: - Building through qs.bash

extension LegacyCLI {
    /// The hidden qs.bash command that builds a sandbox if it needs it (what
    /// every command but `uninstall` does first) and nothing else.
    public static let ensureBuiltCommand = "_ensure-built"

    /// qs.bash's arguments to build `a.sandbox` as `a` asks: its build
    /// options, and its verbosity as -v flags (QUICKSAND_ARGS and
    /// QS_VERBOSE are already folded into `a`, so the child gets neither).
    public static func ensureBuiltArguments(_ a: QsArguments) -> [String] {
        var args = [ensureBuiltCommand, a.sandbox]
        if a.rebuild { args.append("--rebuild") }
        if a.noBuild { args.append("--no-build") }
        if !a.useSandbox { args.append("--no-sandbox") }
        args += Array(repeating: "-v", count: max(0, a.verbose))
        return args
    }

    /// Run `qs.bash _ensure-built …` with the terminal, and return its exit
    /// status (128 + signal when one ended it). Like system(3), this process
    /// ignores Ctrl-C while bash runs: bash gets it and decides.
    public static func ensureBuilt(_ a: QsArguments, script: URL, environment: [String: String]) -> Int32 {
        var env = environment
        env["QUICKSAND_ARGS"] = nil
        env["QS_VERBOSE"] = nil
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in [0, 1, 2] { posix_spawn_file_actions_addinherit_np(&actions, fd) }

        let previousINT = signal(SIGINT, SIG_IGN), previousQUIT = signal(SIGQUIT, SIG_IGN)
        defer { signal(SIGINT, previousINT); signal(SIGQUIT, previousQUIT) }
        guard let pid = BrokerLauncher.spawn(bash, arguments(script: script, passing: ensureBuiltArguments(a)),
                                             env: env, actions: &actions)
        else { return 126 }
        let status = BrokerLauncher.waitForExit(pid)
        return status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    }
}
