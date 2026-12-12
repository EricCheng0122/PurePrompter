# 原感提词（PurePrompter）

专为 **iPhone 17 Pro Max** 前置口播自拍打造的原生高清提词相机（Swift / SwiftUI + 原生 `AVFoundation`）。

---

## 核心特性

1. **原生 4K 60fps SDR 直出（零美颜、零多余锐化）**
   - 直接调用苹果前置摄像头硬件编码管线（HEVC），强制关闭杜比 HDR（输出标准 SDR，导入剪映/PR 不发灰）。
   - 支持切换 **4K 60fps / 4K 50fps / 4K 30fps**。
   - 预览保持镜面自拍习惯，成片默认**自动翻正**（手拿哈药瓶身/包装时文字为正向），也可在设置里随时切换。
2. **固定色温 + 50Hz 室内灯光防闪烁**
   - **固定色温**：支持「自动 / 一键锁定当前色温 / 手动 K 值精调（3000K~7500K + 快捷预设）」，口播全程不飘色。
   - **50Hz 防闪烁**：开启后锁定 **1/100s**（30fps 下为 1/50s）抗频闪快门，同时内置平滑自动 ISO 回路（并支持曝光补偿 EV 与棚拍锁 ISO）。
3. **大疆外接麦识别 + 实时动态电平条**
   - 顶部实时显示当前收音设备名（插上 Type-C 大疆麦自动亮绿标提示），配合 10 段动态音量电平条与爆音红框预警，开拍前一眼确认收音正常。
4. **顺手提词器 & 轻量脚本本**
   - 提词窗口紧贴顶部前置镜头下方，减少眼神飘移。
   - **0.1 档精细控速**（1.0x ~ 10.0x），录制中也可随时点 `- / +` 微调或一键暂停/继续滚动。
   - 手指直接在文字区上下滑动即可跳句定位，无极拖拽底部大热区调节窗口高度。
   - **前 3 秒钩子高亮**：首段文字自动以暖黄色加粗高亮，内置按产品分类的轻量脚本本，支持**一键粘贴剪贴板（微信/飞书）**。
5. **拍完直存相册 + 大按钮一键删废片**
   - 停录即刻自动保存进 iPhone 系统相册，底部常驻大号 **「已存相册 · 回看」** 与 **「删刚拍废片」** 按钮；删除废片后提词自动回顶，马上开拍下一条。

---

## Windows 电脑云端打包 `.ipa` + SideStore 安装步骤

无需 Mac，直接利用 GitHub Actions 免费云端 Apple Silicon 编译机生成 `.ipa`：

### 第一步：推送代码到 GitHub 并自动构建 `.ipa`
1. 在 [GitHub](https://github.com) 新建一个仓库（例如 `PurePrompter`，设为 **Public** 可无限使用免费 macOS 构建时长；**Private** 也有免费额度）。
2. 在本目录打开 PowerShell，执行：
   ```powershell
   git init
   git add .
   git commit -m "init PurePrompter v1"
   git branch -M main
   git remote add origin https://github.com/<你的用户名>/PurePrompter.git
   git push -u origin main
   ```
3. 打开 GitHub 仓库顶部的 **Actions** 页面，等待 **`Build PurePrompter iOS IPA`** 跑完（约 2~3 分钟变成绿色勾）。
4. 点进该次构建记录，在最下方 **Artifacts** 区域点击下载 **`PurePrompter-iOS-IPA`**，解压得到 **`PurePrompter.ipa`**。

### 第二步：用 SideStore 安装到 iPhone 17 Pro Max（之后手机 Wi-Fi 免插线续签）
1. 首次在 Windows 电脑上按 [SideStore 官方指引](https://sidestore.io/) 用数据线给 iPhone 装好 **SideStore**（同时在 iPhone 上开启「设置 → 隐私与安全性 → 开发者模式」）。
2. 把刚才下载的 `PurePrompter.ipa` 通过微信文件传输助手、AirDrop 或数据线传到 iPhone 的「文件」App 里。
3. 打开 iPhone 上的 **SideStore**，确保 WireGuard / StosVPN 已连接，点击左上角 **`+`** 选择 **`PurePrompter.ipa`** 安装即可。
4. 之后每 7 天在手机上打开 SideStore 点一下 **Refresh All** 即可免电脑续签。

> **备选更简单方式（Sideloadly）：** 如果不想折腾 SideStore，也可以在 Windows 安装 [Sideloadly](https://sideloadly.io/)，用 USB-A 转 Type-C 线把 iPhone 17 Pro Max 接到主板后置红色 USB 口，直接把 `PurePrompter.ipa` 拖进 Sideloadly 输入 Apple ID 点 Start 即可装入手机（每 7 天插一次线续签）。
