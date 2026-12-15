import Combine
import Foundation

final class APIProbeSession: NSObject, URLSessionTaskDelegate {
    static func make() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config, delegate: APIProbeSession(), delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class DraftProbe: ObservableObject {
    @Published private(set) var runtime = BackendRuntime()
    var running: Bool { runtime.state == .connecting }
    var passed: Bool { runtime.state == .connected }

    // Only the current attempt owns its session and temporary tunnel. All callbacks borrow it weakly.
    @MainActor private final class Attempt {
        let requested: Backend
        init(requested: Backend) { self.requested = requested }
        var tunnel: TunnelController?
        var session: URLSession?

        deinit {
            session?.invalidateAndCancel()
            tunnel?.onReady = nil
            tunnel?.stop()
        }
    }

    private var active: Attempt?
    private var verified: (backend: Backend, key: String)?

    func passed(for candidate: Backend, key: String) -> Bool {
        guard passed, let verified, verified.backend.id == candidate.id else { return false }
        return verified.backend.hasSameConnection(as: candidate) && verified.key == key
    }

    func cancel() {
        active = nil
        verified = nil
        runtime = BackendRuntime()
    }

    func test(_ candidate: Backend, key: String, guardianPath: String, excluding: Set<Int>) {
        cancel()
        var backend: Backend
        do {
            backend = try candidate.validated()
            guard !key.contains(where: \.isNewline) else { throw BackendError.invalid("API Key 不能换行") }
        } catch {
            runtime.state = .error
            runtime.errorMessage = error.localizedDescription
            return
        }

        let attempt = Attempt(requested: backend)
        active = attempt
        runtime.beginConnection(viaSSH: backend.transport == .ssh)
        if backend.transport == .direct {
            request(backend, key: key, attempt: attempt)
            return
        }

        var reserved = excluding
        if let requested = backend.localPort { reserved.insert(requested) }
        let port = PortChecker.nextAvailable(startingAt: 49152, excluding: reserved)
        // nextAvailable returns the starting value when the range is exhausted.
        guard !reserved.contains(port), PortChecker.isAvailable(port) else {
            active = nil
            runtime.recordStartFailure("没有可用的临时测试端口", local: true)
            return
        }
        backend.localPort = port
        let tunnel = TunnelController(backend: backend, ownerPID: ProcessInfo.processInfo.processIdentifier,
                                      guardianPath: guardianPath)
        attempt.tunnel = tunnel
        tunnel.onLog = { [weak self, weak attempt] text in
            guard let self, let attempt, self.active === attempt else { return }
            self.runtime.log = String((self.runtime.log + text).suffix(6000))
        }
        tunnel.onReady = { [weak self, weak attempt] in
            guard let self, let attempt, self.active === attempt else { return }
            attempt.tunnel?.onReady = nil
            self.runtime.forwardingReady()
            self.request(backend, key: key, attempt: attempt)
        }
        tunnel.onExit = { [weak self, weak attempt] status in
            guard let self, let attempt, self.active === attempt else { return }
            self.active = nil
            self.runtime.recordTunnelExit(status: status, log: self.runtime.log)
        }
        do {
            try tunnel.start()
        } catch {
            active = nil
            if case TunnelError.portUnavailable = error {
                runtime.recordStartFailure(error.localizedDescription, local: true)
            } else {
                runtime.recordStartFailure(error.localizedDescription, local: false)
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self, weak attempt] in
            guard let self, let attempt, self.active === attempt, attempt.session == nil else { return }
            self.active = nil
            self.runtime.recordStartFailure("SSH 连接超时", local: false)
        }
    }

    private func request(_ backend: Backend, key: String, attempt: Attempt) {
        let viaSSH = backend.transport == .ssh
        guard let url = URL(string: backend.healthURL) else {
            active = nil
            runtime.recordFailure("地址格式不正确", viaSSH: viaSSH)
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let session = APIProbeSession.make()
        attempt.session = session
        let start = ProcessInfo.processInfo.systemUptime
        session.dataTask(with: request) { [weak self, weak attempt] data, response, error in
            let latency = max(1, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
            let validList = BackendRuntime.isModelList(data)
            DispatchQueue.main.async {
                guard let self, let attempt, self.active === attempt else { return }
                // A dying tunnel reports the SSH diagnostic through onExit.
                if viaSSH, attempt.tunnel?.isRunning != true { return }
                self.active = nil
                if let http = response as? HTTPURLResponse, error == nil {
                    if (200..<300).contains(http.statusCode) && validList {
                        self.verified = (attempt.requested, key)
                    }
                    self.runtime.recordHTTP(http.statusCode, latency: latency, viaSSH: viaSSH, validList: validList)
                } else {
                    let log = self.runtime.log
                    let message = BackendRuntime.forwardingFailure(in: log)
                    let prohibited = BackendRuntime.forwardingProhibited(in: log)
                    let timedOut = (error as? URLError)?.code == .timedOut
                    self.runtime.recordFailure(
                        message ?? (timedOut ? "/models 检查超时" : error?.localizedDescription ?? "无法连接"),
                        viaSSH: viaSSH, upstreamFailure: message != nil && !prohibited
                    )
                    if prohibited {
                        self.runtime.bridgeState = .error
                        self.runtime.bridgeText = "转发受限"
                        self.runtime.state = .error
                    }
                }
            }
        }.resume()
    }
}
