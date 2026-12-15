import Foundation

// This target links AppModel without Security, the login item or the local WebDAV monitor.
enum KeychainStore {
    enum Lookup {
        case found(String, legacy: Bool), missing, authorizationRequired, unavailable(Int32)
    }

    struct PendingRead {
        let result: Lookup
        let interactive: Bool
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let returning = DispatchSemaphore(value: 0)
    }

    private static let lock = NSLock()
    private static var stored: [String: String] = [:]
    private static var pending: [String: PendingRead] = [:]
    static var values: [String: String] {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    static var rejectWrites = false
    static var writes = 0
    static var deletions = 0

    static func pauseNextRead(_ id: UUID, returning result: Lookup, interactive: Bool = false) -> PendingRead {
        let read = PendingRead(result: result, interactive: interactive)
        lock.withLock { pending[id.uuidString] = read }
        return read
    }

    static func existing(account: String, interactive: Bool) -> Lookup {
        precondition(!Thread.isMainThread, "不能在主线程读取钥匙串")
        let (read, value) = lock.withLock { (pending.removeValue(forKey: account), stored[account]) }
        precondition(interactive == (read?.interactive ?? false), "仅用户明确授权时可交互读取凭据")
        guard let read else { return value.map { .found($0, legacy: false) } ?? .missing }
        read.started.signal()
        precondition(read.resume.wait(timeout: .now() + 10) == .success, "模拟钥匙串读取超时")
        read.returning.signal()
        return read.result
    }

    static func importLegacy(_ value: String, account: String) -> Bool {
        precondition(!Thread.isMainThread, "不能在主线程同步旧版凭据")
        return lock.withLock {
            if let saved = stored[account] { return saved == value }
            stored[account] = value
            return true
        }
    }

    static func write(_ value: String, account: String) -> Bool {
        writes += 1
        guard !rejectWrites else { return false }
        lock.withLock { stored[account] = value }
        return true
    }

    static func delete(account: String) -> Bool {
        deletions += 1
        lock.withLock { stored[account] = nil }
        return true
    }
}

enum LaunchAtLogin {
    enum State { case off, awaitingApproval }
    static let state = State.off
    static func setEnabled(_ enabled: Bool) throws { fatalError("Unexpected login item change") }
    static func openSystemSettings() { fatalError("Unexpected login item settings") }
}

struct WebDAVMonitor {
    static let port = 18786
    let available = false
}

private let serverCode = #"""
import signal
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
signal.alarm(30)

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_GET(self):
        keys = {"/old/models": "old-test", "/new/models": "new-test", "/edit/models": "edit-test"}
        key = keys.get(self.path)
        auth = self.headers.get("Authorization")
        valid = auth is None if self.path == "/moved/models" else key and auth == "Bearer " + key
        self.send_response(200 if valid else 401)
        self.end_headers()
        try:
            self.wfile.write(b'{"data":[]}')
        except OSError:
            pass

with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    print(server.server_port)
    server.serve_forever()
"""#

// Replace the guardian with a loopback HTTP server. Never execute the SSH arguments.
private let fakeGuardian = #"""
#!/bin/sh
exec /usr/bin/env python3 -I -B -u - "$0" "$@" <<'PY'
import os, signal, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
signal.alarm(25)
assert "--claim-port" not in sys.argv
address, port, host, upstream = sys.argv[sys.argv.index("-L") + 1].split(":")
assert address == host == "127.0.0.1"

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_GET(self):
        requests = {("/v1/models", "Bearer ssh-first-test"): 1,
                    ("/v1/models", "Bearer ssh-next-test"): 2,
                    ("/v2/models", "Bearer ssh-next-test"): 3}
        step = requests.get((self.path, self.headers.get("Authorization")))
        marker = f"request-{step}"
        Path(sys.argv[1]).with_name(marker).write_text(f"{os.getpid()} {self.server.server_port}")
        print(marker, file=sys.stderr)
        self.send_response(200 if step else 401)
        self.end_headers()
        self.wfile.write(b'{"data":[]}')

with HTTPServer((address, int(port)), Handler) as server:
    print("1", end="")
    server.serve_forever()
PY
"""#

@main
@MainActor
struct MappingIntegrationTests {
    static func check(_ success: Bool, _ message: String) throws {
        guard success else { throw BackendError.invalid(message) }
        print("PASS", message)
    }

    static func expectFailure(_ action: () throws -> Void) throws {
        do {
            try action()
        } catch {
            return
        }
        throw BackendError.invalid("保存应当失败")
    }

    static func wait(_ failure: String, until done: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !done() {
            guard Date() < deadline else { throw BackendError.invalid(failure) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    static func checkStartup(guardian: URL, direct: Backend) throws {
        let port = PortChecker.nextAvailable(startingAt: 49152, excluding: [direct.port])
        let ssh = Backend(name: "等待凭据", host: "127.0.0.1", port: direct.port, apiPath: "/v1",
                          localPort: port, sshTarget: "fake", enabled: true)
        let disabled = Backend(name: "已关闭的映射", transport: .direct, host: "127.0.0.1", port: direct.port,
                               apiPath: "/off", enabled: false)
        try ConfigurationStore.save(AppConfiguration(backends: [disabled, ssh, direct]))
        let inactive = KeychainStore.pauseNextRead(disabled.id, returning: .authorizationRequired)
        let initial = KeychainStore.pauseNextRead(ssh.id, returning: .authorizationRequired)
        let writes = KeychainStore.writes
        let model = AppModel(guardianOverride: guardian.path)
        defer { model.shutdown() }
        model.start()
        try wait("未开始读取 SSH 映射的凭据") { initial.started.wait(timeout: .now()) == .success }
        try wait("凭据读取阻塞了 SSH 启动或其他映射") {
            model.runtime(for: ssh.id).bridgeState == .connected && model.state(for: direct) == .connected
        }
        let invalidRequest = guardian.deletingLastPathComponent().appendingPathComponent("request-None")
        try check(model.isLoadingKey(ssh.id) && !PortChecker.isAvailable(port)
                  && model.runtime(for: ssh.id).httpStatus == nil && !FileManager.default.fileExists(atPath: invalidRequest.path),
                  "凭据读取期间 SSH 已监听，其他映射正常连接，当前映射等待凭据再检查 HTTP")

        inactive.resume.signal()
        try wait("未收到已关闭映射的读取结果") { model.needsKeyAuthorization(disabled.id) }
        try check(model.firstKeyReminderID == nil && model.keyAuthorizationTip(ssh.id) == nil,
                  "关闭的映射与静默读取中的映射都不主动弹出授权提示")
        initial.resume.signal()
        try wait("未提示凭据需要授权") { model.needsKeyAuthorization(ssh.id) }
        try check(!model.isLoadingKey(ssh.id) && model.apiKey(for: ssh.id).isEmpty
                  && model.runtime(for: ssh.id).httpStatus == nil, "静默读取被拒绝后等待用户授权")
        let tip = model.keyAuthorizationTip(ssh.id) ?? ""
        try check(model.firstKeyReminderID == ssh.id && tip.contains("始终允许") && tip.contains("Always Allow"),
                  "系统弹窗前主动提醒为当前映射选择「始终允许」（Always Allow）")
        let cancelled = KeychainStore.pauseNextRead(ssh.id, returning: .authorizationRequired, interactive: true)
        model.authorizeKey(ssh.id)
        try wait("未开始模拟取消授权") { cancelled.started.wait(timeout: .now()) == .success }
        try check(model.firstKeyReminderID == nil && model.keyAuthorizationTip(ssh.id) == tip,
                  "等待系统授权时保留双语提示，避免再次触发提醒")
        cancelled.resume.signal()
        try wait("取消授权后无法重新授权") { model.needsKeyAuthorization(ssh.id) }
        model.testConnection(ssh.id)
        try check(model.keyAuthorizationTip(ssh.id) == tip && model.runtime(for: ssh.id).httpStatus == nil,
                  "取消后保留提示，检查连接不会自行申请授权")
        let retry = KeychainStore.pauseNextRead(ssh.id, returning: .found("ssh-first-test", legacy: true), interactive: true)
        model.authorizeKey(ssh.id)
        try wait("授权后未重新读取凭据") { retry.started.wait(timeout: .now()) == .success }
        retry.resume.signal()
        try wait("授权后未使用旧版凭据完成检查") { model.state(for: ssh) == .connected }
        let account = ssh.id.uuidString
        try check(model.keyAuthorizationTip(ssh.id) == nil && model.firstKeyReminderID == nil,
                  "授权成功立即收起提示，不受其他关闭的映射影响")
        try check(!model.needsKeyAuthorization(ssh.id) && !model.isLoadingKey(ssh.id)
                  && model.legacyKeys.contains(ssh.id) && KeychainStore.writes == writes && KeychainStore.values[account] == nil
                  && !FileManager.default.fileExists(atPath: invalidRequest.path),
                  "明确授权后使用旧版凭据，不自动改写钥匙串，全程未发送未授权请求")

        KeychainStore.values[account] = "other-test"
        model.migrateLegacyKey(ssh.id)
        try check(model.isLoadingKey(ssh.id), "用户选择同步后，旧版凭据在后台迁移")
        try wait("同步冲突后仍在等待") { !model.isLoadingKey(ssh.id) }
        try check(model.legacyKeys.contains(ssh.id) && model.apiKey(for: ssh.id) == "ssh-first-test"
                  && KeychainStore.values[account] == "other-test", "同步冲突时保留本机旧版凭据和已有云端凭据")
        KeychainStore.values[account] = nil
        model.migrateLegacyKey(ssh.id)
        try wait("旧版凭据迁移未完成") { !model.isLoadingKey(ssh.id) }
        try check(!model.legacyKeys.contains(ssh.id) && KeychainStore.values[account] == "ssh-first-test"
                  && model.state(for: ssh) == .connected, "同步成功后清除旧版标记，原隧道保持连接")
        model.shutdown()
        try wait("模拟 SSH 端口未释放") { PortChecker.isAvailable(port) }
    }

    static func checkStaleReads(port: Int) throws {
        enum Change: String, CaseIterable { case delete = "删除", move = "更换目标", shutdown = "退出" }
        for change in Change.allCases {
            try ConfigurationStore.save(AppConfiguration())
            let model = AppModel()
            defer { model.shutdown() }
            let row = Backend(name: "载入", transport: .direct, host: "127.0.0.1", port: port, apiPath: "/old", enabled: true)
            let read = KeychainStore.pauseNextRead(row.id, returning: .found("old-test", legacy: true))
            try ConfigurationStore.save(AppConfiguration(backends: [row]))
            model.reloadConfiguration()
            try wait("重新载入时未读取新映射凭据") { read.started.wait(timeout: .now()) == .success }
            try check(model.isLoadingKey(row.id), "重新载入时可在凭据读取期间\(change.rawValue)")
            switch change {
            case .delete:
                model.deleteBackend(row)
            case .move:
                var moved = row
                moved.apiPath = "/moved"
                try ConfigurationStore.save(AppConfiguration(backends: [moved]))
                model.reloadConfiguration()
            case .shutdown:
                model.shutdown()
            }
            read.resume.signal()
            try wait("模拟读取未返回") { read.returning.wait(timeout: .now()) == .success }
            // Let the queued completion run even when there is no surviving mapping to observe.
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            if change == .move {
                try wait("更换目标后未按无凭据地址连接") { model.state(for: row) == .connected }
            }
            try check(model.apiKey(for: row.id).isEmpty && !model.legacyKeys.contains(row.id)
                      && (change != .delete || (model.backend(id: row.id) == nil && model.runtimes[row.id] == nil)),
                      "\(change.rawValue)后丢弃过期凭据及其旧版标记")
        }
    }

    static func checkTunnelEdits(guardian: URL, occupiedPort: Int) throws {
        let root = guardian.deletingLastPathComponent()
        let model = AppModel(guardianOverride: guardian.path)
        defer { model.shutdown() }
        guard model.guardianPath == guardian.path else { throw BackendError.invalid("未使用模拟守护进程") }
        var ssh = Backend(name: "临时隧道", host: "127.0.0.1", port: occupiedPort, apiPath: "/v1",
                          localPort: occupiedPort, sshTarget: "fake", enabled: true)
        let priorData = ConfigurationStore.currentData()
        try expectFailure { _ = try model.validateMapping(ssh, original: nil) }
        try check(!PortChecker.isAvailable(occupiedPort) && ConfigurationStore.currentData() == priorData,
                  "已由其他服务监听的本地端口不能用作映射端口")

        let port = PortChecker.nextAvailable(startingAt: 49152, excluding: [occupiedPort])
        ssh.localPort = port
        // The server reports the PID and port only after inspecting the actual URL and bearer token.
        func servingPID(_ row: Backend, step: Int) throws -> Int {
            let marker = "request-\(step)"
            let deadline = Date().addingTimeInterval(5)
            repeat {
                let runtime = model.runtime(for: row.id)
                if runtime.state == .connected && runtime.log.contains(marker) {
                    let line = try String(contentsOf: root.appendingPathComponent(marker), encoding: .utf8)
                    let fields = line.split(separator: " ")
                    if fields.count == 2, let pid = Int(fields[0]), Int(fields[1]) == port { return pid }
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            } while Date() < deadline
            throw BackendError.invalid("未收到模拟隧道第 \(step) 次请求的诊断和有效响应")
        }

        try model.saveMapping(ssh, key: "ssh-first-test", original: nil)
        let firstPID = try servingPID(ssh, step: 1)
        try model.saveMapping(ssh, key: "ssh-next-test", original: ssh)
        guard let rekeyed = model.backends.last else { throw BackendError.invalid("更换密钥后映射丢失") }
        let secondPID = try servingPID(rekeyed, step: 2)
        try check(rekeyed.id != ssh.id && secondPID == firstPID && model.backend(id: ssh.id) == nil,
                  "仅换密钥时原 SSH 进程和端口继续服务，新映射收到使用新密钥的请求结果")

        var nextPath = rekeyed
        nextPath.apiPath = "/v2"
        try model.saveMapping(nextPath, key: "ssh-next-test", original: rekeyed)
        guard let moved = model.backends.last else { throw BackendError.invalid("路径变更后映射丢失") }
        let thirdPID = try servingPID(moved, step: 3)
        try check(moved.id != rekeyed.id && thirdPID == firstPID && model.backend(id: rekeyed.id) == nil,
                  "仅改路径时原 SSH 进程继续服务，新映射收到新路径的请求结果")

        model.setEnabled(false, for: moved.id)
        let deadline = Date().addingTimeInterval(5)
        while !PortChecker.isAvailable(port) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        try check(PortChecker.isAvailable(port) && !PortChecker.isAvailable(occupiedPort),
                  "停用修改后的映射只释放自己的监听端口")
    }

    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("freeapi-mappings-\(UUID())")
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        setenv("FREEAPI_CONFIG_DIR", root.path, 1)
        setenv("FREEAPI_LOCAL_DIR", root.path, 1)
        setenv("FREEAPI_ICLOUD_DIR", root.appendingPathComponent("cloud").path, 1)
        guard ConfigurationStore.directoryURL.path == root.path, ConfigLocation.defaultDirectory.path == root.path
        else { throw BackendError.invalid("配置和备份必须位于临时目录") }

        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", "-I", "-B", "-u", "-c", serverCode]
        server.standardOutput = output
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        guard let port = Int(line.trimmingCharacters(in: .newlines)) else {
            throw BackendError.invalid("本机模拟服务启动失败")
        }

        let old = Backend(name: "已有", transport: .direct, host: "127.0.0.1", port: port, apiPath: "/old", enabled: true)
        let off = Backend(name: "停用", transport: .direct, host: "127.0.0.1", port: port, apiPath: "/off")
        let initial = AppConfiguration(mode: .single, backends: [old, off])
        let originalData = try ConfigurationStore.save(initial)
        let originalKeys = [old.id.uuidString: "old-test"]
        KeychainStore.values = originalKeys
        let model = AppModel()
        defer { model.shutdown() }
        func connected(_ backend: Backend) throws {
            let deadline = Date().addingTimeInterval(5)
            while model.state(for: backend) != .connected {
                guard Date() < deadline else { throw BackendError.invalid("连接失败：\(backend.name)") }
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
        }

        // Trigger only the loopback check. No OS observers or config watchers are needed.
        try wait("启动时读取凭据超时") { !model.isLoadingKey(old.id) && !model.isLoadingKey(off.id) }
        model.testConnection(old.id)
        try connected(old)
        let oldRuntime = model.runtime(for: old.id)
        let initialBackups = model.backups
        var draft = MappingDraft(original: nil)
        draft.name = "新增"
        draft.transport = .direct
        draft.address = "http://127.0.0.1:\(port)/new"
        draft.key = "new-test"
        let added = try model.validateMapping(draft.candidate(), original: nil)
        let newKey = try draft.resolvedKey(for: added, stored: "")
        let probe = DraftProbe()
        probe.test(added, key: newKey, guardianPath: "", excluding: model.reservedPorts)
        probe.cancel()
        try check(model.backends == initial.backends && ConfigurationStore.currentData() == originalData
                  && KeychainStore.writes == 0 && KeychainStore.deletions == 0 && model.backups == initialBackups,
                  "取消新建草稿保留旧版单路配置和凭据")

        KeychainStore.rejectWrites = true
        try expectFailure { try model.saveMapping(added, key: newKey, original: nil) }
        KeychainStore.rejectWrites = false
        try check(KeychainStore.writes == 1 && KeychainStore.values == originalKeys
                  && model.backends == initial.backends && ConfigurationStore.currentData() == originalData
                  && model.backups == initialBackups && model.runtime(for: old.id) == oldRuntime,
                  "写入凭据失败不添加映射、不重启原连接")

        try model.saveMapping(added, key: newKey, original: nil)
        try connected(added)
        let saved = try ConfigurationStore.load().configuration
        try check(saved.mode == .parallel && saved.backends == [old, off, added] && model.configuration == saved
                  && model.runtime(for: old.id) == oldRuntime && model.apiKey(for: added.id) == newKey,
                  "旧版单路配置添加新映射后保留其他映射的开关和连接")

        var edited = added
        edited.apiPath = "/edit"
        let beforeEdit = model.runtimes
        let beforeKeys = KeychainStore.values
        let beforeBackups = model.backups
        var external = saved
        external.backends[1].name = "其他设备改名"
        let externalData = try ConfigurationStore.save(external)
        try expectFailure { try model.saveMapping(edited, key: "edit-test", original: added) }
        try check(KeychainStore.writes == 3 && KeychainStore.deletions == 1 && KeychainStore.values == beforeKeys
                  && model.configuration == saved && model.runtimes == beforeEdit && model.backups == beforeBackups
                  && ConfigurationStore.currentData() == externalData,
                  "编辑时检测外部更新，回收刚写入的凭据并保留原连接和磁盘改动")

        model.reloadConfiguration()
        try wait("重新载入后读取凭据超时") { !model.isLoadingKey(added.id) }
        try model.saveMapping(edited, key: "edit-test", original: added)
        guard let replacement = model.backends.last else { throw BackendError.invalid("编辑后缺少映射") }
        try connected(replacement)
        try check(replacement.id != added.id && replacement.apiPath == edited.apiPath
                  && model.backend(id: added.id) == nil && KeychainStore.values[added.id.uuidString] == nil
                  && KeychainStore.values[replacement.id.uuidString] == "edit-test"
                  && model.backends[1] == external.backends[1] && model.runtime(for: old.id) == oldRuntime,
                  "重新载入后编辑成功，新地址使用新凭据并保留外部修改")

        let beforeDeletion = model.configuration
        let savedText = try String(contentsOf: ConfigurationStore.fileURL, encoding: .utf8)
        let backupText = try String(contentsOf: ConfigBackupStore.fileURL, encoding: .utf8)
        try check(["old-test", "new-test", "edit-test"].allSatisfy { !(savedText + backupText).contains($0) },
                  "配置和历史备份均不包含明文凭据")

        var moved = beforeDeletion
        moved.backends[2].apiPath = "/moved"
        try ConfigurationStore.save(moved)
        model.reloadConfiguration()
        try connected(moved.backends[2])
        try check(model.apiKey(for: replacement.id).isEmpty && KeychainStore.values[replacement.id.uuidString] == "edit-test",
                  "外部修改目标但沿用映射 ID 时，新目标收不到原凭据")
        try ConfigurationStore.save(beforeDeletion)
        model.reloadConfiguration()
        try connected(replacement)

        model.deleteBackend(replacement)
        try check(model.recentlyDeleted == replacement && model.backend(id: replacement.id) == nil
                  && KeychainStore.values[replacement.id.uuidString] == "edit-test",
                  "删除映射时暂留可撤销的凭据")
        model.undoDeletion()
        try connected(replacement)
        let restored = try ConfigurationStore.load().configuration
        try check(model.recentlyDeleted == nil && restored == beforeDeletion && model.configuration == restored
                  && model.runtime(for: old.id) == oldRuntime && model.apiKey(for: replacement.id) == "edit-test",
                  "撤销恢复原映射、启用状态、凭据和连接，不影响其他映射")

        model.deleteBackend(replacement)
        var restoredElsewhere = restored
        restoredElsewhere.backends[1].name = "其他设备恢复"
        let latest = try ConfigurationStore.save(restoredElsewhere)
        model.shutdown()
        try check(ConfigurationStore.currentData() == latest && KeychainStore.values[replacement.id.uuidString] == "edit-test",
                  "退出时不覆盖外部恢复的映射，也不清理它使用的凭据")

        let guardian = root.appendingPathComponent("guardian.sh")
        try Data(fakeGuardian.utf8).write(to: guardian)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: guardian.path)
        try checkTunnelEdits(guardian: guardian, occupiedPort: port)
        try checkStartup(guardian: guardian, direct: old)
        try checkStaleReads(port: port)

        let unreadable = Data("{".utf8)
        try unreadable.write(to: ConfigurationStore.fileURL)
        let invalid = AppModel()
        defer { invalid.shutdown() }
        let writes = KeychainStore.writes
        try expectFailure { try invalid.saveMapping(added, key: newKey, original: nil) }
        try check(invalid.startupError != nil && KeychainStore.writes == writes && ConfigurationStore.currentData() == unreadable,
                  "启动时配置损坏，拒绝创建映射覆盖原文件")
    }
}
