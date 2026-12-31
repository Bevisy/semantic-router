import Foundation

@main
struct AgentChecks {
    private static let files = FileManager.default

    private static func check(_ condition: Bool, line: UInt = #line) {
        precondition(condition, "Agent check failed at line \(line)")
    }

    private static func mustFail(_ action: () throws -> Void, line: UInt = #line) {
        do {
            try action()
            preconditionFailure("Expected refusal at line \(line)")
        } catch {}
    }

    private static func write(_ text: String, to url: URL, mode: Int = 0o600) throws {
        try Data(text.utf8).write(to: url)
        try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private static func inode(_ url: URL, mode: mode_t) throws -> ino_t {
        var info = stat()
        check(lstat(url.path, &info) == 0)
        check(info.st_mode == S_IFREG | mode && info.st_nlink == 1)
        return info.st_ino
    }

    static func main() throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent(".codex")
        let state = root.appendingPathComponent(#"Desktop's "$HOME" \ VSR"#)
        try files.createDirectory(at: state, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }

        let bridge = AgentBridge(home: home, state: state, port: 18432)
        let key = state.appendingPathComponent("gateway.key")
        let profile = home.appendingPathComponent("vsr-desktop.config.toml")
        check(!bridge.connected && !bridge.claudeConnected)
        try bridge.disconnect()
        try bridge.removeClaudeLauncher()
        mustFail { try bridge.connect() }
        mustFail { _ = try bridge.installClaudeLauncher() }
        check(!files.fileExists(atPath: home.path))

        try write("test-before-rotation\n", to: key)
        for port in [0, 65536] {
            let invalid = AgentBridge(home: home, state: state, port: port)
            mustFail { try invalid.connect() }
            mustFail { _ = try invalid.installClaudeLauncher() }
        }
        try bridge.connect()
        let original = try inode(profile, mode: 0o600)
        let text = try String(contentsOf: profile, encoding: .utf8)
        check(bridge.connected && text.contains(#"model = "vsr/codex""#))
        check(text.contains(#"base_url = "http://127.0.0.1:18432/v1""#))
        check(text.contains(#"wire_api = "responses""#))
        check(text.contains(#"command = "/bin/cat""#))
        check(!text.contains("test-before-rotation"))
        let args = text.components(separatedBy: "args = ")[1].components(separatedBy: "\n")[0]
        check(try JSONDecoder().decode([String].self, from: Data(args.utf8)) == [key.path])
        try bridge.connect()
        check(try inode(profile, mode: 0o600) == original)

        let shared = home.appendingPathComponent("config.toml")
        try write("# existing settings", to: shared)
        try write(text + "# my edits\n", to: profile)
        check(!bridge.connected)
        mustFail { try bridge.connect() }
        mustFail { try bridge.disconnect() }
        check(try String(contentsOf: profile, encoding: .utf8) == text + "# my edits\n")
        try write(text, to: profile)
        try bridge.disconnect()
        try bridge.disconnect()
        check(!bridge.connected && !files.fileExists(atPath: profile.path))

        try files.createSymbolicLink(at: profile, withDestinationURL: shared)
        mustFail { try bridge.connect() }
        mustFail { try bridge.disconnect() }
        check(try files.destinationOfSymbolicLink(atPath: profile.path) == shared.path)
        try files.removeItem(at: profile)
        try files.linkItem(at: shared, to: profile)
        mustFail { try bridge.connect() }
        try files.removeItem(at: profile)
        let alias = root.appendingPathComponent("alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: home)
        mustFail { try AgentBridge(home: alias, state: state, port: 18432).connect() }
        check(!files.fileExists(atPath: profile.path))
        try files.removeItem(at: alias)
        try files.createSymbolicLink(at: alias, withDestinationURL: state)
        mustFail { _ = try AgentBridge(home: home, state: alias, port: 18432).installClaudeLauncher() }

        try bridge.connect()
        check(bridge.connected && !bridge.claudeConnected)
        let launcher = try bridge.installClaudeLauncher()
        check(bridge.connected && bridge.claudeConnected)
        check(launcher.path == state.appendingPathComponent("claude-vsr").path)
        let executable = try inode(launcher, mode: 0o700)
        check(try bridge.installClaudeLauncher() == launcher)
        check(try inode(launcher, mode: 0o700) == executable)
        check(try !String(contentsOf: launcher, encoding: .utf8).contains("test-before-rotation"))
        try checkLauncher(root: root, launcher: launcher, key: key, bridge: bridge)

        // Removing either client preserves the other, even if the key is lost.
        check(!files.fileExists(atPath: key.path))
        try bridge.removeClaudeLauncher()
        try bridge.removeClaudeLauncher()
        check(!files.fileExists(atPath: launcher.path))
        check(files.fileExists(atPath: profile.path))
        try bridge.disconnect()
        check(try files.contentsOfDirectory(atPath: home.path) == ["config.toml"])
        check(try String(contentsOf: shared, encoding: .utf8) == "# existing settings")
        print("Agent checks passed")
    }

    private static func checkLauncher(root: URL, launcher: URL, key: URL,
                                      bridge: AgentBridge) throws {
        let fake = root.appendingPathComponent("claude")
        try write(#"""
        #!/bin/sh
        set -eu
        [ "$ANTHROPIC_BASE_URL" = http://127.0.0.1:18432 ]
        [ "$ANTHROPIC_AUTH_TOKEN" = test-after-rotation ]
        [ "$ANTHROPIC_API_KEY" = '' ]
        [ "$ANTHROPIC_MODEL" = vsr/claude ]
        [ "$ANTHROPIC_DEFAULT_OPUS_MODEL" = vsr/claude ]
        [ "$ANTHROPIC_DEFAULT_SONNET_MODEL" = vsr/claude ]
        [ "$ANTHROPIC_DEFAULT_HAIKU_MODEL" = vsr/claude ]
        [ "$CLAUDE_CODE_GATEWAY_HINT_HEADERS" = 1 ]
        [ "$#" = 4 ] && [ "$1" = --setting-sources ] && [ "$2" = '' ]
        [ "$3" = --print ] && [ "$4" = 'arg $HOME with *' ]
        """#, to: fake, mode: 0o700)

        func run() throws -> Int32 {
            let process = Process()
            process.executableURL = launcher
            process.arguments = ["--print", "arg $HOME with *"]
            process.currentDirectoryURL = root
            process.environment = ["PATH": root.path, "HOME": root.path,
                                   "ANTHROPIC_API_KEY": "other", "ANTHROPIC_AUTH_TOKEN": "other"]
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }

        try write("test-after-rotation\n", to: key)
        check(try run() == 0)
        try bridge.disconnect()
        check(!bridge.connected && bridge.claudeConnected)
        try bridge.connect()
        try bridge.removeClaudeLauncher()
        check(bridge.connected && !bridge.claudeConnected)
        _ = try bridge.installClaudeLauncher()
        try write("test-after-rotation\n", to: key, mode: 0o644)
        check(!bridge.connected && !bridge.claudeConnected)
        mustFail { try bridge.connect() }
        mustFail { _ = try bridge.installClaudeLauncher() }
        check(try run() != 0)
        let target = root.appendingPathComponent("other-key")
        try write("test-after-rotation\n", to: target)
        try files.removeItem(at: key)
        try files.createSymbolicLink(at: key, withDestinationURL: target)
        mustFail { try bridge.connect() }
        mustFail { _ = try bridge.installClaudeLauncher() }
        check(try run() != 0)
        try files.removeItem(at: key)
        check(try run() != 0)

        try write("test-after-rotation\n", to: key)
        try write("# my command", to: launcher, mode: 0o700)
        check(!bridge.claudeConnected)
        mustFail { _ = try bridge.installClaudeLauncher() }
        mustFail { try bridge.removeClaudeLauncher() }
        check(try String(contentsOf: launcher, encoding: .utf8) == "# my command")
        try files.removeItem(at: launcher)
        try files.createSymbolicLink(at: launcher, withDestinationURL: fake)
        mustFail { _ = try bridge.installClaudeLauncher() }
        mustFail { try bridge.removeClaudeLauncher() }
        check(try files.destinationOfSymbolicLink(atPath: launcher.path) == fake.path)
        try files.removeItem(at: launcher)
        _ = try bridge.installClaudeLauncher()
        try files.removeItem(at: key)
    }
}
