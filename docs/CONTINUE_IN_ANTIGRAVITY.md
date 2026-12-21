# 如何在任意电脑的 Antigravity 客户端继续我们的项目

只需 3 步，即可在任何新电脑上让 Antigravity 瞬间恢复完整上下文并继续迭代 **原感提词（PurePrompter）**：

---

## 第 1 步：把仓库克隆到新电脑

```powershell
git clone https://github.com/EricCheng0122/PurePrompter.git
cd PurePrompter
```

在 Antigravity 客户端中打开这个 `PurePrompter` 文件夹作为工作区。

---

## 第 2 步：给新对话发这段「一键接力提示词」

直接复制下面这段话发给 Antigravity 即可：

```text
请继续迭代我的 iOS 项目「原感提词（PurePrompter）」，GitHub 仓库地址：https://github.com/EricCheng0122/PurePrompter
1. 如果当前工作区还没有仓库代码，请先帮我 git clone 到当前目录；
2. 先完整阅读仓库里的 README.md、docs/PROJECT_CONTEXT.md 和 docs/DEV_LOG_AND_DECISIONS.md，了解完整背景、架构和 iPhone 17 Pro Max 10 条真机排坑铁律；
3. 每次迭代完成后，请按固定发版流程执行：升级 project.yml 版本号 → 同步更新 README.md 更新记录与 docs/ 文档 → 提交并推送到 GitHub 触发云端单测与编译 → 打 tag（正式版 `vX.Y.Z` 自动发 Release 并更新 `docs/apps.json`；测试版 `vX.Y.Z-beta.N` 自动发 Pre-release 且严格不改 `docs/apps.json`）→ 如需本地安装可下载 PurePrompter.ipa 到本地 builds/ 目录。

本次需要迭代的新需求如下：
- （在这里写你的新想法或要改的地方）
```

---

## 第 3 步：新电脑若要让 Agent 自动推代码 & 下 `.ipa`

如果新电脑还没登录 GitHub CLI，运行一次即可（如有本地代理，先设 `HTTP_PROXY` / `HTTPS_PROXY`）：

```powershell
gh auth login -h github.com -p https -w -s workflow
```

---

## 常用快捷指令参考

- **直接下载永久保存的最新版安装包**：打开 https://github.com/EricCheng0122/PurePrompter/releases 下载最新的 `PurePrompter.ipa`。
- **USB 抓取 iPhone 崩溃日志（排查真机问题时）**：
  ```powershell
  pip install pymobiledevice3
  python -m pymobiledevice3 crash ls
  ```
- **下载最新一次云端编译的 `.ipa`**：
  ```powershell
  gh run list --limit 3
  gh run download <runId> -n PurePrompter-iOS-IPA -D dist
  ```
