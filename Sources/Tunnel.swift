import Foundation
import Darwin

enum TunnelError: LocalizedError {
    case guardianMissing
    case portUnavailable(Int)
    case failedToStart(String)

    var errorDescription: String? {
        switch self {
        case .guardianMissing: return "找不到 guardian.sh，应用包不完整"
        case .portUnavailable(let port): return "本地端口 \(port) 不可用，请检查占用情况或更换端口"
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
    private var logSource: DispatchSourceRead?
    private var readyPipe: Pipe?
    private(set) var isForwarding = false
    private var generation = 0
    private let stopLock = NSLock()
    private var stopNotified = false

    var onLog: ((String) -> Void)?
    var onReady: (() -> Void)?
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
        guard PortChecker.isAvailable(localPort) else { throw TunnelError.portUnavailable(localPort) }

        generation += 1
        let token = generation
        stopLock.lock()
        stopNotified = false
        stopLock.unlock()

        let output = Pipe()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        let options = Backend.sshOptions + ["PermitLocalCommand=yes", "LocalCommand=printf 1"]
        child.arguments = [guardianPath, String(ownerPID), "/usr/bin/ssh", "-NT"]
            + options.flatMap { ["-o", $0] } + ["-L", backend.forwardingArgument, backend.sshTarget]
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
                guard let self, self.generation == token, self.isRunning else { return }
                self.isForwarding = true
                self.onReady?()
            }
        }

        // Serialize log reads and exit handling so a fast SSH failure retains its last diagnostic.
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
            ready.fileHandleForReading.readabilityHandler = nil
            throw TunnelError.failedToStart("无法读取 SSH 诊断信息")
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, self.generation == token else { return }
            self.readLog()
        }
        source.setCancelHandler { try? output.fileHandleForReading.close() }
        logSource = source
        source.resume()

        child.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.isForwarding = false
                self.readyPipe?.fileHandleForReading.readabilityHandler = nil
                self.readyPipe = nil
                self.readLog()
                self.logSource?.cancel()
                self.logSource = nil
                self.process = nil
                self.pipe = nil
                self.onExit?(status)
            }
        }

        do {
            try child.run()
        } catch {
            ready.fileHandleForReading.readabilityHandler = nil
            source.cancel()
            logSource = nil
            throw TunnelError.failedToStart(error.localizedDescription)
        }
        process = child
        pipe = output
        readyPipe = ready
    }

    private func readLog() {
        guard logSource?.isCancelled == false, let fd = pipe?.fileHandleForReading.fileDescriptor else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<8 {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if count == 0 { logSource?.cancel() }
            guard count > 0 else { return }
            onLog?(String(decoding: buffer.prefix(count), as: UTF8.self))
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        generation += 1
        isForwarding = false
        readyPipe?.fileHandleForReading.readabilityHandler = nil
        readyPipe = nil
        logSource?.cancel()
        logSource = nil
        guard let child = process, child.isRunning else {
            notifyStopped(completion)
            return
        }

        child.terminationHandler = { [weak self] _ in
            self?.notifyStopped(completion)
        }
        child.terminate()

        // The app removes this controller before stopping it. Keep it alive until completion is guaranteed.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [self] in
            if child.isRunning {
                kill(child.processIdentifier, SIGKILL)
            }
            notifyStopped(completion)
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
