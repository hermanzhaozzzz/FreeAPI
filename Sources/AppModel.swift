import Foundation
import AppKit
import Network
import Combine

final class AppModel: ObservableObject {
    @Published private(set) var configuration: AppConfiguration
    @Published var requestedEditor: UUID?
    @Published var searchText: String = ""
    @Published private(set) var runtimes: [UUID: BackendRuntime] = [:]
    @Published private(set) var apiKeys: [UUID: String] = [:]
    @Published private(set) var legacyKeys: Set<UUID> = []
    private enum KeyAccess: Equatable {
        case loading, authorizing, migrating, ready, authorizationRequired, unavailable(Int32)
    }

    @Published private var keyAccess: [UUID: KeyAccess] = [:]
    private var readTokens: [UUID: UUID] = [:]
    private var pendingKeyChecks: [UUID: Bool] = [:]
    @Published private(set) var recentlyDeleted: Backend?
    private var deletionTask: DispatchWorkItem?
    private var deletedIndex = 0
    private var releasingPorts = Set<Int>()
    @Published private(set) var testingIDs: Set<UUID> = []
    @Published private(set) var toast: String?
    @Published private(set) var startupError: String?
    @Published private(set) var isShuttingDown = false
    @Published private(set) var didMigrate = false
    @Published private(set) var launchAtLoginEnabled = LaunchAtLogin.state != .off
    @Published private(set) var launchAtLoginAwaitingApproval = LaunchAtLogin.state == .awaitingApproval
    @Published private(set) var configLocationWarning: String?
    @Published private(set) var backups: [ConfigBackup] = []

    var onOpenWindow: ((UUID?) -> Void)?

    private var tunnels: [UUID: TunnelController] = [:]
    private var retryTasks: [UUID: DispatchWorkItem] = [:]
    private var retryAttempts: [UUID: Int] = [:]
    private var checks: [UUID: URLSessionDataTask] = [:]
    private var checkTokens: [UUID: UUID] = [:]
    private var checkLogs: [UUID: String] = [:]
    private var toastTask: DispatchWorkItem?
    private var healthTimer: Timer?
    private let monitor = NWPathMonitor()
    private let session: URLSession
    private var started = false
    private var wakeObserver: NSObjectProtocol?
    private var lastPathSatisfied: Bool?
    private var configWatchTimer: Timer?
    private var lastKnownConfigData: Data?
    // Legacy and manually edited files may reuse a credential ID for a different host.
    private var credentialOrigins: [UUID: Backend] = [:]
    private var isApplyingRemoteConfig = false

    private let guardianOverride: String?

    init(guardianOverride: String? = nil) {
        self.guardianOverride = guardianOverride
        session = APIProbeSession.make()

        do {
            let loaded = try ConfigurationStore.load()
            configuration = loaded.configuration.sanitized()
            startupError = nil
            didMigrate = loaded.migrated
            lastKnownConfigData = loaded.data
            if loaded.migrated {
                lastKnownConfigData = (try? ConfigurationStore.save(configuration, condition: .unchanged(loaded.data))) ?? loaded.data
            }
        } catch let error as ConfigurationStoreError {
            configuration = AppConfiguration()
            if case .missing = error {
                startupError = nil
            } else {
                startupError = error.localizedDescription
            }
        } catch {
            configuration = AppConfiguration()
            startupError = error.localizedDescription
        }

        backups = ConfigBackupStore.load()
        for backup in backups.reversed() {
            for row in backup.configuration.backends where credentialOrigins[row.id] == nil {
                credentialOrigins[row.id] = row
            }
        }
        for backend in configuration.backends {
            readKey(for: backend)
            runtimes[backend.id] = BackendRuntime()
        }
        configLocationWarning = ConfigLocation.fallbackWarning
        if backups.isEmpty, !configuration.backends.isEmpty {
            backups = ConfigBackupStore.add(configuration: configuration, summary: "初始配置")
        }
    }

    // All model mutations stay on the main thread. Each mapping has its own
    // read generation so an old dialog cannot publish into a different route.
    func isLoadingKey(_ id: UUID) -> Bool {
        keyAccess[id] == .loading || keyAccess[id] == .authorizing || keyAccess[id] == .migrating
    }

    func needsKeyAuthorization(_ id: UUID) -> Bool { keyAccess[id] == .authorizationRequired }

    var firstKeyReminderID: UUID? {
        guard !isShuttingDown else { return nil }
        return backends.first { $0.enabled && needsKeyAuthorization($0.id) }?.id
    }

    func keyAuthorizationTip(_ id: UUID) -> String? {
        guard needsKeyAuthorization(id) || keyAccess[id] == .authorizing else { return nil }
        return "核对无误后，建议选择「始终允许」（Always Allow）"
    }

    func keyNotice(_ id: UUID) -> String? {
        switch keyAccess[id] {
        case .migrating: return "正在存入 iCloud 钥匙串"
        case .loading: return "正在读取检查用密钥"
        case .authorizing: return "等待系统授权。隧道与其他映射可独立运行。"
        case .authorizationRequired: return "API 检查需要读取钥匙串。请在授权时选择「始终允许」。"
        case .unavailable(let status): return "钥匙串暂时无法读取（\(status)），请解锁后重试。"
        case .ready, nil: return nil
        }
    }

    func authorizeKey(_ id: UUID) {
        guard !isShuttingDown, let backend = backend(id: id), !isLoadingKey(id),
              keyNotice(id) != nil else { return }
        readKey(for: backend, interactive: needsKeyAuthorization(id))
        if backend.enabled { check(backend, manual: false) }
    }

    func migrateLegacyKey(_ id: UUID) {
        guard !isShuttingDown, let original = backend(id: id), keyAccess[id] == .ready,
              legacyKeys.contains(id), let key = apiKeys[id], !key.isEmpty,
              credentialOrigins[id]?.hasSameDestination(as: original) == true else { return }
        let token = UUID()
        readTokens[id] = token
        keyAccess[id] = .migrating
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let imported = KeychainStore.importLegacy(key, account: id.uuidString)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isShuttingDown, self.readTokens[id] == token,
                      let current = self.backend(id: id), current.hasSameDestination(as: original) else { return }
                self.readTokens[id] = nil
                self.keyAccess[id] = .ready
                if imported { self.legacyKeys.remove(id) }
                self.showToast(imported ? "已存入可同步钥匙串，保留本机原件" : "无法存入可同步钥匙串。请核对签名、权限和已有条目。")
                if let manual = self.pendingKeyChecks.removeValue(forKey: id), current.enabled {
                    self.check(current, manual: manual)
                }
            }
        }
    }

    private func readKey(for backend: Backend, interactive: Bool = false) {
        let id = backend.id
        readTokens[id] = nil
        if let known = credentialOrigins[id], !known.hasSameDestination(as: backend) {
            keyAccess[id] = .ready
            apiKeys[id] = nil
            legacyKeys.remove(id)
            return
        }
        credentialOrigins[id] = backend
        let token = UUID()
        readTokens[id] = token
        keyAccess[id] = interactive ? .authorizing : .loading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = KeychainStore.existing(account: id.uuidString, interactive: interactive)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isShuttingDown, self.readTokens[id] == token,
                      let current = self.backend(id: id), current.hasSameDestination(as: backend) else { return }
                self.readTokens[id] = nil
                let previous = self.apiKeys[id]
                self.legacyKeys.remove(id)
                self.apiKeys[id] = nil
                switch result {
                case let .found(value, legacy):
                    self.apiKeys[id] = value
                    if legacy { self.legacyKeys.insert(id) }
                    self.keyAccess[id] = .ready
                case .missing: self.keyAccess[id] = .ready
                case .authorizationRequired: self.keyAccess[id] = .authorizationRequired
                case .unavailable(let code): self.keyAccess[id] = .unavailable(code)
                }
                let waiting = self.pendingKeyChecks.removeValue(forKey: id)
                let refresh = self.started && (previous != self.apiKeys[id] || self.keyAccess[id] != .ready)
                if current.enabled && (waiting != nil || refresh) {
                    self.cancelCheck(id)
                    self.check(current, manual: waiting ?? false)
                }
            }
        }
    }

    private func awaitKey(_ backend: Backend, manual: Bool) -> Bool {
        let id = backend.id
        guard keyAccess[id] != .ready else { return false }
        if keyAccess[id] == .migrating { return false }
        let waiting = isLoadingKey(id)
        if waiting { pendingKeyChecks[id] = manual || pendingKeyChecks[id] == true }
        let message = keyNotice(id) ?? "尚未读取密钥"
        mutateRuntime(id) { runtime in
            runtime.state = waiting ? .connecting : .degraded
            runtime.remoteState = runtime.state
            runtime.remoteText = waiting ? "等待读取密钥" : "待验证"
            runtime.httpStatus = nil
            runtime.latency = nil
            runtime.errorMessage = waiting ? nil : message
        }
        if manual { showToast(message) }
        return true
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        startNetworkMonitor()
        startHealthTimer()
        startConfigWatcher()
        observeWake()
        for backend in configuration.backends where backend.enabled {
            startBackend(backend.id)
        }
        if let warning = configLocationWarning {
            showToast(warning)
        }
    }

    func shutdown() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        readTokens.removeAll()
        pendingKeyChecks.removeAll()
        healthTimer?.invalidate()
        healthTimer = nil
        configWatchTimer?.invalidate()
        configWatchTimer = nil
        monitor.cancel()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        finishDeletion()
        for work in retryTasks.values { work.cancel() }
        for task in checks.values { task.cancel() }
        session.invalidateAndCancel()
        for tunnel in tunnels.values { tunnel.stop() }
        tunnels.removeAll()
    }

    private func startHealthTimer() {
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            self?.checkEnabledBackends()
        }
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
    }

    private func startNetworkMonitor() {
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                let satisfied = path.status == .satisfied
                let previous = self.lastPathSatisfied
                self.lastPathSatisfied = satisfied
                if previous == false && satisfied {
                    self.scheduleRecovery(after: 1)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "freeapi.network"))
    }

    private func observeWake() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleRecovery(after: 2)
        }
    }

    private func scheduleRecovery(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            for backend in self.configuration.backends where backend.enabled {
                if backend.transport == .ssh, self.tunnels[backend.id] == nil {
                    self.cancelRetry(backend.id)
                    self.startBackend(backend.id)
                } else {
                    self.check(backend, manual: false)
                }
            }
        }
    }

    // MARK: - Reading state

    var backends: [Backend] { configuration.backends }
    var enabledCount: Int { configuration.backends.filter(\.enabled).count }
    var filteredBackends: [Backend] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return configuration.backends }
        return configuration.backends.filter {
            [$0.name, $0.host, $0.endpoint, $0.sshTarget].joined(separator: " ").lowercased().contains(query)
        }
    }

    func backend(id: UUID) -> Backend? { configuration.backend(id: id) }

    func runtime(for id: UUID) -> BackendRuntime { runtimes[id] ?? BackendRuntime() }

    func state(for backend: Backend) -> ConnectionState {
        guard backend.enabled else { return .off }
        let current = runtimes[backend.id]?.state ?? .off
        return current == .off ? .connecting : current
    }

    func latencyText(for backend: Backend) -> String {
        guard backend.enabled else { return "—" }
        switch state(for: backend) {
        case .connecting: return "连接中"
        case .error: return "失败"
        default:
            if let latency = runtimes[backend.id]?.latency { return "\(latency) ms" }
            return "—"
        }
    }

    func httpText(for backend: Backend) -> String {
        guard let status = runtimes[backend.id]?.httpStatus else { return "—" }
        return "HTTP \(status)"
    }

    func lastCheckedText(for backend: Backend) -> String {
        relativeTime(runtimes[backend.id]?.lastChecked)
    }

    func errorText(for backend: Backend) -> String? {
        runtimes[backend.id]?.errorMessage
    }

    func log(for backend: Backend) -> String {
        runtimes[backend.id]?.log ?? ""
    }

    func relativeTime(_ date: Date?) -> String {
        guard let date else { return "未检查" }
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        if seconds < 5 { return "刚刚" }
        if seconds < 60 { return "\(seconds) 秒前" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) 分钟前" }
        let hours = minutes / 60
        return "\(hours) 小时前"
    }

    func sshCommand(for backend: Backend) -> String { backend.sshCommand }

    func apiKey(for id: UUID) -> String { apiKeys[id] ?? "" }

    func isTesting(_ id: UUID) -> Bool { testingIDs.contains(id) }

    func openMainWindow(select id: UUID? = nil) {
        if id == nil { searchText = "" }
        onOpenWindow?(id)
    }

    // MARK: - Explicit edits

    private var davPort: Int? { WebDAVMonitor().available ? WebDAVMonitor.port : nil }

    var reservedPorts: Set<Int> {
        var ports = Set(backends.filter { $0.transport == .ssh }.compactMap(\.localPort))
        if let davPort { ports.insert(davPort) }
        return ports.union(releasingPorts)
    }

    func validateMapping(_ candidate: Backend, original: Backend?) throws -> Backend {
        let tunnel = tunnels[candidate.id]
        let owns = tunnel?.isRunning == true && tunnel?.isForwarding == true
            && tunnel?.backend.localPort == candidate.localPort
        return try configuration.validatedMapping(candidate, original: original, webDAVPort: davPort, ownsPort: owns)
    }

    func saveMapping(_ candidate: Backend, key: String, original: Backend?) throws {
        try requireReadableConfig()
        let checked = try validateMapping(candidate, original: original)
        if original != nil, let notice = keyNotice(checked.id) {
            throw BackendError.invalid(notice)
        }
        let priorKey = apiKey(for: checked.id)
        if let original, original.enabled != checked.enabled {
            throw BackendError.invalid("映射状态已改变，请重新打开编辑页")
        }
        let commit = MappingCommit(current: configuration, candidate: checked, key: key, oldKey: priorKey)
        let expected = lastKnownConfigData
        let data = try commit.publish(
            writeCredential: { KeychainStore.write(key, account: $0.uuidString) },
            discardStaged: { KeychainStore.delete(account: $0.uuidString) },
            persist: { try ConfigurationStore.save($0, condition: .unchanged(expected)) }
        )
        let summary = commit.retiredAccount == nil ? nil : "更新「\(checked.name)」的连接或凭据"
        accept(commit.configuration, data: data, summary: summary, confirmed: (commit.saved.id, key))
        searchText = ""
        if let retired = commit.retiredAccount, !priorKey.isEmpty,
           !KeychainStore.delete(account: retired.uuidString) {
            showToast("映射已更新，但未能移除旧钥匙串条目")
        } else {
            showToast(original == nil ? "已添加「\(checked.name)」" : "已保存「\(checked.name)」")
        }
    }

    private func accept(_ next: AppConfiguration, data: Data, summary: String? = nil,
                        confirmed: (UUID, String)? = nil) {
        let description = summary ?? ConfigurationDiff.summary(from: configuration, to: next)
        lastKnownConfigData = data
        backups = ConfigBackupStore.add(configuration: next, summary: description)
        applyLoadedConfiguration(next, confirmed: confirmed, refreshKeys: false)
    }

    private func requireReadableConfig() throws {
        guard startupError == nil else {
            throw BackendError.invalid("现有配置无法读取，已阻止覆盖。请先在设置中重新载入配置。")
        }
    }

    private func commit(_ next: AppConfiguration, summary: String? = nil) throws {
        try requireReadableConfig()
        let data = try ConfigurationStore.save(next, condition: .unchanged(lastKnownConfigData))
        accept(next, data: data, summary: summary)
    }

    func refreshLaunchAtLogin() {
        let state = LaunchAtLogin.state
        launchAtLoginEnabled = state != .off
        launchAtLoginAwaitingApproval = state == .awaitingApproval
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLogin.setEnabled(enabled)
            refreshLaunchAtLogin()
            if launchAtLoginAwaitingApproval {
                showToast("已在系统设置中登记登录项，请允许后生效")
            } else {
                showToast(enabled ? "已设置登录时启动" : "已关闭登录时启动")
            }
        } catch {
            refreshLaunchAtLogin()
            showToast("设置登录时启动失败：\(error.localizedDescription)")
        }
    }

    func openLoginItemsSettings() {
        LaunchAtLogin.openSystemSettings()
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let i = configuration.index(id: id), backends[i].enabled != enabled else { return }
        do {
            var next = configuration
            if enabled { next.backends[i] = try validateMapping(backends[i], original: backends[i]) }
            next.backends[i].enabled = enabled
            try commit(next)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func deleteBackend(_ backend: Backend) {
        guard keyAccess[backend.id] != .migrating else { showToast("请等待密钥保存完成"); return }
        guard backend == configuration.backend(id: backend.id),
              let index = configuration.index(id: backend.id) else {
            showToast("映射已更改，请重新确认")
            return
        }
        do {
            var next = configuration
            next.backends.remove(at: index)
            try commit(next)
            finishDeletion()
            deletedIndex = index
            recentlyDeleted = backend
            let work = DispatchWorkItem { [weak self] in self?.finishDeletion() }
            deletionTask = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func undoDeletion() {
        guard let removed = recentlyDeleted else { return }
        do {
            var next = configuration
            _ = try configuration.validatedMapping(removed, original: nil, webDAVPort: davPort,
                                                  ownsPort: false, available: { _ in true })
            next.backends.insert(removed, at: min(deletedIndex, backends.count))
            try commit(next, summary: "撤销删除「\(removed.name)」")
            finishDeletion()
            showToast("已恢复「\(removed.name)」")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func finishDeletion() {
        deletionTask?.cancel()
        deletionTask = nil
        guard let removed = recentlyDeleted else { return }
        recentlyDeleted = nil
        guard configuration.backend(id: removed.id) == nil,
              ConfigurationStore.currentData() == lastKnownConfigData else { return }
        if !KeychainStore.delete(account: removed.id.uuidString) {
            showToast("已移除映射，旧钥匙串条目未能清除")
        }
    }

    func testConnection(_ id: UUID) {
        guard let backend = configuration.backend(id: id), backend.enabled else { return }
        do {
            _ = try backend.validated()
        } catch {
            showToast(error.localizedDescription)
            return
        }
        check(backend, manual: true)
    }

    func retryConnection(_ id: UUID) {
        guard configuration.backend(id: id)?.enabled == true else {
            showToast("请先启用服务")
            return
        }
        restartBackend(id)
    }

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    // MARK: - Configuration location

    var configLocationLabel: String { ConfigLocation.displayName }
    var isUsingICloudConfig: Bool { ConfigLocation.isUsingICloud }
    var isUsingLocalConfig: Bool { ConfigLocation.isUsingLocal }

    func useICloudLocation() {
        switchConfigLocation(loadExisting: true) { try ConfigLocation.useICloud() }
    }

    func useLocalLocation() {
        switchConfigLocation(loadExisting: true) { ConfigLocation.useLocal() }
    }

    func chooseConfigFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "使用此文件夹"
        panel.message = "选择保存 FreeAPI 配置的文件夹。选择 iCloud Drive 中的文件夹可多端同步。"
        panel.directoryURL = ConfigLocation.activeDirectory
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        switchConfigLocation(loadExisting: true) { try ConfigLocation.setCustomFolder(url) }
    }

    func reloadConfiguration() {
        do {
            let loaded = try ConfigurationStore.load()
            applyLoadedConfiguration(loaded.configuration)
            lastKnownConfigData = loaded.data
            if loaded.migrated { saveNow() }
            showToast("已重新载入配置")
        } catch {
            showToast("重新载入失败：\(error.localizedDescription)")
        }
    }

    private func switchConfigLocation(loadExisting: Bool, _ action: () throws -> Void) {
        let snapshot = ConfigLocation.snapshot()
        do {
            try action()
        } catch {
            ConfigLocation.restore(snapshot)
            showToast(error.localizedDescription)
            return
        }

        let target = ConfigurationStore.fileURL
        if loadExisting, FileManager.default.fileExists(atPath: target.path) {
            do {
                let loaded = try ConfigurationStore.load()
                applyLoadedConfiguration(loaded.configuration)
                lastKnownConfigData = loaded.data
                if loaded.migrated { saveNow() }
                showToast("已载入 \(ConfigLocation.displayName) 的配置")
            } catch {
                ConfigLocation.restore(snapshot)
                showToast("载入失败：\(error.localizedDescription)")
            }
        } else {
            do {
                try requireReadableConfig()
                try persistNow(switchingLocation: true)
                showToast("配置已保存到 \(ConfigLocation.displayName)，之后会实时同步")
            } catch {
                ConfigLocation.restore(snapshot)
                showToast("保存失败：\(error.localizedDescription)")
            }
        }
    }

    private func applyLoadedConfiguration(_ loaded: AppConfiguration, confirmed: (UUID, String)? = nil,
                                          refreshKeys: Bool = true) {
        startupError = nil
        isApplyingRemoteConfig = true
        defer { isApplyingRemoteConfig = false }

        let previous = configuration
        let sanitized = loaded.sanitized()
        var retained = Set<UUID>()
        for backend in previous.backends {
            let updated = sanitized.backend(id: backend.id)
            // A credential rotation changes the config ID. Match the existing forwarding
            // socket by its exact SSH parameters and move its callbacks, not its health result.
            if updated == nil, backend.transport == .ssh,
               let tunnel = tunnels[backend.id], tunnel.isRunning,
               let replacement = sanitized.backends.first(where: {
                   $0.enabled && $0.isReady && previous.backend(id: $0.id) == nil && $0.hasSameTunnel(as: backend)
               }) {
                tunnels[backend.id] = nil
                cancelCheck(backend.id)
                cancelRetry(backend.id)
                retryAttempts[backend.id] = nil
                attach(tunnel, to: replacement.id)
                retained.insert(replacement.id)
            } else if updated?.enabled != true || updated?.hasSameTunnel(as: backend) != true {
                stopBackend(backend.id)
            } else if updated?.hasSameConnection(as: backend) != true {
                cancelCheck(backend.id)
            }
        }
        configuration = sanitized
        let ids = Set(sanitized.backends.map(\.id))
        legacyKeys.formIntersection(ids)
        let oldKeys = apiKeys
        keyAccess = keyAccess.filter { ids.contains($0.key) }
        readTokens = readTokens.filter { ids.contains($0.key) }
        pendingKeyChecks = pendingKeyChecks.filter { ids.contains($0.key) }
        var lookups: [Backend] = []
        var newRuntimes: [UUID: BackendRuntime] = [:]
        var newKeys: [UUID: String] = [:]
        for backend in sanitized.backends {
            if let old = previous.backend(id: backend.id), old.hasSameConnection(as: backend) {
                newRuntimes[backend.id] = runtime(for: backend.id)
            } else {
                newRuntimes[backend.id] = BackendRuntime()
            }
            let id = backend.id
            let sameDestination = previous.backend(id: id)?.hasSameDestination(as: backend) == true
            if let confirmed, confirmed.0 == id {
                if credentialOrigins[id] == nil { credentialOrigins[id] = backend }
                readTokens[id] = nil
                pendingKeyChecks[id] = nil
                keyAccess[id] = .ready
                if !confirmed.1.isEmpty { newKeys[id] = confirmed.1 }
                if oldKeys[id] != confirmed.1 { legacyKeys.remove(id) }
            } else if sameDestination {
                newKeys[id] = oldKeys[id]
                if refreshKeys && keyAccess[id] != .authorizing && keyAccess[id] != .migrating {
                    if checkTokens[id] != nil { pendingKeyChecks[id] = testingIDs.contains(id) }
                    if keyAccess[id] != .ready && backend.enabled { pendingKeyChecks[id] = false }
                    cancelCheck(id)
                    lookups.append(backend)
                }
            } else {
                legacyKeys.remove(id)
                pendingKeyChecks[id] = nil
                lookups.append(backend)
            }
        }
        runtimes = newRuntimes
        apiKeys = newKeys
        for backend in lookups { readKey(for: backend) }

        for backend in sanitized.backends where backend.enabled {
            if retained.contains(backend.id) {
                mutateRuntime(backend.id) { $0.beginConnection(viaSSH: true) }
                if tunnels[backend.id]?.isForwarding == true {
                    mutateRuntime(backend.id) { $0.forwardingReady() }
                    check(backend, manual: false)
                }
            } else if let old = previous.backend(id: backend.id), old.enabled, old.hasSameTunnel(as: backend) {
                if !old.hasSameConnection(as: backend) || oldKeys[backend.id] != newKeys[backend.id] {
                    cancelCheck(backend.id)
                    check(backend, manual: false)
                }
            } else {
                startBackend(backend.id)
            }
        }
    }

    private func startConfigWatcher() {
        let timer = Timer(timeInterval: 8, repeats: true) { [weak self] _ in
            self?.pollConfigFile()
        }
        RunLoop.main.add(timer, forMode: .common)
        configWatchTimer = timer
    }

    private func pollConfigFile() {
        guard !isShuttingDown, !isApplyingRemoteConfig else { return }
        let known = lastKnownConfigData
        DispatchQueue.global(qos: .utility).async {
            guard let data = ConfigurationStore.currentData(),
                  data != known,
                  let decoded = try? ConfigurationStore.decode(data) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      !self.isShuttingDown,
                      self.lastKnownConfigData == known, ConfigurationStore.currentData() == data,
                      !self.isApplyingRemoteConfig,
                      data != self.lastKnownConfigData else { return }
                self.applyLoadedConfiguration(decoded)
                self.lastKnownConfigData = data
                self.showToast("已载入同步文件夹中的新配置")
            }
        }
    }

    private func persistNow(switchingLocation: Bool = false) throws {
        let sanitized = configuration.sanitized()
        configuration = sanitized

        let previousData = ConfigurationStore.currentData()
        let previousConfiguration = previousData.flatMap { try? ConfigurationStore.decode($0) }
        if previousConfiguration == sanitized {
            lastKnownConfigData = previousData
            return
        }

        let summary = ConfigurationDiff.summary(from: previousConfiguration, to: sanitized)
        let data = try ConfigurationStore.save(sanitized, condition: .unchanged(switchingLocation ? previousData : lastKnownConfigData))
        backups = ConfigBackupStore.add(configuration: sanitized, summary: summary)
        lastKnownConfigData = data
    }

    func saveNow() {
        do {
            try persistNow()
        } catch {
            showToast("保存失败：\(error.localizedDescription)")
        }
    }

    var lastBackupText: String {
        backups.first.map { backupTimeText($0.createdAt) } ?? "暂无"
    }

    func backupTimeText(_ date: Date) -> String {
        Self.backupDateFormatter.string(from: date)
    }

    func restoreBackup(_ backup: ConfigBackup) {
        do {
            try commit(backup.configuration.sanitized(), summary: "恢复到 \(backupTimeText(backup.createdAt)) 的配置")
            showToast("已恢复到 \(backupTimeText(backup.createdAt)) 的配置")
        } catch {
            showToast("恢复保存失败：\(error.localizedDescription)")
        }
    }

    private static let backupDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    // MARK: - Tunnel lifecycle

    var guardianPath: String {
        if let guardianOverride { return guardianOverride }
        if let path = Bundle.main.path(forResource: "guardian", ofType: "sh") { return path }
        return URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
            .appendingPathComponent("guardian.sh")
            .path
    }

    private func startBackend(_ id: UUID) {
        guard !isShuttingDown, let backend = configuration.backend(id: id), backend.enabled else { return }
        let validated: Backend
        do {
            validated = try backend.validated()
        } catch {
            mutateRuntime(id) { runtime in
                runtime.state = .error
                runtime.errorMessage = error.localizedDescription
            }
            return
        }
        if let index = configuration.index(id: id), validated != configuration.backends[index] {
            configuration.backends[index] = validated
        }

        if backend.transport == .direct {
            mutateRuntime(id) { if $0.state == .off { $0.beginConnection(viaSSH: false) } }
            check(validated, manual: false)
            return
        }

        if let port = validated.localPort, releasingPorts.contains(port) { return }
        if let existing = tunnels[id] {
            if existing.isRunning { return }
            tunnels[id] = nil
            existing.stop { [weak self] in self?.startBackend(id) }
            return
        }

        if tunnels.values.contains(where: { $0.backend.localPort == validated.localPort && $0.isRunning }) {
            mutateRuntime(id) { $0.recordStartFailure("该端口正在用于另一个 FreeAPI 隧道", local: true) }
            scheduleRetry(id)
            return
        }
        let controller = TunnelController(
            backend: validated,
            ownerPID: ProcessInfo.processInfo.processIdentifier,
            guardianPath: guardianPath
        )
        attach(controller, to: id)
        mutateRuntime(id) { runtime in
            runtime.beginConnection(viaSSH: true)
            runtime.log = ""
        }
        do {
            try controller.start()
            cancelRetry(id)
        } catch {
            tunnels[id] = nil
            mutateRuntime(id) { runtime in
                if case TunnelError.portUnavailable = error {
                    runtime.recordStartFailure(error.localizedDescription, local: true)
                } else {
                    runtime.recordStartFailure(error.localizedDescription, local: false)
                }
            }
            scheduleRetry(id)
        }
    }

    private func attach(_ controller: TunnelController, to id: UUID) {
        controller.onLog = { [weak self, weak controller] text in
            guard let self, let controller, self.tunnels[id] === controller else { return }
            self.appendLog(id: id, text: text)
        }
        controller.onReady = { [weak self, weak controller] in
            guard let self, let controller, self.tunnels[id] === controller,
                  let current = self.backend(id: id), current.enabled,
                  controller.backend.hasSameTunnel(as: current) else { return }
            self.mutateRuntime(id) { $0.forwardingReady() }
            self.check(current, manual: false)
        }
        controller.onExit = { [weak self, weak controller] status in
            guard let self, let controller, self.tunnels[id] === controller else { return }
            self.handleTunnelExit(id: id, status: status)
        }
        tunnels[id] = controller
    }

    private func restartBackend(_ id: UUID) {
        guard !isShuttingDown, let backend = configuration.backend(id: id), backend.enabled else { return }
        retryAttempts[id] = nil
        cancelRetry(id)
        cancelCheck(id)
        mutateRuntime(id) { $0.beginConnection(viaSSH: backend.transport == .ssh) }
        if let tunnel = tunnels[id] {
            tunnels[id] = nil
            tunnel.stop { [weak self] in self?.startBackend(id) }
        } else {
            startBackend(id)
        }
    }

    private func stopBackend(_ id: UUID) {
        pendingKeyChecks[id] = nil
        cancelRetry(id)
        retryAttempts[id] = nil
        cancelCheck(id)
        if let tunnel = tunnels[id] {
            tunnels[id] = nil
            if let port = tunnel.backend.localPort {
                releasingPorts.insert(port)
                tunnel.stop { [weak self] in
                    guard let self else { return }
                    self.releasingPorts.remove(port)
                    if let next = self.backends.first(where: { $0.enabled && $0.transport == .ssh && $0.localPort == port }) {
                        self.startBackend(next.id)
                    }
                }
            } else { tunnel.stop() }
        }
        runtimes[id] = BackendRuntime()
    }

    private func handleTunnelExit(id: UUID, status: Int32) {
        guard !isShuttingDown,
              let backend = configuration.backend(id: id),
              backend.enabled else { return }
        tunnels[id] = nil
        cancelCheck(id)
        mutateRuntime(id) { runtime in
            runtime.recordTunnelExit(status: status, log: runtime.log)
        }
        scheduleRetry(id)
    }

    private func scheduleRetry(_ id: UUID) {
        guard !isShuttingDown,
              let backend = configuration.backend(id: id),
              backend.enabled, backend.transport == .ssh else { return }
        cancelRetry(id)
        let attempt = min((retryAttempts[id] ?? 0) + 1, 5)
        retryAttempts[id] = attempt
        let delay = BackendRuntime.retryDelay(attempt: attempt)
        mutateRuntime(id) { runtime in
            let base = (runtime.errorMessage ?? "连接已断开")
                .replacingOccurrences(of: #"，\d+ 秒后重试"#, with: "", options: .regularExpression)
            runtime.state = .error
            runtime.errorMessage = "\(base)，\(Int(delay)) 秒后重试"
        }
        let work = DispatchWorkItem { [weak self] in
            self?.retryTasks[id] = nil
            self?.startBackend(id)
        }
        retryTasks[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelRetry(_ id: UUID) {
        retryTasks[id]?.cancel()
        retryTasks[id] = nil
    }

    // MARK: - Health checks

    private func cancelCheck(_ id: UUID) {
        checkTokens[id] = nil
        checkLogs[id] = nil
        checks.removeValue(forKey: id)?.cancel()
        testingIDs.remove(id)
    }

    private func checkEnabledBackends() {
        guard !isShuttingDown else { return }
        for backend in configuration.backends where backend.enabled {
            check(backend, manual: false)
        }
    }

    private func check(_ backend: Backend, manual: Bool) {
        guard !isShuttingDown, backend.enabled, backend.isReady else { return }
        if backend.transport == .ssh {
            guard let tunnel = tunnels[backend.id], tunnel.isRunning, tunnel.isForwarding,
                  tunnel.backend.hasSameTunnel(as: backend) else {
                if manual { showToast("SSH 隧道尚未连接") }
                return
            }
        }
        if awaitKey(backend, manual: manual) { return }
        if !manual, checkTokens[backend.id] != nil { return }
        cancelCheck(backend.id)
        if manual { testingIDs.insert(backend.id) }
        if backend.enabled, runtime(for: backend.id).state == .off {
            mutateRuntime(backend.id) { runtime in
                runtime.beginConnection(viaSSH: backend.transport == .ssh)
                if backend.transport == .ssh { runtime.forwardingReady() }
            }
        }

        guard let url = URL(string: backend.healthURL) else {
            if manual {
                testingIDs.remove(backend.id)
                showToast("地址格式不正确")
            }
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let key = apiKeys[backend.id] ?? ""
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        let token = UUID()
        checkTokens[backend.id] = token
        if backend.transport == .ssh { checkLogs[backend.id] = "" }
        let startedAt = ProcessInfo.processInfo.systemUptime
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            let validList = BackendRuntime.isModelList(data)
            DispatchQueue.main.async {
                guard let self, self.checkTokens[backend.id] == token else { return }
                self.checkTokens[backend.id] = nil
                let log = self.checkLogs.removeValue(forKey: backend.id) ?? ""
                self.checks[backend.id] = nil
                if manual { self.testingIDs.remove(backend.id) }
                let errorCode = (error as? URLError)?.code
                guard errorCode != .cancelled, !self.isShuttingDown,
                      let current = self.backend(id: backend.id), current.hasSameConnection(as: backend) else { return }
                let milliseconds = max(1, Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))
                let viaSSH = current.transport == .ssh

                if let http = response as? HTTPURLResponse, error == nil {
                    self.mutateRuntime(backend.id) { runtime in
                        runtime.recordHTTP(http.statusCode, latency: milliseconds, viaSSH: viaSSH, validList: validList)
                        if !current.enabled { runtime.state = .off }
                    }
                    if current.enabled { self.retryAttempts[backend.id] = nil }
                    if manual {
                        self.showToast(
                            self.runtime(for: backend.id).errorMessage
                                ?? "连接正常 · HTTP \(http.statusCode) · \(milliseconds) ms"
                        )
                    }
                } else if viaSSH, errorCode == .cannotConnectToHost,
                          let port = current.localPort, PortChecker.isAvailable(port) {
                    let message = "本地端口 \(port) 没有监听，请重新连接"
                    self.mutateRuntime(backend.id) { $0.recordStartFailure(message, local: true) }
                    if manual { self.showToast(message) }
                } else {
                    let forwardingFailure = BackendRuntime.forwardingFailure(in: log)
                    let prohibited = BackendRuntime.forwardingProhibited(in: log)
                    let message = forwardingFailure ?? (errorCode == .timedOut
                        ? "/models 检查超时" : (error?.localizedDescription ?? "无法连接"))
                    self.mutateRuntime(backend.id) { runtime in
                        runtime.recordFailure(message, viaSSH: viaSSH, upstreamFailure: forwardingFailure != nil && !prohibited)
                        if prohibited {
                            runtime.bridgeState = .error
                            runtime.bridgeText = "转发受限"
                            runtime.state = .error
                        }
                        if !current.enabled { runtime.state = .off }
                    }
                    if manual { self.showToast("测试失败：\(message)") }
                }
            }
        }
        checks[backend.id] = task
        task.resume()
    }

    private func appendLog(id: UUID, text: String) {
        if let active = checkLogs[id] {
            checkLogs[id] = String((active + text).suffix(4096))
        }
        mutateRuntime(id) { runtime in
            runtime.log = String((runtime.log + text).suffix(6000))
        }
    }

    private func mutateRuntime(_ id: UUID, _ body: (inout BackendRuntime) -> Void) {
        var all = runtimes
        var runtime = all[id] ?? BackendRuntime()
        body(&runtime)
        all[id] = runtime
        runtimes = all
    }
}
