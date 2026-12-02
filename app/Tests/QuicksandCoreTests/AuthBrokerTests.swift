import Darwin
import Foundation
import Testing
@testable import QuicksandCore

/// The credential broker inside the app, through a real socket, with stub
/// providers.
@Suite(.serialized) struct AuthBrokerTests {
    let me = getuid()

    final class Setup {
        let fx: Fixture
        let priv: URL

        init() throws {
            fx = try Fixture()
            priv = fx.paths.privateDir("work")
            try FileManager.default.createDirectory(at: priv, withIntermediateDirectories: true)
            let marker = fx.paths.installMarker("work").path
            FileManager.default.createFile(atPath: marker, contents: Data("fp\n".utf8))
            chmod(marker, 0o644)
        }

        func broker(timeout: TimeInterval = 10, _ providers: [CredentialProvider]) -> AuthBroker {
            AuthBroker(paths: fx.paths, hostPath: { "/opt/test/bin:/usr/bin:/bin" }, providerTimeout: timeout,
                       providers: providers)
        }

        var events: [BrokerEvent] {
            let text = (try? String(contentsOf: fx.paths.eventsLog, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { BrokerEvent.decode(line: Data($0.utf8)) }
        }
    }

    func run(_ s: Setup, _ broker: AuthBroker, request: String, user: String = "qs-work") throws
        -> (reply: String?, done: BrokerConnection?) {
        let updates = Updates()
        let l = BrokerListener(kind: .auth, paths: s.fx.paths, users: FakeUsers(byUID: [me: user]),
                               broker: broker) { updates.add($0) }
        try l.start()
        defer { l.stop() }
        let reply = exchange(l.socketPath, request)
        let done = updates.wait(timeout: 15) {
            switch $0.outcome {
            case .finished, .rejected: return true
            case .running: return false
            }
        }
        return (reply, done)
    }

    @Test func runsEveryProvidersRefreshInNameOrderForThisSandbox() throws {
        let s = try Setup()
        let a = StubProvider(name: "aaa", says: ["from a"], outcome: .ok)
        let z = StubProvider(name: "zzz", says: ["from z"], outcome: .ok)
        let (reply, done) = try run(s, s.broker([z, a]), request: "refresh\n")

        #expect(reply == "from a\nfrom z\ndone\n")
        #expect(try #require(done).outcome == .finished(pid: nil, status: 0))
        let ctx = try #require(a.seen.first)
        #expect(ctx.sandbox == "work")
        #expect(ctx.privateDir.standardizedFileURL.path == s.priv.standardizedFileURL.path)
        #expect(ctx.installDir.standardizedFileURL.path == s.fx.paths.installDir.standardizedFileURL.path)
        // Tools run with the login shell's PATH and a clean environment.
        #expect(ctx.runner.environment["PATH"] == "/opt/test/bin:/usr/bin:/bin")
        let event = try #require(s.events.last)
        #expect(event.broker == "auth" && event.verb == "refresh" && event.result == "ok")
        #expect(event.providers == "aaa=ok,zzz=ok")
    }

    @Test func relaysMessagesCleanly() throws {
        let s = try Setup()
        let p = StubProvider(name: "op", says: ["WARNING: unlock 1Password", "x\u{1b}[2Jy"], outcome: .ok)
        let (reply, _) = try run(s, s.broker([p]), request: "refresh\n")
        #expect(reply == "WARNING: unlock 1Password\nx[2Jy\ndone\n")
    }

    @Test func acceptsNoRequestButRefresh() throws {
        let s = try Setup()
        let p = StubProvider(name: "one", says: [], outcome: .ok)
        for request in ["refresh; rm -rf /\n", "provision\n", "\n"] {
            let (reply, _) = try run(s, s.broker([p]), request: request)
            #expect(reply == "qs-auth-broker: unknown request\n")
        }
        #expect(p.seen.isEmpty)
        let event = try #require(s.events.first)
        #expect(event.result == "rejected" && event.verb == "refresh; rm -rf /")
        #expect(event.reason == "unknown request")
    }

    @Test func givesUpOnABlockingToolAndStopsWhatItStarted() throws {
        let s = try Setup()
        let childFile = s.priv.appendingPathComponent("child")
        // A provider whose tool hangs, run through the broker's real runner.
        let slow = StubProvider(name: "slow", says: []) { ctx in
            let r = ctx.runner.run("/bin/sh", ["-c", "sleep 30 & echo $! > '\(childFile.path)'; wait"],
                                   timeout: ctx.remaining)
            return r.timedOut ? .timedOut : .ok
        }
        let next = StubProvider(name: "zzz", says: ["next ran"], outcome: .ok)
        let start = Date()
        let (reply, done) = try run(s, s.broker(timeout: 1, [slow, next]), request: "refresh\n")

        #expect(Date().timeIntervalSince(start) < 8)
        #expect(reply == "WARNING: the host's slow credential refresh gave up after 1s — it may be waiting for you to approve or unlock something on the host.\nnext ran\ndone\n")
        #expect(try #require(done).outcome == .finished(pid: nil, status: 1 << 8))
        // The tool's own child went with it (its process group was stopped).
        let child = try String(contentsOf: childFile, encoding: .utf8)
        let pid = try #require(pid_t(child.trimmingCharacters(in: .whitespacesAndNewlines)))
        usleep(200_000)
        #expect(kill(pid, 0) == -1)
        #expect(s.events.last?.providers == "slow=timeout,zzz=ok")
        #expect(s.events.last?.result == "error")
    }

    @Test func aRequestDuringARefreshSharesIt() throws {
        let s = try Setup()
        let p = StubProvider(name: "one", says: []) { _ in usleep(1_000_000); return .ok }
        let broker = s.broker([p])
        let updates = Updates()
        let l = BrokerListener(kind: .auth, paths: s.fx.paths, users: FakeUsers(byUID: [me: "qs-work"]),
                               broker: broker) { updates.add($0) }
        try l.start()
        defer { l.stop() }

        var replies: [String?] = [nil, nil]
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { replies[0] = exchange(l.socketPath, "refresh\n") }
        usleep(300_000)
        DispatchQueue.global().async(group: group) { replies[1] = exchange(l.socketPath, "refresh\n") }
        group.wait()

        #expect(replies[0] == "done\n" && replies[1] == "done\n")
        #expect(p.seen.count == 1)
        #expect(Set(s.events.map(\.result)) == ["ok", "shared"])
    }

    @Test func refusesSandboxesThatArentBuilt() throws {
        let s = try Setup()
        try FileManager.default.removeItem(at: s.fx.paths.installMarker("work"))
        let (_, done) = try run(s, s.broker([]), request: "refresh\n")
        guard case .rejected(let why) = try #require(done).outcome else { Issue.record("expected refusal"); return }
        #expect(why.contains("qs build work"))
    }

    @Test func repliesAreCleanAndCapped() {
        #expect(AuthBroker.replyLine("a\u{7}b\tc") == Data("abc\n".utf8))
        #expect(AuthBroker.replyLine(String(repeating: "x", count: 900)).count == 501)
    }

    @Test func asksTheLoginShellForItsPath() {
        let path = HostEnvironment.askShell("/bin/sh", flags: [], timeout: 5)
        #expect(path == ProcessInfo.processInfo.environment["PATH"])
        #expect(HostEnvironment.askShell("/nonexistent/shell", flags: ["-l"], timeout: 1) == nil)
        #expect(HostEnvironment.loginShellPath(shell: "/nonexistent/shell", timeout: 1) == HostEnvironment.fallbackPath)
    }
}

/// A provider for broker tests: says what it's told (then does `work`, if
/// given), records what it got.
final class StubProvider: CredentialProvider, @unchecked Sendable {
    let name: String
    let says: [String]
    let work: @Sendable (ProviderContext) -> ProviderOutcome
    private let lock = NSLock()
    private var contexts: [ProviderContext] = []

    init(name: String, says: [String], outcome: ProviderOutcome) {
        self.name = name
        self.says = says
        self.work = { _ in outcome }
    }

    init(name: String, says: [String], work: @escaping @Sendable (ProviderContext) -> ProviderOutcome) {
        self.name = name
        self.says = says
        self.work = work
    }

    var seen: [ProviderContext] { lock.withLock { contexts } }

    func refresh(_ ctx: ProviderContext) -> ProviderOutcome {
        lock.withLock { contexts.append(ctx) }
        for line in says {
            ctx.emit(line.hasPrefix("WARNING: ") ? .warning(String(line.dropFirst(9))) : .info(line))
        }
        return work(ctx)
    }

    func cleanup(_ ctx: ProviderContext) -> ProviderOutcome { .ok }
}
