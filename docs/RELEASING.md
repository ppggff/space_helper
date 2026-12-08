# Space Helper macOS 发布

稳定版面向 Apple Silicon 和 macOS 14 或更新版本。发布机需要 Swift 6、Python 3.11 或更新版本、Git 和已登录的 GitHub CLI。登录钥匙串需要经验证的 `SpaceHelper Local Signing` 代码签名身份，以及 `space-helper-release` 账户下的 Sparkle Ed25519 私钥。两把私钥的加密备份由维护者保管。

## 准备与发布

在 `main` 上提交要发布的源码和 Markdown 更新说明。使用比上一次发行版更高的版本和构建号。下方以首次发行 `0.1.0`（build 41）为例。

```sh
python3 Scripts/release-macos.py --version 0.1.0 --build 41 --notes docs/releases/0.1.0.md
```

默认只在本机准备产物。脚本从指定 Git 提交构建签名应用，运行自检，从 ZIP 解包复核签名，验证 Sparkle 签名，再写入 `build/releases/v0.1.0/`。同一版本再次运行会核对原提交、更新说明和产物摘要，并复用 ZIP。

推送源码前，核对将公开的提交、分支和标签。只推审过的 `main`。仓库的 Pages 构建来源使用 GitHub Actions。源码就绪后，用相同参数加上 `--publish`。

```sh
python3 Scripts/release-macos.py --version 0.1.0 --build 41 --notes docs/releases/0.1.0.md --publish
```

脚本验证源码已在公开 `main` 上，推送对应标签，准备 GitHub Release 草稿并校验资产，确认公开下载后才发布 Pages 上的 Sparkle appcast 和 Homebrew cask。Pages 从所选的公开 Release 下载 `appcast.xml`。脚本回读 Pages 的文件确认生效。发布中断后使用相同参数和输出目录继续。若本地 `HEAD` 后来移动，用 `--commit` 指定最初的完整提交 ID。

## 验收

- 从 GitHub 下载 ZIP，核对签名和 SHA-256，按 README 验证首次打开及完全磁盘访问。
- 在干净的测试 Mac 上通过 `brew install --cask ppggff/tap/space-helper` 验证安装和版本，确认应用可发起 Sparkle 检查。
- 用两个构建验证 Sparkle 原位安装和重启，核对升级前后完全磁盘访问、配置、索引及历史。保留旧版和测试结果直至验收结束。
