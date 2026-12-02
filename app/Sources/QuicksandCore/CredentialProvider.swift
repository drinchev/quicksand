import Darwin
import Foundation

/// One line a credential provider has for the person: printed by `qs`
/// (info to stdout, warnings to stderr), relayed by the credentials broker
/// to the sandbox.
public struct ProviderMessage: Equatable, Sendable {
    public enum Level: Sendable { case info, warning }
    public var level: Level
    public var text: String

    public static func info(_ text: String) -> ProviderMessage { ProviderMessage(level: .info, text: text) }
    public static func warning(_ text: String) -> ProviderMessage { ProviderMessage(level: .warning, text: text) }

    /// As qs.bash printed it: warnings start with "WARNING: ".
    public var rendered: String { level == .warning ? "WARNING: \(text)" : text }
}

/// What a provider works on: one sandbox, the host tools, and a deadline.
public struct ProviderContext: Sendable {
    public var sandbox: String
    /// `/Users/Shared/qs-NAME/_quicksand`: staged tokens go here.
    public var privateDir: URL
    /// `~/.config/quicksand`: the providers' manifests live here.
    public var installDir: URL
    public var runner: CommandRunner
    /// Every tool call must be done by then (`refresh` from the broker gets
    /// 30 s; a terminal command gets longer).
    public var deadline: Date
    /// Receives messages as they happen.
    public var emit: @Sendable (ProviderMessage) -> Void

    public init(sandbox: String, privateDir: URL, installDir: URL, runner: CommandRunner,
                deadline: Date, emit: @escaping @Sendable (ProviderMessage) -> Void) {
        self.sandbox = sandbox
        self.privateDir = privateDir
        self.installDir = installDir
        self.runner = runner
        self.deadline = deadline
        self.emit = emit
    }

    /// Time left before the deadline (at least a moment, so a call can fail
    /// cleanly rather than not run).
    public var remaining: TimeInterval { max(0.1, deadline.timeIntervalSinceNow) }
}

/// How a `refresh` or `cleanup` ended. Both are best-effort: problems are
/// warnings, never failures, except running out of time.
public enum ProviderOutcome: Equatable, Sendable {
    case ok
    case timedOut
}

/// A provisioning step that can't go on; `qs` prints "ERROR: " + message
/// and exits 1.
public struct ProviderError: Error, Equatable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

/// A credential integration (Google Cloud, GitHub, 1Password): setup behind a `qs` command, a
/// refresh before every session and on `qs-auth-refresh`, and cleanup at
/// uninstall. Each owns its own files under the context's directories and
/// gates itself on them: an unprovisioned sandbox makes refresh and cleanup
/// silent no-ops.
public protocol CredentialProvider: Sendable {
    /// Short name, as in the event log's `providers` field (`op`).
    var name: String { get }
    func refresh(_ ctx: ProviderContext) -> ProviderOutcome
    func cleanup(_ ctx: ProviderContext) -> ProviderOutcome
}

/// Every credential provider (refresh and cleanup run them in name order).
public enum CredentialProviders {
    public static let all: [CredentialProvider] = [GoogleCloudProvider(), GitHubProvider(), OnePasswordProvider()]
}

/// Files providers stage into the workspace's private area.
enum CredentialFiles {
    /// Write `text` to `url` readable by its owner only, whatever the umask,
    /// never through a symlink planted at `url`.
    static func writePrivate(_ text: String, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fchmod(fd, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let data = Data(text.utf8)
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == data.count else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
