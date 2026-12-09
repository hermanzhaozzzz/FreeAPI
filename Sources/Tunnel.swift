import Foundation
import Darwin

enum TunnelError: LocalizedError {
    case guardianMissing
    case failedToStart(String)

    var errorDescription: String? {
        switch self {
        case .guardianMissing: return "找不到 guardian.sh，应用包不完整"
        case .failedToStart(let message): return "SSH 启动失败：\(message)"
        }
    }
}

final class TunnelController {
    private(set) var backend: Backend
    let ownerPID: pid_t
    let guardianPath: String

    private var process: Process?
    private var pipe: Pipe?
    private var readyPipe: Pipe?
    private(set) var isForwarding = false
    private var generation = 0
    private let stopLock = NSLock()
    private var stopNotified = false

    var onLog: ((String) -> Void)?
    var onExit: ((Int32) -> Void)?
    var isRunning: Bool { process?.isRunning == true }

    init(backend: Backend, ownerPID: pid_t, guardianPath: String) {
        self.backend = backend
        self.ownerPID = ownerPID
        self.guardianPath = guardianPath
    }

    func start() throws {
        guard backend.transport == .ssh, let localPort = backend.localPort else {
            throw TunnelError.failedToStart("SSH 后端缺少本地端口")
        }
        guard !backend.sshTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TunnelError.failedToStart("SSH 目标为空")
        }
        guard FileManager.default.isExecutableFile(atPath: guardianPath) else {
            throw TunnelError.guardianMissing
        }

        generation += 1
        let token = generation
        stopLock.lock()
        stopNotified = false
        stopLock.unlock()

        let output = Pipe()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        var arguments = [guardianPath, String(ownerPID)]
        if !PortChecker.isAvailable(localPort) {
            guard let executable = Bundle.main.executableURL else {
                throw TunnelError.failedToStart("找不到 FreeAPI 端口接管程序")
            }
            arguments += ["--claim-port", String(localPort), executable.path]
        }
        child.arguments = arguments + [
            "/usr/bin/ssh", "-NT",
            "-o", "RemoteCommand=none",
            "-o", "RequestTTY=no",
            "-o", "BatchMode=yes",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "PermitLocalCommand=yes",
            "-o", "LocalCommand=printf 1",
            "-o", "ServerAliveInterval=10",
            "-o", "ServerAliveCountMax=9",
            "-o", "ConnectTimeout=10",
            "-o", "ConnectionAttempts=1",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "StrictHostKeyChecking=yes",
            "-L", backend.forwardingArgument,
            backend.sshTarget
        ]
        child.standardInput = FileHandle.nullDevice
        let ready = Pipe()
        child.standardOutput = ready
        child.standardError = output

        // LocalCommand runs after SSH has set up the local forwarding socket.
        ready.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            handle.readabilityHandler = nil
            guard data.first == 0x31 else { return }
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.isForwarding = true
            }
        }

        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async { self?.onLog?(text) }
        }

        child.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.isForwarding = false
                self.readyPipe?.fileHandleForReading.readabilityHandler = nil
                self.readyPipe = nil
                self.pipe?.fileHandleForReading.readabilityHandler = nil
                self.process = nil
                self.pipe = nil
                self.onExit?(status)
            }
        }

        do {
            try child.run()
        } catch {
            ready.fileHandleForReading.readabilityHandler = nil
            output.fileHandleForReading.readabilityHandler = nil
            throw TunnelError.failedToStart(error.localizedDescription)
        }
        process = child
        pipe = output
        readyPipe = ready
    }

    func stop(completion: (() -> Void)? = nil) {
        generation += 1
        isForwarding = false
        readyPipe?.fileHandleForReading.readabilityHandler = nil
        readyPipe = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        guard let child = process else {
            notifyStopped(completion)
            return
        }

        child.terminationHandler = { [weak self] _ in
            self?.notifyStopped(completion)
        }
        child.terminate()

        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [weak self] in
            if child.isRunning {
                kill(child.processIdentifier, SIGKILL)
            }
            self?.notifyStopped(completion)
        }
    }

    private func notifyStopped(_ completion: (() -> Void)?) {
        stopLock.lock()
        if stopNotified {
            stopLock.unlock()
            return
        }
        stopNotified = true
        stopLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.process = nil
            self?.pipe = nil
            completion?()
        }
    }
}
