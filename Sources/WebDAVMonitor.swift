import AppKit
import Combine
import Darwin
import Foundation

/// Observes the existing launchd job. No part of its lifecycle belongs to FreeAPI.
final class WebDAVMonitor: ObservableObject {
    private static let label = "local.zotero.kaust-webdav"
    static let port = 18786
    private static let drivePath = "kaust:Zotero"
    var folderName: String { String(Self.drivePath.split(separator: ":").last ?? "") }
    private static let root = "http://127.0.0.1:\(port)/"
    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let directory = home.appendingPathComponent("Library/Application Support/Zotero-KAUST")
    private static let executable = directory.appendingPathComponent("rclone")

    let endpoint = WebDAVMonitor.root
    var available: Bool {
        let plist = Self.home.appendingPathComponent("Library/LaunchAgents/\(Self.label).plist")
        return FileManager.default.fileExists(atPath: plist.path)
    }

    @Published private(set) var runtime = BackendRuntime()
    @Published private(set) var lastCloudCheck: Date?
    @Published private(set) var checking = false
    private static let localInterval: TimeInterval = 30
    private static let cloudInterval: TimeInterval = 300
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var work: Task<Void, Never>?
    private var generation = 0
    private var sleeping = false

    func start() {
        guard observers.isEmpty, available else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers = [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] event in
                guard let self else { return }
                self.sleeping = event.name == NSWorkspace.willSleepNotification
                self.invalidate()
                if !self.sleeping { self.probe() }
            }
        }
        probe()
    }

    func stop() {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
        sleeping = false
        invalidate()
    }

    private func invalidate() {
        timer?.invalidate()
        timer = nil
        generation += 1
        work?.cancel()
        work = nil
        checking = false
        lastCloudCheck = nil
        var pending = BackendRuntime()
        pending.lastSuccess = runtime.lastSuccess
        pending.history = runtime.history
        runtime = pending
    }

    func probe() { refresh(manual: true) }

    static func needsCloudCheck(_ last: Date?, at now: Date = Date()) -> Bool {
        guard let last else { return true }
        return !(0..<cloudInterval).contains(now.timeIntervalSince(last))
    }

    private func scheduleNext() {
        guard !observers.isEmpty, !sleeping else { return }
        let local = (runtime.lastChecked ?? Date()).addingTimeInterval(Self.localInterval)
        let cloud = lastCloudCheck?.addingTimeInterval(Self.cloudInterval) ?? local
        let next = runtime.localState == .connected ? min(local, cloud) : local
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            self?.refresh(manual: false)
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refresh(manual: Bool) {
        guard !checking, !sleeping else { return }
        timer?.invalidate()
        guard available else {
            invalidate()
            scheduleNext()
            return
        }
        generation += 1
        let token = generation
        let previous = runtime
        let cloudDate = lastCloudCheck
        let forceCloud = manual || previous.localState != .connected || Self.needsCloudCheck(cloudDate)
        var pending = BackendRuntime()
        pending.history = previous.history
        pending.lastChecked = previous.lastChecked
        pending.lastSuccess = previous.lastSuccess
        pending.state = .connecting
        pending.localState = .connecting
        pending.localText = "正在检查"
        pending.remoteText = forceCloud ? "等待检查" : "等待本机检查"
        runtime = pending
        checking = true
        work = Task.detached(priority: .utility) { [weak self] in
            let local = await Self.inspectLocal(previous: previous)
            guard !Task.isCancelled else { return }
            // Recheck the age after PROPFIND. A cached Drive result can expire mid-request.
            let checkDrive = local.localState == .connected && (forceCloud || Self.needsCloudCheck(cloudDate))
            if checkDrive {
                await MainActor.run { [weak self] in
                    guard let self, self.generation == token else { return }
                    var waiting = local
                    waiting.remoteState = .connecting
                    waiting.remoteText = "正在检查"
                    self.runtime = waiting
                }
            }
            guard !Task.isCancelled else { return }
            let drive = checkDrive ? Self.checkCloud() : nil
            let completed = Date()
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.generation == token else { return }
                self.work = nil
                self.checking = false
                guard self.available else {
                    self.invalidate()
                    self.scheduleNext()
                    return
                }
                // A delayed completion (for example after suspending the app)
                // must not re-publish an expired listener result.
                guard let checked = local.lastChecked,
                      (0..<Self.localInterval).contains(Date().timeIntervalSince(checked)) else {
                    self.probe()
                    return
                }
                var result = local
                if let drive {
                    self.lastCloudCheck = completed
                    (result.remoteState, result.remoteText) = drive
                } else if local.localState == .connected {
                    guard !Self.needsCloudCheck(cloudDate) else { self.probe(); return }
                    result.remoteState = previous.remoteState
                    result.remoteText = previous.remoteText
                }
                if result.bridgeState == .connected {
                    if result.remoteState == .connected {
                        result.state = .connected
                        if checkDrive { result.lastSuccess = completed }
                    } else {
                        result.state = result.remoteState == .error ? .error : .degraded
                        result.errorMessage = result.remoteText
                    }
                }
                self.runtime = result
                self.scheduleNext()
            }
        }
    }

    // Bare launchctl list contains only PID, exit status and job label.
    // Looking up the job by name would also expose its environment and arguments.
    static func listenerPID(_ listing: String) -> Int32? {
        for row in listing.split(whereSeparator: \.isNewline) {
            let fields = row.split(whereSeparator: \.isWhitespace)
            if fields.count == 3, fields[2] == label, let pid = Int32(fields[0]), pid > 1 { return pid }
        }
        return nil
    }

    static func verifyListener(_ sockets: (code: Int32, output: String)?, pid: Int32, port: Int,
                               fallback: () -> String?) -> Bool {
        guard pid > 1 else { return false }
        // netstat can exit successfully with an empty TCP table. Never override a conflicting table.
        if let sockets, !sockets.output.allSatisfy(\.isWhitespace) {
            return sockets.code == 0 && ownsListener(sockets.output, pid: pid, port: port)
        }
        // lsof -Fpftn must report a single descriptor for the expected IPv4 listener.
        guard let fields = fallback()?.split(whereSeparator: \.isNewline), fields.count == 4,
              fields[0] == "p\(pid)", fields[1].first == "f",
              let descriptor = Int32(fields[1].dropFirst()), descriptor >= 0 else { return false }
        return fields[2] == "tIPv4" && fields[3] == "n127.0.0.1:\(port)"
    }

    static func ownsListener(_ listing: String, pid: Int32, port: Int) -> Bool {
        guard pid > 1 else { return false }
        var found = false
        for line in listing.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count > 5, fields[5] == "LISTEN" else { continue }
            if fields[3] == "*.\(port)" || fields[3] == "0.0.0.0.\(port)" { return false }
            if fields[3] == "127.0.0.1.\(port)" {
                // macOS 15 reports the PID alone. macOS 27 also includes the process name.
                guard fields[0] == "tcp4", fields.count > 10,
                      fields[10] == String(pid) || fields[10] == "rclone:\(pid)" else { return false }
                found = true
            }
        }
        return found
    }

    static func davState(status: Int, validCollection: Bool) -> ConnectionState {
        if status == 207, validCollection { return .connected }
        if status == 401 || status == 403 { return .error }
        return .degraded
    }

    static func isRootCollection(_ data: Data) -> Bool {
        guard data.count <= 64 * 1024,
              let xml = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]) else { return false }
        guard let root = xml.rootElement(), root.localName == "multistatus", root.uri == "DAV:" else { return false }
        func children(_ parent: XMLElement, _ name: String) -> [XMLElement] {
            parent.elements(forLocalName: name, uri: "DAV:")
        }
        for response in children(root, "response") where children(response, "href").first?.stringValue == "/" {
            for stat in children(response, "propstat") {
                guard let status = children(stat, "status").first?.stringValue,
                      status.split(whereSeparator: \.isWhitespace).dropFirst().first == "200" else { continue }
                for property in children(stat, "prop") {
                    for type in children(property, "resourcetype") where !children(type, "collection").isEmpty {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func inspectLocal(previous: BackendRuntime) async -> BackendRuntime {
        var result = BackendRuntime()
        result.history = previous.history
        result.lastSuccess = previous.lastSuccess
        func localFailure(_ message: String) -> BackendRuntime {
            result.lastChecked = Date()
            result.localState = .error
            result.state = .error
            result.localText = message
            result.errorMessage = message
            return result
        }
        guard let jobs = run("/bin/launchctl", ["list"]), jobs.code == 0 else {
            return localFailure("无法查询登录服务")
        }
        guard let pid = listenerPID(jobs.output), !Task.isCancelled else { return localFailure("rclone 未运行") }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
              String(cString: path) == executable.path else { return localFailure("无法确认 rclone 的身份") }
        let sockets = run("/usr/sbin/netstat", ["-anv", "-p", "tcp"])
        let listening = verifyListener(sockets, pid: pid, port: port) {
            // Avoid blocking filesystem calls and include other owners of this port in the result.
            let args = ["-b", "-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpftn"]
            guard !Task.isCancelled, let result = run("/usr/sbin/lsof", args), result.code == 0 else { return nil }
            return result.output
        }
        guard listening, !Task.isCancelled else { return localFailure("未确认 rclone 监听端口 \(port)") }
        result.localState = .connected
        result.localText = "rclone 已监听"
        await checkWebDAV(&result)
        result.lastChecked = Date()
        if result.bridgeState == .connected {
            result.state = .connecting
        } else {
            result.state = result.bridgeState
            result.errorMessage = result.bridgeText
        }
        return result
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func checkWebDAV(_ result: inout BackendRuntime) async {
        result.bridgeState = .error
        result.bridgeText = "无法安全读取本机 WebDAV 密码"
        guard let data = privateData("webdav.password"),
              let password = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines),
              !password.isEmpty, let url = URL(string: root) else { return }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("Basic " + Data("zotero:\(password)".utf8).base64EncodedString(),
                         forHTTPHeaderField: "Authorization")
        request.httpBody = Data(#"<propfind xmlns="DAV:"><prop><resourcetype/></prop></propfind>"#.utf8)
        let start = Date()
        do {
            let (body, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let latency = max(1, Int(Date().timeIntervalSince(start) * 1000))
            result.latency = latency
            result.history = Array((result.history + [latency]).suffix(20))
            result.httpStatus = status
            result.bridgeState = davState(status: status, validCollection: status == 207 && isRootCollection(body))
            switch status {
            case 207 where result.bridgeState == .connected: result.bridgeText = "已认证 · 207"
            case 207: result.bridgeText = "未能确认根目录可读 · HTTP 207"
            case 401: result.bridgeText = "WebDAV 认证失败 · HTTP 401"
            case 403: result.bridgeText = "WebDAV 拒绝读取根目录 · HTTP 403"
            case 300..<400: result.bridgeText = "已阻止 WebDAV 重定向 · HTTP \(status)"
            default: result.bridgeText = "WebDAV 返回 HTTP \(status)"
            }
        } catch {
            result.bridgeText = (error as? URLError)?.code == .timedOut ? "WebDAV 响应超时" : "本机 WebDAV 请求失败"
        }
    }

    private static func checkCloud() -> (ConnectionState, String) {
        // Pass a private copy via a pipe. The child cannot rewrite the original
        // configuration during token refresh. Never collect file names or stderr.
        guard let config = privateData("rclone.conf"),
              let child = run(executable.path, [
                "lsf", drivePath, "--config", "/dev/fd/0", "--ask-password=false",
                "--dirs-only", "--max-depth", "1", "--retries", "1", "--low-level-retries", "1",
                "--contimeout", "4s", "--timeout", "8s"
              ], input: config) else { return (.off, "未核实 Google Drive 访问权限") }
        switch child.code {
        case 0: return (.connected, "云端目录可读")
        case 3, 4: return (.error, "找不到 Google Drive 目录")
        case 5: return (.degraded, "Google Drive 暂时无法访问")
        case -SIGKILL: return (.degraded, "Google Drive 检查超时")
        default: return (.degraded, "未能验证 Google Drive 目录 · rclone \(child.code)")
        }
    }

    private static func privateData(_ name: String) -> Data? {
        let fd = open(directory.appendingPathComponent(name).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= 65536 else { return nil }
        return try? handle.read(upToCount: 65536)
    }

    private static func run(_ path: String, _ arguments: [String], input: Data? = nil)
        -> (code: Int32, output: String)? {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: path)
        child.arguments = arguments
        child.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home.path]
        child.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        if input != nil {
            child.standardInput = pipe
            child.standardOutput = FileHandle.nullDevice
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        } else {
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = pipe
        }
        do { try child.run() } catch { return nil }
        let deadline = DispatchWorkItem {
            // Only the short-lived probe is owned by us. Never signal the launchd job.
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + (input == nil ? 4 : 15), execute: deadline)
        defer { deadline.cancel() }
        var output = ""
        if let input {
            try? pipe.fileHandleForWriting.write(contentsOf: input)
            try? pipe.fileHandleForWriting.close()
        } else {
            output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        child.waitUntilExit()
        let status = child.terminationStatus
        return (child.terminationReason == .uncaughtSignal ? -status : status, output)
    }
}
