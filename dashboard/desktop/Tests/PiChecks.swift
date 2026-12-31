import Foundation

@main
struct PiChecks {
    private static let files = FileManager.default

    private static func check(_ condition: Bool, line: UInt = #line) {
        precondition(condition, "Pi check failed at line \(line)")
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

    private static func inode(_ url: URL, mode: mode_t) -> ino_t {
        var info = stat()
        check(lstat(url.path, &info) == 0 && info.st_mode == S_IFREG | mode && info.st_nlink == 1)
        return info.st_ino
    }

    static func main() throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = root.appendingPathComponent(#"Desktop's "$HOME" \ VSR"#)
        try files.createDirectory(at: state, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let key = state.appendingPathComponent("gateway.key")
        let launcher = state.appendingPathComponent("pi-vsr")
        let agent = state.appendingPathComponent("pi")
        let models = agent.appendingPathComponent("models.json")
        let home = root.appendingPathComponent("other-client")
        let bridge = AgentBridge(home: home, state: state, port: 18432)
        check(!bridge.piConnected)
        try bridge.removePiLauncher()
        mustFail { _ = try bridge.installPiLauncher() }
        try write("test-before-rotation", to: key)
        mustFail { _ = try AgentBridge(home: home, state: state, port: 0).installPiLauncher() }

        // An unrelated launcher must not trigger creation of an agent directory.
        try write("# user script", to: launcher, mode: 0o700)
        mustFail { _ = try bridge.installPiLauncher() }
        check(!files.fileExists(atPath: agent.path))
        try files.removeItem(at: launcher)
        try files.createSymbolicLink(at: agent, withDestinationURL: root)
        mustFail { _ = try bridge.installPiLauncher() }
        mustFail { try bridge.removePiLauncher() }
        check(!files.fileExists(atPath: root.appendingPathComponent("models.json").path))
        try files.removeItem(at: agent)

        check(try bridge.installPiLauncher() == launcher && bridge.piConnected)
        let scriptID = inode(launcher, mode: 0o700)
        let configID = inode(models, mode: 0o600)
        _ = try bridge.installPiLauncher()
        check(inode(launcher, mode: 0o700) == scriptID && inode(models, mode: 0o600) == configID)
        let script = try String(contentsOf: launcher, encoding: .utf8)
        let config = try String(contentsOf: models, encoding: .utf8)
        check(!script.contains("test-before-rotation") && !config.contains("test-before-rotation"))
        let json = try JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any]
        let providers = json?["providers"] as? [String: [String: Any]]
        let provider = providers?["vsr-desktop"]
        check(providers?.count == 1 && provider?["api"] as? String == "openai-completions")
        check(provider?["baseUrl"] as? String == "http://127.0.0.1:18432/v1")
        check(provider?["apiKey"] as? String == "$VSR_PI_GATEWAY_KEY")
        check(provider?["models"] as? [[String: String]] == [["id": "vsr/pi"]])

        let fake = root.appendingPathComponent("pi")
        try write(#"""
        #!/bin/sh
        set -eu
        [ "$VSR_PI_GATEWAY_KEY" = test-after-rotation ]
        [ -z "${PI_CODING_AGENT_DIR-}" ]
        [ -z "${PI_CODING_AGENT_SESSION_DIR-}" ]
        [ "$1" = --agent-dir ]
        [ "$2" = "$EXPECTED_AGENT" ]
        [ "$3" = --provider ]
        [ "$4" = vsr-desktop ]
        [ "$5" = --model ]
        [ "$6" = vsr/pi ]
        shift 6
        case "$1" in
          -p) [ "$#" = 2 ] && [ "$2" = 'arg $HOME with *' ] ;;
          --) [ "$#" = 2 ] && [ "$2" = --model ] ;;
          *) exit 42 ;;
        esac
        """#, to: fake, mode: 0o700)
        func run(_ args: [String] = ["-p", "arg $HOME with *"]) throws -> Int32 {
            let process = Process()
            process.executableURL = launcher
            process.arguments = args
            process.currentDirectoryURL = root
            process.environment = ["PATH": root.path, "HOME": root.path, "EXPECTED_AGENT": agent.path,
                                   "VSR_PI_GATEWAY_KEY": "other", "PI_CODING_AGENT_DIR": "other",
                                   "PI_CODING_AGENT_SESSION_DIR": "other"]
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }

        try write("test-after-rotation\n", to: key)
        check(try run() == 0)
        check(try run(["--", "--model"]) == 0)
        for flag in ["--agent-dir", "--model", "--provider", "--api-key"] {
            check(try run([flag, "override"]) == 1)
            check(try run(["\(flag)=override"]) == 1)
        }
        let settings = agent.appendingPathComponent("settings.json")
        try write("user settings", to: settings)
        for file in [models, launcher] {
            let changed = file == models ? config.replacingOccurrences(of: "18432", with: "12345") : "# edit"
            try write(changed, to: file, mode: file == models ? 0o600 : 0o700)
            check(!bridge.piConnected)
            mustFail { _ = try bridge.installPiLauncher() }
            mustFail { try bridge.removePiLauncher() }
            check(try String(contentsOf: file, encoding: .utf8) == changed)
            check(files.fileExists(atPath: models.path) && files.fileExists(atPath: launcher.path))
            if file == models { check(try run() != 0) }
            try write(file == models ? config : script, to: file, mode: file == models ? 0o600 : 0o700)
        }
        try files.removeItem(at: models)
        try files.createSymbolicLink(at: models, withDestinationURL: settings)
        mustFail { _ = try bridge.installPiLauncher() }
        mustFail { try bridge.removePiLauncher() }
        check(try run() != 0)
        try files.removeItem(at: models)
        _ = try bridge.installPiLauncher()
        try write("test-after-rotation", to: key, mode: 0o644)
        check(!bridge.piConnected)
        mustFail { _ = try bridge.installPiLauncher() }
        check(try run() != 0)
        try files.removeItem(at: key)
        check(try run() != 0)
        try bridge.removePiLauncher()
        try bridge.removePiLauncher()
        check(!files.fileExists(atPath: launcher.path) && !files.fileExists(atPath: models.path))
        check(try String(contentsOf: settings, encoding: .utf8) == "user settings")
        check(!files.fileExists(atPath: root.appendingPathComponent(".pi").path))
        check(!files.fileExists(atPath: home.path))
        print("Pi checks passed")
    }
}
