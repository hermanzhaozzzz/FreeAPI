import Foundation
import Darwin

enum BackendTransport: String, Codable, CaseIterable, Identifiable {
    case ssh
    case direct

    var id: String { rawValue }
    var label: String { self == .ssh ? "SSH 隧道" : "直连" }
    var shortLabel: String { self == .ssh ? "SSH" : "直连" }
}

enum RunMode: String, Codable, CaseIterable, Identifiable {
    case parallel
    case single

    var id: String { rawValue }
    var label: String { self == .parallel ? "并行" : "单路" }
    var note: String {
        self == .parallel
            ? "每个后端使用独立本地端口，可同时提供。"
            : "同一时间只运行一个后端，切换时自动停用其它后端。"
    }
}

struct Backend: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var transport: BackendTransport
    var scheme: String
    var host: String
    var port: Int
    var apiPath: String
    var localPort: Int?
    var sshTarget: String
    var enabled: Bool

    init(
        id: UUID = UUID(),
        name: String = "新后端",
        transport: BackendTransport = .ssh,
        scheme: String = "http",
        host: String = "",
        port: Int = 8080,
        apiPath: String = "/v1",
        localPort: Int? = nil,
        sshTarget: String = "",
        enabled: Bool = false
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.scheme = scheme
        self.host = host
        self.port = port
        self.apiPath = apiPath
        self.localPort = localPort
        self.sshTarget = sshTarget
        self.enabled = enabled
    }

    var schemeValue: String { scheme.lowercased() == "https" ? "https" : "http" }
    var urlHost: String { host.contains(":") ? "[\(host)]" : host }
    var upstreamAddress: String { "\(host):\(port)" }
    var localAddress: String {
        if transport == .ssh, let localPort { return "127.0.0.1:\(localPort)" }
        return host
    }

    var endpoint: String {
        switch transport {
        case .ssh:
            return "http://127.0.0.1:\(localPort ?? 0)\(apiPath)"
        case .direct:
            let defaultPort = (schemeValue == "https" && port == 443) || (schemeValue == "http" && port == 80)
            return "\(schemeValue)://\(urlHost)\(defaultPort ? "" : ":\(port)")\(apiPath)"
        }
    }

    var healthURL: String { endpoint + "/models" }

    var forwardingArgument: String {
        let destination = host.contains(":") ? "[\(host)]" : host
        return "127.0.0.1:\(localPort ?? 0):\(destination):\(port)"
    }

    static let sshOptions = [
        "RemoteCommand=none", "RequestTTY=no", "BatchMode=yes", "ExitOnForwardFailure=yes",
        "ServerAliveInterval=10", "ServerAliveCountMax=3", "ConnectTimeout=10", "ConnectionAttempts=1",
        "ControlMaster=no", "ControlPath=none", "ForwardAgent=no", "ForwardX11=no", "StrictHostKeyChecking=yes"
    ]

    var sshCommand: String {
        let options = Self.sshOptions.map { "-o \($0)" }.joined(separator: " ")
        return "ssh -NT \(options) -L \(forwardingArgument) \(sshTarget)"
    }

    func hasSameTunnel(as other: Backend) -> Bool {
        transport == other.transport && host == other.host && port == other.port
            && (transport == .direct || (localPort == other.localPort && sshTarget == other.sshTarget))
    }

    func hasSameConnection(as other: Backend) -> Bool {
        hasSameTunnel(as: other) && apiPath == other.apiPath && schemeValue == other.schemeValue
    }

    var remoteURL: String {
        ServiceAddress(scheme: schemeValue, host: host, port: port, path: apiPath).displayURL
    }

    func hasSameDestination(as other: Backend) -> Bool {
        transport == other.transport && schemeValue == other.schemeValue && host == other.host
            && port == other.port && apiPath == other.apiPath && (transport != .ssh || sshTarget == other.sshTarget)
    }

    func validated() throws -> Backend {
        var result = self
        result.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.scheme = scheme.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        result.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        result.apiPath = apiPath.trimmingCharacters(in: .whitespacesAndNewlines)
        result.sshTarget = sshTarget.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !result.name.isEmpty, result.name.count <= 80,
              !result.name.contains(where: { $0.isNewline }) else {
            throw BackendError.invalid("名称需要 1–80 个字符，且不能换行")
        }
        guard ["http", "https"].contains(result.scheme) else {
            throw BackendError.invalid("协议只能是 http 或 https")
        }
        guard Self.matches(result.host, "^[A-Za-z0-9:][A-Za-z0-9.:-]*$"),
              !result.host.contains("://"), !result.host.contains("/"),
              !result.host.contains("?"), !result.host.contains("#") else {
            throw BackendError.invalid("服务器地址只填主机名或 IP，不含协议和路径")
        }
        if result.host.contains(":") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, result.host, &address) == 1 else {
                throw BackendError.invalid("IPv6 地址无效")
            }
        }
        guard (1...65535).contains(result.port) else {
            throw BackendError.invalid("端口范围为 1–65535")
        }
        guard Self.matches(result.apiPath, "^(/[A-Za-z0-9._~-]+)*$"), result.apiPath.count <= 512,
              !result.apiPath.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw BackendError.invalid("API 路径应类似 /v1 或为空，不带末尾斜杠和参数")
        }
        if result.transport == .ssh {
            guard result.scheme == "http" else {
                throw BackendError.invalid("SSH 转发目前仅支持 HTTP 目标，请核对协议")
            }
            guard Self.matches(result.sshTarget, "^[A-Za-z0-9_][A-Za-z0-9_.@:-]*$") else {
                throw BackendError.invalid("SSH 目标应为 user@host 或 ~/.ssh/config 中的 Host 别名")
            }
            guard let localPort = result.localPort, (1024...65535).contains(localPort) else {
                throw BackendError.invalid("本地端口范围为 1024–65535")
            }
        }
        return result
    }

    var isReady: Bool { (try? validated()) != nil }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        guard let range = value.range(of: pattern, options: .regularExpression) else { return false }
        return range == value.startIndex..<value.endIndex
    }
}

enum BackendError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        }
    }
}

struct ServiceAddress {
    let scheme: String
    let host: String
    let port: Int
    let path: String

    static func parse(_ raw: String) -> ServiceAddress? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace || $0.isNewline }),
              !value.contains("%"), !value.contains("\\"),
              let parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              var host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !value.dropFirst(scheme.count + 3).prefix(while: { $0 != "/" }).hasSuffix(":")
        else { return nil }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        var path = parts.path
        if path.hasSuffix("/") { path.removeLast() }
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        let check = Backend(transport: .direct, scheme: scheme, host: host, port: port, apiPath: path)
        guard check.isReady else { return nil }
        return ServiceAddress(scheme: scheme, host: host, port: port, path: path)
    }

    var displayURL: String {
        let defaultPort = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        let urlHost = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(urlHost)\(defaultPort ? "" : ":\(port)")\(path)"
    }
}

struct AppConfiguration: Codable, Equatable {
    static let currentVersion = 2

    var version: Int
    var mode: RunMode
    var backends: [Backend]

    init(version: Int = AppConfiguration.currentVersion, mode: RunMode = .parallel, backends: [Backend] = []) {
        self.version = version
        self.mode = mode
        self.backends = backends
    }

    enum CodingKeys: String, CodingKey {
        case version
        case mode
        case backends
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        mode = try container.decodeIfPresent(RunMode.self, forKey: .mode) ?? .parallel
        backends = try container.decode([Backend].self, forKey: .backends)
    }

    /// Makes local ports unique without probing the network, so it is deterministic.
    func sanitized() -> AppConfiguration {
        var result = self
        // v2 keeps the wire field for old Macs. Preserve all enabled flags on upgrade.
        result.mode = .parallel
        var used = Set<Int>()
        var next = 18189
        for index in result.backends.indices {
            guard result.backends[index].transport == .ssh else { continue }
            var candidate = result.backends[index].localPort
            if candidate == nil || !(1024...65535).contains(candidate!) || used.contains(candidate!) {
                while next <= 65535 && used.contains(next) { next += 1 }
                guard next <= 65535 else { result.backends[index].enabled = false; continue }
                candidate = next
            }
            result.backends[index].localPort = candidate
            used.insert(candidate!)
        }
        return result
    }

    func validatedMapping(_ candidate: Backend, original: Backend?, webDAVPort: Int?,
                          ownsPort: Bool, available: (Int) -> Bool = PortChecker.isAvailable) throws -> Backend {
        let checked = try candidate.validated()
        guard original == backend(id: checked.id), original == nil || original?.id == checked.id else {
            throw BackendError.invalid("这条映射已在别处更改，请重新打开编辑页")
        }
        let others = backends.filter { $0.id != checked.id }
        guard !others.contains(where: { $0.name.localizedCaseInsensitiveCompare(checked.name) == .orderedSame }) else {
            throw BackendError.invalid("已有同名映射，请换一个名称")
        }
        if checked.transport == .ssh, let port = checked.localPort {
            if port == webDAVPort { throw BackendError.invalid("本地端口 \(port) 已留给 WebDAV") }
            if let conflict = others.first(where: { $0.transport == .ssh && $0.localPort == port }) {
                throw BackendError.invalid("本地端口 \(port) 已分配给「\(conflict.name)」")
            }
            let samePort = original?.transport == .ssh && original?.localPort == port
            if !(samePort && ownsPort) && !available(port) {
                throw BackendError.invalid("本地端口 \(port) 已被占用，请换一个端口")
            }
        }
        return checked
    }

    func backend(id: UUID) -> Backend? { backends.first { $0.id == id } }

    func index(id: UUID) -> Int? { backends.firstIndex { $0.id == id } }
}

struct LegacyConfiguration: Decodable {
    let sshDestination: String
    let remoteHost: String
    let remotePort: Int
    let localPort: Int
    let apiPath: String

    var migratedBackend: Backend {
        Backend(
            name: remoteHost,
            transport: .ssh,
            scheme: "http",
            host: remoteHost,
            port: remotePort,
            apiPath: apiPath,
            localPort: localPort,
            sshTarget: sshDestination,
            enabled: true
        )
    }
}

enum PortChecker {
    static func isAvailable(_ port: Int) -> Bool {
        bindError(port) == 0
    }

    private static func bindError(_ port: Int) -> Int32 {
        guard (1...65535).contains(port) else { return EINVAL }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return errno }
        defer { close(fd) }
        var yes: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0 else {
            return errno
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 ? 0 : errno
            }
        }
    }

    private static func listeners(on port: Int) throws -> Set<pid_t> {
        let task = Process()
        let output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-nP", "-a", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpn"]
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 || task.terminationStatus == 1 else {
            throw BackendError.invalid("无法查询端口 \(port) 的监听进程")
        }
        var matches = Set<pid_t>()
        var pid: pid_t?
        for field in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if field.first == "p" {
                pid = pid_t(field.dropFirst())
            } else if field == "n127.0.0.1:\(port)", let pid {
                matches.insert(pid)
            }
        }
        return matches
    }

    private static func auditToken(for pid: pid_t) -> audit_token_t? {
        var name: mach_port_t = 0
        guard task_name_for_pid(mach_task_self_, pid, &name) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, name) }
        var token = audit_token_t()
        let capacity = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard status == KERN_SUCCESS, count == mach_msg_type_number_t(capacity) else { return nil }
        return token
    }

    static func claim(_ port: Int, ownerPID: pid_t, guardianPID: pid_t) throws {
        guard (1024...65535).contains(port) else { throw BackendError.invalid("本地端口无效") }
        func available() throws -> Bool {
            guard ownerPID > 1, guardianPID > 1, getppid() == guardianPID, kill(ownerPID, 0) == 0 else {
                throw BackendError.invalid("端口接管已取消")
            }
            let error = bindError(port)
            guard error == 0 || error == EADDRINUSE else {
                throw BackendError.invalid("无法绑定端口 \(port)：\(String(cString: strerror(error)))")
            }
            return error == 0
        }

        if try available() { return }
        var targets = [pid_t: audit_token_t]()
        for pid in try listeners(on: port) {
            guard pid > 1, pid != ownerPID, pid != guardianPID, pid != getpid(),
                  let token = auditToken(for: pid) else { continue }
            targets[pid] = token
        }
        for signal in [SIGTERM, SIGKILL] {
            if try available() { return }
            let current = try listeners(on: port)
            let remaining = targets.filter { current.contains($0.key) }
            guard !remaining.isEmpty else { break }
            for (pid, identity) in remaining {
                if try available() { return }
                var token = identity
                let result = proc_signal_with_audittoken(&token, signal)
                if result != 0 && result != ESRCH {
                    throw BackendError.invalid("无法终止占用端口 \(port) 的进程 PID \(pid)：\(String(cString: strerror(result)))")
                }
                if result == 0 {
                    FileHandle.standardError.write(Data("接管端口 \(port)：向监听进程 PID \(pid) 发送信号 \(signal)\n".utf8))
                }
            }
            for _ in 0..<10 {
                if try available() { return }
                usleep(100_000)
            }
        }
        if try !available() {
            throw BackendError.invalid("端口 \(port) 仍被占用，未能确认或无权终止监听进程")
        }
    }

    static func nextAvailable(startingAt start: Int = 18189, excluding: Set<Int> = []) -> Int {
        var port = max(1024, start)
        while port <= 65535 {
            if !excluding.contains(port) && isAvailable(port) { return port }
            port += 1
        }
        return start
    }
}

enum ConnectionState: String, Equatable {
    case off
    case connecting
    case connected
    case degraded
    case error

    var label: String {
        switch self {
        case .off: return "未启用"
        case .connecting: return "正在连接"
        case .connected: return "已连接"
        case .degraded: return "连接受限"
        case .error: return "连接异常"
        }
    }
}

struct BackendRuntime: Equatable {
    var state: ConnectionState = .off
    var localState: ConnectionState = .off
    var bridgeState: ConnectionState = .off
    var remoteState: ConnectionState = .off
    var localText = "未检查"
    var bridgeText = "未检查"
    var remoteText = "未检查"
    var latency: Int?
    var httpStatus: Int?
    var lastChecked: Date?
    var lastSuccess: Date?
    var history: [Int] = []
    var errorMessage: String?
    var consecutiveFailures: Int = 0
    var log: String = ""

    static func retryDelay(attempt: Int) -> TimeInterval {
        [1, 2, 4, 8, 15][min(max(attempt, 1), 5) - 1]
    }

    mutating func beginConnection(viaSSH: Bool) {
        state = .connecting
        latency = nil
        httpStatus = nil
        errorMessage = nil
        consecutiveFailures = 0
        localState = viaSSH ? .connecting : .off
        localText = viaSSH ? "等待监听" : "无需监听"
        bridgeState = viaSSH ? .connecting : .off
        bridgeText = viaSSH ? "正在连接" : "无需隧道"
        remoteState = viaSSH ? .off : .connecting
        remoteText = viaSSH ? "未检查" : "正在检查"
    }

    mutating func forwardingReady() {
        localState = .connected
        localText = "已监听"
        bridgeState = .connected
        bridgeText = "已建立"
        remoteState = .connecting
        remoteText = "正在检查"
    }

    static func isModelList(_ data: Data?) -> Bool {
        guard let data, let root = try? JSONSerialization.jsonObject(with: data) else { return false }
        if root is [Any] { return true }
        guard let object = root as? [String: Any] else { return false }
        return object["data"] is [Any] || object["models"] is [Any]
    }

    mutating func recordHTTP(_ status: Int, latency milliseconds: Int, viaSSH: Bool,
                             validList: Bool = true, at now: Date = Date()) {
        if viaSSH { forwardingReady() }
        latency = milliseconds
        httpStatus = status
        lastChecked = now
        history = Array((history + [milliseconds]).suffix(20))
        consecutiveFailures = 0
        switch status {
        case 200..<300 where validList:
            lastSuccess = now
            errorMessage = nil
        case 200..<300: errorMessage = "HTTP \(status)，返回内容不是模型列表，请核对 API 地址"
        case 401: errorMessage = "HTTP 401，API 鉴权失败，请检查 API Key"
        case 403: errorMessage = "HTTP 403，API 拒绝访问，请检查权限"
        case 429: errorMessage = "HTTP 429，请求受限，请稍后再试"
        default: errorMessage = "远端 API 返回 HTTP \(status)"
        }
        state = errorMessage == nil ? .connected : .degraded
        remoteState = state
        switch status {
        case 200..<300 where !validList: remoteText = "响应格式异常"
        case 401: remoteText = "认证失败 · 401"
        case 403: remoteText = "无访问权限 · 403"
        case 429: remoteText = "请求受限 · 429"
        default: remoteText = "HTTP \(status)"
        }
    }

    mutating func recordFailure(
        _ message: String, viaSSH: Bool, upstreamFailure: Bool = false, at now: Date = Date()
    ) {
        lastChecked = now
        latency = nil
        httpStatus = nil
        errorMessage = message
        consecutiveFailures += 1
        state = consecutiveFailures >= 2 ? .error : .degraded
        if viaSSH {
            // A timeout alone does not establish which part of the route failed.
            if upstreamFailure { forwardingReady() }
            bridgeState = upstreamFailure ? .connected : .off
            bridgeText = upstreamFailure ? "已建立" : "未验证"
        }
        remoteState = viaSSH && !upstreamFailure ? .off : state
        remoteText = viaSSH && !upstreamFailure ? "未验证" : "连接失败"
    }

    mutating func recordStartFailure(_ message: String, local: Bool, at now: Date = Date()) {
        lastChecked = now
        latency = nil
        httpStatus = nil
        errorMessage = message
        consecutiveFailures = 0
        state = .error
        localState = local ? .error : .off
        localText = local ? "监听失败" : "未监听"
        bridgeState = local ? .off : .error
        bridgeText = local ? "未验证" : "连接失败"
        remoteState = .off
        remoteText = "未验证"
    }

    mutating func recordTunnelExit(status: Int32, log: String, at now: Date = Date()) {
        // Earlier channel failures concern the destination, not the eventual SSH exit.
        let reason = log.lowercased().split(separator: "\n")
            .filter { !$0.contains("open failed:") }.joined(separator: "\n")
        let message: String
        let local = reason.contains("address already in use") || reason.contains("cannot listen to port")
            || reason.contains("could not request local forwarding") || reason.contains("bind [127.0.0.1]")
        if local {
            message = "本地端口监听失败，请检查端口是否已被占用"
        } else if reason.contains("host key verification failed") || reason.contains("host identification has changed") {
            message = "SSH 主机指纹校验失败，请核实跳板机身份"
        } else if reason.contains("permission denied") || reason.contains("authentication failed") {
            message = "SSH 认证失败，请检查登录账户和密钥"
        } else if reason.contains("could not resolve hostname") {
            message = "无法解析 SSH 主机名，请检查跳板机地址"
        } else if reason.contains("server not responding") || reason.contains("timeout, server")
            || reason.contains("connection timed out") {
            message = "SSH 连接超时"
        } else {
            message = "SSH 连接已断开（退出码 \(status)）"
        }
        recordStartFailure(message, local: local, at: now)
    }

    static func forwardingProhibited(in log: String) -> Bool {
        log.lowercased().contains("open failed: administratively prohibited")
    }

    static func forwardingFailure(in log: String) -> String? {
        let reason = log.lowercased()
        if forwardingProhibited(in: reason) {
            return "跳板机拒绝端口转发，请检查 SSH 转发权限"
        }
        if reason.contains("open failed: connect failed") {
            return "跳板机无法连接远端 API，请检查 API 地址和端口"
        }
        return nil
    }
}
