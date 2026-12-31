import Foundation

@main
enum SettingsChecks {
    static func main() throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: state) }
        let storage = try DesktopStorage(directory: state)
        let gateway = try storage.gatewayKey()
        let reloaded = try storage.gatewayKey()
        precondition(gateway.count == 64 && gateway == reloaded)
        var s = DesktopSettings()
        var a = Provider(name: "Work", baseURL: "https://example.invalid/v1", models: ["tiny", "large"])
        let b = Provider(name: "Home", baseURL: "http://127.0.0.1:9000/v1", models: ["tiny"])
        try s.replaceProviders([a, b])
        let first = s.models[0]
        precondition(s.route(for: .codex) == .fixed(first))
        try s.replaceProviders([b, a])
        precondition(s.route(for: .codex) == .fixed(first))
        s.routes[.claude] = .fixed(s.models[0])
        s.standard = first
        s.advanced = s.models.last
        s.routes[.desktop] = .automatic
        precondition(s.usesDecision && s.route(for: .codex) == .automatic)
        a.enabled = false
        do {
            try s.replaceProviders([b, a])
            fatalError("Disabling an active automatic route must fail")
        } catch is DesktopError {}
        precondition(s.models.count == 3)
        s.routes[.desktop] = .fixed(first)
        do {
            try s.replaceProviders([b, a])
            fatalError("An active destination must not silently change")
        } catch is DesktopError {}
        s.routes[.desktop] = .fixed(s.models[0])
        try s.replaceProviders([b, a])
        precondition(s.models.count == 1 && s.advanced == nil && s.standard == nil)
        try storage.save(s)
        let copy = try storage.read()
        precondition(copy == s)
        let data = try String(contentsOf: state.appendingPathComponent("settings.json"), encoding: .utf8)
        precondition(!data.contains(gateway))
        try s.replaceProviders([])
        precondition(s.routes.isEmpty && s.route(for: .desktop) == nil)
        let keyURL = state.appendingPathComponent("gateway.key")
        try FileManager.default.removeItem(at: keyURL)
        try FileManager.default.createSymbolicLink(at: keyURL, withDestinationURL: state.appendingPathComponent("settings.json"))
        do {
            _ = try storage.gatewayKey()
            fatalError("Refuse symlink for gateway keys")
        } catch {}
        print("PASS private gateway key, stable aliases, provider changes, settings round trip")
    }
}
