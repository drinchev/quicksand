import Darwin
import Foundation

/// What a host tool (`op`, `gcloud`, `gh`) did.
public struct CommandResult: Equatable, Sendable {
    /// Exit code (128 + signal when a signal ended it); 127 when the tool
    /// couldn't be started.
    public var status: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool

    public init(status: Int32, stdout: Data = Data(), stderr: Data = Data(), timedOut: Bool = false) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }

    public var succeeded: Bool { status == 0 && !timedOut }
    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }

    /// The tool's first three stderr lines on one line, at most 300 bytes —
    /// enough to say why it failed in a warning ("locked", "login expired").
    public var stderrSummary: String {
        let lines = stderrText.split(separator: "\n", omittingEmptySubsequences: false)
        var text = lines.prefix(3).joined(separator: " ").replacingOccurrences(of: "\t", with: " ")
        while text.contains("  ") { text = text.replacingOccurrences(of: "  ", with: " ") }
        var bytes = Data(text.utf8.prefix(300))
        for _ in 0..<3 where String(data: bytes, encoding: .utf8) == nil && !bytes.isEmpty { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
}

/// Runs the host tools credential providers drive. Swapped for a fake in
/// tests, so the exact commands and every failure path can be checked
/// without 1Password, Google Cloud or GitHub.
public protocol CommandRunner: Sendable {
    /// The environment every tool starts with (before a call's additions).
    var environment: [String: String] { get }
    /// The tool's path, or nil when it isn't installed.
    func find(_ tool: String) -> String?
    /// Run `tool` with `arguments`, adding `environment` to the base
    /// environment, with no stdin. Past `timeout` the tool and everything
    /// it started is stopped and the result says `timedOut`.
    func run(_ tool: String, _ arguments: [String], environment: [String: String],
             timeout: TimeInterval) -> CommandResult
}

extension CommandRunner {
    public func run(_ tool: String, _ arguments: [String], timeout: TimeInterval) -> CommandResult {
        run(tool, arguments, environment: [:], timeout: timeout)
    }
}

/// The real runner: looks tools up on PATH and runs each in a process group
/// of its own, so a deadline stops everything it started. Output goes to
/// unlinked temp files, never a pipe a straggler could hold open.
public struct HostCommandRunner: CommandRunner {
    public let environment: [String: String]
    public var path: String { environment["PATH"] ?? HostEnvironment.fallbackPath }
    /// Output past this many bytes per stream is dropped.
    static let maxOutputBytes = 1 << 20

    /// `environment` is what tools start with. The `qs` command passes its
    /// own (your shell's, so `op` keeps its session variables); the app
    /// passes a clean one with your login shell's PATH.
    public init(environment: [String: String]) { self.environment = environment }

    /// The app's runner: a clean environment with `path`.
    public init(path: String) {
        var env = BrokerLauncher.environment()
        env["PATH"] = path
        self.environment = env
    }

    public func find(_ tool: String) -> String? {
        tool.hasPrefix("/") ? (FileManager.default.isExecutableFile(atPath: tool) ? tool : nil)
            : HostEnvironment.find(tool, in: path)
    }

    public func run(_ tool: String, _ arguments: [String], environment: [String: String],
                    timeout: TimeInterval) -> CommandResult {
        guard let executable = find(tool) else { return CommandResult(status: 127) }
        guard let out = Self.tempFile(), let err = Self.tempFile() else { return CommandResult(status: 127) }
        defer { close(out); close(err) }

        let env = self.environment.merging(environment) { _, new in new }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, out, 1)
        posix_spawn_file_actions_adddup2(&actions, err, 2)
        guard let pid = BrokerLauncher.spawn(executable, [executable] + arguments, env: env,
                                             actions: &actions, ownGroup: true)
        else { return CommandResult(status: 127) }

        let outcome = AuthBroker.wait(pid, timeout: timeout)
        let status: Int32
        switch outcome {
        case .exited(let code): status = code
        case .timedOut, .notStarted: status = 124
        }
        return CommandResult(status: status, stdout: Self.read(out), stderr: Self.read(err),
                             timedOut: outcome == .timedOut)
    }

    static func tempFile() -> Int32? {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("qs-cmd-\(UUID().uuidString)").path
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        unlink(path)
        return fd
    }

    static func read(_ fd: Int32) -> Data {
        var data = Data(count: maxOutputBytes)
        let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, maxOutputBytes, 0) }
        data.count = max(0, n)
        return data
    }
}
