import SwiftUI
import AppKit

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var pendingRestore: ConfigBackup?

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    startupSection
                    storageSection
                    backupsSection
                }
                .padding(22)
            }
            footer
        }
        .frame(width: 680, height: 620)
        .background(Color.canvas)
        .overlay(alignment: .bottom) {
            ToastOverlay(text: model.toast)
                .padding(.bottom, 58)
        }
        .animation(.easeInOut(duration: 0.2), value: model.toast)
        .onAppear {
            model.refreshLaunchAtLogin()
        }
        .alert(item: $pendingRestore) { backup in
            Alert(
                title: Text("恢复这份备份？"),
                message: Text("""
                \(model.backupTimeText(backup.createdAt)) · \(backup.summary)
                将用备份中的 \(backup.configuration.backends.count) 条 API 映射替换当前的 \(model.backends.count) 条映射，包括地址和启用状态。已有连接可能中断。
                备份不包含 API Key。系统托管的 WebDAV 将继续运行。
                """),
                primaryButton: .destructive(Text("恢复")) {
                    model.restoreBackup(backup)
                },
                secondaryButton: .cancel(Text("取消"))
            )
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("设置")
                    .font(Typography.display(20))
                    .foregroundStyle(Color.ink)
                Text("登录启动、配置位置与本机备份")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.ink2)
            }
            Spacer()
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(IconButtonStyle())
            .help("关闭设置")
            .accessibilityLabel("关闭设置")
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 10)
    }

    private var startupSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("启动")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.ink)
                Text("登录这台 Mac 后，FreeAPI 会在菜单栏运行，并连接已启用的 API。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.ink2)
            }

            GlassCard(cornerRadius: 12, padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("登录时启动 FreeAPI")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.ink)
                            Text(model.launchAtLoginAwaitingApproval
                                 ? "已在系统设置登记，需要允许后才会生效。"
                                 : "系统托管的 WebDAV 独立运行。")
                                .font(.system(size: 11))
                                .foregroundStyle(Color.ink2)
                        }
                        Spacer()
                        Toggle("登录时启动 FreeAPI", isOn: Binding(
                            get: { model.launchAtLoginEnabled },
                            set: { model.setLaunchAtLogin($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(Color.accent)
                    }

                    if model.launchAtLoginAwaitingApproval {
                        Button("打开登录项设置") {
                            model.openLoginItemsSettings()
                        }
                        .buttonStyle(SecondaryButtonStyle())
                    }
                }
            }
        }
    }

    private var storageSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("配置存储")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.ink)
                Text("映射配置保存在所选目录，备份始终保留在本机。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.ink2)
            }

            GlassCard(cornerRadius: 12, padding: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: model.isUsingICloudConfig ? "icloud" : "folder")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Color.accent)
                            .frame(width: 30, height: 30)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.accentSoft)
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前位置")
                                .font(.system(size: 11))
                                .foregroundStyle(Color.ink2)
                            Text(model.configLocationLabel)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.ink)
                            Text(abbreviatedPath)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Color.ink2)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(abbreviatedPath)
                        }
                        Spacer()
                    }

                    HStack(spacing: 7) {
                        if !model.isUsingICloudConfig {
                            Button("使用 iCloud Drive") {
                                model.useICloudLocation()
                            }
                            .buttonStyle(SecondaryButtonStyle())
                        }
                        if !model.isUsingLocalConfig {
                            Button("使用本机默认位置") {
                                model.useLocalLocation()
                            }
                            .buttonStyle(SecondaryButtonStyle())
                        }
                        Button("选择文件夹…") {
                            model.chooseConfigFolder()
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        Spacer()
                    }

                    HStack(spacing: 7) {
                        Button {
                            model.reloadConfiguration()
                        } label: {
                            Label("重新载入", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(SecondaryButtonStyle())

                        Button {
                            ConfigurationStore.revealInFinder()
                        } label: {
                            Label("在 Finder 中显示", systemImage: "folder")
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        Spacer()
                    }

                    Text("API Key 单独保存在可同步的钥匙串中。旧版本保存在本机的 Key 仍可读取。")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var backupsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("配置备份")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.ink)
                    Text("本机最多保留 \(ConfigBackupStore.maxBackups) 份备份，按保存时间排列。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.ink2)
                }
                Spacer(minLength: 8)
                Text("上次备份：\(model.lastBackupText)")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.ink2)
            }

            GlassCard(cornerRadius: 12, padding: 0) {
                if model.backups.isEmpty {
                    Text("暂无备份，修改配置后会自动生成。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.ink2)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 22)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(model.backups.enumerated()), id: \.element.id) { index, backup in
                                backupRow(backup)
                                if index < model.backups.count - 1 {
                                    Rectangle()
                                        .fill(Color.border)
                                        .frame(height: 1)
                                        .padding(.leading, 42)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 190)
                }
            }

            Text("备份不包含 API Key。恢复映射后，已删除的 Key 需要重新填写。")
                .font(.system(size: 11))
                .foregroundStyle(Color.ink2)
        }
    }

    private func backupRow(_ backup: ConfigBackup) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.accent)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(model.backupTimeText(backup.createdAt))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.ink)
                Text(backup.summary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.ink2)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Button("恢复") {
                pendingRestore = backup
            }
            .buttonStyle(SecondaryButtonStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color.border)
                .frame(height: 1)
            HStack {
                Text("映射地址和 API Key 可在主窗口编辑。")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.ink2)
                Spacer()
                Button("完成") {
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
        }
    }

    private var abbreviatedPath: String {
        (ConfigLocation.activeDirectory.path as NSString).abbreviatingWithTildeInPath
    }
}
