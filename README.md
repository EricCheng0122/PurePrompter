# 原感提词（PurePrompter）

专为 **iPhone 17 Pro Max** 信息流口播与产品实拍打造的原生高清提词相机（Swift / SwiftUI + 原生 `AVFoundation`）。

> 换电脑继续开发或查看完整历史决策，请直接阅读：
> - 产品背景与完整需求：[docs/PROJECT_CONTEXT.md](docs/PROJECT_CONTEXT.md)
> - v1.0.0 → v1.5.2 开发与真机排坑日志：[docs/DEV_LOG_AND_DECISIONS.md](docs/DEV_LOG_AND_DECISIONS.md)
> - 任意电脑 Antigravity 无缝接力指南：[docs/CONTINUE_IN_ANTIGRAVITY.md](docs/CONTINUE_IN_ANTIGRAVITY.md)

### 换电脑 / 新对话继续开发：一键接力提示词（点右上角直接复制）

```text
请继续迭代我的 iOS 项目「原感提词（PurePrompter）」，GitHub 仓库地址：https://github.com/EricCheng0122/PurePrompter
1. 如果当前工作区还没有仓库代码，请先帮我 git clone 到当前目录；
2. 先完整阅读仓库里的 README.md、docs/PROJECT_CONTEXT.md 和 docs/DEV_LOG_AND_DECISIONS.md，了解完整背景、架构和 iPhone 17 Pro Max 7 条真机排坑铁律；
3. 每次迭代完成后，请按固定发版流程执行：升级 project.yml 版本号 → 同步更新 README.md 更新记录与 docs/ 文档 → 提交并推送到 GitHub main 触发云端编译 → 等编译通过后下载最新 PurePrompter.ipa 到本地 builds/ 目录供我安装测试 → 同步发布对应版本 GitHub Release（将 PurePrompter.ipa 上传到 Assets）并更新 docs/apps.json（SideStore 订阅源）。

本次需要迭代的新需求如下：
```

---

## 核心特性（v1.5.2）

1. **前后置高码率原生 4K / 1080P 60fps SDR 直出（零美颜、零 B 帧闪烁）**
   - 直接调用苹果底层硬件编码管线（HEVC Main Profile，关闭 B 帧重排输出纯 `IPPP...`，GOP = 帧率，锁定 `420v` 8-bit Video Range + Rec.709 色彩属性），强制输出标准 SDR（关闭杜比 HDR，导入剪映/PR 不发灰），支持 **4K 60fps（88 Mbps）/ 4K 50fps（73 Mbps）/ 4K 30fps（44 Mbps）/ 1080P 60fps（35 Mbps 高码率）**，为后期调色裁剪留足空间。
   - **原生最宽视角 FOV**：格式筛选优先最宽 `videoFieldOfView`，前置防抖默认关闭还原零裁切最宽自拍视角（可在「参数 → 光与画质」按需开启标准防抖）。
   - **原生独立多镜头切换**：底部悬浮胶囊 `[ 前置 | 0.5x · 1x · 2x · 4x ]` 直调对应物理镜头（前置 18MP / 后置 0.5x 超广角 / 1x 48MP 主摄 / 2x 无损中焦 / 4x 独立长焦），自动记忆默认镜头，切换失败自动回滚并恢复曝光控制。
   - 前置预览镜像、成片默认自动翻正（手拿产品包装文字为正向，可在设置切换）；后置预览与成片始终正向无镜像。
   - **点按持续追焦**：点按人脸/产品优先进入 `.continuousAutoFocus` 持续追焦（不支持点位连续对焦的机型 3 秒后自动恢复），避免移动或举产品虚焦。
2. **录制自动锁色防呼吸 + 专业悬浮实时调参栏**
   - **录制期自动锁定白平衡与曝光**：遵循「录制时自动锁曝光与色温」开关，开录瞬间锁死当下白平衡与 ISO（顶部提示 `录锁`），杜绝举产品瓶身或走动时偏色与曝光呼吸；停录自动恢复待机平滑测光。
   - **固定色温**：支持「自动 / 一键锁当前色温（硬件精准增益防回环跳色）/ 手动 K 值（3000K~7500K + 快捷预设 + 色调微调）」。
   - **50Hz 室内灯光防闪烁**：锁定 **1/100s**（30fps 下为 1/50s）抗频闪快门 + 抗呼吸 EMA 滞回平滑自动 ISO（50Hz 下拖动 EV 滑块平滑跟手不重启回路；锁 ISO 时自动禁用 EV 滑块防误触）。
   - 调节画面参数时自动隐藏提词框，留出 65%+ 完整人像实时预览，关闭面板后原提词滚动位置完好保留。
3. **多麦拾音自由切换 + 大疆麦无波动强提醒 + 独立低开销电平条**
   - **右上角二级「选择拾音设备」面板**：显式接管 `AVAudioSession`（支持 `.allowBluetooth`），点击右上角电平胶囊即可在 **USB-C 大疆麦（绿标）**、**蓝牙耳机麦（如华为 FreeClip 2，青标）**、**iPhone 机内麦** 之间一键手动切换或设为「自动优先切换（USB 麦 > 蓝牙耳机 > 机内麦）」，面板内自带实时试音电平条；录影按采样率自适应 AAC 码率（兼容 16kHz 蓝牙 HFP 与 48kHz 大疆麦）。
   - **大疆麦仅连接收器 / 无电平波动强提醒**：检测到外接麦已连接但电平持续无有效波动（发射器未开机、留在充电仓、误触静音或演员未佩戴）时，实时触发**顶部红色脉冲强提醒横幅 + 震动反馈 + 右上角红标「无波动」**，并在点按录制键时弹出强拦截确认窗（防误录整段无声素材，可在「参数 → 光与画质」开关）。
   - **防录无声素材**：开录前自动校验麦克风权限与活跃音频链路，异常时弹窗明确警告「当前没有声音，录出来是无声视频」；后补授权麦克风回 App 自动补挂音频输入。
4. **离线中文语音跟随 + 精细匀速双模式提词器**
   - **离线中文「语音跟读」**：底层升级为 `AVCaptureVideoDataOutput` + `AVCaptureAudioDataOutput` + `AVAssetWriter` 原生管线（仍保 4K 60fps SDR HEVC 直出 + 10 秒分片保片），直接把大疆麦/蓝牙麦清晰干声同步喂给苹果端侧离线语音识别；配合**脚本专有词库偏置（`contextualStrings`）**、**拼音平翘舌/前后鼻音模糊滑动窗口匹配**与 **48 秒无缝续接**，跟随演员语速丝滑滚动，支持随时手动拖滑重定位或一键切回「匀速」滚动。
   - 提词框紧贴顶部前置镜头下方减少眼神飘移；切后置或调参隐藏时自动暂停滚动并保留当前滚动位置；`CADisplayLink` 限帧 60Hz 降耗并在卸载时安全销毁防泄漏。
   - 提词框下方对称双胶囊：**`语速 − 3.5x +`**（±0.1 档）与 **`字号 − 28 +`**（±2pt），录制中也可实时调节；手指直接在文字区上下拖滑定位。
   - 无 3-2-1 倒计时，点红键立刻切中间态防连点开录，默认保持当前提词位置不回顶（适配分段拍短句跳切）。
   - 内置按产品分类的「口播脚本」，支持剪贴板一键粘贴新建、首段前 3 秒钩子暖黄色高亮；JSON 损坏自动备份为 `.bak` 保护数据，写入失败可见提示。
5. **生产级防丢片保障 + 拍完直存相册与清爽回看**
   - **多重保片**：10 秒分片 MP4 写入防异常退出丢片、来电/切后台中断完整成片照常自动入相册、切后台录制先收尾保存再停会话、回前台/中断结束完整恢复预览与色温曝光、开录前校验磁盘空间（<1GB 预警 / <500MB 拦截 + 500MB 保底阈值）。
   - 停录异步后台解码 4K 缩略图不卡顿，保存失败保留临时文件支持原地「重试保存」（清理保护 24 小时内临时素材）；大号「已存相册 · 回看」页采用三段式排版，播放进度条与底部操作按钮完全分离不遮挡；「删刚拍废片」精准识别相册「有限访问」受限态并引导开启完全访问。

---

## 目录结构

```text
PurePrompter/
├── project.yml                           # XcodeGen 工程配置（iOS 17.0+, Swift 5）
├── .github/workflows/build-ipa.yml       # GitHub Actions macos-26 云端自动打 .ipa
├── docs/
│   ├── PROJECT_CONTEXT.md                # 业务背景与完整需求规格
│   ├── DEV_LOG_AND_DECISIONS.md          # v1.0.0 → v1.2.4 迭代记录与 7 条真机铁律
│   └── CONTINUE_IN_ANTIGRAVITY.md        # 换电脑 Antigravity 一键接力指南
└── PurePrompter/
    ├── App/PurePrompterApp.swift
    ├── Models/
    │   ├── CameraSettings.swift          # 镜头、帧率、50Hz 防闪烁、色温、提词配置持久化
    │   └── ScriptItem.swift              # 脚本模型、首段钩子拆分与 JSON 本地存储
    ├── Services/
    │   ├── CameraManager.swift           # 原生 AVAssetWriter 4K/1080P SDR 多镜头、RotationCoordinator、色温/快门/多麦切换与电平引擎
    │   ├── CameraLevelMotionManager.swift # CoreMotion 双轴电子水平仪（120Hz 待机 / 30Hz 录影幽灵态、EMA 滤波、迟滞防抖与待机轻震）
    │   ├── VoiceFollowEngine.swift       # 离线中文语音跟随（脚本词库偏置 + 拼音模糊滑动窗口匹配 + 48秒无缝续接）
    │   └── PhotoLibraryManager.swift     # 直存系统相册、缩略图、一键删废片
    ├── Views/
    │   ├── MainCameraView.swift          # 主拍摄界面、可点击直达顶部胶囊、镜头胶囊、电平 HUD、底部控制栏
    │   ├── CameraLevelHUDView.swift      # 独立 Canvas 双轴电子水平仪（平拍双轴 + 俯仰拍双十字准星 + 录影静默幽灵态）
    │   ├── CameraPreviewView.swift       # AVCaptureVideoPreviewLayer 预览与点按对焦
    │   ├── TeleprompterOverlayView.swift # CADisplayLink 丝滑滚动、全区拖滑、语音跟读、语速/字号双胶囊
    │   ├── CameraSettingsSheet.swift     # 底部半透明实时悬浮调参面板 + 独立偏好设置 Sheet
    │   ├── ScriptListView.swift          # 分类脚本本与一键粘贴剪贴板
    │   └── LastClipPlayerView.swift      # 刚拍成片回看与删除页
    └── Resources/
        ├── Info.plist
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

> 完整排坑记录与 7 条真机铁律见 [docs/DEV_LOG_AND_DECISIONS.md](docs/DEV_LOG_AND_DECISIONS.md)。
