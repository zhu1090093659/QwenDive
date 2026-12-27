# QwenDive macOS + local1 Strata 共享契约（Lead 冻结，所有子代理必读）

本文件与 `macos/Sources/QwenDiveCore/Models.swift`、`Interfaces.swift`、`TextProcessing.swift` 共同构成跨模块唯一事实来源。
**严禁修改 `Package.swift`、`Models.swift`、`Interfaces.swift`、`TextProcessing.swift`、`scripts/with_build_lock.py`、`.gitignore` 以及其他子代理的目录。**

## 1. 文件边界
- 服务端子代理：仓库 `server/**`、`tests/` 下新增的 Python 文件、`server/scripts/**`、`.env.example`（只追加）、`docs/MACOS_LOCAL1.md`；远端 local1 仅限 `/home/zcl/apps/qwendive` 和 `~/.config/systemd/user/qwendive-gateway.service`。不得改 `client/**`，不得碰 Strata 目录和进程。
- Core 子代理：仅 `macos/Sources/QwenDiveCore/` 下**新增**文件（不得改上述三个冻结文件和 `CorePlaceholder.swift`）+ `macos/Tests/QwenDiveCoreTests/` 下**新增**测试文件（不得改 `CoreFoundationTests.swift`）。
- Net 子代理：仅 `macos/Sources/QwenDiveNet/` 和 `macos/Tests/QwenDiveNetTests/`（新增或覆盖 `NetPlaceholder*.swift` 均可，但保留 `PlaceholderTransport` 类不删以免其它引用报错——最佳做法是只新增文件不动现有占位文件）。
- Platform 子代理：仅 `macos/Sources/QwenDivePlatform/`、`macos/Tests/QwenDivePlatformTests/`（只新增文件，不动 `PlatformPlaceholder*`）、`macos/scripts/download_models.sh`（只写脚本，不重新下载已存在的模型）。
- Tooling 子代理：仅 `macos/scripts/build_app.sh`、`macos/scripts/README_BUILD.md`（如需）。
- App 集成在 Wave 2 单独执行。

## 2. 网络与二进制帧协议（已逐行核对 gateway.py）
- 只连一条 native WSS：`wss://192.168.31.50:8151/ws/skydive-native?token=<urlencoded token>&session=<固定 UUID 字符串>`（`session` 整个进程生命周期内固定，重连复用同一 session id，因为服务端 video/native 按 session 索引）。无需连接 `/ws/skydive-video`。
- URL 路径/查询：`token`、`session` 走 query；连接参数对齐 Python：`ping` 间隔 20s（`URLSessionWebSocketTask.sendPing` 定时发），`maxSize` 16MB（`task.maximumMessageSize = 16 * 1024 * 1024`）。TLS 自签：实现 `URLSessionDelegate` 对 `serverTrust` 返回 `.useCredential`（若 `AppConfig.certFingerprintSHA256` 非空则先校验叶子证书 SHA-256 指纹匹配才信任）。`URLSessionConfiguration` 必须设 `connectionProxyDictionary = [:]` 绕开系统代理。
- `connect()` 非阻塞发起；断线后在 `sessionActive` 或 App 运行期间指数退避自动重连（1s, 2s, 4s ... 上限 15s），`disconnect()` 显式断开后不再自动重连。所有回调（`onEvent`、`onConnectionState`）在后台队列触发即可（上层会切主线程）。
- 文本上行：`URLSessionWebSocketTask` 发 `.string` UTF-8 字符串，内容 = `try message.jsonData()`。所有上行消息构造一律用 `OutgoingMessage`（已冻结，字段名与 Python 一致），其中 `config` 的 `platform` 传 `"macos"`，`ttsEngine` 传 `"client_sapi"`（服务端会走本地 TTS 下发 `speak_text`）。
- 二进制关键帧（**只走 native 这条连接发 `.data`**）：格式严格为 `[0x01] + UInt16BE(width) + UInt16BE(height) + JPEG bytes`，直接用 `BinaryFrameCodec.keyframe(jpegData:width:height:)` 生成。网关 `gateway.py:1196-1197` 收 `raw_b[1:]` 调 `apply_binary_keyframe`，内部 `struct.unpack(">HH", payload[:4])` 是大端。JPEG 尺寸默认 1920×1080、quality 82（由 Platform `captureScreenJPEG(maxWidth: 1920, maxHeight: 1080, ...)` 保证，返回的 `width`/`height` 是实际 JPEG 像素宽高）。
- **帧时序（保证多步任务看到新屏幕的关键）**：
  1) 客户端发 `local_transcript` 之前，先发一张最新截屏的 `0x01` 二进制关键帧（让服务端 `canvas_im` 非空且 `canvas_ts` 在 30s 内新鲜，`gateway.py:678` 直接零等待返回画布）。若用户画了红笔，`draw_overlay_b64` 放合成后的 JPEG base64（服务端第 1 步 `override_frame_b64` 会优先用它）。
  2) 收到 `.captureNow`：后台队列调用 `platform.captureScreenJPEG(...)`，把结果 `jpegData` 用 `BinaryFrameCodec` 打包并通过 `transport.sendBinaryKeyframe` 发出（`apply_binary_keyframe` 内部会自动唤醒 `pending_frame_fut`）。
  3) 收到 `exec_batch` 执行完毕：先发 `OutgoingMessage.execResult`（含最新 `win_ctx`），**紧接着**在后台连续补发 2 次全新截屏的 `0x01` 关键帧（一次立即，一次延迟 80ms，每次重新调 `captureScreenJPEG` 截新图）。原因：服务端 `request_fresh_frame(min_ts=last_exec_end_ts)` 在收到 `exec_result` 后才开始轮询 `canvas_ts >= min_ts`（1.1s 窗口），后到的这两张新关键帧能把 `canvas_ts` 推到 `min_ts` 之后并更新 `latest_frame_b64`。
- 心跳 `win_ctx`：仅在唤醒（`sessionActive == true`）且已连接时，每 1.0s 通过 native 发 `OutgoingMessage.winCtx(platform.captureWindowContext(includeUIA: false))`（`gateway.py:1253` native 处理 `win_ctx`）。

## 3. 坐标、窗口与动作语义（Swift 端严格统一）
- 坐标空间：统一使用**主屏 Quartz 左上角原点「点」坐标**（与 `CGEvent(source: nil)?.location` 和 `CGEvent` 鼠标事件坐标一致）。`WinContext.screenW/screenH` 取主屏点坐标宽高（例如 1440×900 或 1512×982，不要乘 Retina backingScaleFactor），`cursorXY` 也是点坐标整数。`uia` 的 `x,y` 是控件中心相对该宽高的 0..1000 归一化整数。点击像素/点换算：先 `x_n = max(0, min(1000, x ?? 500))`，再 `px = Int(Double(x_n) / 1000.0 * Double(screenW))`（Py `int()` 截断一致）。
- `win_ctx.foreground_title`：格式 `"AppName | 窗口标题"`（例如 `"Safari | Apple"`），**不要带 `.exe`**（拿不到标题时可只写 `"AppName"` 或 `"AppName | AppName"`）。`open_windows` 最多 14 项，格式 `"AppName | title"`。`uia` 最多 32 个元素（页内输入框优先、浏览器地址栏固定命名为「浏览器地址栏」、书签栏 Combo 最多 3 个排尾），类型 `t` 只能用原 10 类缩写：`Btn`, `Chk`, `Combo`, `Input`, `Link`, `Item`, `Menu`, `Radio`, `Tab`, `UI`；`id` 从 1 递增；`n` 为名称/标题（截断到 24 字符内）。当窗口位于外接屏（`window_on_secondary_display`）或 Stage Manager 缩略/非活动 Space 几何失真（`window_not_active_space`）时，可附 `coord_warning` 且 `uia` 缺省，客户端护栏会拒绝盲点。
- `exec_batch` 动作默认值与行为（严格对齐 `client/qwendive_app.py:371-492`，客户端循环在 Core `SessionEngine` 实现）：
  - `x_n/y_n` 缺省 500，`px,py` 按上面公式计算。
  - `focus_window`：参数 `app ?? title ?? label`，按名称聚焦已开窗口，sleep 0.18s；成功 `detail` 为 `focus:...`，未找到正在运行的窗口时抛错（`focus_not_found:`，整批返回 `ok:false` 并停止，绝不误报成功）。
  - `open_app`：`openApp` 优先启动/激活 Mac 应用（`app` 可能是中文名如「备忘录/访达/计算器/浏览器/Safari」或英文名，做常见中英文映射到 Mac 应用名/bundleId），找不到再尝试聚焦同名窗口，`http(s)://` URL 优先直接 `NSWorkspace.open`；sleep 0.18s；成功 `detail` 为 `open:<app>` 或 `focus_existing:...`，失败时抛错（`open_app_failed:` / `open_url_failed:`，返回 `ok:false`）。
  - `wait`：`ms` 默认 400 并 clamp 到 40..1200，可中断等待（检查 `abortFlag`），`detail` 为 `wait:<ms>ms`。
  - `click`：平滑移动鼠标到 `(px,py)` → 左键 down/up → sleep 0.05s，`detail` `click(px,py)`。
  - `double_click`：移动 → 左键两次点击（间隔约 0.03s）→ sleep 0.06s，`detail` `dblclick(px,py)`。
  - `right_click`：移动 → 右键 down/up → sleep 0.06s，`detail` `rclick(px,py)`。
  - `type`：`click_first` 默认 true 且 `x,y` 均非 nil 时先点击目标点（`(500,500)` 为正常坐标，无魔法哨兵）；点击后轮询确认前台 App 焦点位于文本输入 role（`AXTextField`/`AXTextArea`/`AXComboBox`/`AXSearchField`）或 `isEditable` 元素，未确认立即抛错（`focus_not_input:`）且绝不发送 `cmd+a`/`backspace`/文字/回车；确认后若 `clear == true` 先复查焦点再按 `cmd+a` + `backspace`，再复查焦点用 `CGEvent` Unicode 字符串输入 `text`（显式清空修饰键 flags）；`press_enter` 为 true 时再复查焦点后按回车；`detail` 为 `type@px,py:<前20字>`（有点击）或 `type:focus-ok:<前20字>`（无点击）。
  - `hotkey`：`keys` 修饰键映射：`cmd`/`command`/`win`/`super` → `.maskCommand`；`option`/`alt`/`opt` → `.maskAlternate`；`ctrl`/`control` → `.maskControl`；`shift` → `.maskShift`。普通键支持 `enter`/`return`、`esc`/`escape`、`tab`、`space`、`backspace`/`delete`、`forward_delete`、`up`/`down`/`left`/`right`、`home`/`end`、`pageup`/`pagedown`、`a`-`z`、`0`-`9`、`f1`-`f12` 等。sleep 0.06s，`detail` `hotkey:<k1+k2>`。
  - `scroll`：`dy` 默认 -400，约定 **`dy < 0` 向下滚动，`dy > 0` 向上滚动**（与 Windows 原版 `MOUSEEVENTF_WHEEL data=dy` 一致），`CGEvent` 的 `wheel1` 符号据此换算（例如 `wheel1 = Int32(dy / 40)` 或按 pixel/line 对应换算，在代码注释写明换算依据）；sleep 0.06s，`detail` `scroll:<dy>`。
  - `bg_subtask`（Core `SessionEngine` 处理，调 `SubtaskRunning`）：`cmd` 非空时 `submit(title: cmd 摘要前36字, command: cmd)`，`detail` 加 `bg_subtask:<title>(<tid>)`。
  - `recall_memory`（Core `SessionEngine` 处理，调 `MemoryStoring`）：`memory.search(query: query ?? "", minutesAgo: minutes, limit: 5)`，格式 `"[HH:mm fg前14字] user前28字"` 用 `"; "` 连接后存入 `extraNotes`，无结果写 `"无匹配记录"`，`detail` 加 `recall:<条数>`。
  - 整个批次开始前以及每个动作前检查 `abortFlag()` 或 `platform.isCursorInFailsafeCorner()`（主屏左上角 ≤4 点区域），命中则返回 `ok=false, error="已急停"`；动作结束 sleep 0.22s 后采集 `winContext = platform.captureWindowContext(includeUIA: true)`，`detail` 用 `", "` 连接，`memoryNotes` 用 `" | "` 连接。若任一动作抛异常，返回 `ok=false, error: String(describing: e)`。

## 4. 本地语音、声纹与全双工规则
- 麦克风权限默认不自动弹窗抢屏：App 启动后由 `AppDelegate` 自动调用 `setSessionActive(true)` 唤醒（开启本地麦克风进入 `listening`；Core `SessionEngine.start()` 自身仍保持默认不开麦的安全默认，声纹与 Jev 意图门控照常工作）；用户可通过休眠/停止按钮、急停或「退下」类指令关闭麦克风进入休眠。`submitText` 文字指令在任何状态下都直接发送 `OutgoingMessage`（若用 `text_input` 类型直接发 `OutgoingMessage.textInput(text:)` 到服务端走 `force_direct=True` 规划执行；同时确保若用户有红笔或最新画布先推一张 `0x01` 帧让服务端看得到当前屏！注意服务端 `text_input` 路径是 `dispatch_utterance(..., force_direct=True)`，它会走 `request_fresh_frame` 取画布，因此 `submitText` 也**先发一张新 `0x01` 关键帧再发 `text_input`**）。
- `PlatformServices.startListening` 产出 `EdgeTranscriptInfo`（文本已经过 `TextProcessing.processSenseVoice` 清洗，附 `embedding`（CAM++ 向量，非 partial）与 `rmsPeak`、`asrMs`）。音频采集细节：`AVAudioEngine` 采集转 16kHz 单声道 Float32，Silero VAD 512 样本帧（threshold 0.48, minSilence 0.25, minSpeech 0.14），0.28s 静音切句、最短 4 帧（与 Python `qwendive_app.py:1351-1404` 一致），`setMicrophoneGateMuted(true)` 期间丢弃或暂停触发新句（用于 TTS 播报防回声）。
- Core `VoiceprintProfile`（实现 `VoiceprintManaging`）：直接移植 `client/edge_audio.py:105-282` 的 `AdaptiveVoiceprintLock` 语义（阈值 `>=0.48 owner`、`>=0.30 uncertain`、`<0.30 stranger` 拒识；前 2 条确认指令 EMA 0.90/0.10 自适应；`stashCandidate` + `confirmOwnerUtterance(uttId)` 确认后才学习；`statusLabel` 返回中文状态说明；持久化到 `~/.qwendive/owner_voiceprint.json` 或 `.bin`，同时若读到旧 Python `.npy` 可兼容导入，失败不影响新建）。
- Core `ShortcutEngine`（实现 `ShortcutMatching`）：先读 `client/local_shortcuts.py:1-254`，移植其正则/意图规则并映射为 `LocalShortcutAction`（Mac 语义：记事本→`TextEdit`，计算器→`Calculator`，浏览器/Edge/Chrome→`Safari` 或已安装的 `Chrome`，文件管理器/资源管理器→`Finder`，终端→`Terminal`，设置→`System Settings`；搜索百度/B站保留；音量/静音/播放暂停映射 `volume/muteToggle/mediaKey`；`annotateOnly == true` 时只做标注类不执行破坏性或打开类动作——按原 `try_execute_local_shortcut` 对 `annotate_only` 的处理逻辑）。
- Core `MemoryStore`（实现 `MemoryStoring`）：SQLite3 C API，默认路径 `~/.qwendive/memory_mac.db`（避免与 Python 客户端抢同一个 DB 文件锁，schema 与 `client/memory_store.py` 完全一致：`episodes(id, ts, time_str, fg_window, user_text, ai_reply, actions_summary, mode, thumb_path)`），`recentSummary` 与 `search` 的格式/截断规则严格照抄 `memory_store.py:109-141`，缩略图 `thumbnailJPEG` 存到 `~/.qwendive/thumbs_mac/ep_<ms>.jpg`（或同 `thumbs` 目录，保留最近 220 张）。
- Core `SubtaskRunner`（实现 `SubtaskRunning`）：`Process` 启动 `/bin/zsh -c command`，35s 超时终止，捕获 stdout+stderr 前 10 行 / 600 字符摘要，异步回调 `onFinish`，`cancelAll()` 终止所有活动子进程。后台执行，不阻塞主线程。

## 5. 本地资源与构建纪律（Mac 只有 16GB 内存，必须严格遵守）
- 模型已在 `~/.qwendive/models/` 就绪（`silero_vad.onnx`、`3dspeaker_campplus.onnx`、`sense-voice-int8/model.int8.onnx` 与 `tokens.txt`），**严禁重新下载模型或任何权重**，只读引用。
- **所有** `swift build` / `swift test` 必须通过锁脚本运行，且带上 Xcode 工具链环境：
  ```bash
  cd /Users/zcl/code/work/QwenDive/macos
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  export PATH="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin:$PATH"
  python3 scripts/with_build_lock.py -- swift build --jobs 2
  python3 scripts/with_build_lock.py -- swift test --jobs 2
  ```
- 等锁是正常现象（其它子代理可能正在编译），不要绕过锁，不要另建 `--scratch-path` 或 `.build-*` 目录，不要跑 `swift package clean`，不要并行启动多个编译，不要用 `--jobs` 大于 2，不要开 watch 循环。
- 严禁在 Mac 上 `pip install`、创建 Python venv、启动 Python 客户端、运行本地大模型、`open` 任何 GUI App、截全屏图、执行 `git add` / `git commit` / `git push`。
- sherpa-onnx 依赖已由 Lead 拉好并编译通过，Swift 源码位于 `macos/.build/checkouts/sherpa-onnx/swift-api-examples/SherpaOnnx.swift`（模块名 `import SherpaOnnx`；已核实存在 `SherpaOnnxOfflineRecognizer`、`SherpaOnnxVoiceActivityDetectorWrapper`、`SherpaOnnxSpeakerEmbeddingExtractorWrapper` 等类，具体构造/属性/方法签名写代码前**必须读这个文件和参考示例 `compute-speaker-embeddings.swift`、`decode-file-sense-voice-with-hr.swift`（同 checkout 目录下）核对**，不要猜 API 签名）。
- 代码注释用简洁英文，用户可见 UI 文案用简体中文，代码与文案中一律不要 emoji。
