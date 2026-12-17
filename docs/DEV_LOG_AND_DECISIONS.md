# 开发迭代日志与真机排坑全记录（v1.0.0 → v1.5.2）

> 记录本项目从需求调研、环境搭建、真机 USB 排错到各版本迭代的完整技术决策，避免后续迭代重复踩坑。

---

## 一、前期硬件与环境调研结论

1. **主板接口核实**：微星 `X470 Gaming Plus` 后置共 8 个 Type-A（无原生 Type-C）：2 个 USB 2.0（黑）、4 个 USB 3.1 Gen 1（5Gbps，红，分别贴着 HDMI 与 LAN 网口）、**2 个 USB 3.1 Gen 2（10Gbps，红，夹在 LAN 网口与音频/光纤口之间的独立一对红口）**，可跑满 iPhone 17 Pro Max 的 10Gbps USB 3 速度。
2. **黑苹果评估**：本机黑苹果为 macOS 14.8.9（Sonoma），且 macOS 26 Tahoe / Xcode 26 是 x86_64 终点；iPhone 17 Pro Max 运行 **iOS 27.2**（需要 Xcode 27 / Apple Silicon 才能本地调试）。因此采用 **Windows 本地开发 + GitHub Actions `macos-26` 云端编译（Deployment Target iOS 17.0）+ Sideloadly 签名安装** 方案，无需购买 Mac。
3. **本机已配置工具**：
   - `Git` + `GitHub CLI (gh)`（命令行推送需注意 Windows 系统代理，例如 `HTTP_PROXY` / `HTTPS_PROXY`）；
   - Python `pymobiledevice3`（可通过 USB 直连 iPhone 17 Pro Max 拉取 `.ips` 崩溃日志、查安装信息、抓实时 `syslog` / `tccd` 日志）；
   - Windows `Sideloadly`（USB / 同 Wi-Fi 签名安装 `.ipa`）。

---

## 二、版本演进时间线

| 版本 | Build | 核心变更与解决的问题 |
| :--- | :---: | :--- |
| **v1.0.0** | 1 | 首版完整架构：SwiftUI + `AVFoundation` 4K 60fps SDR + 50Hz 防闪烁 + 固定色温 + 大疆麦电平条 + `CADisplayLink` 提词器 + 脚本本 + 相册直存/删废片 + GitHub Actions 自动出包。 |
| **v1.0.1** | 2 | 移除同时挂载的 `AVCaptureAudioDataOutput`（消除与 `AVCaptureMovieFileOutput` 的音频通道冲突），改回 `automaticallyConfiguresApplicationAudioSession = true`，`sessionPreset = .inputPriority` 放进 `beginConfiguration()` 内，延后 0.4s 启动自定义快门以完成首帧测光。 |
| **v1.0.2** | 3 | 通过 USB 拉取 `.ips` 崩溃日志定位真正死因：**启动时 `onAppear` 同时调用 `PHPhotoLibrary.requestAuthorization` 与 `AVCaptureDevice.requestAccess` 导致 TCC 权限死锁**，导致相机未启动、`startRecording` 在无 `liveConnections` 时闪退。彻底移除开屏相册授权请求、增加 `startRecording` 安全守卫、移除 3-2-1 倒计时。 |
| **v1.0.3** | 4 | 增加 `scenePhase == .active` 激活检测、显式诊断卡片（相机/麦克风状态码 + 镜头检测）与手动授权/直连硬件按钮。随后通过 USB 实时抓取 `tccd` 日志捕获原话 `Delaying prompt for ...`，定位为旧版闪退遗留导致 iOS `tccd` 弹窗队列卡死；**重启 iPhone 后彻底恢复正常出画面**。 |
| **v1.0.4** | 5 | 真机实拍发现 iPhone 17 Pro Max 前置 18MP 方形传感器在写死 `90°` 时预览与导出均横转 90°；全面改用苹果官方 iOS 17+ **`AVCaptureDevice.RotationCoordinator`**，预览与导出成片全部恢复正向 9:16 竖屏；修正「口播脚本本」错字为「口播脚本」；默认关闭开拍/删废片自动回顶以适配分段跳切口播。 |
| **v1.0.5** | 6 | 拍摄主界面提词框下方重构为双行对称磨砂胶囊，新增 **「字号 − / +」（±2pt，18~46pt）** 与 **「语速 − / +」（±0.1x）** 并排实时调节。 |
| **v1.0.6** | 7 | 将全屏遮挡式设置弹窗重构为**底部半透明悬浮专业调参栏**（`色温` / `光与画质` / `提词与成片` 三栏）：调画面参数时自动隐藏提词框留出 65%+ 完整人像预览；拆分 `applyWhiteBalanceLive` / `applyExposureLive` 避免拖动滑块时重复 `beginConfiguration()` 导致卡顿闪屏。 |
| **v1.1.0** | 8 | 新增原生**后置多镜头拍摄**（`[ 前置 | 0.5x · 1x · 2x · 4x ]`），直调独立物理镜头并持久化默认镜头；切后置自动隐藏提词框并暂停滚词，后置预览与成片始终不镜像。 |
| **v1.2.0** | 9 | 录制期自动锁定白平衡与曝光（防偏色/防曝光呼吸）；待机自动 ISO 升级为 EMA 滤波 + 滞回宽死区抗呼吸算法；修复脚本全删光后重启复活示例稿的 Bug；音频电平条抽离为独立 `AudioMeterModel` 并录制期降频至 8Hz（零全屏重绘）+ 计时仅按秒刷新；增加启动清理旧临时 4K 缓存、切后台中断保护、触感反馈与 0.35s 快门防连点。 |
| **v1.2.1** | 10 | **第一批（录制不丢素材）**：① `didFinishRecordingTo` 检查 `AVErrorRecordingSuccessfullyFinishedKey`，来电/切后台中断产生的完整成片照常存相册并提示，真正失败才清残缺临时文件，同时把时长计算挪回主线程避免跨线程竞态；② `movieFragmentInterval` 改为 10 秒定期写入分片头，防断电/杀进程丢片；③ 启动清理临时 `.mov` 改为仅删修改时间超过 24 小时的文件，保护待重试素材；④ 相册保存失败保留临时文件并在界面展示「去设置 / 重试保存」操作条；⑤ 相机与麦克风授权全部完成后串行提前请求一次相册权限（仅 `.notDetermined` 触发），拒绝时明确弹窗提示。 |
| **v1.2.2** | 11 | **第二批（无声录制防护 + 前后台生命周期 + 定时器安全 + 回看界面排版）**：⑥ `startSessionDirectly` / 回前台 / 中断恢复时在 `sessionQueue` 自动检查麦克风后补授权并补加音频输入，移除 `try?` 改为 `Logger` 记录错误；⑦ 开录前在 `sessionQueue` 校验麦克风权限与活跃音频连接，异常时弹窗警告「当前没有声音，录出来是无声视频」并提供「去设置开启 / 仍然录制」，取消或去设置不误滚提词；⑧ 完善前后台与系统中断恢复：进后台若在录制则先 `stopRecording` 并等 `didFinishRecordingTo` 触发保存后再停定时器与 `session.stopRunning()`（未录制直接停），回前台与 `handleSessionInterruptionEnded` 完整重启 session、重应用白平衡/曝光、重启电平定时器并刷新音频路由；⑨ `SmoothPrompterTextView` 补全 `dismantleUIView` 销毁 `CADisplayLink` 防泄漏并限制 `preferredFrameRateRange` 为 30~60Hz 降耗；⑩ 电平定时器改至 `sessionQueue` 消除与 session 重配置并发竞态、`refreshAudioRouteInfo()` 补充无输入回退分支、`onRecordingError` 补上 `isPrompterScrolling = false`；另修复 `LastClipPlayerView` 回看页采用三段式 `VStack` 分离播放器与底/顶部按钮，彻底解决底部按钮与视频进度条重合（及右上角关闭按钮遮挡静音图标）问题。 |
| **v1.2.3** | 12 | **第三批（对焦、提词与调参状态一致性）**：⑪ `focus(at:)` 设点后优先使用 `.continuousAutoFocus` 持续追焦，若设备不支持则退回 `.autoFocus` 并在 3 秒后自动恢复 `.continuousAutoFocus`；⑫ `switchLens` 失败分支恢复当前镜头曝光控制并在主线程回滚 `settings.selectedLens`，保证 UI 高亮、持久化与实际硬件一致；⑬ 启动后 0.5s 和切镜头后 0.3s 的延时 `applyWhiteBalance` / `applyExposure` 增加 `!movieOutput.isRecording` 守卫，防立刻开录开头跳色跳亮度；⑭ `stop()` 在正在录制时改为标记等待 `didFinishRecordingTo` 收尾后再停 session，防截断封包；⑮ 新增 `isStartingRecording` 中间态屏蔽开录异步期连点，`setupRecordingCallbacks` 改为 `[weak cameraManager, weak photoManager]` + `Binding` 消除强引用循环；⑯ `TeleprompterOverlayView` 改为常驻并用 `.opacity` + `.allowsHitTesting` 显隐（隐藏时自动停滚），切后置或开参数面板再回来保留提词滚动进度；⑰ 三处调参一致性修复：白平衡自动录锁移入 `lockExposureAndWBDuringRecording` 开关内；「锁定当前」色温回写设置时通过同步标志 + 硬件快照双重防回环跳色；50Hz 下调 EV 走专用 `applyExposureBiasLive` 不重启 `autoISOTimer` 或清零 `filteredErrorEV` 保持跟手，且 `antiFlicker50Hz && lockISO` 时面板禁用 EV 滑块。 |
| **v1.2.4** | CI自增 | **第四批（数据安全、后台解码与 CI 优化）**：⑱ `ScriptStore` 读取 JSON 损坏时先重命名备份为 `pure_prompter_scripts.json.bak` 再初始化为空，`save()` 改用 `do/catch` + `Logger` 记录错误并通过状态条/Toast 提示用户保存失败；⑲ `PhotoLibraryManager.deleteLastClip()` 改返回 `ClipDeleteResult` 枚举，区分已删除、取消与 `.limited` 有限访问无权读取/删除，受限时弹窗引导前往系统设置改为「完全访问」；⑳ `generateThumbnail(for:)` 改用 `Task.detached(priority: .userInitiated)` + `await generator.image(at: .zero)` 移出主线程解码 4K 首帧，停录零卡顿；㉑ `startRecording` 前检查可用磁盘空间（低于 1GB 警告，低于 500MB 拦截），同时配置 `movieOutput.minFreeDiskSpaceLimit = 500MB` 保底；㉒ 清理未使用的 `CameraSettings.countdownSeconds` 与 `CameraManager.isStarting`，诊断卡片镜头名称改为按 `settings.selectedLens` 动态显示，参数面板框高三档按钮补上黄色选中态高亮并将默认 `prompterHeight` 从 `230` 对齐为标准档 `240`；㉓ `.github/workflows/build-ipa.yml` 顶层增加 `concurrency` 并发取消，并在 `xcodebuild` 注入 `CURRENT_PROJECT_VERSION=${{ github.run_number }}` 实现云端构建号自动递增。 |
| **v1.2.5** | CI自增 | **外接麦（大疆接收器）无电平波动强提醒**：① 在 `CameraManager` 的 `sessionQueue` 电平采集中新增外接麦波动检测（结合 dBFS 电平与 16 帧滑动窗口波动幅度，精准区分真实环境底噪与仅连接收器的纯静默/死线，严守铁律 #1 与 #7 零主界面重绘）；② 新增独立局部订阅视图 `ExternalMicNoSignalBannerView`（顶部红黄脉冲强提醒横幅 + 警告震动 + 支持临时忽略与有声自动解除）及右上角 `AudioMeterBadgeView` 红标「无波动」联动；③ `checkAudioReadyForRecording` 升级为 `AudioReadinessStatus` 枚举，开录前若外接麦无波动则弹窗强拦截提示「外接麦没有声音波动！」（提供「先去检查 / 仍然录制」）；④ 在 `CameraSettings` 与 `CameraSettingsSheet`「光与画质」页新增「外接麦无波动强提醒」持久化开关（默认开启）。 |
| **v1.3.0** | CI自增 | **离线中文语音跟随 + 多麦拾音自由切换（经独立 Beta 真机 3 轮验证后合并正式版）**：① 底层录影从 `AVCaptureMovieFileOutput` 升级为 `AVCaptureVideoDataOutput` + `AVCaptureAudioDataOutput` + `AVAssetWriter`（仍保 4K 60fps SDR HEVC 直出与 10 秒分片保片），音频流直通电平计算、录影写入与语音识别，零通道冲突；② 新增 `VoiceFollowEngine`：基于苹果端侧离线 `SFSpeechRecognizer`，结合当前脚本词库偏置（`contextualStrings`）、拼音平翘舌/前后鼻音模糊滑动窗口匹配、60Hz 弹性平滑追随、手指拖滑重定位与 48 秒无缝续接（首次点击「语音跟读」才请求语音识别权限，严守 TCC 串行铁律）；③ 定位并解决热插拔外接麦与蓝牙耳机共存问题：显式配置 `AVAudioSession`（`.playAndRecord` + `.allowBluetooth` + `.defaultToSpeaker`）并设 `usesApplicationAudioSession = true` + `automaticallyConfiguresApplicationAudioSession = false`，新增右上角「选择拾音设备」二级面板支持大疆 USB-C 麦 / 华为 FreeClip 2 等蓝牙耳机 / iPhone 机内麦自动优先与手动一键切换，并按采样率自适应 AAC 码率（16kHz 蓝牙 HFP → 64kbps，48kHz 大疆麦 → 192kbps）。 |
| **v1.3.1** | CI自增 | **语音跟读防提前翻行优化**：① `VoiceFollowEngine` 滚动锚点向后留出 3 字缓冲（`max(0, matchedIdx - 3)`），确保当前行完全念完并进入下一行 3 字左右才平稳滚动；② 收紧前瞻窗口从 +55 字降至 +28 字，且跨度 >8 字强制要求 ≥3 字命中且高匹配率，彻底防止下方重复词提前把顶部行拽走；③ `SmoothPrompterTextView` 语音跟读阻尼系数由 `8.5` 柔和调整为 `5.2`，翻行更顺眼不突兀。 |
| **v1.4.0** | CI自增 | **对齐原相机高码率 IPPP 编码 + 48kHz 立体声严格音画同步 + 1080P 60fps + 最宽前置视角**：① 视频编码升级为 HEVC Main Profile、`AVVideoAllowFrameReorderingKey = false`（纯 `IPPP...` 消除 B 帧锐度闪烁）、`AVVideoMaxKeyFrameIntervalKey = fps`、显式锁定 `420v` + Rec.709；4K 60fps 提升至 **88 Mbps**（其他 4K 按像素吞吐量等比缩放），新增 **1080P 60fps（35 Mbps 高码率）** 选项；② `AVAudioSession` 设 `preferredSampleRate = 48000`，内置麦按前后镜头自动选 `dataSource` 并启用 `.stereo` 立体声指向，提升内置麦响度；③ `AVAssetWriter` 开录等待首帧视频与首包音频双到达（300ms 静音兜底）以 `max(firstVideoPTS, firstAudioPTS)` 启动会话，停录以 `min(lastVideoEndPTS, lastAudioEndPTS)` 结束会话，彻底消除 +37.2ms 音频滞后；④ 格式评分引入 `videoFieldOfView` 优先最宽原生视角，新增「前置视频防抖」开关默认关闭消除 10% 裁切，并开启 `isSubjectAreaChangeMonitoringEnabled`。 |
| **v1.4.1** | CI自增 | **修复 v1.4.0 点击录制延迟 5 秒（铁律 #9）**：① 定位原因为 `pendingSyncVideoBuffers` 滞留硬件 `CVPixelBuffer` 且 `alwaysDiscardsLateVideoFrames = false` 触发缓冲池枯竭阻塞，同时待机期音频每包都向 `writerQueue` 派发；② 改为零视频帧滞留的同步起录（`alwaysDiscardsLateVideoFrames = true`，仅保留最近 4 包极小 PCM 音频 + 80ms 兜底），待机期完全不派发 `writerQueue`，`configureVideoDataConnection` 改为仅在属性真正变化时写入，并为 `AVAssetWriterInput` 传入 `sourceFormatHint` 加速硬件编码器初始化，恢复秒开录。 |
| **v1.4.2** | CI自增 | **修复 `-11822 无法编码媒体`（铁律 #10）**：① 定位为 HEVC 强传仅适用于 H.264 的 `AVVideoProfileLevelKey` + `sourceFormatHint` 严格校验冲突，以及手写 2 声道缺少 `AVChannelLayoutKey`；② 全面改用苹果官方 `recommendedVideoSettingsForAssetWriter` 与 `recommendedAudioSettingsForAssetWriter` 作为硬件安全基底，仅覆盖高码率（4K60 88 Mbps / 1080P60 35 Mbps）、`AVVideoAllowFrameReorderingKey = false` 与 1 秒 GOP；③ 按用户需求将音频会话回退至原版稳健配置（移除激进的内置麦立体声极性覆写），错误日志补充底层 `NSError.code` 便于排错。 |
| **v1.5.0** | CI自增 | **拍摄界面与交互体验全面升级**：① 新增 `CameraLevelMotionManager` + `CameraLevelHUDView` 独立双轴电子水平仪（基于 3D 重力矢量零万向节死锁、120Hz 待机 / 30Hz 录影、EMA alpha=0.20、±0.4° 磁吸 / ±1.2° 迟滞防连震、±18° 智能淡出、>75° 自动切双十字俯仰拍准星、待机 `.rigid(0.45)` 轻震、录制中 100% 禁震并淡化为 0.28 幽灵参考态，与 `MainCameraView` 零重绘隔离）；② 重构 `topStatusBar` 为「画质·快门」与「色温」两个独立可点击直达 Tab 的紧凑胶囊防拥挤，并在录制计时旁展示按当前真实码率估算的预计可录时长；③ 底部 `CameraSettingsSheet` 减负为纯高频实时调参，顶部新增齿轮按钮打开独立 `PreferencesSheet` 集中收纳 6 项低频偏好开关（所有 `UserDefaults` Key 100% 保持兼容）。 |
| **v1.5.1** | CI自增 | **修复水平仪无震动**：在 `AVAudioSession` 显式开启 `setAllowHapticsAndSystemSoundsDuringRecording(true)` 解锁待机触觉反馈，并将 `.rigid` 强度调至 `0.78`、磁吸容差调至 `±0.8°`（滞回 `±1.8°`），录制中仍 100% 禁震。 |
| **v1.5.2** | CI自增 | **全代码专项修复（1080P60 -17691 + 语音跟读安全区 + 水平仪避让）**：① 定位 `1080P 60` 报 `-11800/-17691` 为 `recommendedVideoSettingsForAssetWriter` 返回 H.264 字典（含 `AVVideoH264EntropyModeKey`）混入 HEVC 所致，改用 `recommendedVideoSettings(forVideoCodecType: .hevc, assetWriterOutputFileType: .mov)` + 显式剥离 H.264 字段，并增加自动回退苹果原生 HEVC 保底开录与 `writer.status == .writing` 防崩守卫；② 语音跟读黄色阅读基准线下移至第 2 行（第 1 行常驻保留刚读完台词当安全区），前瞻窗口收紧至 `+18` 字且跨度 >6 字强求 ≥4 字高置信命中，彻底杜绝当前行未读完就消失；③ 前置开提词框时电子水平仪自动下移避让 `语速/字号` 胶囊，切后置回屏幕正中。 |

---

## 三、后续开发必须牢记的 7 条真机铁律（防踩坑）

1. **禁止同时添加 `AVCaptureMovieFileOutput` 和 `AVCaptureAudioDataOutput`**：v1.3.0 起已全面升级为 `AVCaptureVideoDataOutput` + `AVCaptureAudioDataOutput` + `AVAssetWriter` 纯数据流管线（同时支撑 4K 60fps SDR 录影、PCM 实时电平、大疆麦无波动检测与离线语音跟随），切勿再混挂 `AVCaptureMovieFileOutput`。
2. **禁止并发请求多个系统权限（防 TCC 死锁）**：必须严格按 **「相机 → 麦克风 → 相册（仅 `status == .notDetermined` 时串行触发）」** 顺序请求，**语音识别权限仅在用户主动点击「语音跟读」时按需请求**，绝不可在 `onAppear` 中并发发起多个权限请求。
3. **禁止写死 `videoRotationAngle = 90`**：必须通过 `AVCaptureDevice.RotationCoordinator` 动态读取 `videoRotationAngleForHorizonLevelPreview` 与 `videoRotationAngleForHorizonLevelCapture`，否则 iPhone 17 Pro Max 前置 18MP 方形传感器会横转 90°。
4. **拖动色温/亮度滑块时禁止调用 `session.beginConfiguration()`**：必须走 `applyWhiteBalanceLive` / `applyExposureLive` 直接 `device.lockForConfiguration()`，否则实时预览会卡顿黑闪。
5. **白平衡增益必须严格 Clamp 到 `[1.0, maxWhiteBalanceGain - 0.01]`**：否则极端色温下 `setWhiteBalanceModeLocked` 会抛出 `NSInvalidArgumentException` 闪退。
6. **后置摄像头强制关闭镜像**：`RotationCoordinator` 设置预览镜像时必须按 `device.position == .front` 判断；`configureMovieConnection` 同理，后置成片永远 `isVideoMirrored = false`。
7. **高频 UI 状态（电平条 / 语音跟读 / 计时）必须与 `CameraManager` 主对象隔离**：音频电平隔离在 `AudioMeterModel`，语音跟读状态隔离在 `VoiceFollowState`，严禁把 10Hz+ 高频 `@Published` 放回主 `CameraManager` 或让 `MainCameraView` 直接订阅，避免录制 4K 60fps 时触发整个拍摄页面反复 diff 重绘。
8. **外接 USB-C 麦与蓝牙耳机 HFP 音频会话铁律**：使用 `AVCaptureAudioDataOutput` 时必须设置 `session.usesApplicationAudioSession = true` 与 `session.automaticallyConfiguresApplicationAudioSession = false`，显式配置 `.playAndRecord` + `[.allowBluetooth, .defaultToSpeaker]` 才能在 `availableInputs` 中同时枚举 USB-C 大疆麦与蓝牙耳机并稳定生效 `setPreferredInput`；同时 `AVAssetWriter` 的 AAC 码率必须按采样率自适应（16kHz 蓝牙 HFP 用 64kbps，48kHz 大疆麦用 192kbps），否则 16kHz 蓝牙录影会初始化失败。

---

## 四、暂缓项与后续演进备忘（供后续迭代参考）

1. 跨线程共享状态全面快照重构（`CameraManager.currentSettings` 等值类型化改造）：`SWIFT_VERSION 5.0` 下暂不大改，后续视需要再排期。
2. 待机降帧省电、录制计时 UI 进一步隔离优化：待真机长时间连续录影实测发热后再评估。
3. 外接麦热插拔底层音频流是否真实切换：需带大疆 Mic 真机插拔实录对比音质后再决定是否改动 `handleAudioRouteChange`。
4. 后续体验增强备忘：`LastClipPlayerView` 回看时暂停相机采集并切扬声器外放、iOS 17.2+ `AVCaptureEventInteraction` 蓝牙/音量键快门、脚本产品分类自定义。
