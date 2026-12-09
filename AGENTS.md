# AGENTS.md

FreeAPI 是 macOS 菜单栏代理工具，本文件记录仓库的工作约定，重点是版本发布和 GitHub Release 维护。

## 日常改动

- 直接在 `main` 上提交，不建功能分支，不建 PR。
- 提交信息用英文祈使句，一行说清做了什么，例如 `Add an opt-in launch-at-login setting`。
- 提交前跑 `./scripts/check.sh` 和 `./scripts/test.sh`；prek 钩子会再跑一遍。
- 涉及配置结构时同步 `AppConfiguration.currentVersion` 并提供迁移，不能只改 `Backends` 字段。

## 版本号

版本只在 `Resources/Info.plist` 维护。`CFBundleShortVersionString` 是语义化版本，`CFBundleVersion` 是构建号，每次发版加 1。主窗口侧栏读取应用包中的版本，打包脚本用同一版本命名 DMG。README 的安装说明适用于各版本。

版本策略：新功能升 minor，修复升 patch，配置文件结构破坏性变更才升 major。

## 发布流程

```bash
# 1. 确认工作区干净、检查和测试通过
git status
./scripts/check.sh
./scripts/test.sh

# 2. 读取已更新的版本，后续命令在同一终端使用这些变量
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
tag="v${version}"
dmg="dist/FreeAPI-${version}.dmg"
git add Resources/Info.plist
git commit -m "Bump the version to ${version}"

# 3. 打附注 tag，标题固定为 FreeAPI X.Y.Z
git tag -a "$tag" -m "FreeAPI ${version}"

# 4. 推送 main 和 tag，两者都要推
git push origin main
git push origin "$tag"

# 5. 本地构建 Universal DMG，产物在 dist/
./scripts/package.sh universal
# 产物为 "$dmg" 与 dist/SHA256SUMS
```

推送后 CI 会在 macOS 15 上跑检查并构建 DMG 作为 Actions 产物（`FreeAPI-macOS`）。等它通过再发布，不要写轮询脚本盯着。

## 创建 GitHub Release

tag 已经在远端且 CI 通过后，用 `gh` 创建 Release 并上传两个附件。下例从标准输入读取人工撰写的中文发布说明，在终端输入正文后按 Ctrl-D 结束。

```bash
gh release create "$tag" "$dmg" dist/SHA256SUMS \
  --verify-tag --title "FreeAPI ${version}" --notes-file -
```

发布要点：

- Release 标题与附注 tag 的说明都是 `FreeAPI X.Y.Z`，tag 名为 `vX.Y.Z`。
- 正文用中文，先列更新内容（按 `git log v<上一个>..HEAD --oneline` 归纳，面向用户而不是逐条抄提交），再写安装与校验说明。
- 安装说明写明 macOS 15 或更新版本、退出旧版后将应用拖入 Applications、构建使用 ad-hoc 签名且未经公证。下载 DMG 和 `SHA256SUMS` 后，可在同一目录运行 `shasum -a 256 -c SHA256SUMS`。
- 附件只放 `FreeAPI-X.Y.Z.dmg` 和 `SHA256SUMS`，不要上传 `build/` 中间产物。
- 不把已发布的历史 Release 当作可随意改写的对象：正文可以修错别字，附件和 tag 不要悄悄替换。

## Release 页面维护

以下是按需单独执行的命令。维护历史版本时，先将 `tag` 设为该 Release 的实际标签。

```bash
gh release list                              # 看现有版本
gh release view "$tag"                       # 看正文和附件
gh release view "$tag" --json assets --jq '.assets[].name'
gh release edit "$tag" --notes-file notes.md # 改正文
gh release upload "$tag" "dist/FreeAPI-${tag#v}.dmg" --clobber   # 替换附件
gh release delete "$tag"                     # 删 Release，tag 仍在
```

- 附件损坏或漏传时用 `--clobber` 重传，并在正文里补一句修正说明。
- 删除 Release 前先确认：外部文章（如 `articles/freeapi-zhihu.md` 里的下载链接）是否引用该 tag，tag 本身是否还有人依赖。
- 已发表文章里指向旧版本（`v3.0.0`）的链接保持可用，不要为了新版本去改文章内容。

## 发版后的验证

- `gh release view <tag> --json assets` 确认 DMG 和 `SHA256SUMS` 都在。
- 下载并挂载 DMG，启动其中的应用或从中安装的新版本。核对主窗口侧栏显示的完整版本、应用包 `Info.plist` 的版本、DMG 文件名和 tag 中的版本一致。
- 新功能要在真实应用里点一次，菜单栏应用的界面状态（登录项、隧道连接）无法靠类型检查覆盖。
