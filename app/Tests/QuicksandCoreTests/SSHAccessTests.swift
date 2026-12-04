import Foundation
import Testing
@testable import QuicksandCore

/// The end-to-end behaviour (real files, stub sudo and sshd) is in
/// tests/qs.bats, through `qs _ssh`; these cover the pieces.
@Suite struct SSHAccessTests {
    final class Setup {
        let root: URL
        var layout: SSHAccess.Layout
        let out = Collected(), err = Collected()
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("qs-ssh-\(UUID().uuidString)")
            let config = root.appendingPathComponent("config")
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
            layout = SSHAccess.Layout(sandbox: "work", configDir: config, hostUser: "me",
                                      hostHome: root.appendingPathComponent("hosthome"))
            layout.sshdConfig = root.appendingPathComponent("etc/sshd_config")
            layout.dropinDir = root.appendingPathComponent("etc/sshd_config.d")
            layout.stateDir = root.appendingPathComponent("var")
            try FileManager.default.createDirectory(at: layout.dropinDir, withIntermediateDirectories: true)
        }
        func access(_ runner: FakeRunner) -> SSHAccess {
            SSHAccess(layout: layout, runner: runner, out: { [out] in out.add($0) }, err: { [err] in err.add($0) })
        }
    }

    @Test func layoutMatchesWhatQsBashUsed() {
        let l = SSHAccess.Layout(sandbox: "work", configDir: URL(fileURLWithPath: "/repo/config"),
                                 hostUser: "me", hostHome: URL(fileURLWithPath: "/Users/me"))
        #expect(l.dropin.path == "/etc/ssh/sshd_config.d/010-quicksand-qs-work.conf")
        #expect(l.authorizedKeys.path == "/var/quicksand/ssh-qs-work/authorized_keys")
        #expect(l.session.path == "/var/quicksand/ssh-qs-work/session")
        #expect(l.zdotdir.path == "/var/quicksand/ssh-qs-work/zdotdir")
        #expect(l.sandboxProfile.path == "/var/quicksand/sandbox-qs-work.sb")
        #expect(l.workspace.path == "/Users/Shared/qs-work")
        #expect(l.sandboxHome.path == "/Users/qs-work")
    }

    @Test func rendersEveryToken() throws {
        let s = try Setup()
        let template = s.layout.configDir.appendingPathComponent("t")
        try "@SANDBOX_NAME@ @QUICKSAND_USER@ @QUICKSAND_USER_HOME@ @SHARED_WORKSPACE@ @SANDBOX_PROFILE@ @HOST_USER@ @AUTHORIZED_KEYS@ @SESSION_COMMAND@ @ZDOTDIR@"
            .write(to: template, atomically: true, encoding: .utf8)
        let l = s.layout
        #expect(try s.access(FakeRunner()).render(template) == [
            "work", "qs-work", "/Users/qs-work", "/Users/Shared/qs-work", l.sandboxProfile.path, "me",
            l.authorizedKeys.path, l.session.path, l.zdotdir.path,
        ].joined(separator: " "))
    }

    @Test func needsTheDropinInclude() throws {
        let s = try Setup()
        let access = s.access(FakeRunner())
        #expect(!access.includesDropins())
        try "Port 22\n# Include \(s.layout.dropinDir.path)/*\n".write(to: s.layout.sshdConfig, atomically: true, encoding: .utf8)
        #expect(!access.includesDropins())
        try "  Include \(s.layout.dropinDir.path)/*\nPort 22\n".write(to: s.layout.sshdConfig, atomically: true, encoding: .utf8)
        #expect(access.includesDropins())
    }

    @Test func countsKeysButNotCommentsOrBlankLines() throws {
        let s = try Setup()
        try FileManager.default.createDirectory(at: s.layout.sshdDir, withIntermediateDirectories: true)
        try "# keys\n\nssh-ed25519 AAAA a\n  ssh-ed25519 BBBB b\n".write(to: s.layout.authorizedKeys, atomically: true, encoding: .utf8)
        #expect(s.access(FakeRunner()).keyCount() == 2)
    }

    /// Nothing is checked with ssh-keygen, and nothing echoed, when the
    /// line isn't a bare public key.
    @Test func refusesKeyLinesWithOptionsWithoutEchoingThem() throws {
        let s = try Setup()
        let runner = FakeRunner(installed: ["ssh-keygen"])
        let access = s.access(runner)
        #expect(throws: SSHAccess.Stop.self) { try access.readKeys("command=\"/bin/sh\" ssh-ed25519 AAAA x") }
        #expect(s.err.all == ["ERROR: Expected a public key file or a quoted public key line ('ssh-ed25519 AAAA... comment'); the argument given is neither."])
        #expect(runner.calls.isEmpty)
    }

    @Test func asksForTheSudoPasswordBeforeChangingAnything() throws {
        let s = try Setup()
        try "Include \(s.layout.dropinDir.path)/*\n".write(to: s.layout.sshdConfig, atomically: true, encoding: .utf8)
        // A password refused: nothing else runs.
        let runner = FakeRunner(installed: ["sudo", "ssh-keygen"]) { call in
            CommandResult(status: call.arguments.last == "true" ? 1 : 0, stdout: Data("256 SHA256:x a (ED25519)\n".utf8))
        }
        #expect(s.access(runner).authorize("ssh-ed25519 AAAA a") == 1)
        #expect(runner.commandLines.map { $0.components(separatedBy: " ").prefix(2).joined(separator: " ") }
                == ["ssh-keygen -l", "sudo -pPassword"])
    }

    @Test func offRemovesEverything() throws {
        let s = try Setup()
        let runner = FakeRunner(installed: ["sudo"])
        #expect(s.access(runner).authorize("off") == 0)
        let l = s.layout
        #expect(runner.commandLines == [
            "sudo -pPassword required to remove SSH access to the sandbox:  true",
            "sudo -n /bin/rm -f \(l.dropin.path)",
            "sudo -n /bin/rm -rf \(l.sshdDir.path)",
            "sudo -n dseditgroup -o edit -d qs-work -t user com.apple.access_ssh",
            "sudo -n dseditgroup -o edit -d qs-work -t user com.apple.access_ssh-disabled",
        ])
        #expect(s.out.all.first == "SSH access disabled for 'work': keys revoked, sshd configuration removed.")
    }
}
