import SwiftUI

struct MenuBarView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var webDAV: WebDAVMonitor
    let close: () -> Void
    let quit: () -> Void

    static let width: CGFloat = 416
    private static let rowHeight: CGFloat = 80

    static func preferredHeight(rowCount: Int) -> CGFloat {
        104 + CGFloat(min(max(rowCount, 1), 6)) * rowHeight
    }

    var body: some View {
        let count = model.backends.count + (webDAV.available ? 1 : 0)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "link").foregroundStyle(Color.accent)
                Text("FreeAPI").font(Typography.wordmark(16))
                Spacer()
                Text(MappingSummary(model: model, webDAV: webDAV).caption)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.ink2)
            }
            .padding(.horizontal, 16)
            .frame(height: 46)

            if count == 0 {
                Text("打开主窗口添加第一条 API 映射")
                    .font(.system(size: 12)).foregroundStyle(Color.ink2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.backends) { backend in
                            row(backend)
                        }
                        if webDAV.available { row(nil) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .background(Color.surface)
            }

            HStack(spacing: 8) {
                Button {
                    close()
                    model.openMainWindow()
                } label: {
                    Label("打开主窗口", systemImage: "macwindow")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())

                Button(action: quit) { Image(systemName: "power") }
                    .buttonStyle(IconButtonStyle())
                    .accessibilityLabel("退出 FreeAPI")
                    .help("退出 FreeAPI 并关闭它建立的 SSH 隧道")
            }
            .padding(.horizontal, 14)
            .frame(height: 58)
        }
        .frame(width: Self.width, height: Self.preferredHeight(rowCount: count))
        .foregroundStyle(Color.ink)
        .background(Color.canvas)
        .overlay(alignment: .bottom) {
            ToastOverlay(text: model.toast)
                .padding(.horizontal, 12)
                .allowsHitTesting(false)
        }
        .animation(.easeInOut(duration: 0.2), value: model.toast)
    }

    private func row(_ backend: Backend?) -> some View {
        let name = backend?.name ?? "Google Drive WebDAV"
        let address = backend?.endpoint ?? webDAV.endpoint
        let enabled = backend?.enabled ?? true
        let checking = backend.map { model.isTesting($0.id) } ?? webDAV.checking
        let runtime = backend.map { model.runtime(for: $0.id) } ?? webDAV.runtime
        let state = backend.map { model.state(for: $0) } ?? runtime.state
        let title = backend == nil ? "查看 WebDAV 状态" : "编辑 \(name)"
        let checkTitle = backend == nil ? "检查 WebDAV 和 Google Drive" : "检查 \(name)"
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    close()
                    model.openMainWindow(select: backend?.id)
                } label: {
                    HStack(spacing: 6) {
                        StatusDot(state: state, size: 7).frame(width: 13, height: 13)
                        Text(verbatim: name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Image(systemName: backend == nil ? "arrow.up.right" : "pencil")
                            .font(.system(size: 10)).foregroundStyle(Color.ink2)
                        Spacer(minLength: 0)
                        Text(backend?.transport.shortLabel ?? "系统托管")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.ink2)
                            .fixedSize()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(title).accessibilityLabel(title)

                Button {
                    Clipboard.copy(address)
                    model.showToast("已复制 \(name) 的地址")
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.on.doc").frame(width: 13)
                        Text(verbatim: address).lineLimit(1).truncationMode(.middle)
                    }
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color.accent)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("复制地址 \(address)")
                .accessibilityLabel("复制 \(name) 的地址 \(address)")

                TimelineView(.periodic(from: .now, by: 5)) { _ in
                    let detail = statusText(backend, runtime: runtime, state: state)
                    Text(verbatim: detail)
                        .font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(state == .off ? Color.ink2 : state.statusInk)
                        .lineLimit(1).help(detail)
                }
                .padding(.leading, 19)
            }

            Button {
                if let backend { model.testConnection(backend.id) }
                else { webDAV.probe() }
            } label: {
                if checking {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(IconButtonStyle())
            .disabled(!enabled || checking)
            .opacity(enabled ? 1 : 0.45)
            .help(enabled ? checkTitle : "启用后可检查连接")
            .accessibilityLabel(checkTitle)

            Group {
                if let backend {
                    Toggle("\(name) 开关", isOn: Binding(
                        get: { model.backend(id: backend.id)?.enabled ?? false },
                        set: { model.setEnabled($0, for: backend.id) }
                    ))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Color.accent)
                } else {
                    Image(systemName: "lock").foregroundStyle(Color.ink2)
                        .help("rclone 由系统独立运行。FreeAPI 只检查连接。")
                        .accessibilityLabel("WebDAV 由系统托管")
                }
            }
            .frame(width: 36)
        }
        .padding(.horizontal, 15)
        .frame(height: Self.rowHeight)
        .overlay(alignment: .top) { Rectangle().fill(Color.border).frame(height: 1) }
    }

    private func statusText(_ backend: Backend?, runtime: BackendRuntime, state: ConnectionState) -> String {
        if backend?.enabled == false { return "已关闭" }
        if let backend, let notice = model.keyNotice(backend.id) {
            if model.needsKeyAuthorization(backend.id) { return "点名称授权 · 选择「始终允许」(Always Allow)" }
            return notice
        }
        if let error = runtime.errorMessage { return error }
        if state == .off { return "未检查" }
        if state == .connecting { return "正在检查" }
        if backend == nil {
            return "本机 \(model.relativeTime(runtime.lastChecked)) · 云端 \(model.relativeTime(webDAV.lastCloudCheck))"
        }
        let latency = runtime.latency.map { " · \($0) ms" } ?? ""
        return "\(state.label)\(latency) · \(model.relativeTime(runtime.lastChecked))"
    }
}
