# FreeAPI

[![macOS CI](https://github.com/hermanzhaozzzz/FreeAPI/actions/workflows/build.yml/badge.svg)](https://github.com/hermanzhaozzzz/FreeAPI/actions/workflows/build.yml)

<img src="Resources/AppIcon.png" alt="FreeAPI icon" width="120">

**自用项目，仅供别人参考。** 按作者自己的使用习惯维护，其他环境需要自行调整；不承诺通用兼容性或长期支持。

一个 macOS 菜单栏多后端 API 网关：把多个模型 API 集中管理，每个后端可以选择直连，或经 SSH 跳板机转发到本机回环地址。支持多个 SSH 隧道同时运行，也支持同一时间只运行一个。

```text
客户端 → 127.0.0.1:18189 → SSH 跳板机 → 模型 API
```

视觉稿见 [`design/freeapi-ux.html`](design/freeapi-ux.html)，原生界面按 LiquidBar 的平面主题实现：Claude 暖米色、陶土橙、纯色卡片和 1px 边框，不使用渐变或玻璃效果。

## 使用方式

打开 FreeAPI 后，菜单栏出现链环图标和状态圆点。点击图标打开快速弹层，点「打开主窗口」进入完整管理界面。应用退出时关闭全部隧道；没有 launchd 服务或系统代理设置。设置里可以打开「登录时启动」，让 FreeAPI 在登录后自动驻留菜单栏（登录项由系统登记，可随时关闭或到「系统设置 › 通用 › 登录项与扩展」中移除）。

| 状态 | 含义 |
| --- | --- |
| 绿色 | 已启用的后端全部可达 |
| 橙色 | 正在连接、恢复连接，或上游返回异常状态 |
| 红色 | 至少一个已启用后端连接失败 |
| 灰色 | 没有启用任何后端 |

**菜单栏弹层**：总开关、已连接计数、并行/单路模式、每个后端的开关/延迟/复制地址，以及打开主窗口和退出。

**主窗口**：左侧是服务列表和搜索，底部 `+`、`−`、电源三个按钮分别添加、删除、启停光标所在的服务；按住 Shift 点击可以连续多选，批量删除或启停。右侧详情可以改名，查看连接摘要，点「编辑」修改 API 地址；打开「经跳板机」后填写跳板机目标、调整本地端口并复制生成的 SSH 命令。API Key 单独保存在钥匙串。底栏显示客户端应使用的 Base URL，可一键复制。左下角齿轮打开「设置」：登录时启动、配置位置、备份与恢复、运行模式。

**添加服务**：点 `+` 粘贴 API 地址即可，路径会自动识别；没有写路径时默认 `/v1`。添加时只选择直连，跳板机、本地端口这些高级选项在服务详情的「连接」里再打开，避免一开始就做不必要的选择。

**运行模式**：

- 并行：每个 SSH 后端使用独立的本地端口，可以同时提供。
- 单路：同一时间只运行选中的后端，打开另一个会自动停用其它后端。

SSH 在没有收到数据时每 10 秒发送一次保活请求，可容忍约 90 秒无响应。SSH 退出后，FreeAPI 在原端口重连，重试间隔逐步增加到 15 秒。每 15 秒检查一次 `/models`，探测失败只更新连接状态。网络恢复或系统唤醒时会保留已有的隧道。退出应用时，看护进程会清理 SSH 子进程。

## 配置与 iCloud 同步

需要 macOS 15 或更新版本，以及已经可以非交互登录的 SSH 密钥或 ssh-agent。先用终端连接自己的跳板机，确认主机指纹并完成首次登录。应用启用严格主机密钥检查和 `BatchMode`，不弹出密码输入框。

配置默认保存在 iCloud Drive：

```text
~/Library/Mobile Documents/com~apple~CloudDocs/FreeAPI/config.json
```

首次启动时，应用会创建这个文件夹，并把旧的 `~/Library/Application Support/FreeAPI/config.json` 复制过去；本机原文件保留为备份。如果本机副本比 iCloud 副本更新，会以本机修改时间较新的版本为准。之后修改停止约 1.5 秒后会原子写入 iCloud Drive，并同步到登录同一 iCloud 账户的其它 Mac；内容没有变化时跳过写入。每次实际保存会生成本机备份，最多保留 20 份；首次启动会先保存一份「初始配置」基线。设置里的「配置备份」直接显示上次备份时间和可恢复列表，每份记录改动内容和时间；备份保存在 `~/Library/Application Support/FreeAPI/Backups`，不写入 iCloud。恢复前会先保存当前配置；API Key 在钥匙串，恢复配置不会带回已删除的 Key。应用每 8 秒检查一次文件变化，另一台设备改了配置后会自动载入。

如果 iCloud Drive 暂不可用，会自动回退到本机 `~/Library/Application Support/FreeAPI/config.json`。左下角齿轮打开「设置」：可以开关登录时启动、查看/切换配置位置、重新载入配置、打开配置文件夹，以及查看/恢复备份和切换运行模式。

多端同时修改时采用最后写入覆盖；iCloud 产生的冲突副本不会自动合并。

通常不需要手写：在主窗口左下角点 `+` 粘贴 API 地址即可；需要跳板机时再到服务详情里打开。想手动准备时，可以复制示例：

```bash
mkdir -p "$HOME/Library/Mobile Documents/com~apple~CloudDocs/FreeAPI"
cp config.example.json "$HOME/Library/Mobile Documents/com~apple~CloudDocs/FreeAPI/config.json"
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
- `localPort` 是 SSH 后端在 `127.0.0.1` 上监听的端口，范围为 1024–65535。新建服务时自动分配。启动或重连时，FreeAPI 默认自动接管已配置的端口。若其他进程正在监听该地址，FreeAPI 会要求它退出，约一秒后仍占用就强制终止，该进程的连接会中断。macOS 权限不足或端口正由另一个 FreeAPI 隧道使用时，FreeAPI 会在原端口重试。
- `apiPath`：API 路径，例如 `/v1`；不带结尾斜杠，也可为空字符串。
- `sshTarget`：SSH 的 `user@host` 或 `~/.ssh/config` 中的 Host 别名。端口、密钥和 ProxyJump 可放在 SSH 配置里。
- 直连后端使用 `scheme`（`http` 或 `https`），SSH 后端的本机入口固定为 `http://127.0.0.1:<localPort>`。

旧版单隧道配置（`sshDestination` / `remoteHost` / `remotePort` / `localPort` / `apiPath`）会在启动时自动迁移成一个 SSH 后端，并在当前配置位置备份为 `config.v1.backup.json`。

API Key 保存在 macOS 钥匙串，不写入 `config.json`，也不出现在连接日志里。优先使用可随 iCloud 钥匙串同步的条目；读取旧的仅本机 Key 时会尝试创建同步副本。开启 iCloud 钥匙串后，多台 Mac 可以共用 Key；未开启时 Key 只在本机。它用于应用自己的连通性测试（`Authorization: Bearer`），不会替客户端添加鉴权头；客户端仍需填写自己的 Key。

绿色状态包含 HTTP 200、401 和 403：表示 HTTP 接口可达，不代表模型鉴权或生成请求已经成功。SSH 隧道转发的是 TCP，应用不做 TLS 终止；经 SSH 转发时请使用 HTTP 上游，HTTPS 上游请用直连或自行在跳板机侧处理证书。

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

产物为 `build/FreeAPI.app` 和 `dist/FreeAPI-<版本号>.dmg`。主窗口和安装包文件名都使用 `Resources/Info.plist` 中的应用版本。打开 DMG，把 FreeAPI 拖到 Applications，然后从应用程序文件夹启动。构建使用 ad-hoc 签名，未进行 Apple 公证。运行验证以作者的 Intel / macOS 15 环境为主；Apple Silicon 版本需要自行验证。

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

直连后端的 Base URL 就是它的上游地址，例如 `https://api.deepseek.com/v1`。每个 SSH 后端有自己的本地端口，可在列表和主窗口底部查看并复制。

在 CC Switch 中添加自定义供应商，填写对应地址、自己的 Key 和上游实际提供的模型 ID。模型上下文长度、图片输入和思考能力应以具体部署和实际测试为准。

Claude Code / Claude Desktop 使用 Anthropic 协议；如果上游只有 OpenAI Chat Completions，需要启用 CC Switch 的协议转换路由，并让 FreeAPI 和 CC Switch 同时保持运行。FreeAPI 本身只负责转发或提供地址。

## 可选 Hermes 兼容补丁

[`integrations/hermes/`](integrations/hermes/) 保存了作者使用 FreeAPI + DeepSeek 时遇到的重复思考字段问题的临时补丁。它单独安装，不随应用自动启用；作用范围和卸载方式见该目录说明。

## 文章

- [DeepSeek v4.1 Flash 部署在内网，怎么拿到本机用？](articles/freeapi-zhihu.md)：面向普通读者的 FreeAPI 3.0 介绍，含配图和知乎发布版式。另有[渲染版 HTML](articles/freeapi-zhihu.html) 和[图片与 Markdown 打包](articles/freeapi-zhihu-assets.zip)。

## 卸载

从菜单选择「退出并关闭隧道」，然后把 FreeAPI 从应用程序文件夹拖到废纸篓。iCloud Drive 中的 `FreeAPI` 文件夹、本机配置目录 `~/Library/Application Support/FreeAPI`、钥匙串中的 `local.freeapi.apikey` 条目和下载的 DMG 可按需删除。没有系统后台服务需要卸载。Hermes 插件需按其独立说明移除。

## 仓库边界

本仓库包含应用源码、生成的应用图标、构建脚本、脱敏配置示例、视觉稿、文章及可选兼容补丁。真实地址、SSH 密钥、API Key、运行日志和会话数据保留在本机。不要将自己的配置或客户端数据库提交到仓库。
