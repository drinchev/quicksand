import Darwin
import Foundation

/// Asks the person at the terminal: a question (which project?) or a secret
/// (a pasted token). Swapped for a fake in tests.
public protocol TerminalPrompt: Sendable {
    /// False when stdin isn't a terminal (a piped `qs clone`): providers
    /// skip their questions rather than hang.
    var isInteractive: Bool { get }
    /// Show `prompt` and read one line, echoed as typed; nil at end of input.
    func readLine(_ prompt: String) -> String?
    /// Show `prompt`, read one line without echoing it, and return it; nil
    /// at end of input.
    func readSecret(_ prompt: String) -> String?
}

/// The real prompt, like bash's `read -r -p` and `read -rs -p`: the prompt
/// goes to stderr; for a secret, echo is off while the line is typed and the
/// terminal is put back however the read ends — Ctrl-C included.
public struct HostTerminalPrompt: TerminalPrompt {
    public init() {}

    public var isInteractive: Bool { isatty(0) == 1 }

    public func readLine(_ prompt: String) -> String? {
        FileHandle.standardError.write(Data(prompt.utf8))
        return Self.readLineFromStdin()
    }

    public func readSecret(_ prompt: String) -> String? {
        FileHandle.standardError.write(Data(prompt.utf8))
        let restore = EchoGuard.disable()
        defer {
            if restore { EchoGuard.restore() }
            FileHandle.standardError.write(Data("\n".utf8))
        }
        return Self.readLineFromStdin()
    }

    /// One line from fd 0, byte by byte (nothing read past the newline),
    /// without the newline; nil at end of input with nothing read.
    static func readLineFromStdin() -> String? {
        var line = Data()
        var byte: UInt8 = 0
        while true {
            let n = Darwin.read(0, &byte, 1)
            if n < 0, errno == EINTR { continue }
            guard n == 1 else { return line.isEmpty ? nil : String(decoding: line, as: UTF8.self) }
            if byte == UInt8(ascii: "\n") { return String(decoding: line, as: UTF8.self) }
            line.append(byte)
            if line.count > 64 * 1024 { return String(decoding: line, as: UTF8.self) }
        }
    }
}

/// Echo off for the terminal on stdin, with the original settings saved
/// where a SIGINT/SIGTERM handler can put them back before the process
/// dies (tcsetattr is async-signal-safe).
private enum EchoGuard {
    nonisolated(unsafe) static var saved = termios()
    nonisolated(unsafe) static var previousINT = sigaction()
    nonisolated(unsafe) static var previousTERM = sigaction()

    /// True when echo was turned off and has to be restored.
    static func disable() -> Bool {
        guard tcgetattr(0, &saved) == 0 else { return false }
        var action = sigaction()
        action.__sigaction_u.__sa_handler = { sig in
            tcsetattr(0, TCSAFLUSH, &EchoGuard.saved)
            signal(sig, SIG_DFL)
            raise(sig)
        }
        sigaction(SIGINT, &action, &previousINT)
        sigaction(SIGTERM, &action, &previousTERM)
        var quiet = saved
        quiet.c_lflag &= ~tcflag_t(ECHO)
        if tcsetattr(0, TCSAFLUSH, &quiet) != 0 {
            restoreHandlers()
            return false
        }
        return true
    }

    static func restore() {
        tcsetattr(0, TCSAFLUSH, &saved)
        restoreHandlers()
    }

    private static func restoreHandlers() {
        sigaction(SIGINT, &previousINT, nil)
        sigaction(SIGTERM, &previousTERM, nil)
    }
}
