# 原感相机（PurePrompter）

专为 **iPhone 17 Pro Max** 信息流口播与产品实拍打造的原生高清提词相机（Swift / SwiftUI + 原生 `AVFoundation`）。

> 换电脑继续开发或查看完整历史决策，请直接阅读：
> - 产品背景与完整需求：[docs/PROJECT_CONTEXT.md](docs/PROJECT_CONTEXT.md)
> - v1.0.0 → v2.2.0 开发与真机排坑日志：[docs/DEV_LOG_AND_DECISIONS.md](docs/DEV_LOG_AND_DECISIONS.md)
> - 任意电脑 Antigravity 无缝接力指南：[docs/CONTINUE_IN_ANTIGRAVITY.md](docs/CONTINUE_IN_ANTIGRAVITY.md)

### 换电脑 / 新对话继续开发：一键接力提示词（点右上角直接复制）

```text
请继续迭代我的 iOS 项目「原感相机（PurePrompter）」，GitHub 仓库地址：https://github.com/EricCheng0122/PurePrompter
1. 如果当前工作区还没有仓库代码，请先帮我 git clone 到当前目录；
2. 先完整阅读仓库里的 README.md、docs/PROJECT_CONTEXT.md 和 docs/DEV_LOG_AND_DECISIONS.md，了解完整背景、架构和 iPhone 17 Pro Max 10 条真机排坑铁律；
3. 每次迭代完成后，请按固定发版流程执行：升级 project.yml 版本号 → 同步更新 README.md 更新记录与 docs/ 文档 → 提交并推送到 GitHub main 触发云端编译 → 等编译通过后下载最新 PurePrompter.ipa 到本地 builds/ 目录供我安装测试 → 同步发布对应版本 GitHub Release（将 PurePrompter.ipa 上传到 Assets）并更新 docs/apps.json（SideStore 订阅源）。

本次需要迭代的新需求如下：
```

---

## 核心特性（v2.2.0）

1. **前后置多帧率多码率原生 4K / 1080P SDR 直出（零美颜、零 B 帧闪烁）**
   - 直接调用苹果底层硬件编码管线（HEVC Main Profile，关闭 B 帧重排输出纯 `IPPP...`，GOP = 帧率，锁定 `420v` 8-bit Video Range + Rec.709 色彩属性），强制输出标准 SDR（关闭杜比 HDR，导入剪映/PR 不发灰）；支持 **4K 60 / 50 / 30 / 25fps 与 1080P 60fps**（其中 4K 25fps + 1/50s 原生契合国内 50Hz 灯光），并提供 **标准（45M）/ 高清（65M）/ 电影（88M）** 三档码率自由切换。
   - **原生最宽视角 FOV + 后置三档防抖 + 竖屏方向锁**：前置防抖默认关闭还原零裁切最宽视角，后置支持「关闭 / 标准 / 增强」三档防抖；默认基于 `RotationCoordinator` 锁定竖屏基准角防架机微倾误录成横屏。
   - **所见即所得 9:16 精准取景器 + 物理多镜头实时倍率与归位**：28pt 等高液态玻璃顶栏干净落位在灵动岛下方黑边区（零遮挡演员额头），12pt 连续圆角 Tally 红框精准包裹真实 9:16 成片画幅；格式优选硬件相位自动对焦（PDAF），支持**四边刻度光学对焦框、50Hz 点测光长按锁 AF/AE、上下滑调 EV、后置捏合变焦实时显示倍率（如 `1.6x`）与再点当前镜头一键丝滑归位原生 `1.0x/2.0x`**。
2. **录制自动锁色防呼吸 + 50Hz 无闪白防闪烁 + 待机风险前置**
   - **录制期自动锁定白平衡与曝光**：开录瞬间锁死当下白平衡与 ISO（顶部提示 `录锁`），杜绝举产品瓶身或走动时偏色与曝光呼吸；停录自动恢复待机平滑测光。
   - **50Hz 室内灯光防闪烁**：切入 1/100s（25/30fps 下 1/50s）时按快门比值等比换算初始 ISO 消除瞬时爆白，采用 1% 相对步进阈值避免低 ISO 死锁，ISO 触底触发过曝提示；底部右下角展示预计可录时长，顶栏常驻画质/色温/温控/AE-AF 锁状态，进出回看 1:1 复原光学快照。
   - **iOS 原生相机 + 液态玻璃质感界面与图标**：全面升级为苹果原生液态玻璃设计语言（`AppleNativeDesign`，`.ultraThinMaterial` + 镜面高光描边）：原生圆形焦段镜头切换轨道、双环快门键与正圆玻璃侧键、液态玻璃顶栏与底部调参抽屉，配拉丝钛金属原生相机风格 App 图标；同时保持全套底层稳定性（连续快拍 FIFO 串行存相册与绑定目标删片、预览/录制防抖策略对齐、异步外部导稿队列、独立轻量相机异常横幅与按 `recordingID` 归属的技术诊断）。
3. **L/R 双声道大疆麦电平 + 蓝牙防抢麦 + 录制期 100% 禁震**
   - 动态解析单声道/交错与非交错双声道（完美适配 **DJI Mic 双 TX 分轨**），提供 L/R 独立电平与 Peak Hold 监测；Auto 路由默认 `USB 外接麦 > 机内麦`，默认禁止蓝牙 HFP 静默抢麦（避免无意降成 16kHz 电话音质，仍支持手动切换蓝牙耳机麦）。
   - 外接麦仅连接收器 / 无电平波动时继续提供顶部脉冲提醒与开录前强拦截；**录制中严禁触发任何震动马达反馈**，彻底保护 OIS 镜头与收音纯净度。
4. **Windows 多路批量进稿 + 离线中文语音跟读 v2 + 全宽贴顶与构图避让提词**
   - **无摩擦批量进稿 & 全库备份**：支持微信/企微/文件 App「用原感提词打开」`{MMDD}提词导入.json` / 备份 JSON / `.txt`，剪贴板一键智能拆条与全库 JSON 导出备份（防 SideStore 重装丢稿）。
   - **片场顺拍队列**：动态产品线分类（废除硬编码）、拍摄日期场次、`#01` 顺序编号、拖拽调序、已拍 OK 标记、净字数与预计口播时长估算，主屏一键切「上一条 / 下一条」；支持「移动/归位」上下拖动提词框、右下角拇指热区大号「隐藏提词 / 显示提词」一键清屏查看全屏构图（拍摄中自动隐藏），以及「不滚动」静止提词模式。
   - **防丢跟离线语音跟读 v2**：行首角色名（`演员：`）与括号动作/景别提示自动弱化为青灰小字并剔除出语音匹配与字数统计；升级词组级多音字注音（修 `红参/阿胶`）、数字双向展开（`99↔九十九`）、`n/l`/`f/h`/`r/l` 模糊音、增量尾窗分词、气口静音 48s 无感续租、**NG 原地重念宽窗自动回弹**与**已读渐暗（45%）**；采用全宽贴顶提词布局紧贴前摄，统一底部暂停/继续控制权，严格保持零倒计时与分段不回顶习惯。
5. **生产级防丢片抢救 + 回看强制扬声器外放与逐帧拖动**
   - **多重保片与崩溃抢救**：录制落盘迁至 `Application Support/PendingRecordings/`，系统来电/中断立即安全收尾 Writer，写入失败保留已落盘 10 秒分段，启动自动扫描并一键抢救断片入相册；录制中每 5 秒巡检余量防写满，入相册真正完成后才释放后台任务并即删暂存原片（告别双倍 4K 占用）。
   - **高效率飓风式成片图库 & 全屏胶片带快审（v2.2.0）**：底部配备 `126×42pt` 左右严格对称液态玻璃大双翼（**「成片库 ↔ 隐藏提词」**），点击直达对标飓风相机的 **全屏横向胶片带预览页**（双胶囊无遮挡逐帧进度条、左右拨胶片缩略图秒切多条空镜/口播对比、长按画面 `2.0x` 倍速快审、删废片自动切下一条不误退、标为佳片同步系统相册收藏 `★`、AirDrop 导出）与 **5 列高密无缝图库**（`本场实拍 / 原感片库 / 系统相册` 悬浮毛玻璃切换 + 多选批量删/导出，`PHCachingImageManager` 滑动缓存 + 零双倍存储轻量索引）。

---

## 目录结构

```text
PurePrompter/
├── project.yml                           # XcodeGen 工程配置（iOS 17.0+, Xcode 16.4, Swift 5 + PurePrompterTests）
├── .swiftlint.yml                        # 轻量 SwiftLint 静态安全检查配置
├── .github/workflows/build-ipa.yml       # GitHub Actions 双 Job CI（单测 + 编译校验 + Release / SideStore 分流）
├── docs/
│   ├── PROJECT_CONTEXT.md                # 业务背景与完整需求规格
│   ├── DEV_LOG_AND_DECISIONS.md          # v1.0.0 → v2.1.3 迭代记录与 10 条真机铁律
│   ├── CONTINUE_IN_ANTIGRAVITY.md        # 换电脑 Antigravity 一键接力指南
│   └── apps.json                         # SideStore / AltStore 正式版一键更新订阅源
├── PurePrompterTests/                    # XCTest 单元测试（iOS Simulator CI 自动运行）
└── PurePrompter/
    ├── App/PurePrompterApp.swift         # App 入口与 onOpenURL 外部文件导入
    ├── Models/
    │   ├── CameraSettings.swift          # 镜头、25-60fps、三档码率、防抖、安全区、全宽提词配置与线程安全快照
    │   ├── LiveHUDModels.swift           # 隔离态 AudioMeterModel / RecordingTimerModel / CameraTelemetryModel / PrompterRuntimeState
    │   ├── ScriptItem.swift              # 容错 Codable 脚本模型与导入 Wire Schema
    │   ├── ScriptImportCodec.swift       # 纯 Foundation 导入编解码器（UTF-8/UTF-16 BOM/GB18030 + 2MB 剪贴板上限）
    │   ├── ScriptStore.swift             # 后台异步脚本导入、按日自动分场、当前拍摄置顶与原子持久化存储
    │   ├── ClipLibraryStore.swift        # 零双倍存储 PHAsset localIdentifier 片场图库轻量索引
    │   └── ScriptImportBus.swift         # 外部文件 URL 导入总线
    ├── Services/
    │   ├── CameraManager.swift           # 相机门面与状态编排（委托下列单一职责协作者）
    │   ├── Camera/
    │   │   ├── CameraTestableProtocols.swift          # Clock / SessionRunning / PhotoSaving / AssetWriterFactory 可测边界
    │   │   ├── CameraPermissionAndStartupCoordinator.swift # 零点击串行 TCC 权限状态机（相机→麦克风）
    │   │   ├── CaptureSessionConfigurator.swift       # 镜头解析、SDR 格式优选与 RotationCoordinator
    │   │   ├── CameraHardwareControlService.swift     # 白平衡、50Hz Auto-ISO、AF/AE 锁、EV 与变焦控制
    │   │   ├── CameraAudioRouteCoordinator.swift      # AVAudioSession、回看强制外放与多麦路由热插拔
    │   │   ├── RecordingLifecycleCoordinator.swift    # 回看光学快照、前后台暂停与 backgroundTaskID 编排
    │   │   ├── CaptureAssetWriterPipeline.swift       # 4 级兜底 HEVC Writer 管线与 PTS 真实媒体时长计算
    │   │   ├── AudioMeterDSP.swift                    # 零堆分配 vDSP 单/双声道电平与 Peak Hold
    │   │   ├── AutoISOController.swift                # 50Hz 等比初值 + EMA + 低 ISO 相对步进控制器
    │   │   ├── ExternalMicSilenceDetector.swift       # 外接麦静默滑动窗口检测状态机
    │   │   ├── LevelMotionProcessor.swift             # 3D 重力→双轴水平仪纯算法状态机
    │   │   ├── PendingRecordingStore.swift            # PendingRecordings 断片扫描与清理
    │   │   └── RecordingDiagnosticsService.swift      # 本地技术诊断摘要（OSSignposter + MetricKit 零上传）
    │   ├── CameraHardwareSyncCoordinator.swift # Combine 去抖集中硬件参数同步（解耦抽屉副作用）
    │   ├── CameraLevelMotionManager.swift # CoreMotion 双轴水平仪与隔离态 LevelHUDModel（60Hz 死区去重）
    │   ├── ScriptTextParser.swift        # 纯 Foundation 台词清洗、高置信角色白名单与单一 UTF-16 坐标系
    │   ├── Voice/
    │   │   ├── MandarinSpeechTokenizer.swift # 词组多音字、大小写不敏感单位、全角归一化与万/亿数词展开
    │   │   └── VoiceScriptMatcher.swift      # 零分配 1D 滚动 DP 三层滑动窗口匹配器
    │   ├── VoiceFollowEngine.swift       # 离线中文语音跟随 v2（气口续租/NG 回弹/已读渐暗）
    │   └── PhotoLibraryManager.swift     # 直存系统相册、AVAsset 时长兜底、即删暂存原片与删废片
    ├── Views/
    │   ├── MainCameraView.swift          # 录制纯净态主界面与隔离态装配层
    │   ├── MainCamera/                   # MainCameraViewModel、顶栏、底栏、单 Canvas 电平、横幅与纯布局计算
    │   ├── CompositionOverlayView.swift  # 三分网格 + 抖音/小红书安全区参考框（纯预览层）
    │   ├── CameraLevelHUDView.swift      # 独立 Canvas 双轴电子水平仪（仅订阅 LevelHUDModel）
    │   ├── CameraPreviewView.swift       # 预览、点按对焦、长按 AF/AE 锁、上下滑 EV 与捏合变焦
    │   ├── TeleprompterOverlayView.swift # 全宽贴顶提词、拖动避让/一键隐藏、CADisplayLink 丝滑滚动与已读渐暗
    │   ├── CameraSettingsSheet.swift     # 底部半透明实时调参抽屉 + 偏好设置与技术诊断导出
    │   ├── ScriptListView.swift          # 按日自动分场拍摄队列、当前拍摄置顶与同日覆盖更新保护
    │   ├── MediaLibraryViews.swift       # 飓风式 5 列高密成片图库 + 全屏横向胶片带快审页
    │   └── LastClipPlayerView.swift      # 停相机强制扬声器外放回看控制器 + 2.0x 长按倍速快审
    └── Resources/
        ├── Info.plist
        ├── PrivacyInfo.xcprivacy         # Apple Required Reason API 隐私清单
        └── Assets.xcassets/
```

---

## 安装到 iPhone（无需 Mac）

- **方式一（推荐 · 手机端一键更新，配置一次后不再需要电脑）**：在 iPhone 上安装 [SideStore](https://sidestore.io/)，在 Sources 中添加本仓库订阅源即可随时一键覆盖更新与续签：
  ```text
  https://raw.githubusercontent.com/EricCheng0122/PurePrompter/main/docs/apps.json
  ```
- **方式二（Windows Sideloadly 有线/无线安装）**：
  1. 直接在 [GitHub Releases](https://github.com/EricCheng0122/PurePrompter/releases) 下载最新的 **`PurePrompter.ipa`**（或在推送代码后从 **Actions → PurePrompter-iOS-IPA** 下载最新构建）；
  2. 在 Windows 上打开 [Sideloadly](https://sideloadly.io/)（支持 USB 有线或同 Wi-Fi 无线），选入 `PurePrompter.ipa` 点 **Start** 安装；
  3. 首次安装后在 iPhone 打开 **设置 → 通用 → VPN 与设备管理（信任）** → **隐私与安全性 → 开发者模式（打开并重启）** 即可使用。

---

## 更新记录

| 版本 | 核心更新内容 |
| :--- | :--- |
| **v2.2.0** | **飓风式成片图库 & 胶片带快审 + 液态玻璃对称双翼 + 8 项底层硬伤根治正式版（应用名：`原感相机`）**：① **新增飓风相机同款片场成片系统**：全屏横向胶片带快审页（双胶囊悬浮进度条、居中放大胶片带秒切前后多条空镜/口播对比、删废片自动切下一条连审不误退、标为佳片同步系统相册收藏 `★`、长按画面 `2.0x` 倍速快审、下滑关闭与 AirDrop 导出）+ 5 列无缝高密图库（`本场实拍 / 原感片库 / 系统相册` 悬浮液态玻璃栏 + 多选批量删除/导出，基于 `ClipLibraryStore` 零双倍存储索引与 `PHCachingImageManager` 120Hz 缓存）；② **拍摄主屏空间几何与对称双翼重塑**：28pt 等高顶栏上移入黑边不挡额头，12pt 圆角 Tally 红框精准包裹真实 9:16 画幅；删掉提词框下冗余切稿行与多余小角标，底部升级为 `126×42pt` 严格对称大双翼（`成片库 ↔ 隐藏提词`）并将余量移至镜头栏右侧；统一三段式液态玻璃提词舱、语速/字号按住连调、点取景画面秒收参数抽屉、四边刻度光学对焦框、后置镜头实时显示 `1.6x` 变焦倍率且再点一键归位 `1.0x`，配全新满版深空钛金大口径光学镜头图标并校准全局 14 处「原感相机」名称；③ **8 项底层代码与语音硬伤修复**：`fetchAVAsset(for: clip)` 锁定精确 ID 防删错片、多任务独立 `UIBackgroundTask` 引用计数池防连续录制切后台丢片、消除回前台双重 `start()` 曝光连闪、50Hz 长按锁焦补齐点测光、`AudioLevelStreamModel` 拆分实现未插外接麦时路由/横幅 0 重绘 + 框高拖拽冻结 `bottomInset`、格式优选硬件相位对焦（PDAF）、升级保健品专属分词词库（`朴雪 pu xue` / `黄芪` / `枸杞` / `μg/mcg/IU` / `2支↔两支` / `2000mg↔两千毫克`），恢复 `macos-15` Apple Silicon 编译机并将自动化单测扩充至 88 项全绿通过。 |
| **v2.1.3** | **苹果原生液态玻璃 UI & 图标 + 6 项深度稳定性加固正式版（应用名：`原感相机`）**：① 全新苹果原生风格钛金属相机 App 图标与 iOS 液态玻璃质感界面（圆形焦段镜头切换器、原相机双环快门键、正圆玻璃侧键、通透液态玻璃顶栏/提词框/调参抽屉/回看条）；② 连续快拍相册保存改为 FIFO 串行队列 + 递增 `recordingID` 双保险，回看「删并重拍」绑定精确成片，杜绝乱序覆盖与误删；③ 预览层连接与录制连接对齐防抖策略（并在进出回看、切镜头与中断恢复后同步）；④ 「用原感提词打开」外部文件入口迁至后台异步 FIFO 队列 + `importGeneration` 防覆盖；⑤ 新增独立轻量相机异常横幅（仅真实失败/中断显示，恢复自动清除，绝不恢复旧诊断卡）；⑥ 录制诊断按 `recordingID` 精准归属并保留低存储状态，规范 CI 发布说明过滤，自动化单元测试扩充至 81 项全绿通过。 |
| **v2.1.2** | **实拍手感与所见即所得预览优化（Build 46）**：① 修复拍摄预览画幅比成片更紧的问题——预览层由 `.resizeAspectFill` 改为 `.resizeAspect` 完整呈现真实 9:16 成片画幅（消除 19.5:9 全面屏约 22% 放大与左右裁切），并对焦区增加真实视频矩形守卫，九宫格与抖音/小红书安全区同步约束到真实 9:16 画幅内；② 将「隐藏提词 / 显示提词」统一放大至 40pt 高对比度大胶囊并移至右下角拇指热区，拍摄中自动隐藏；③ 双轴电子水平仪回正指示条由黄色改为高对比度绿色（`#30D158`）。 |
| **v2.1.1** | **PP-001 ~ PP-009 深度体验与工程加固正式版（应用名：`原感相机`）**：① 修复首次安装零点击串行权限死锁（严格 `相机 → 麦克风` 串行且后台返回自动恢复）；② 媒体 PTS 真实成片时长计算（不受封包延迟影响）；③ 移除未用窄列配置并统一全宽贴顶布局；④ 语音跟读大小写单位（`500G`/`250ML`/`10000mAh`）、万级大数与全角字符等长归一化；⑤ 高置信角色白名单防误删「核心成分：/适用人群：」等口播标签；⑥ 脚本导入迁后台异步并修复无 BOM GB18030 乱码 + 2MB 剪贴板上限；⑦ `CameraManager` 进一步职责拆分、新增偏好页本地技术诊断 JSON 导出（含 MetricKit 零上传）与 73 项全量单元测试。 |
| **v2.1.0** | **全量 27 项深度优化重构 + 50 项单测 + 隐私合规正式版（应用名：`原感相机`）**：① 彻底隔离 1Hz 计时与高频遥测/电平/水平仪，消灭录制期预览与主界面整页重绘；② 模块化拆分相机、DSP、水平仪、剧本编解码与语音跟读核心并根治回放幽灵播放、EV 双触发、多场次 UUID 冲突等问题；③ 移除底部「相机待启动」提示弹窗，保持取景界面纯净；④ CI 升级双 Job（iOS Simulator 50 项单测 + SwiftLint + `PlistBuddy` 验签 + `.dSYM` 归档 + 预发布隔离），补齐 `PrivacyInfo.xcprivacy` 与加密合规声明。 |
| **v2.0.4** | **曝光与防误触修复（Build 33）**：进出回看 1:1 精准复原曝光/白平衡/变焦/对焦光学快照防变暗偏色；解除 50Hz 防频闪低 ISO (<47) 数学死锁；新增底栏/顶栏对焦防误触禁区（底部待机 184pt / 录制 136pt）并将录制键热区扩至 92×92。 |
| **v2.0.3** | **构图查看优化（Build 32）**：提词框把手条新增左侧「移动/归位」上下自由拖动与右侧「隐藏/显示提词」一键清屏查看全屏构图与水平仪，恢复后保留滚动进度。 |
| **v2.0.2** | **晨拍紧急修复（Build 31）**：修复 `ZStack` 缺 `.top` 对齐与顶栏 32pt 锁高彻底根治开录下沉；新增「不滚动」静止提词开关；回看页精简为「删并重拍 / 保留并继续」两键；移除提词框下方重复「换稿」按钮。 |
| **v2.0.1** | **紧急真机修复（Build 30）**：根治 4K60 按录制瞬闪与 1080P60 无法录制（4 档真首帧兜底 + 音频 VBR 修复）；提词文字上移紧贴前摄；移除局域网传稿与顶栏电量标志，剩余可录时长移至右下角。 |
| **v2.0.0** | **全面重构跃升版（Build 28）**：① **Windows 批量进稿与备份**：支持微信/企微/文件「用原感提词打开」筹备 JSON/TXT、剪贴板智能拆条与全库备份；废除硬编码产品线，支持 `#01` 顺序队列、拖拽调序、已拍标记与一键切下一条；② **语音跟读 v2 + 录制纯净态**：动作括号与角色名弱化显示并剔除出语音匹配/字数统计，升级多音字/数字展开/气口静音续租/NG 原地回弹/已读渐暗，新增 2pt Tally 红框录制纯净态（注：初版窄列宽调节已于 v2.0.2/v2.1.1 统一收口为全宽贴顶布局）；③ **专业控光收音与全部 P0 稳定修复**：L/R 双声道 DJI Mic 电平表、默认禁蓝牙 HFP 静默抢麦、录制期 100% 禁震、回看停相机强制扬声器外放 + 高热区逐帧精准进度条、长按 AF/AE 锁 + 上下滑 EV + 捏合变焦、4K 25fps + 三档码率 + 后置三档防抖 + 三分网格与抖音/小红书安全区、系统中断保片与崩溃断片启动抢救、全屏零高频重绘。 |
| **v1.5.2** | **全代码专项体检修复**：① 彻底修复 `1080P 60` 报 `-11800/-17691`（改用 `recommendedVideoSettings(forVideoCodecType: .hevc, ...)` 并剥离 H.264 专用字段，增加自动原生 HEVC 保底降级与 `writer.status` 异常防崩保护）；② 语音跟读黄色阅读基准线下移至第 2 行（第 1 行常驻保留刚读完的台词做 1 行安全区）+ 收紧防重复词误跳窗口（`+18` 字、大跨度需 ≥4 字高置信命中），彻底杜绝当前行未读完就消失；③ 前置开启提词框时电子水平仪自动下移避让 `语速/字号` 胶囊，切后置自动回屏幕正中。 |
| **v1.5.1** | **修复电子水平仪（及待机震动）无震动问题**：`AVAudioSession` 在 `.playAndRecord` 录音会话激活时默认静音全部 Taptic Engine 触觉反馈，现显式开启 `setAllowHapticsAndSystemSoundsDuringRecording(true)` 解锁待机震动；同时将水平仪 `.rigid` 震动强度调至 `0.78`、磁吸容差放宽至 `±0.8°`（滞回 `±1.8°`）更跟手，录制中仍 100% 禁震。 |
| **v1.5.0** | **专业双轴电子水平仪 + 顶部直达胶囊 + 参数抽屉分层减负**：① 新增基于 `CoreMotion` 与独立 `Canvas` 的专业双轴电子水平仪（重力矢量无万向节死锁、EMA 低通滤波、±0.4° 磁吸归零 / ±1.2° 滞回防连震、±18° 斜构图自动淡出、>75° 自动切换俯仰拍双十字准星、待机 `.rigid` 机械卡扣轻震、录制中完全静默并淡化为 0.28 幽灵参考态且降频省电，严守零主界面重绘铁律）；② 顶部状态栏拆分为「画质·快门」与「色温」两个独立胶囊，点击直达对应参数 Tab 防拥挤截断，录制计时胶囊旁新增基于真实码率的预计可录时长；③ 底部悬浮抽屉精简为纯高频实时调参，6 项低频偏好开关统一收进抽屉右上角齿轮入口的独立「偏好设置」Sheet。 |
| **v1.4.2** | **修复 `-11822 无法编码媒体` 并恢复原版稳健音频会话**：改用苹果官方 `recommendedVideoSettingsForAssetWriter` / `recommendedAudioSettingsForAssetWriter` 作为硬件安全基底（移除引发拒编的 `AVVideoProfileLevelKey` 与 `sourceFormatHint`），仅精准覆盖高码率（4K60 88 Mbps / 1080P60 35 Mbps）、关闭 B 帧重排（纯 `IPPP...`）与 1 秒 GOP；音频会话回退至稳健原版配置，保持秒开录与严格音画同步。 |
| **v1.4.1** | **紧急修复点击录制延迟 5 秒问题**：彻底移除开录前保留 4K 视频帧缓冲导致的 `CVPixelBufferPool` 枯竭阻塞，改为零视频帧滞留同步起录（`alwaysDiscardsLateVideoFrames = true` + 仅保留 4 包极小 PCM 音频 + 80ms 兜底）、待机期零 `writerQueue` 派发、连接属性按需差量写入并补充 `sourceFormatHint`，恢复秒开录手感同时保持严格音画同步与 88 Mbps 高码率。 |
| **v1.4.0** | **高码率母带级编码 + 48kHz 立体声与严格音画同步 + 1080P 60fps**：① 4K 60fps 提至 **88 Mbps** HEVC（纯 `IPPP...` 关闭 B 帧消除清晰度闪烁、GOP=fps、锁定 `420v` + Rec.709）；② 新增 **1080P 60fps（35 Mbps 高码率）** 档位降低发热同时保留大后期空间；③ 内置麦升级 48kHz 立体声并随前后镜头自动指向，开录等待首帧音视频双到达取 `max(vPTS, aPTS)` 严格对齐 `0.000s` 并对齐结尾；④ 格式筛选优先最宽 `videoFieldOfView`，新增「前置视频防抖」开关默认关闭消除 10% 裁切。 |
| **v1.3.1** | 优化「语音跟读」防提前翻行：滚动锚点滞后当前识别字 3 字并收紧跨行前瞻窗口（+28 字且大跨度需多字高置信命中），搭配更柔和的平滑阻尼，彻底解决顶部第一行还没念完就提前滚走的问题。 |
| **v1.3.0** | 底层录影升级为 `AVAssetWriter` + `AVCaptureAudioDataOutput`（仍保原生 4K 60fps SDR HEVC 直出 + 10 秒分片）；新增**离线中文「语音跟读」提词跟随**（脚本词库偏置 + 拼音模糊滑动窗口匹配 + 手动拖滑重定位 + 48 秒无缝续接）；新增**右上角「选择拾音设备」二级面板**，支持大疆 USB-C 麦 / 蓝牙耳机麦（如华为 FreeClip 2）/ iPhone 机内麦热插拔自动优先与手动一键切换，并适配 16kHz 蓝牙 HFP 录影码率。 |
| **v1.2.5** | 新增大疆外接麦「仅连接收器 / 无电平波动」三层强提醒（顶部红黄脉冲横幅 + 震动反馈 + 右上角红标「无波动」+ 开录前弹窗强拦截），参数面板新增开关，严守零主界面重绘铁律。 |
| **v1.2.4** | 脚本 JSON 损坏自动 `.bak` 备份与写入失败提示；相册「有限访问」删片受限精准引导；4K 首帧缩略图移出主线程异步解码；开录前磁盘空间校验（<1GB 预警 / <500MB 拦截）；CI 并发取消与构建号自动递增。 |
| **v1.2.3** | 点按对焦持续追焦防虚焦；切镜头失败自动回滚；开录防连点中间态；切后置或调参保留提词滚动位置；白平衡与 50Hz EV 调参一致性修复。 |
| **v1.2.2** | 开录前无声防护弹窗与麦克风后补授权自动挂载；前后台与系统中断完整恢复；`CADisplayLink` 防泄漏限帧 60Hz；回看页三段式排版防遮挡。 |
| **v1.2.1** | 10 秒分片 MP4 防断电丢片；来电/切后台中断成片自动存相册；保存失败保留临时文件支持原地重试；串行相册权限申请。 |
| **v1.2.0** | 录制自动锁色温与曝光防呼吸；待机 EMA 抗呼吸自动 ISO；独立 `AudioMeterModel` 隔离电平刷新（录制降频至 8Hz）。 |
| **v1.1.0** | 新增原生后置多镜头切换（`前置 | 0.5x · 1x · 2x · 4x`）并自动记忆默认镜头，切后置自动收起提词框。 |
| **v1.0.0 ~ v1.0.6** | 首版 4K 60fps SDR 原生采集、50Hz 防闪烁、固定色温、大疆麦电平条、iOS 17+ `RotationCoordinator` 竖屏适配、语速/字号对称双胶囊与底部悬浮实时调参栏。 |

> 完整排坑记录与 10 条真机铁律见 [docs/DEV_LOG_AND_DECISIONS.md](docs/DEV_LOG_AND_DECISIONS.md)。
