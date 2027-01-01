# Space Helper macOS 发布

稳定版面向 Apple Silicon 和 macOS 14 或更新版本。发布机需要 Swift 6、Python 3.11 或更新版本、Git 和已登录的 GitHub CLI。登录钥匙串需要经验证的 `SpaceHelper Local Signing` 代码签名身份，以及 `space-helper-release` 账户下的 Sparkle Ed25519 私钥。两把私钥的加密备份由维护者保管。

## 准备与发布

在 `main` 上提交要发布的源码和 Markdown 更新说明。使用比上一次发行版更高的版本和构建号。新克隆在维护者的本机启用一次仓库钩子。

```sh
git config --local core.hooksPath .githooks
```

以下以发布 `0.1.3`（build 78）为例。准备阶段会读取公开 `main` 的位置，只在本机生成发布产物。

```sh
python3 Scripts/release-macos.py --version 0.1.3 --build 78 --notes docs/releases/0.1.3.md
```

脚本从指定 Git 提交构建签名应用，运行 `SpaceHelperAppTests`，对打包后的应用执行 API 冒烟测试，从 ZIP 解包复核签名并验证 Sparkle 签名，然后写入 `build/releases/`。同一版本再次运行会核对原提交、更新说明和产物摘要，并复用 ZIP。

从 0.2.0 起，公开包固定包含普通后台和按需启动的特权服务，两者均由用户主动启用。构建时隔离本地环境开关。新建和复用归档时都会解压核验两个服务的签名、可执行文件摘要、启动配置与组件范围，并拒绝预览数据路径。可用 `python3 Scripts/test_release_guards.py` 离线检查这些边界。

公开检查覆盖远端 `main` 以来的每个提交和准备好的发布资产。查看输出的变更清单，核对新增或改动的截图、文档、提交元数据和更新说明。扫描会拦截常见凭据、本机路径和诊断数据，审阅时还要看名称、图片和文字的实际含义。确认可公开后，用输出的 Review ID 记录本次审查。

```sh
python3 Scripts/release-macos.py --version 0.1.3 --build 78 --notes docs/releases/0.1.3.md --record-reviewed REVIEW_ID
python3 Scripts/release-macos.py --version 0.1.3 --build 78 --notes docs/releases/0.1.3.md --publish
```

发布入口复核本机记录、目标提交、版本、构建号、更新说明及各资产的 SHA-256，通过后推送公开 `main` 和相应标签。脚本校验 GitHub Release 的公开下载，再通过 GitHub Actions 部署 Sparkle appcast 并更新 Homebrew cask。

发布中断后用相同参数、提交和输出目录继续。若本地 `HEAD` 已移动，用 `--commit` 指定已审核的完整提交 ID。若远端出现其它提交或待发布内容发生变化，重新生成并审阅 Review ID。记录保存在被 Git 忽略的 `build/public-review/`。

## 仅推送源码

```sh
python3 Scripts/public_review.py
python3 Scripts/public_review.py --record-reviewed REVIEW_ID
git push origin HEAD:refs/heads/main
```

在记录前按同样标准审阅输出。推送钩子使用 Git 提供的目标引用和远端基线，在本机检查对应记录。发布标签还需要相应版本的发布记录。

## 验收

- 从 GitHub 下载 ZIP，核对签名和 SHA-256，按 README 验证首次打开及完全磁盘访问。
- 在干净的测试 Mac 上通过 `brew install --cask ppggff/tap/space-helper` 验证安装和版本，确认应用可发起 Sparkle 检查。
- 用两个构建验证 Sparkle 原位安装和重启，核对升级前后完全磁盘访问、配置、索引及历史。保留旧版和测试结果直至验收结束。
