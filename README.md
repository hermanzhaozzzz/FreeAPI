# FreeAPI

[![macOS CI](https://github.com/hermanzhaozzzz/FreeAPI/actions/workflows/build.yml/badge.svg)](https://github.com/hermanzhaozzzz/FreeAPI/actions/workflows/build.yml)

<img src="Resources/AppIcon.png" alt="FreeAPI icon" width="120">

**自用项目，仅供别人参考。** 按作者自己的使用习惯维护，其他环境需要自行调整；不承诺通用兼容性或长期支持。

**FreeAPI 是一款 macOS 菜单栏工具，用于将远程服务映射到本机。** 有些资源只能从特定网络访问，有些缺少本地应用支持的协议。FreeAPI 的目标是让你在授权范围内，通过稳定的本地地址使用这些资源。

一条映射描述三件事——远程资源在哪里、如何接入、本地应用使用什么接口。服务按资源和用途命名。集群更换模型，或用户换用另一个 WebDAV 客户端，原有映射都可以继续使用。

| 映射名称 | 远程资源 | 接入方式 | 本地接口 |
| --- | --- | --- | --- |
| 北极星 API | 集群内的模型 API | 通过 SSH 隧道转发 | HTTP API，供 CC Switch 等客户端调用 |
| Google Drive WebDAV | 已授权的云盘目录 | 由 rclone 把 Drive API 转为 WebDAV | WebDAV，供 Zotero 等客户端读写 |

FreeAPI 管理 SSH 隧道和直连 API，并监测本机已有的 Google Drive WebDAV。只读监测不接管 rclone 的生命周期。模型选择和文献同步由客户端负责。

## 使用方式

点击菜单栏的链环图标即可复制地址、检查连接或单独启停 API。点击映射名称可直接编辑。「打开主窗口」显示全部映射，按本机入口、接入方式和远端服务分别显示检查结果。直连只检查远端。点「连接详情」可查看检查范围和 SSH 诊断。配置达到四条 API 映射时会出现搜索框。

| 状态 | 含义 |
| --- | --- |
| 绿色 | 该环节的检查已通过 |
| 橙色 | 正在连接或检查结果异常，例如 API 返回 401 |
| 红色 | 确认失败或连续检查失败 |
| 灰色 | 关闭、无需经过或缺少单独验证的证据 |

**北极星 API 等模型服务**

1. 按 ⌘N 或点击「添加 API 映射」。默认通过 SSH 转发。填写能免密登录的跳板机、跳板机能访问的完整 HTTP 地址和本地端口。可以用 SSH 配置中的别名。若目标可直接访问，可选「直连」，使用 HTTP 或 HTTPS。
2. 确认客户端 Base URL。地址中的路径会保留，例如填入 `http://api.internal:8080/v1`，转发到端口 `18189` 时，客户端使用 `http://127.0.0.1:18189/v1`。省略路径时使用根路径。按需输入 API Key。
3. 点击「测试连接」。SSH 测试单独使用临时回环端口，直连测试直接访问目标。两者都会请求 Base URL 下的 `/models`，拒绝重定向。目标、协议、跳板机或路径有变化时，必须重新输入原先的密钥或明确移除它。修改连接和凭据会作废上一轮测试。
4. 测试通过后点击「保存并启用」。编辑已有映射时保存后保持原启停状态。只改名可直接保存。点击「取消」会中止测试并丢弃草稿。

- SSH 就绪时立即检查模型列表，之后每 15 秒检查一次。模型列表检查通过仅表示接口可读，不代表成功生成过内容。401、403 和 429 分别提示鉴权、权限和限流。超时无法定位到单一环节时标为未验证。
- SSH 每 10 秒发送保活请求，连续 3 次无响应时由 SSH 判断断线。进程退出后在原端口重试，间隔从 1 秒逐步增加到 15 秒。单次 API 超时不会主动拆除隧道。点击「重连」会先确认，因为操作会中断这条隧道上的请求。
- 每条映射独立启停。旧单路配置沿用原开关，后续保存为并行。新增映射不会停掉其他连接。仅修改名称、密钥或路径时保留原 SSH 监听。更换转发目标或本地端口会重建这一条隧道。
- 删除前先确认，十秒内可以撤销。到期或退出 FreeAPI 后会尝试移除对应的钥匙串条目。

**Google Drive WebDAV**

- 本版识别这台 Mac 已部署的 `local.zotero.kaust-webdav` 登录服务。没有对应 LaunchAgent 的 Mac 不显示该行。它尚不负责安装 rclone 或创建 Google 授权。
- 每 30 秒核验进程、监听地址和 WebDAV 根目录。仅当进程身份与端口归属核验通过后，才对本机地址发送带认证的 `PROPFIND`。每 5 分钟由一个独立的 rclone 只读查询确认云端目录。点击「检查连接」可立即重查两项。界面分别标明本机检查和云端检查的时间与时区。这两次只读检查无法确认文件同步进度。
- 退出 FreeAPI 会关闭它创建的 SSH 隧道。系统托管的 WebDAV 继续运行。要在登录后恢复 API，可在「设置」打开「登录时启动」。

## 配置与 iCloud 同步

需要 macOS 15 或更新版本，以及已经可以非交互登录的 SSH 密钥或 ssh-agent。先用终端连接自己的跳板机，确认主机指纹并完成首次登录。应用启用严格主机密钥检查和 `BatchMode`，不弹出密码输入框。

配置默认保存在 iCloud Drive：

```text
~/Library/Mobile Documents/com~apple~CloudDocs/FreeAPI/config.json
```

首次迁移只在 iCloud 尚无该文件时复制 `~/Library/Application Support/FreeAPI/config.json`。本机原件保留。保存时应用核对所读文件与当前文件。如果文件已经改变，会拒绝覆盖。应用每八秒检查一次配置变化，配置文件冲突副本不会自动合并。

当 iCloud Drive 不可用时，配置文件可以使用本机目录。齿轮设置提供登录时启动、切换配置位置、重新载入和恢复备份。已有配置的位置会载入该处的配置。每次保存后尝试在 `~/Library/Application Support/FreeAPI/Backups` 保留最近二十份配置。恢复会替换当前配置和启停状态，无法找回已经移除的密钥。

也可以手动准备配置。以下命令仅适合还没有配置的新安装。

```bash
mkdir -p "$HOME/Library/Mobile Documents/com~apple~CloudDocs/FreeAPI"
cp -n config.example.json "$HOME/Library/Mobile Documents/com~apple~CloudDocs/FreeAPI/config.json"
chmod 600 "$HOME/Library/Mobile Documents/com~apple~CloudDocs/FreeAPI/config.json"
```

如果使用本机位置，把上面的路径换成 `~/Library/Application Support/FreeAPI`。

示例字段：

```json
{
  "version": 2,
  "mode": "parallel",
  "backends": [
    {
      "id": "11111111-1111-1111-1111-111111111111",
      "name": "上海 GPU 集群",
      "transport": "ssh",
      "scheme": "http",
      "host": "api.internal.example.com",
      "port": 8189,
      "apiPath": "/v1",
      "localPort": 18189,
      "sshTarget": "user@bastion.example.com",
      "enabled": false
    }
  ]
}
```

- `transport`：`ssh` 或 `direct`。
- `host` / `port`：**跳板机或本机能访问**的 API 主机和端口，不填 `http://` 或路径。
- `localPort` 是 SSH 在 `127.0.0.1` 上监听的端口，范围为 1024–65535。若端口已被占用，应用显示错误并等待重试，不会终止占用进程。

- `apiPath`：API 路径，例如 `/v1`；不带结尾斜杠，也可为空字符串。
- `sshTarget`：SSH 的 `user@host` 或 `~/.ssh/config` 中的 Host 别名。端口、密钥和 ProxyJump 可放在 SSH 配置里。
- 直连后端使用 `scheme`（`http` 或 `https`），SSH 后端的本机入口固定为 `http://127.0.0.1:<localPort>`。

旧版单隧道配置（`sshDestination` / `remoteHost` / `remotePort` / `localPort` / `apiPath`）会在启动时自动迁移成一个 SSH 后端，并在当前配置位置备份为 `config.v1.backup.json`。

### 密钥与首次授权

API Key 只用于 FreeAPI 检查模型列表。调用 API 的客户端需另行配置密钥。启动和重新载入配置时，FreeAPI 在后台静默读取钥匙串。若系统需要确认，只有对应映射的 API 检查会等待。SSH 转发、其他映射和 WebDAV 监控仍可启动。

1. 已启用的映射需要授权时，FreeAPI 会主动展示提示，每次启动最多自动打开一次主窗口。点击「授权读取密钥…」后，确认系统弹窗中的应用是 FreeAPI，条目是 `local.freeapi.apikey`，再选择 **「始终允许」（Always Allow）**。「允许一次」仅对这次读取有效。
2. 需要跨 Mac 使用时，在连接详情选择「存入 iCloud 钥匙串…」。FreeAPI 保留本机原件，遇到已有不同值会停止。其他 Mac 需使用相同签名团队和应用标识的 FreeAPI，登录同一 Apple 账户并开启 iCloud 钥匙串。配置先到时，可等密钥同步后在设置里重新载入。
3. 临时签名版更新或重新编译后，系统可能再次要求确认。使用固定签名的版本升级时需保持签名身份和钥匙串访问组一致。

配置文件不含密钥。更换目标或凭据时会分配新的凭据标识。新密钥只写入可同步钥匙串，写入失败时保留草稿和现有映射。仅在同步条目不存在时读取旧版本机条目，同步访问出错时不会回退。

SSH 只转发 TCP。经 SSH 转发时请使用 HTTP 上游，HTTPS 上游请使用直连或在跳板机侧处理证书。

## 构建与安装

安装 Apple Command Line Tools 后执行：

```bash
xcode-select --install    # 已安装则跳过
./scripts/test.sh
./scripts/package.sh
```

默认构建包含 Intel 和 Apple Silicon 的 Universal 应用。也可以指定架构：

```bash
./scripts/package.sh x86_64
./scripts/package.sh arm64
```

产物为 `build/FreeAPI.app` 和 `dist/FreeAPI-<版本号>.dmg`。主窗口和安装包文件名都使用 `Resources/Info.plist` 中的应用版本。打开 DMG，把 FreeAPI 拖到 Applications，然后从应用程序文件夹启动。构建脚本不执行 Apple 公证。

### 保持升级时的钥匙串授权

日常安装和后续更新使用同一团队的 Developer ID Application 证书，并使用绑定 `local.freeapi` 的 macOS Developer ID 分发描述文件。签名私钥留在构建机的登录钥匙串，其他 Mac 只需安装签好的应用。示例中的证书全名和文件路径需替换为实际值。

```bash
FREEAPI_SIGN_IDENTITY='Developer ID Application: Example Name (ABCDEFGHIJ)' \
FREEAPI_SIGN_PROFILE='/path/to/FreeAPI.provisionprofile' \
./scripts/build.sh universal
```

正式构建会核对描述文件、签名证书、应用标识、时间戳和已安装正式版的签名要求与默认钥匙串访问组。只传一个参数或校验失败时会停止构建。未提供签名参数时仅供本地测试或 CI 使用临时签名。检测到已安装正式版或构建目录中已有嵌入的描述文件时，脚本会阻止自动退回临时签名。

GitHub Actions 在 macOS 15 上运行 shellcheck、plist/JSON、Swift typecheck、配置/迁移和 guardian 清理测试，并构建 Universal 应用和 DMG。CI 不连接任何真实跳板机，也不需要密钥。

版本号规则、tag 和 GitHub Release 的发布与维护流程见 [`AGENTS.md`](AGENTS.md)。

## 开发检查

需要 Xcode Command Line Tools、shellcheck 和 prek（`brew install prek`）。提交前检查：

```bash
./scripts/check.sh
./scripts/test.sh
prek validate-config .pre-commit-config.yaml
prek install
prek run --all-files
```

`prek install` 安装 `pre-commit` hook，只跑提交前检查，不在 push 重复。CI 运行相同检查并构建 DMG；Release 仍使用本地验证过的 DMG 附件。

开发时可以用隔离配置预览界面，不影响本机配置：

```bash
FREEAPI_CONFIG_DIR=/tmp/freeapi-config \
FREEAPI_SHOW_WINDOW=1 \
  build/FreeAPI.app/Contents/MacOS/FreeAPI
```

## 客户端

使用示例配置时，OpenAI 兼容客户端的 Base URL 是：

```text
http://127.0.0.1:18189/v1
```

直连后端的 Base URL 就是它的上游地址，例如 `https://api.deepseek.com/v1`。每个 SSH 后端有自己的本地端口，可在映射总览中查看并复制。

在 CC Switch 中添加自定义供应商，填写对应地址、自己的 Key 和上游实际提供的模型 ID。模型上下文长度、图片输入和思考能力应以具体部署和实际测试为准。

Claude Code / Claude Desktop 使用 Anthropic 协议；如果上游只有 OpenAI Chat Completions，需要启用 CC Switch 的协议转换路由，并让 FreeAPI 和 CC Switch 同时保持运行。FreeAPI 本身只负责转发或提供地址。

## 可选 Hermes 兼容补丁

[`integrations/hermes/`](integrations/hermes/) 保存了作者使用 FreeAPI + DeepSeek 时遇到的重复思考字段问题的临时补丁。它单独安装，不随应用自动启用；作用范围和卸载方式见该目录说明。

## 文章

- [DeepSeek v4.1 Flash 部署在内网，怎么拿到本机用？](articles/freeapi-zhihu.md)：面向普通读者的 FreeAPI 3.0 介绍，含配图和知乎发布版式。另有[渲染版 HTML](articles/freeapi-zhihu.html) 和[图片与 Markdown 打包](articles/freeapi-zhihu-assets.zip)。

## 卸载

在菜单栏面板点击电源图标退出 FreeAPI，然后把 FreeAPI 从应用程序文件夹拖到废纸篓。iCloud Drive 中的 `FreeAPI` 文件夹、本机配置目录 `~/Library/Application Support/FreeAPI`、钥匙串中的 `local.freeapi.apikey` 条目和下载的 DMG 可按需删除。卸载 FreeAPI 不会移除独立部署的 WebDAV 登录服务。Hermes 插件需按其独立说明移除。

## 仓库边界

本仓库包含应用源码、生成的应用图标、构建脚本、脱敏配置示例、视觉稿、文章及可选兼容补丁。真实地址、SSH 密钥、API Key、运行日志和会话数据保留在本机。不要将自己的配置或客户端数据库提交到仓库。
