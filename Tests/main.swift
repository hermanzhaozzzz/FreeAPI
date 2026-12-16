import Foundation
import Darwin

setbuf(stdout, nil)

let syncTestRoot = NSTemporaryDirectory() + "freeapi-config-store-\(ProcessInfo.processInfo.processIdentifier)"
let syncLocalDir = syncTestRoot + "/local"
let syncCloudRoot = syncTestRoot + "/icloud"
let syncCloudDir = syncCloudRoot + "/FreeAPI"
unsetenv("FREEAPI_CONFIG_DIR")
setenv("FREEAPI_LOCAL_DIR", syncLocalDir, 1)
setenv("FREEAPI_ICLOUD_DIR", syncCloudDir, 1)
setenv("FREEAPI_FORCE_ICLOUD", "1", 1)
let syncFileManager = FileManager.default
try? syncFileManager.createDirectory(atPath: syncCloudRoot, withIntermediateDirectories: true)
try? syncFileManager.createDirectory(atPath: syncLocalDir, withIntermediateDirectories: true)

var failures = 0

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if condition() {
        print("PASS \(message)")
    } else {
        failures += 1
        print("FAIL \(message)")
    }
}

let ssh = Backend(
    name: "上海 GPU 集群",
    transport: .ssh,
    scheme: "http",
    host: "api.sh-gpu.example.com",
    port: 8189,
    apiPath: "/v1",
    localPort: 18189,
    sshTarget: "hnzhao@bastion.example.com",
    enabled: true
)
check(ssh.endpoint == "http://127.0.0.1:18189/v1", "SSH 本地地址")
check(ssh.healthURL == "http://127.0.0.1:18189/v1/models", "SSH 健康检查")
check(ssh.forwardingArgument == "127.0.0.1:18189:api.sh-gpu.example.com:8189", "SSH 转发参数")
check(
    ssh.sshCommand.contains("-L 127.0.0.1:18189:api.sh-gpu.example.com:8189 hnzhao@bastion.example.com"),
    "SSH 命令"
)

let ipv6 = Backend(
    name: "IPv6",
    transport: .ssh,
    scheme: "http",
    host: "2001:db8::1",
    port: 8080,
    apiPath: "/v1",
    localPort: 18190,
    sshTarget: "u@b",
    enabled: false
)
check(ipv6.forwardingArgument == "127.0.0.1:18190:[2001:db8::1]:8080", "IPv6 转发")

let direct = Backend(
    name: "DeepSeek",
    transport: .direct,
    scheme: "https",
    host: "api.deepseek.com",
    port: 443,
    apiPath: "/v1",
    localPort: nil,
    sshTarget: "",
    enabled: false
)
check(direct.endpoint == "https://api.deepseek.com/v1", "直连默认端口")
check(direct.healthURL == "https://api.deepseek.com/v1/models", "直连健康检查")

var directPort = direct
directPort.port = 8443
check(directPort.endpoint == "https://api.deepseek.com:8443/v1", "直连非默认端口")

var emptyPath = ssh
emptyPath.apiPath = ""
check(emptyPath.endpoint == "http://127.0.0.1:18189", "空 API 路径")
check(emptyPath.healthURL == "http://127.0.0.1:18189/models", "空路径健康检查")

check((try? ssh.validated()) != nil, "合法 SSH 配置")
check((try? direct.validated()) != nil, "合法直连配置")

let parsedDomain = ServiceAddress.parse("https://api.example.com")
check(parsedDomain?.scheme == "https" && parsedDomain?.port == 443, "保留明确的 https 和标准端口")
check(parsedDomain?.path == "", "无路径时保留根路径")
check(ServiceAddress.parse("http://[::1]:8189/v1/")?.displayURL == "http://[::1]:8189/v1", "IPv6 地址往返")
for raw in ["api.example.com", "ftp://example.org", "https://u:p@example.org",
            "https://example.org?p=x", "https://example.org/v1#frag", "http://example.org:",
            "https://example.org:65536", "https://example.org/../bad", "http://a/b%2Fc"] {
    check(ServiceAddress.parse(raw) == nil, "拒绝不明确或不受支持的 URL \(raw)")
}
var tlsTunnel = ssh
tlsTunnel.scheme = "https"
check((try? tlsTunnel.validated()) == nil, "从文件加载的 SSH 目标也不能静默降级为 HTTP")
var fresh = MappingDraft(original: nil)
check(fresh.transport == .ssh && (try? fresh.candidate()) == nil, "空草稿默认 SSH 并拒绝空 URL")
fresh.address = "http://mock.example.invalid:8123/path/"
fresh.localPort = "22455"
fresh.sshTarget = "jump"
let created = try! fresh.candidate()
check(created.endpoint == "http://127.0.0.1:22455/path" && fresh.requiresTest(for: created, hasStoredKey: false),
      "新建映射预览与实际路径一致，必须先检查")
var edit = MappingDraft(original: ssh)
edit.name = "renamed"
let justName = try! edit.candidate()
check(!edit.requiresTest(for: justName, hasStoredKey: true) &&
      (try? edit.resolvedKey(for: justName, stored: "test")) == "test", "仅改名无需重新输入凭据")
edit.key = "pending"
edit.sshTarget = "other"
check(edit.key.isEmpty && (try? edit.resolvedKey(for: edit.candidate(), stored: "test")) == nil,
      "更换跳板机清空输入，旧密钥不复用")
edit.sshTarget = ssh.sshTarget
check((try? edit.resolvedKey(for: edit.candidate(), stored: "test")) == nil, "切回原目标不恢复已作废的凭据")
edit.key = "other"
edit.transport = .direct
check(edit.key.isEmpty && (try? edit.resolvedKey(for: edit.candidate(), stored: "test")) == nil, "直连切换不带入 SSH 密钥")
edit.removeKey = true
check((try? edit.resolvedKey(for: edit.candidate(), stored: "test")) == "", "确认移除后不发送旧密钥")
edit.removeKey = false
edit.key = "bad\nvalue"
check((try? edit.resolvedKey(for: edit.candidate(), stored: "")) == nil, "拒绝无效的请求头")
let available = { (_: Int) in true }
let busy = { (_: Int) in false }
let fixed = AppConfiguration(backends: [ssh])
var conflict = created
conflict.localPort = ssh.localPort
check((try? fixed.validatedMapping(conflict, original: nil, webDAVPort: nil, ownsPort: false, available: available)) == nil,
      "已保存的端口即使空闲也不能重用")
check((try? fixed.validatedMapping(created, original: nil, webDAVPort: 22455, ownsPort: false, available: available)) == nil,
      "保留系统托管 WebDAV 端口")
check((try? fixed.validatedMapping(created, original: nil, webDAVPort: nil, ownsPort: false, available: busy)) == nil,
      "其他进程的监听不会被接管")
check((try? fixed.validatedMapping(justName, original: ssh, webDAVPort: nil, ownsPort: true, available: busy)) != nil,
      "现有映射可以在原端口自测")
check((try? fixed.validatedMapping(ssh, original: justName, webDAVPort: nil, ownsPort: true, available: busy)) == nil,
      "编辑期间原映射变化时拒绝覆盖")
let parsedHTTP = ServiceAddress.parse("http://11.250.1.209:8189")
check(parsedHTTP?.scheme == "http", "地址解析保留 http")
check(parsedHTTP?.port == 8189, "地址解析保留端口")
check(ServiceAddress.parse("") == nil, "拒绝空地址")

var badTarget = ssh
badTarget.sshTarget = "-oProxyCommand=bad"
check((try? badTarget.validated()) == nil, "拒绝参数注入的 SSH 目标")

var badNewline = ssh
badNewline.sshTarget = "user@host\n-oProxyCommand=bad"
check((try? badNewline.validated()) == nil, "拒绝换行的 SSH 目标")

var trimmedTarget = ssh
trimmedTarget.sshTarget = "user@host\n"
check((try? trimmedTarget.validated())?.sshTarget == "user@host", "修剪 SSH 目标空白")

var badHostScheme = ssh
badHostScheme.host = "http://host"
check((try? badHostScheme.validated()) == nil, "拒绝带协议的服务器地址")

var badHostPath = ssh
badHostPath.host = "host:80/other"
check((try? badHostPath.validated()) == nil, "拒绝带路径的服务器地址")

var badLocal = ssh
badLocal.localPort = 80
check((try? badLocal.validated()) == nil, "拒绝低本地端口")

var badPort = ssh
badPort.port = 0
check((try? badPort.validated()) == nil, "拒绝零端口")

var badQuery = ssh
badQuery.apiPath = "/v1?secret=bad"
check((try? badQuery.validated()) == nil, "拒绝 API 路径参数")

var badSlash = ssh
badSlash.apiPath = "/v1/"
check((try? badSlash.validated()) == nil, "拒绝末尾斜杠")

var badRelative = ssh
badRelative.apiPath = "v1"
check((try? badRelative.validated()) == nil, "拒绝相对 API 路径")

var badName = ssh
badName.name = "   "
check((try? badName.validated()) == nil, "拒绝空名称")

var badScheme = direct
badScheme.scheme = "ftp"
check((try? badScheme.validated()) == nil, "拒绝未知协议")

var duplicateA = ssh
duplicateA.id = UUID()
duplicateA.localPort = 18189
var duplicateB = ssh
duplicateB.id = UUID()
duplicateB.localPort = 18189
let sanitized = AppConfiguration(backends: [duplicateA, duplicateB]).sanitized()
let ports = sanitized.backends.compactMap(\.localPort)
check(ports.count == 2 && Set(ports).count == 2, "本地端口唯一化")

var noPort = ssh
noPort.localPort = nil
let assigned = AppConfiguration(backends: [noPort]).sanitized()
check(assigned.backends[0].localPort != nil, "补全缺失的本地端口")

let legacyJSON = """
{"sshDestination":"u@b","remoteHost":"api.internal","remotePort":8189,"localPort":18189,"apiPath":"/v1"}
""".data(using: .utf8)!
let legacy = try! JSONDecoder().decode(LegacyConfiguration.self, from: legacyJSON)
check(legacy.migratedBackend.transport == .ssh, "旧配置迁移为 SSH")
check(legacy.migratedBackend.enabled, "旧配置迁移后启用")
check(legacy.migratedBackend.endpoint == "http://127.0.0.1:18189/v1", "旧配置迁移地址")

let original = AppConfiguration(mode: .single, backends: [ssh, direct])
let encoded = try! JSONEncoder().encode(original)
let decoded = try! JSONDecoder().decode(AppConfiguration.self, from: encoded)
check(decoded == original, "v2 配置往返")
check(original.sanitized().mode == .parallel && original.sanitized().backends == original.backends, "旧单路保留原启停状态")
let repeated = try! JSONEncoder().encode(AppConfiguration(backends: [ssh, ssh]))
check((try? ConfigurationStore.decode(repeated)) == nil, "拒绝有重复身份的配置")
let future = try! JSONEncoder().encode(AppConfiguration(version: 999, backends: [ssh]))
check((try? ConfigurationStore.decode(future)) == nil, "新格式配置不能被旧版覆盖")

// MARK: - config store / iCloud migration

let syncSeed = Backend(
    name: "同步测试",
    transport: .direct,
    scheme: "https",
    host: "api.example.com",
    port: 443,
    apiPath: "/v1",
    localPort: nil,
    sshTarget: "",
    enabled: false
)
let syncEncoder = JSONEncoder()
syncEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
try! syncEncoder.encode(AppConfiguration(backends: [syncSeed]))
    .write(to: URL(fileURLWithPath: syncLocalDir + "/config.json"))

do {
    let loaded = try ConfigurationStore.load()
    check(loaded.configuration.backends.first?.name == "同步测试", "本机配置迁移到 iCloud")
    check(ConfigLocation.isUsingICloud, "当前使用 iCloud 位置")
    let cloudURL = URL(fileURLWithPath: syncCloudDir + "/config.json")
    check(syncFileManager.fileExists(atPath: cloudURL.path), "iCloud 配置文件已创建")
    check(syncFileManager.fileExists(atPath: syncLocalDir + "/config.json"), "本机配置保留为备份")
} catch {
    check(false, "iCloud 配置迁移失败：\(error.localizedDescription)")
}

do {
    var changed = try ConfigurationStore.load().configuration
    changed.backends[0].name = "同步已保存"
    let data = try ConfigurationStore.save(changed)
    check(!data.isEmpty, "iCloud 保存返回数据")
    let reopened = try ConfigurationStore.load()
    check(reopened.configuration.backends.first?.name == "同步已保存", "iCloud 保存后重新读取")
    check(ConfigurationStore.currentData() != nil, "iCloud 当前配置数据可读")
} catch {
    check(false, "iCloud 保存测试失败：\(error.localizedDescription)")
}

do {
    var newerBackend = syncSeed
    newerBackend.name = "本机更新"
    try syncEncoder.encode(AppConfiguration(backends: [newerBackend]))
        .write(to: URL(fileURLWithPath: syncLocalDir + "/config.json"))
    try syncFileManager.setAttributes(
        [.modificationDate: Date().addingTimeInterval(10)],
        ofItemAtPath: syncLocalDir + "/config.json"
    )
    let loaded = try ConfigurationStore.load()
    check(loaded.configuration.backends.first?.name == "同步已保存", "本机旧副本修改时间更新也不能覆盖已有的 iCloud 配置")
    let before = ConfigurationStore.currentData()
    check((try? ConfigurationStore.save(loaded.configuration, condition: .unchanged(Data()))) == nil
        && ConfigurationStore.currentData() == before, "协调写入时检测冲突，原文件不变")
} catch {
    check(false, "较新本机配置迁移失败：\(error.localizedDescription)")
}

// MARK: - config diff / backups

var diffOld = AppConfiguration(backends: [syncSeed])
var diffNew = diffOld
diffNew.backends[0].host = "new.example.com"
check(ConfigurationDiff.summary(from: diffOld, to: diffNew).contains("服务器地址"), "备份摘要记录字段改动")

var added = diffNew
var extraBackend = syncSeed
extraBackend.id = UUID()
extraBackend.name = "新加入"
added.backends.append(extraBackend)
check(ConfigurationDiff.summary(from: diffNew, to: added).contains("添加"), "备份摘要记录添加后端")

var removed = diffOld
removed.backends.removeAll()
check(ConfigurationDiff.summary(from: diffOld, to: removed).contains("删除"), "备份摘要记录删除后端")

var enabled = diffOld
enabled.backends[0].enabled = true
check(ConfigurationDiff.summary(from: diffOld, to: enabled).contains("启用"), "备份摘要记录启用")

var single = diffOld
single.mode = .single
check(ConfigurationDiff.summary(from: diffOld, to: single).contains("单路"), "备份摘要记录模式")

try? syncFileManager.removeItem(at: ConfigBackupStore.directoryURL)
for index in 0..<25 {
    var backend = syncSeed
    backend.name = "备份\(index)"
    ConfigBackupStore.add(configuration: AppConfiguration(backends: [backend]), summary: "修改名称")
}
let storedBackups = ConfigBackupStore.load()
check(storedBackups.count == ConfigBackupStore.maxBackups, "备份数量限制为 20")
check(storedBackups.first?.configuration.backends.first?.name == "备份24", "最新备份在最前")
let countBeforeDuplicate = storedBackups.count
ConfigBackupStore.add(configuration: storedBackups[0].configuration, summary: "重复")
check(ConfigBackupStore.load().count == countBeforeDuplicate, "相同配置不重复备份")

try? syncFileManager.removeItem(atPath: syncTestRoot)

var renamed = ssh
renamed.name = "北极星 API"
check(renamed.hasSameConnection(as: ssh), "改名保留原连接")
renamed.apiPath = "/another"
check(renamed.hasSameTunnel(as: ssh) && !renamed.hasSameConnection(as: ssh), "只改路径可复用隧道")
renamed.localPort = 19766
check(!renamed.hasSameTunnel(as: ssh), "端口改动后不能沿用原隧道")
var health = BackendRuntime()
health.beginConnection(viaSSH: true)
health.forwardingReady()
check(health.remoteState == .connecting && health.lastSuccess == nil, "SSH 已建立不等于 API 可用")
health.recordHTTP(200, latency: 87, viaSSH: true)
let lastOK = health.lastSuccess
check(lastOK != nil && health.state == .connected && health.localState == .connected, "HTTP 成功后完整链路可用")
check(BackendRuntime.isModelList(Data(#"{"object":"list","data":[]}"#.utf8)) &&
      !BackendRuntime.isModelList(Data("<html>Login</html>".utf8)), "模型列表与登录页面分开处理")
health.recordHTTP(200, latency: 72, viaSSH: true, validList: false)
check(health.state == .degraded && health.lastSuccess == lastOK, "HTTP 200 但未返回模型列表时不报绿")
for code in [401, 403, 429, 502] {
    health.recordHTTP(code, latency: 138, viaSSH: true)
    check(health.state != .connected && health.remoteState != .connected &&
          health.errorMessage?.contains(String(code)) == true && health.bridgeState == .connected &&
          health.lastSuccess == lastOK, "HTTP \(code) 仅标记远端异常")
}
health.recordFailure("超时", viaSSH: true)
check(health.latency == nil && health.httpStatus == nil && health.bridgeState == .off &&
      health.remoteState == .off && health.localState == .connected, "超时清除旧成功值并标记待验证")
health.recordFailure("上游拒绝", viaSSH: true, upstreamFailure: true)
check(health.bridgeState == .connected && health.remoteState == .error, "跳板机报告远端拒绝")
health.recordTunnelExit(status: 255, log: "Permission denied (publickey).")
check(health.errorMessage?.contains("认证") == true && health.bridgeState == .error &&
      health.localState == .off && health.remoteState == .off, "SSH 登录失败不会归咎 API")
health.recordTunnelExit(status: 255, log: "bind: Address already in use")
check(health.localState == .error && health.bridgeState == .off, "本地端口冲突")
check([0,1,2,3,4,5,10].map { BackendRuntime.retryDelay(attempt: $0) } == [1,1,2,4,8,15,15], "有上限的重连间隔")
health.beginConnection(viaSSH: false)
health.recordHTTP(200, latency: 24, viaSSH: false)
check(health.localState == .off && health.bridgeState == .off && health.remoteState == .connected, "直连不虚构 SSH")

let now = Date()
check(!WebDAVMonitor.needsCloudCheck(now.addingTimeInterval(-299), at: now), "近期云端结果可复用")
check(WebDAVMonitor.needsCloudCheck(now.addingTimeInterval(-300), at: now) &&
      WebDAVMonitor.needsCloudCheck(now.addingTimeInterval(10), at: now) &&
      WebDAVMonitor.needsCloudCheck(nil, at: now), "云端检查独立过期且能处理时钟回拨")
let listener = "tcp4 0 0 127.0.0.1.18786 *.* LISTEN 0 0 131072 131072 51 0\n"
check(WebDAVMonitor.listenerPID("- 0 local.zotero.kaust-webdav\n51 0 local.zotero.kaust-webdav") == 51,
      "只识别运行中的服务")
check(WebDAVMonitor.ownsListener(listener, pid: 51, port: 18786), "本机进程匹配")
check(!WebDAVMonitor.ownsListener(listener, pid: 56, port: 18786) &&
      !WebDAVMonitor.ownsListener(listener + "tcp4 0 0 *.18786 *.* LISTEN 0 0 0 0 51\n", pid: 51, port: 18786),
      "端口归属不明时不得发送凭据")
let namedListener = listener.replacingOccurrences(of: " 51 0\n", with: " rclone:51 0\n")
let lsofListener = "p51\nf9\ntIPv4\nn127.0.0.1:18786\n"
check(WebDAVMonitor.ownsListener(namedListener, pid: 51, port: 18786), "识别 macOS 27 的 rclone:PID")
check(!WebDAVMonitor.ownsListener(namedListener, pid: 52, port: 18786) &&
      !WebDAVMonitor.ownsListener(namedListener.replacingOccurrences(of: "rclone:", with: "other:"),
                                 pid: 51, port: 18786), "进程名和 PID 必须同时匹配")
let emptyTables: [(Int32, String)?] = [nil, (0, ""), (0, " \n"), (1, "")]
check(emptyTables.allSatisfy { table in
    WebDAVMonitor.verifyListener(table, pid: 51, port: 18786) { lsofListener }
}, "netstat 无输出时用 lsof 验证监听")
var fallbackCalls = 0
func verifyTable(_ table: (Int32, String)) -> Bool {
    WebDAVMonitor.verifyListener(table, pid: 51, port: 18786) {
        fallbackCalls += 1
        return lsofListener
    }
}
check(verifyTable((0, listener)) && verifyTable((0, namedListener)), "两种 netstat 表格均可直接验证")
check(!verifyTable((1, listener)) && !verifyTable((0, "No matching sockets")) &&
      !verifyTable((0, listener + "tcp4 0 0 *.18786 *.* LISTEN\n")) &&
      !verifyTable((0, listener + "tcp4 0 0 127.0.0.1.18786 *.* LISTEN\n")),
      "命令失败且有输出、记录冲突或不完整时拒绝认证")
check(fallbackCalls == 0, "有 netstat 输出时不运行 lsof")
for badListing in ["", "p51\n", "p51\nf9\ntIPv4\nn*:18786\n", "p52\nf9\ntIPv4\nn127.0.0.1:18786\n",
                   "p51\nf9\ntIPv6\nn[::1]:18786\n", "p51\nf9\ntIPv4\nn127.0.0.1:18787\n",
                   lsofListener + "p52\nf8\ntIPv4\nn*:18786\n"] {
    check(!WebDAVMonitor.verifyListener(nil, pid: 51, port: 18786) { badListing },
          "拒绝不匹配或不完整的 lsof 结果")
}
let davXML = """
<D:multistatus xmlns:D="DAV:"><D:response><D:href>/</D:href>
<D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
"""
check(WebDAVMonitor.isRootCollection(Data(davXML.utf8)), "WebDAV 根目录已认证")
check(!WebDAVMonitor.isRootCollection(Data(davXML.replacingOccurrences(of: "200 OK", with: "403 Forbidden").utf8)),
      "207 中的失败属性不能误报成功")
check(WebDAVMonitor.davState(status: 207, validCollection: true) == .connected &&
      WebDAVMonitor.davState(status: 207, validCollection: false) != .connected &&
      WebDAVMonitor.davState(status: 401, validCollection: false) == .error &&
      WebDAVMonitor.davState(status: 403, validCollection: false) == .error, "WebDAV 验证协议和权限")

// The real service is never touched by ordinary unit tests or CI.
if ProcessInfo.processInfo.environment["FREEAPI_VERIFY_WEBDAV"] == "1" {
    let observer = WebDAVMonitor()
    observer.probe()
    let deadline = Date().addingTimeInterval(42)
    while observer.checking && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    let dav = observer.runtime
    print("WebDAV verification:", dav.localText, dav.bridgeText, dav.remoteText)
    observer.stop()
    if dav.state != .connected { exit(2) }
}

if failures > 0 {
    print("\(failures) model test(s) failed")
    exit(1)
}
print("PASS models")
