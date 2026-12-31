import CryptoKit
import Darwin
import Foundation
import Security

struct DesktopStorage {
    let directory: URL

    init(directory: URL) throws {
        self.directory = directory
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        let attributes = try fileManager.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.ownerAccountID] as? UInt32 == getuid(),
              let mode = attributes[.posixPermissions] as? Int, mode & 0o077 == 0 else {
            throw DesktopError("应用数据目录需要由当前用户独占。请检查权限。")
        }
    }

    private var settingsURL: URL { directory.appendingPathComponent("settings.json") }

    func read() throws -> DesktopSettings {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return .init() }
        return try JSONDecoder().decode(DesktopSettings.self, from: Data(contentsOf: settingsURL))
    }

    func save(_ settings: DesktopSettings) throws {
        try JSONEncoder().encode(settings).write(to: settingsURL, options: .atomic)
    }

    static func token() -> String {
        var random = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &random)) }.joined()
    }

    func gatewayKey() throws -> String {
        let path = directory.appendingPathComponent("gateway.key").path
        let create = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if create >= 0 {
            let token = Self.token()
            let handle = FileHandle(fileDescriptor: create, closeOnDealloc: true)
            try handle.write(contentsOf: Data(token.utf8))
            try handle.close()
            return token
        }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw DesktopError("无法打开本地网关密钥。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600, info.st_size == 64,
              let data = try handle.read(upToCount: 64), let key = String(data: data, encoding: .ascii),
              key.count == 64, key.allSatisfy(\.isHexDigit) else {
            throw DesktopError("本地网关密钥内容或权限异常，已停止启动。")
        }
        return key
    }

    func vault(for account: String, endpoint: String) -> Credential {
        let scope = directory.path + "\n" + endpoint
        let digest = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        return Credential(account: "\(account).\(digest)")
    }
}

struct Credential: Hashable {
    let account: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "ai.vllm-sr.desktop",
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    func read() throws -> String? {
        var fields = query
        fields[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(fields as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw DesktopError("无法从钥匙串读取密钥 (\(status))。")
        }
        return value
    }

    func set(_ value: String?) throws {
        let item = query as CFDictionary
        let status: OSStatus
        if let value {
            var data: [String: Any] = [kSecValueData as String: Data(value.utf8)]
            let update = SecItemUpdate(item, data as CFDictionary)
            if update == errSecItemNotFound {
                data[kSecAttrLabel as String] = "vSR Desktop"
                status = SecItemAdd(query.merging(data) { _, new in new } as CFDictionary, nil)
            } else {
                status = update
            }
        } else {
            status = SecItemDelete(item)
            if status == errSecItemNotFound { return }
        }
        guard status == errSecSuccess else { throw DesktopError("无法更新钥匙串 (\(status))。") }
    }
}
