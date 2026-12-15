import SwiftUI

struct MappingSummary {
    let states: [ConnectionState]

    init(model: AppModel, webDAV: WebDAVMonitor) {
        states = model.backends.map { model.state(for: $0) } + (webDAV.available ? [webDAV.runtime.state] : [])
    }

    var state: ConnectionState {
        for status in [ConnectionState.error, .degraded, .connecting, .connected] where states.contains(status) {
            return status
        }
        return .off
    }

    var caption: String {
        guard !states.isEmpty else { return "还没有映射" }
        let count = states.filter { $0 == .connected }.count
        let disabled = states.filter { $0 == .off }.count
        let problems = states.filter { $0 == .error || $0 == .degraded }.count
        var parts = ["\(count) 条可用"]
        if problems > 0 { parts.append("\(problems) 条异常") }
        if states.contains(.connecting) { parts.append("检查中") }
        if disabled > 0 { parts.append("\(disabled) 条未启用") }
        return parts.joined(separator: "  ·  ")
    }
}

struct MappingOverview: View {
    @ObservedObject var model: AppModel
    @ObservedObject var webDAV: WebDAVMonitor
    let edit: (Backend?) -> Void
    let remove: (Backend) -> Void
    let settings: () -> Void
    @State private var revealedKeyReminder = false

    private var summary: MappingSummary { MappingSummary(model: model, webDAV: webDAV) }
    private var query: String { model.searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var showDAV: Bool {
        webDAV.available && (query.isEmpty || "Google Drive WebDAV rclone \(webDAV.endpoint)".localizedCaseInsensitiveContains(query))
    }
    private var checking: Bool { webDAV.checking || !model.testingIDs.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "link").font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.accent)
                Text("FreeAPI").font(Typography.wordmark(18))
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text(verbatim: version).font(.system(size: 11)).foregroundStyle(Color.ink2)
                }
                Spacer()
                if model.backends.count >= 4 || !model.searchText.isEmpty {
                    HStack {
                        Image(systemName: "magnifyingglass")
                        TextField("搜索名称、地址或端口", text: $model.searchText).textFieldStyle(.plain)
                        if !model.searchText.isEmpty {
                            Button { model.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).accessibilityLabel("清除搜索")
                        }
                    }
                    .foregroundStyle(Color.ink2)
                    .padding(.horizontal, 10).frame(width: 220, height: 30)
                    .background(Color.surfaceMuted, in: RoundedRectangle(cornerRadius: 8))
                }
                Button(action: settings) { Image(systemName: "gearshape") }
                    .buttonStyle(IconButtonStyle()).help("设置").accessibilityLabel("设置")
                    .keyboardShortcut(",", modifiers: .command)
            }
            .padding(.top, 28).padding(.bottom, 8).padding(.horizontal, 28)

            HStack(spacing: 12) {
                Text("远程服务映射").font(Typography.display(24))
                StatusDot(state: summary.state, size: 7)
                Text(summary.caption).font(.system(size: 12.5)).foregroundStyle(Color.ink2).lineLimit(1)
                Spacer(minLength: 0)
                Button {
                    for backend in model.backends where backend.enabled { model.testConnection(backend.id) }
                    if webDAV.available { webDAV.probe() }
                } label: {
                    Label(checking ? "检查中" : "检查全部", systemImage: "arrow.clockwise")
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(checking || (model.enabledCount == 0 && !webDAV.available))
                .keyboardShortcut("r", modifiers: .command)
                Button { edit(nil) } label: { Label("添加 API 映射", systemImage: "plus") }
                    .buttonStyle(PrimaryButtonStyle()).keyboardShortcut("n", modifiers: .command)
            }
            .padding(.horizontal, 28).padding(.top, 10).padding(.bottom, 16)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        if let problem = model.startupError {
                            Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Color.badInk)
                        }
                        ForEach(model.filteredBackends) { backend in
                            MappingCard(model: model, webDAV: webDAV, backend: backend,
                                        edit: { edit(backend) }, remove: { remove(backend) })
                                .id(backend.id)
                        }
                        if showDAV {
                            MappingCard(model: model, webDAV: webDAV, backend: nil, edit: {}, remove: {})
                        }
                        if model.filteredBackends.isEmpty && !showDAV {
                            if query.isEmpty {
                                ContentUnavailableView("添加第一条映射", systemImage: "arrow.left.arrow.right",
                                    description: Text("通过 SSH 接入远端模型 API，或检查可直接访问的 API。"))
                            } else {
                                ContentUnavailableView.search(text: query)
                            }
                        }
                    }
                    .padding(.horizontal, 28).padding(.bottom, 28)
                }
                .onChange(of: model.firstKeyReminderID, initial: true) { _, id in
                    guard let id, !revealedKeyReminder, query.isEmpty else { return }
                    revealedKeyReminder = true
                    proxy.scrollTo(id, anchor: .top)
                }
            }
        }
        .foregroundStyle(Color.ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MappingCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var webDAV: WebDAVMonitor
    let backend: Backend?
    let edit: () -> Void
    let remove: () -> Void

    @State private var expanded = false
    @State private var confirmRestart = false
    @State private var confirmKeyMigration = false

    private var ssh: Bool { backend?.transport == .ssh }
    private var name: String { backend?.name ?? "Google Drive WebDAV" }
    private var address: String { backend?.endpoint ?? webDAV.endpoint }
    private var state: ConnectionState { backend.map { model.state(for: $0) } ?? webDAV.runtime.state }
    private var runtime: BackendRuntime { backend.map { model.runtime(for: $0.id) } ?? webDAV.runtime }
    private var checking: Bool { backend.map { model.isTesting($0.id) } ?? webDAV.checking }
    private var icon: String { backend == nil ? "externaldrive.connected.to.line.below" : (ssh ? "terminal" : "globe") }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            route
            if let backend, let notice = model.keyNotice(backend.id) {
                KeychainNotice(model: model, id: backend.id, text: notice)
            }
            if let error = runtime.errorMessage, state != .off, error != backend.flatMap({ model.keyNotice($0.id) }) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(state.statusInk).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Rectangle().fill(Color.border).frame(height: 1)
            footer
            if expanded { detail }
        }
        .padding(.horizontal, 20).padding(.vertical, 15)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(state == .error ? Color.bad.opacity(0.6) : Color.border))
        .alert("存入 iCloud 钥匙串？", isPresented: $confirmKeyMigration) {
            Button("取消", role: .cancel) {}
            Button("存入钥匙串") {
                if let backend, model.backend(id: backend.id) == backend { model.migrateLegacyKey(backend.id) }
            }
        } message: {
            Text("将「\(name)」的检查密钥复制到可同步钥匙串。开启 iCloud 钥匙串的同账号设备可同步。保留本机原件，已有不同密钥时停止。")
        }
        .alert("重新连接「\(name)」？", isPresented: $confirmRestart) {
            Button("取消", role: .cancel) {}
            Button("重新连接") {
                if let backend, model.backend(id: backend.id) == backend { model.retryConnection(backend.id) }
            }
        } message: { Text("这条 SSH 隧道中的请求会中断，其他映射继续运行。") }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.accent)
                .frame(width: 32, height: 32).background(Color.accentSoft, in: RoundedRectangle(cornerRadius: 9))
            if let backend {
                Button(action: edit) {
                    Text(verbatim: backend.name).font(.system(size: 17, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                }.buttonStyle(.plain).help("编辑「\(name)」")
            } else {
                Text(name).font(.system(size: 17, weight: .semibold))
            }
            HStack(spacing: 6) {
                StatusDot(state: state, size: 7)
                Text(state == .connected ? "可用" : state.label)
                    .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(state.statusInk)
            }.fixedSize()
            Spacer(minLength: 6)
            if let backend {
                Button("编辑", action: edit).buttonStyle(SecondaryButtonStyle())
                Menu {
                    if ssh {
                        Button("重新连接…") { confirmRestart = true }.disabled(!backend.enabled)
                        Button("复制 SSH 命令") {
                            Clipboard.copy(backend.sshCommand)
                            model.showToast("已复制 SSH 命令")
                        }
                        Divider()
                    }
                    Button("删除映射…", role: .destructive, action: remove)
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 24)
                .accessibilityLabel("更多操作")
                Toggle("", isOn: Binding(
                    get: { backend.enabled },
                    set: { model.setEnabled($0, for: backend.id) }
                )).toggleStyle(.switch).labelsHidden().controlSize(.small).tint(Color.accent)
                    .accessibilityLabel("启用「\(name)」").help("开关只影响这条映射")
            } else {
                Label("系统托管 · 仅监测", systemImage: "lock")
                    .font(.system(size: 12)).foregroundStyle(Color.ink2)
            }
        }
    }

    private var route: some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                if backend?.transport == .direct {
                    stageTitle("直连地址", state: .off, text: "无需本地端口")
                } else {
                    stageTitle("本机入口", state: runtime.localState, text: runtime.localText)
                }
                HStack(spacing: 9) {
                    value(address)
                    Button {
                        Clipboard.copy(address)
                        model.showToast("已复制「\(name)」的地址")
                    } label: { Image(systemName: "doc.on.doc").foregroundStyle(Color.accent) }
                    .buttonStyle(.plain).help("复制完整地址").accessibilityLabel("复制地址")
                }
            }
            .frame(minWidth: 280, maxWidth: .infinity, alignment: .leading)
            if ssh || backend == nil {
                arrow
                stage(ssh ? "SSH 隧道" : "WebDAV 认证", runtime.bridgeState, runtime.bridgeText,
                      backend?.sshTarget ?? "rclone")
            }
            arrow
            stage(backend == nil ? "Google Drive" : "远程 API", runtime.remoteState, runtime.remoteText,
                  backend.map { ssh ? $0.remoteURL : $0.healthURL } ?? "Google Drive / \(webDAV.folderName)")
        }
        .padding(.vertical, 7)
    }

    private var arrow: some View {
        Image(systemName: "arrow.right").font(.system(size: 17, weight: .regular)).foregroundStyle(Color.ink3)
    }

    private func value(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 13, weight: .medium, design: .monospaced))
            .lineLimit(1).truncationMode(.middle).help(text).textSelection(.enabled)
    }

    private func stageTitle(_ title: String, state: ConnectionState, text: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.ink2)
            Label(text, systemImage: glyph(state))
                .font(.system(size: 12, weight: .medium)).foregroundStyle(state.statusInk)
                .lineLimit(1).help(text)
        }
    }

    private func glyph(_ state: ConnectionState) -> String {
        switch state {
        case .connected: return "checkmark.circle.fill"
        case .connecting: return "clock"
        case .degraded, .error: return "exclamationmark.circle.fill"
        case .off: return "minus.circle"
        }
    }

    private func stage(_ title: String, _ state: ConnectionState, _ text: String, _ target: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            stageTitle(title, state: state, text: text)
            value(target)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .bold))
                    Text("连接详情")
                }
            }
            .buttonStyle(.plain).foregroundStyle(Color.ink2)
            if backend == nil {
                Text("本机检查 \(time(runtime.lastChecked))    云端检查 \(time(webDAV.lastCloudCheck))")
                    .monospacedDigit().foregroundStyle(Color.ink2)
            } else if let checked = runtime.lastChecked {
                Text("上次检查 \(time(checked))").monospacedDigit().foregroundStyle(Color.ink2)
            }
            if let latency = runtime.latency {
                Text(backend == nil ? "本机 \(latency) ms" : "\(latency) ms")
                    .monospacedDigit().foregroundStyle(Color.ink2)
            }
            Spacer(minLength: 0)
            if ssh && (state == .error || state == .degraded) && backend.flatMap({ model.keyNotice($0.id) }) == nil {
                Button("重连…") { confirmRestart = true }.buttonStyle(.plain).foregroundStyle(Color.accent)
            }
            Button {
                if let backend { model.testConnection(backend.id) } else { webDAV.probe() }
            } label: {
                Label(checking ? "检查中" : "检查连接", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.plain).foregroundStyle(Color.accent)
            .disabled(checking || backend?.enabled == false)
            .opacity(checking || backend?.enabled == false ? 0.45 : 1)
        }.font(.system(size: 12)).lineLimit(1)
    }

    private func time(_ date: Date?) -> String {
        guard let date else { return "未检查" }
        let formatter = DateFormatter()
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm:ss O" : "MM-dd HH:mm O"
        return formatter.string(from: date)
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let backend {
                Text(ssh ? "将本机入口填入客户端的 Base URL。客户端需要单独配置密钥。" : "客户端可直接使用上面的地址。关闭此项只会停止检查。")
                Text(verbatim: "GET \(backend.healthURL)  ·  每 15 秒检查一次模型列表")
                if !model.apiKey(for: backend.id).isEmpty {
                    if model.legacyKeys.contains(backend.id) {
                        HStack {
                            Text("API 检查使用旧版本机密钥")
                            Button("存入 iCloud 钥匙串…") { confirmKeyMigration = true }
                                .buttonStyle(SecondaryButtonStyle()).disabled(model.isLoadingKey(backend.id))
                        }
                    } else {
                        Text("API 检查使用可同步钥匙串中的密钥")
                    }
                }
                if ssh && !runtime.log.isEmpty {
                    Text(verbatim: String(runtime.log.suffix(1500)))
                        .font(.system(size: 11.5, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("在客户端中选择 WebDAV，填写本机入口和本机 WebDAV 凭据。退出 FreeAPI 后，系统托管的 rclone 继续运行。")
                Text("每 30 秒检查监听和根目录认证，每 5 分钟独立读取一次云端目录。检查无法验证文件是否同步完成。")
            }
        }
        .font(.system(size: 12.5)).foregroundStyle(Color.ink2).textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12).background(Color.surfaceMuted, in: RoundedRectangle(cornerRadius: 9))
    }
}

struct KeychainNotice: View {
    @ObservedObject var model: AppModel
    let id: UUID
    let text: String

    var body: some View {
        if let tip = model.keyAuthorizationTip(id) {
            HStack(spacing: 12) {
                Image(systemName: "key.fill").foregroundStyle(Color.warnInk)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(tip).font(.system(size: 13, weight: .semibold))
                    Text("请确认请求来自 FreeAPI，条目为 local.freeapi.apikey。选择「允许一次」后，下次读取会再次询问。")
                        .font(.system(size: 12)).foregroundStyle(Color.ink2)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                if model.needsKeyAuthorization(id) {
                    Button("授权读取密钥…") { model.authorizeKey(id) }
                        .buttonStyle(PrimaryButtonStyle()).fixedSize()
                        .accessibilityHint(tip)
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel(text)
                }
            }
            .padding(12)
            .background(Color.warn.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
        } else {
            HStack(spacing: 10) {
                Image(systemName: "key.fill").foregroundStyle(Color.warnInk)
                Text(text).font(.system(size: 12.5)).foregroundStyle(Color.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if model.isLoadingKey(id) {
                    ProgressView().controlSize(.small)
                } else {
                    Button("重新读取") { model.authorizeKey(id) }
                        .buttonStyle(SecondaryButtonStyle()).fixedSize()
                }
            }
        }
    }
}
