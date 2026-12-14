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
请先阅读仓库里的 README.md、docs/PROJECT_CONTEXT.md 和 docs/DEV_LOG_AND_DECISIONS.md，了解「原感提词（PurePrompter）」的完整背景、代码架构、iPhone 17 Pro Max（iOS 27.2）真机排坑铁律和 GitHub Actions 云端打包流程。
读完后帮我继续迭代以下新需求：
1. （在这里写你的新想法或要改的地方）
改完请顺便升级 project.yml 版本号、更新 README.md 更新记录与 docs 文档、推送到 GitHub 触发云端构建；编译完成后帮我把新 PurePrompter.ipa 下载到本地，并同步发布对应版本的 GitHub Release（将 PurePrompter.ipa 上传到 Assets）。
```

---

## 第 3 步：新电脑若要让 Agent 自动推代码 & 下 `.ipa`

如果新电脑还没登录 GitHub CLI，运行一次即可（如有本地代理，先设 `HTTP_PROXY` / `HTTPS_PROXY`）：

```powershell
gh auth login -h github.com -p https -w -s workflow
```

---

## 常用快捷指令参考

- **直接下载永久保存的 `v1.1.0` 安装包**：打开 https://github.com/EricCheng0122/PurePrompter/releases 下载 `PurePrompter.ipa`。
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
