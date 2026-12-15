import SwiftUI

private enum MappingSheet: Identifiable {
    case editor(Backend?)
    case settings

    var id: String {
        switch self {
        case .editor(let existing): return existing?.id.uuidString ?? "new"
        case .settings: return "settings"
        }
    }
}

struct MainWindowView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var webDAV: WebDAVMonitor
    @State private var sheet: MappingSheet?
    @State private var removing: Backend?

    var body: some View {
        MappingOverview(model: model, webDAV: webDAV, edit: { sheet = .editor($0) },
                        remove: { removing = $0 }, settings: { sheet = .settings })
            .background(Color.canvas)
            .frame(minWidth: 920, minHeight: 640)
            .overlay(alignment: .bottom) {
                VStack(spacing: 4) {
                    ToastOverlay(text: model.toast).allowsHitTesting(false)
                    if let deleted = model.recentlyDeleted {
                        HStack(spacing: 16) {
                            Text("已删除「\(deleted.name)」").lineLimit(1)
                            Button("撤销删除") { model.undoDeletion() }
                                .buttonStyle(SecondaryButtonStyle())
                        }
                        .padding(10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .shadow(color: .black.opacity(0.1), radius: 10, y: 4)
                    }
                }.padding(.bottom, 14)
            }
            .onAppear {
                let environment = ProcessInfo.processInfo.environment
                if environment["FREEAPI_SHOW_ADD"] == "1" { sheet = .editor(nil) }
                else if environment["FREEAPI_SHOW_SETTINGS"] == "1" { sheet = .settings }
            }
            .onChange(of: model.requestedEditor) { _, id in
                guard let id else { return }
                model.requestedEditor = nil
                guard sheet == nil, removing == nil, let backend = model.backend(id: id) else { return }
                sheet = .editor(backend)
            }
            .sheet(item: $sheet) { current in
                switch current {
                case .editor(let original):
                    AddServiceView(original: original).environmentObject(model)
                case .settings:
                    SettingsView(model: model)
                }
            }
            .alert(item: $removing) { backend in
                Alert(
                    title: Text("删除「\(backend.name)」？"),
                    message: Text("将从配置中移除这条映射并停止它的连接。同步此配置的 Mac 也会受影响。10 秒内可撤销，之后将移除关联的 API Key。"),
                    primaryButton: .destructive(Text("删除映射")) { model.deleteBackend(backend) },
                    secondaryButton: .cancel(Text("取消"))
                )
            }
    }
}
