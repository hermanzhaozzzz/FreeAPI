import Foundation

// This temporary guardian never executes its SSH arguments. Without arguments it serves direct checks.
private let fixture = #"""
#!/bin/sh
exec /usr/bin/env python3 -I -B -u - "$@" <<'PY'
import signal, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

signal.alarm(30)
ssh = len(sys.argv) > 1
port = 0
if ssh:
    assert "--claim-port" not in sys.argv
    address, port, host, upstream = sys.argv[sys.argv.index("-L") + 1].split(":")
    assert address == host == "127.0.0.1"
    port = int(port)
    if sys.argv[-1] == "denied":
        print("Permission denied (publickey).", file=sys.stderr)
        sys.exit(255)

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        status, body = 200, b'{"data":[]}'
        if self.path == "/slow/models":
            time.sleep(0.3)
        elif self.path == "/redirect/models":
            status = 302
        elif self.path == "/bad/models":
            body = b"<html>login</html>"
        elif self.path != ("/ssh/models" if ssh else "/custom/v1/models"):
            status = 404
        elif self.headers.get("Authorization") != "Bearer draft-test":
            status = 401
        self.send_response(status)
        if status == 302:
            self.send_header("Location", "/custom/v1/models")
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass

with ThreadingHTTPServer(("127.0.0.1", port), Handler) as server:
    if ssh:
        print(port, file=sys.stderr)
        if sys.argv[-1] == "waiting":
            time.sleep(5)
        print("1", end="")
    else:
        print(server.server_port)
    server.serve_forever()
PY
"""#

@main
@MainActor
struct DraftProbeTests {
    static func wait(until done: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !done() {
            guard Date() < deadline else { throw BackendError.invalid("等待草稿检测超时") }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    static func check(_ success: Bool, _ message: String) throws {
        guard success else { throw BackendError.invalid(message) }
        print("PASS", message)
    }

    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("freeapi-probe-\(UUID())")
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let guardian = root.appendingPathComponent("guardian.sh")
        try Data(fixture.utf8).write(to: guardian)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: guardian.path)

        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/bin/sh")
        server.arguments = [guardian.path]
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

        let probe = DraftProbe()
        defer { probe.cancel() }
        let direct = Backend(transport: .direct, host: "127.0.0.1", port: port, apiPath: "/custom/v1")
        func start(_ path: String, key: String = "draft-test") {
            var candidate = direct
            candidate.apiPath = path
            probe.test(candidate, key: key, guardianPath: guardian.path, excluding: [])
        }
        start(direct.apiPath)
        try wait { !probe.running }
        try check(probe.passed && probe.runtime.bridgeState == .off && probe.runtime.httpStatus == 200,
                  "直连草稿使用输入的路径和测试凭据")
        var different = direct
        different.apiPath = "/other"
        try check(probe.passed(for: direct, key: "draft-test") && !probe.passed(for: different, key: "draft-test")
                  && !probe.passed(for: direct, key: "replaced"), "通过记录仅适用于实测地址和凭据")
        start(direct.apiPath, key: "")
        try wait { !probe.running }
        try check(!probe.passed && probe.runtime.httpStatus == 401, "清空凭据不沿用上一次的密钥")
        start("/bad")
        try wait { !probe.running }
        try check(!probe.passed && probe.runtime.httpStatus == 200, "登录页面不能通过模型列表检测")
        start("/redirect")
        try wait { !probe.running }
        try check(!probe.passed && probe.runtime.httpStatus == 302, "草稿检测拒绝 HTTP 重定向")

        start("/slow")
        probe.cancel()
        try check(!probe.running && probe.runtime == BackendRuntime(), "取消草稿检测清空状态")
        start("/slow")
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        start("/bad")
        try wait { !probe.running }
        let latest = probe.runtime
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        try check(!probe.passed && probe.runtime == latest && latest.httpStatus == 200,
                  "被替换的请求不能回写过期结果")

        var ssh = direct
        ssh.transport = .ssh
        ssh.localPort = 49152
        ssh.sshTarget = "denied"
        func testSSH() {
            probe.test(ssh, key: "draft-test", guardianPath: guardian.path, excluding: [49153])
        }
        testSSH()
        try wait { !probe.running }
        try check(!probe.passed && probe.runtime.errorMessage?.contains("SSH 认证失败") == true,
                  "隧道认证失败保留诊断且不回退到可用的直连地址")

        ssh.apiPath = "/ssh"
        ssh.sshTarget = "ready"
        testSSH()
        try wait { !probe.running }
        let temporaryPort = Int(probe.runtime.log.trimmingCharacters(in: .newlines)) ?? 0
        try check(probe.passed && probe.runtime.bridgeState == .connected && temporaryPort > 49153,
                  "通过临时 SSH 端口测试，避开草稿和已配置的端口")
        var anotherPort = ssh
        anotherPort.localPort = 49153
        try check(probe.passed(for: ssh, key: "draft-test") && !probe.passed(for: anotherPort, key: "draft-test"),
                  "临时 SSH 测试结果绑定预定的正式端口")
        try wait { PortChecker.isAvailable(temporaryPort) }

        ssh.sshTarget = "waiting"
        testSSH()
        try wait { probe.runtime.log.contains("\n") }
        let pendingPort = Int(probe.runtime.log.trimmingCharacters(in: .newlines)) ?? 0
        try check(probe.running && probe.runtime.remoteState == .off && pendingPort > 49153,
                  "SSH 确认转发前不发出 HTTP 请求")
        probe.cancel()
        try wait { PortChecker.isAvailable(pendingPort) }
        try check(probe.runtime == BackendRuntime(), "测试结束和取消均回收临时隧道")
    }
}
