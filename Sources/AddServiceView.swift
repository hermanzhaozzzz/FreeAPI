import SwiftUI

@MainActor
struct AddServiceView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var probe = DraftProbe()
    @State private var draft: MappingDraft
    @State private var issue: String?
    @FocusState private var focus: Field?

    private enum Field { case name, port, ssh, address, key }

    init(original: Backend?) {
        _draft = State(initialValue: MappingDraft(original: original))
    }

    private var adding: Bool { draft.original == nil }
    private var ssh: Bool { draft.transport == .ssh }
    private var storedKey: String { adding ? "" : model.apiKey(for: draft.id) }
    private var keyNotice: String? { adding ? nil : model.keyNotice(draft.id) }
    private var hasStoredKey: Bool { !storedKey.isEmpty }
    private var candidate: Backend? { try? draft.candidate() }

    // Clear the result synchronously, before a subsequent button action can see new inputs.
    // A name change goes through its own binding and doesn't invalidate the connection.
    private var connection: Binding<MappingDraft> {
        Binding(get: { draft }, set: { next in
            guard next != draft else { return }
            probe.cancel()
            issue = nil
            draft = next
        })
    }

    private var canSave: Bool {
        guard !probe.running, keyNotice == nil, let candidate else { return false }
        if !draft.requiresTest(for: candidate, hasStoredKey: hasStoredKey) { return true }
        guard let key = try? draft.resolvedKey(for: candidate, stored: storedKey) else { return false }
        return probe.passed(for: candidate, key: key)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            header
            HStack(alignment: .top, spacing: 14) {
                field(.name, "映射名称", "留空使用主机名", $draft.name)
                if ssh {
                    field(.port, "本地端口", "1024–65535", connection.localPort)
                        .frame(width: 142)
                        .onAppear {
                            if draft.localPort.isEmpty {
                                draft.localPort = String(PortChecker.nextAvailable(excluding: model.reservedPorts))
                            }
                        }
                }
            }
            if ssh {
                field(.ssh, "SSH 跳板机", "user@jump.example.com", connection.sshTarget,
                      hint: "填写可免密登录的 user@host 或 SSH 配置中的别名")
            }
            field(.address, "远程 API 地址", ssh ? "http://api.internal:8080/v1" : "https://api.example.com/v1",
                  connection.address, hint: ssh ? "填写跳板机能访问的 HTTP 地址，按需填写路径" : "填写完整的 HTTP 或 HTTPS 地址和路径")
            if let keyNotice {
                KeychainNotice(model: model, id: draft.id, text: keyNotice)
            } else {
                field(.key, "API Key", keyPrompt, connection.key, hint: keyHint)
            }
            preview
            feedback
            actions
        }
        .foregroundStyle(Color.ink)
        .padding(24)
        .frame(width: 586)
        .background(Color.canvas)
        .defaultFocus($focus, .name)
        .onChange(of: draft.name) { issue = nil }
        .onChange(of: keyNotice) {
            probe.cancel()
            issue = nil
        }
        .onChange(of: storedKey) {
            probe.cancel()
            issue = "已保存的 API Key 有变化，请确认后再操作。"
        }
        .onDisappear { probe.cancel() }
    }

    private var header: some View {
        HStack {
            Text(adding ? "添加 API 映射" : "编辑 API 映射")
                .font(Typography.display(21))
            Spacer()
            Picker("连接方式", selection: connection.transport) {
                ForEach(BackendTransport.allCases) { transport in
                    Text(transport.label).tag(transport)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 194)
        }
        .padding(.bottom, 2)
    }

    private func field(_ id: Field, _ title: String, _ placeholder: String,
                       _ text: Binding<String>, hint: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                Text(title).font(.system(size: 12, weight: .semibold))
                if let hint {
                    Text(hint).font(.system(size: 11.5)).foregroundStyle(Color.ink2)
                }
                if id == .key && hasStoredKey {
                    Spacer(minLength: 0)
                    Toggle("保存时移除原密钥", isOn: connection.removeKey)
                        .toggleStyle(.checkbox).controlSize(.small)
                        .disabled(!draft.key.isEmpty)
                }
            }
            Group {
                if id == .key {
                    SecureField(placeholder, text: text)
                        .disabled(draft.removeKey)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .textFieldStyle(.plain)
            .font(.system(size: 13, design: id == .name ? .default : .monospaced))
            .focused($focus, equals: id)
            .accessibilityLabel(title)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.surface))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focus == id ? Color.accent : Color.border))
        }
    }

    private var keyHint: String {
        if draft.removeKey { return "本次测试不发送密钥" }
        if draft.discardedKey { return "目标已改动，已清空刚输入的密钥" }
        if !ssh && candidate?.scheme == "http" { return "HTTP 直连会明文传输密钥" }
        if !hasStoredKey { return "可选，仅用于检查模型列表" }
        return model.legacyKeys.contains(draft.id) ? "原密钥保存在本机钥匙串" : "原密钥保存在可同步钥匙串"
    }

    private var keyPrompt: String {
        if draft.removeKey { return "保存后将删除原密钥" }
        if !hasStoredKey { return "如需认证，请输入密钥" }
        return draft.destinationEdited ? "目标已改动，请重新输入密钥或勾选移除" : "留空保留原密钥，输入新值可替换"
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "laptopcomputer").foregroundStyle(Color.accent)
                Text("客户端 Base URL").fontWeight(.semibold)
                Spacer()
                Text(ssh ? "仅本机可访问" : "直连，无本地端口").foregroundStyle(Color.ink2)
            }
            .font(.system(size: 12))
            if let candidate {
                Text(verbatim: candidate.endpoint)
                    .font(.system(size: 13, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).help(candidate.endpoint)
                    .textSelection(.enabled)
            } else {
                Text("填好地址后在这里预览，路径留空将使用根路径。")
                    .font(.system(size: 12)).foregroundStyle(Color.ink2)
            }
        }
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.surfaceMuted))
    }

    private var feedback: some View {
        HStack(spacing: 8) {
            if let problem = issue ?? probe.runtime.errorMessage {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.badInk)
                Text(verbatim: problem).foregroundStyle(Color.badInk)
                    .lineLimit(2).help(problem).textSelection(.enabled)
            } else if probe.running {
                ProgressView().controlSize(.small)
                Text(ssh && probe.runtime.bridgeState != .connected ? "正在建立临时 SSH 隧道…" : "正在读取模型列表…")
            } else if probe.passed {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.okInk)
                Text("已获取模型列表").foregroundStyle(Color.okInk)
                if let status = probe.runtime.httpStatus { Text("HTTP \(status)") }
                if let ms = probe.runtime.latency { Text("\(ms) ms") }
            } else {
                Image(systemName: "info.circle")
                Text(canSave ? "只改名称可直接保存。" : ssh
                     ? "测试会通过临时 SSH 隧道请求 /models，不影响现有映射。"
                     : "测试会直接请求此地址下的 /models，不影响现有映射。")
            }
        }
        .font(.system(size: 12)).foregroundStyle(Color.ink2)
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button("取消") {
                probe.cancel()
                dismiss()
            }
            .buttonStyle(SecondaryButtonStyle())
            .keyboardShortcut(.cancelAction)
            Spacer(minLength: 0)
            if draft.original?.enabled == false {
                Text("保存后保持关闭").foregroundStyle(Color.ink2)
            } else if let prior = draft.original, prior.transport == .ssh,
                      let candidate, !prior.hasSameTunnel(as: candidate) {
                Text("保存时将断开原隧道").foregroundStyle(Color.warnInk)
            }
            Button(probe.running ? "停止测试" : probe.passed ? "重新测试" : "测试连接") {
                if probe.running { probe.cancel() } else { test() }
            }
            .buttonStyle(SecondaryButtonStyle())
            .disabled(keyNotice != nil)
            .opacity(keyNotice == nil ? 1 : 0.45)
            Button(adding ? "保存并启用" : "保存", action: save)
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
                .opacity(canSave ? 1 : 0.43)
                .help(canSave ? "保存当前映射" : "请先通过连接测试")
        }
        .font(.system(size: 11.5))
    }

    private func validated() throws -> (Backend, String) {
        if let keyNotice { throw BackendError.invalid(keyNotice) }
        let backend = try model.validateMapping(draft.candidate(), original: draft.original)
        let key = try draft.resolvedKey(for: backend, stored: storedKey)
        return (backend, key)
    }

    private func test() {
        issue = nil
        probe.cancel()
        do {
            let (backend, key) = try validated()
            probe.test(backend, key: key, guardianPath: model.guardianPath, excluding: model.reservedPorts)
        } catch {
            issue = error.localizedDescription
        }
    }

    private func save() {
        do {
            let (backend, key) = try validated()
            guard !probe.running, probe.passed(for: backend, key: key) || !draft.requiresTest(for: backend, hasStoredKey: hasStoredKey) else {
                issue = "请先测试当前连接。"
                return
            }
            try model.saveMapping(backend, key: key, original: draft.original)
            dismiss()
        } catch {
            issue = error.localizedDescription
        }
    }
}
