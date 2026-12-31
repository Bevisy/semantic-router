import Foundation

/// Opt-in CLI entry points. Clients' shared settings are never edited.
struct AgentBridge {
    let home: URL
    let state: URL
    let port: Int

    private let profile = "vsr-desktop.config.toml"
    private let launcher = "claude-vsr"
    private let piLauncher = "pi-vsr"
    private let key = "gateway.key"

    var connected: Bool {
        (try? manageProfile(.check)) == true
    }

    func connect() throws {
        _ = try manageProfile(.install)
    }

    func disconnect() throws {
        _ = try manageProfile(.remove)
    }

    var claudeConnected: Bool {
        (try? manageLauncher(.check)) == true
    }

    func installClaudeLauncher() throws -> URL {
        _ = try manageLauncher(.install)
        return state.appendingPathComponent(launcher)
    }

    func removeClaudeLauncher() throws {
        _ = try manageLauncher(.remove)
    }

    var piConnected: Bool {
        (try? managePiLauncher(.check)) == true
    }

    func installPiLauncher() throws -> URL {
        _ = try managePiLauncher(.install)
        return state.appendingPathComponent(piLauncher)
    }

    func removePiLauncher() throws {
        _ = try managePiLauncher(.remove)
    }

    private var endpoint: String { "http://127.0.0.1:\(port)" }
    private var keyPath: String { state.appendingPathComponent(key).path }

    private func manageProfile(_ action: Action) throws -> Bool {
        if action != .remove { _ = try checkedState() }
        guard let directory = try openDirectory(home, create: action == .install) else {
            return false
        }

        // JSON string escaping is also valid for TOML basic strings.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let args = String(decoding: try encoder.encode([keyPath]), as: UTF8.self)
        let text = """
        # Managed by vLLM Semantic Router Desktop. Use codex --profile vsr-desktop.
        model = "vsr/codex"
        model_provider = "vsr-desktop"
        web_search = "disabled"

        [model_providers.vsr-desktop]
        name = "vLLM Semantic Router Desktop"
        base_url = "\(endpoint)/v1"
        wire_api = "responses"

        [model_providers.vsr-desktop.auth]
        command = "/bin/cat"
        args = \(args)

        [memories]
        extract_model = "vsr/codex"
        consolidation_model = "vsr/codex"

        """
        return try manage(action, directory, profile, 0o600, text)
    }

    private func manageLauncher(_ action: Action) throws -> Bool {
        let directory: FileHandle
        if action == .remove {
            guard let existing = try openDirectory(state) else { return false }
            directory = existing
        } else {
            directory = try checkedState()
        }
        let path = keyPath.replacingOccurrences(of: "'", with: "'\\''")
        let script = #"""
        #!/bin/sh
        set -eu
        key='\#(path)'
        [ ! -L "${key%/*}" ] && [ ! -L "$key" ] && [ -f "$key" ] && [ -s "$key" ] &&
          [ "$(/usr/bin/stat -f '%u:%OLp:%l' "$key")" = "$(/usr/bin/id -u):600:1" ] ||
          { echo '找不到本地网关密钥，或密钥文件权限不安全。' >&2; exit 1; }
        ANTHROPIC_AUTH_TOKEN=$(/bin/cat "$key")
        [ -n "$ANTHROPIC_AUTH_TOKEN" ] || exit 1
        unset ANTHROPIC_CUSTOM_HEADERS CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CODE_USE_BEDROCK \
          CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY
        export ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY='' ANTHROPIC_BASE_URL='\#(endpoint)'
        export ANTHROPIC_MODEL=vsr/claude ANTHROPIC_DEFAULT_HAIKU_MODEL=vsr/claude
        export ANTHROPIC_DEFAULT_SONNET_MODEL=vsr/claude ANTHROPIC_DEFAULT_OPUS_MODEL=vsr/claude
        export CLAUDE_CODE_SUBAGENT_MODEL=vsr/claude CLAUDE_CODE_MAX_OUTPUT_TOKENS=32000
        export CLAUDE_CODE_GATEWAY_HINT_HEADERS=1
        exec claude --setting-sources '' "$@"

        """#
        return try manage(action, directory, launcher, 0o700, script)
    }

    private func managePiLauncher(_ action: Action) throws -> Bool {
        let agent = state.appendingPathComponent("pi")
        let models = """
        {
          "providers": {
            "vsr-desktop": {
              "api": "openai-completions",
              "baseUrl": "\(endpoint)/v1",
              "apiKey": "$VSR_PI_GATEWAY_KEY",
              "authHeader": true,
              "models": [{ "id": "vsr/pi" }]
            }
          }
        }
        """
        let path = keyPath.replacingOccurrences(of: "'", with: "'\\''")
        let script = #"""
        #!/bin/sh
        set -eu
        for option do
          case "$option" in
            --) break ;;
            --agent-dir|--agent-dir=*|--provider|--provider=*|--model|--model=*|--api-key|--api-key=*)
              echo 'pi-vsr 使用独立的 Pi 目录、模型和认证。需要自定义连接时请直接使用 pi。' >&2
              exit 1 ;;
          esac
        done
        key='\#(path)'
        agent="${key%/*}/pi"
        [ ! -L "${key%/*}" ] && [ ! -L "$agent" ] ||
          { echo '不能通过符号链接读取 Pi 配置。' >&2; exit 1; }
        for file in "$key" "$agent/models.json"; do
          [ ! -L "$file" ] && [ -f "$file" ] && [ -s "$file" ] &&
            [ "$(/usr/bin/stat -f '%u:%OLp:%l' "$file")" = "$(/usr/bin/id -u):600:1" ] ||
            { echo '找不到本地网关密钥或 Pi 配置，或文件权限不安全。' >&2; exit 1; }
        done
        if ! /usr/bin/cmp -s "$agent/models.json" - <<'VSR_MODELS'
        \#(models)
        VSR_MODELS
        then
          echo 'Pi 配置已更改，已停止连接。' >&2
          exit 1
        fi
        VSR_PI_GATEWAY_KEY=$(/bin/cat "$key")
        [ -n "$VSR_PI_GATEWAY_KEY" ] || exit 1
        export VSR_PI_GATEWAY_KEY
        unset PI_CODING_AGENT_DIR PI_CODING_AGENT_SESSION_DIR
        exec pi --agent-dir "$agent" --provider vsr-desktop --model vsr/pi "$@"

        """#

        func entry(_ operation: Action) throws -> Bool {
            let directory: FileHandle
            if action == .remove {
                guard let existing = try openDirectory(state) else { return false }
                directory = existing
            } else {
                directory = try checkedState()
            }
            return try manage(operation, directory, piLauncher, 0o700, script)
        }
        func config(_ operation: Action) throws -> Bool {
            guard let directory = try openDirectory(agent, create: operation == .install) else { return false }
            return try manage(operation, directory, "models.json", 0o600, models + "\n")
        }

        // Refuse conflicts before changing either file. Leave Pi sessions and settings intact.
        switch action {
        case .check:
            return try entry(.check) && config(.check)
        case .install:
            _ = try entry(.check)
            _ = try config(.install)
            return try entry(.install)
        case .remove:
            _ = try config(.check)
            _ = try entry(.remove)
            return try config(.remove)
        }
    }

    private func checkedState() throws -> FileHandle {
        guard (1...65535).contains(port) else {
            throw Failure("本地推理端口必须在 1 到 65535 之间。")
        }
        guard let directory = try openDirectory(state),
              let file = try openFile(directory, key, 0o600),
              file.info.st_size > 0 else {
            throw Failure("请先启动本地网关，再连接客户端。")
        }
        return directory
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private func systemError() -> Error {
        if errno == ELOOP { return Failure("为了保护现有设置，不能通过符号链接操作文件。") }
        return POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func openDirectory(_ url: URL, create: Bool = false) throws -> FileHandle? {
        // macOS provides /var and /tmp as system aliases. Reject other symlinks,
        // including links in a parent of the application or client directory.
        let path = url.path
        let local = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        let fd = open(local, flags)
        if fd == -1 && errno == ENOENT {
            guard create else { return nil }
            let parent = open((local as NSString).deletingLastPathComponent, flags)
            guard parent >= 0 else { throw systemError() }
            defer { close(parent) }
            guard mkdirat(parent, url.lastPathComponent, 0o700) == 0 || errno == EEXIST else {
                throw systemError()
            }
            guard let created = try openDirectory(url) else { throw POSIXError(.ENOENT) }
            return created
        }
        guard fd >= 0 else { throw systemError() }
        let directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw Failure("请检查 \(url.lastPathComponent) 目录的所有者和写入权限。")
        }
        return directory
    }

    private func openFile(_ directory: FileHandle, _ name: String, _ mode: mode_t) throws
        -> (handle: FileHandle, info: stat)? {
        let fd = openat(directory.fileDescriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd == -1 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw systemError() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode == S_IFREG | mode, info.st_nlink == 1 else {
            throw Failure("请确认 \(name) 是当前用户的普通文件，权限为 \(String(mode, radix: 8))，且没有硬链接。")
        }
        return (file, info)
    }

    private enum Action { case check, install, remove }

    /// Existing files must match exactly, including any trailing comments.
    /// Publish complete files with an exclusive rename, even across concurrent installs.
    private func manage(_ action: Action, _ directory: FileHandle, _ name: String,
                        _ mode: mode_t, _ text: String) throws -> Bool {
        let dir = directory.fileDescriptor
        defer { try? directory.close() }
        let bytes = Data(text.utf8)
        if let existing = try openFile(directory, name, mode) {
            guard try existing.handle.read(upToCount: bytes.count + 1) == bytes else {
                throw Failure("\(name) 已有其他内容，已保留原文件。请先移走该文件再重试。")
            }
            if action == .remove {
                // Check again by name in case an editor replaced the file during the read.
                var current = stat()
                let old = existing.info
                guard fstatat(dir, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                      current.st_dev == old.st_dev, current.st_ino == old.st_ino,
                      current.st_ctimespec.tv_sec == old.st_ctimespec.tv_sec,
                      current.st_ctimespec.tv_nsec == old.st_ctimespec.tv_nsec else {
                    throw Failure("\(name) 在检查期间发生了变化，已保留文件。")
                }
                guard unlinkat(dir, name, 0) == 0 else { throw systemError() }
            }
            return true
        }
        guard action == .install else { return false }

        let temp = ".\(name).\(UUID().uuidString)"
        let fd = openat(dir, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw systemError() }
        defer { close(fd) }
        do {
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: bytes)
            guard fchmod(fd, mode) == 0,
                  renameatx_np(dir, temp, dir, name, UInt32(RENAME_EXCL)) == 0 else {
                throw systemError()
            }
        } catch {
            unlinkat(dir, temp, 0)
            throw error
        }
        return true
    }
}
