# QwenDive macOS 原生客户端

原生 Swift 客户端（AppKit + SwiftUI），连接部署在 local1 上的 QwenDive CPU 网关与 Strata 量化千问多模态模型。原有 Windows 客户端代码未改动，两套客户端可并行使用。

## 架构与数据边界

- **local1 服务端**：Python CPU 网关（`server/gateway.py`，systemd user 服务 `qwendive-gateway.service`，监听 `0.0.0.0:8151`）负责会话状态机、审批门控与任务调度；模型大脑调用本机 `http://127.0.0.1:8080/v1` 的 Strata `qwen4-35b-a3b-ud-iq4_xs`（Bearer 鉴权、`json_schema` 规划、视觉理解）。网关本身不占用 GPU 显存。
- **Mac 客户端本地运行**（模型只存于 `~/.qwendive/models/`，不进 App 包、原始麦克风音频不上传网络）：
  - Silero VAD 本地切句（16kHz、512 样本帧）；
  - SenseVoice-Small int8 本地 ASR（附情绪/声学事件标签与中文同音纠错）；
  - CAM++ 声纹本地提取与三区间自适应门禁（owner >= 0.48 / uncertain >= 0.30 / stranger < 0.30）；
  - 本地 SQLite 记忆库 `~/.qwendive/memory_mac.db` 与本地快捷动作白名单（命中本地快捷指令时直接执行，不调用大模型）。
- **Mac 原生 AX 无障碍增强**：
  - 读上下文：`AXUIElement` 原生遍历前台窗口控件树，结合 `AXUIElementCopyActionNames` 过滤真正支持 `AXPress`/`AXShowMenu` 的交互控件；自动设置 `AXManualAccessibility` 与 `AXEnhancedUserInterface` 让 Chrome/Electron 应用暴露网页内部控件树；带 100ms IPC 超时、深度/节点数与 90ms 时间预算保护，最多取 28 个控件并映射回服务端兼容的 10 类 `t` 词表与 0..1000 归一化坐标。
  - 执行点击：优先对目标坐标下的控件发原生 `AXUIElementPerformAction(AXPress)`（不移动用户鼠标、对部分遮挡更稳），目标处无支持 `AXPress` 的控件时自动回退 `CGEvent` 物理鼠标平滑移动点击。中文输入用 `CGEvent` Unicode 直打（不经输入法，不乱码），`clear` 使用 `cmd+a` + 退格。

## 构建与打包

前置环境：macOS 14+（Apple Silicon / Intel 均可，已在 arm64 macOS 27 + Xcode 27.1 实测）、已安装 Xcode。构建脚本内置了 `DEVELOPER_DIR` 与 Xcode 自带 Swift 工具链路径，不会受 PATH 中第三方工具链管理器影响。

```bash
cd /Users/zcl/code/work/QwenDive
./macos/scripts/download_models.sh   # 只读检查模型是否齐全，不会联网下载
./macos/scripts/build_app.sh --release
```

- 产物：`macos/build/QwenDive.app`（标准签名 App Bundle，约 42 MB，不含任何模型权重）。
- 默认使用钥匙串中固定的 Apple Development 证书指纹 `AF607EA2CBEEF0924FA737BB037CA45545B3E5DA` 签名（可通过 `QWENDIVE_SIGN_IDENTITY` 覆盖）。固定证书签名能保证 TCC 权限在重新编译后依然有效。若证书缺失会依次回退其它 Apple Development 证书或 ad-hoc 签名（ad-hoc 重编后可能需重授权）。
- 所有 `swift build` / `swift test` 均通过 `macos/scripts/with_build_lock.py` 串行文件锁执行并限制 `--jobs 2`，避免在 16 GB 内存的 Mac 上并发编译打爆内存。
- 运行测试：`cd macos && python3 scripts/with_build_lock.py -- swift test --jobs 2`（43 个单测/集成测试）。

## 启动与首次权限授权

```bash
open /Users/zcl/code/work/QwenDive/macos/build/QwenDive.app
```

- 启动后显示菜单栏图标和顶部毛玻璃悬浮状态条，默认处于**休眠待命**状态（不打开麦克风、不采集屏幕，仅在后台保持与网关的 WSS 连接）。
- macOS 的 TCC 权限按 App Bundle（`com.qwendive.macos`）独立计算，与终端是否已有权限无关。首次通过 `open` 启动时，若辅助功能或屏幕录制未授权，App 会自动弹出一次「权限自检与设置」窗口：
  - **辅助功能**：键鼠注入、`AXUIElement` 控件树读取、`AXPress`；
  - **屏幕录制**：ScreenCaptureKit 截取屏幕画面发给模型；
  - **麦克风**：本地语音识别（首次开启唤醒时会弹系统授权框，或在权限窗手动点「请求授权」）；
  - **输入监控**：全局快捷键监听（红笔圈选 `Option+D` 与 Esc 急停）。
- 授权属于 macOS 系统安全边界，需本人在系统设置中勾选。授权「屏幕录制」和「辅助功能」后若状态未立即生效，退出并重新 `open` App 即可。
- 首次连接局域网 `192.168.31.50` 若系统弹出「允许 QwenDive 查找并连接到本地网络上的设备」，请点击允许（`Info.plist` 已含 `NSLocalNetworkUsageDescription`）。
- **台前调度（Stage Manager）说明**：若系统开启了台前调度，非前台的普通窗口会被系统显示为屏幕左侧缩略图，切回前台即恢复完整尺寸；顶部悬浮条为 `NSPanel` 浮动面板，不受影响。

## 日常使用与快捷键

- **唤醒 / 休眠**：点悬浮条或菜单栏菜单的「唤醒」，才会开启麦克风本地监听；点「休眠」立即停止麦克风。
- **文本指令（免开麦克风）**：悬浮条点「输入」展开输入框回车发送，或在菜单栏选「发送文本指令…」，或在「QwenDive 控制台」底部输入框回车。文字指令经服务端 `text_input` 直接进入规划执行（不经过声纹与唤醒词门控）。
- **红笔圈选**：按 `Option+D` 或点「红笔圈选」（进入画模式时边框变红、鼠标变十字）。左键在屏幕上圈画一笔后松开，会自动恢复鼠标穿透并保留红迹在屏幕上；随后直接说出指令或发送文本指令，客户端会把带红圈的截图作为 `draw_overlay_b64` 发给模型并清空红迹。按 `Esc`、右键或再按 `Option+D` 可取消/退出。
- **打断与急停**：
  - 点「急停 / 停止」按钮；
  - 按 `Esc`（播放语音时立即停播；非红笔非播报状态下 0.45 秒内连按两次触发全局急停并发 `manual_barge_in`）；
  - 执行动作过程中随时说「停一下 / 别动 / 取消」等（本地与网关双层停词识别）；
  - 鼠标移到屏幕左上角 4pt 急停角。
- **语音播报与审批**：默认「语音播报」关闭（静音显示回复，与原 Python 默认一致，也避免扬声器回声）。开启后用 macOS 自带 `AVSpeechSynthesizer` 中文音色播报，播报期间自动静音门控麦克风防自激。敏感操作会触发悬浮条下方的审批条（可点「批准」/「拒绝」、语音回复确认词，或 25 秒超时自动拒绝）。

## 本地配置

配置文件：`~/.qwendive/config.json`（权限 `0600`，不写入仓库；环境变量 `QWENDIVE_SERVER`、`QWENDIVE_TOKEN`、`QWENDIVE_MODELS_DIR` 优先级更高）。

| 键名 | 说明 |
| --- | --- |
| `server_url` | 网关 native WSS 地址，如 `wss://192.168.31.50:8151/ws/skydive-native` |
| `token` | 网关共享口令，与 local1 `/home/zcl/apps/qwendive/.env` 中 `QWENDIVE_TOKEN` 一致 |
| `models_dir` | 本地 ONNX 模型目录，默认 `~/.qwendive/models` |
| `safety_mode` | `smart` / `strict` / `auto` |
| `listen_mode` | `smart`（服务端选择性应答）/ `wake`（唤醒词）/ `always` |
| `annotate_only` | `true` 时只画圈讲解不执行物理动作（服务端也会硬拦截 `exec_batch`） |
| `voice_reply_enabled` | 是否本地播报回复，默认 `false` |
| `voiceprint_enabled` | 是否开启本地声纹门禁，默认 `true` |
| `cert_fingerprint_sha256` | local1 网关自签证书 SHA-256 指纹；非空时严格校验，留空则信任自签直连 |

查看 local1 网关证书指纹：
`ssh local1 "openssl x509 -in /home/zcl/apps/qwendive/certs/cert.pem -noout -fingerprint -sha256"`

## 自检命令与开发维护

运行以下命令请使用 `.app` 内二进制路径 `macos/build/QwenDive.app/Contents/MacOS/QwenDive`（直接 exec 会继承启动终端的 TCC 权限，可用于在终端里自检；`open` 启动则使用 App 自身独立权限）：

- `--smoke-connect`：连接网关收到 `.ready` 后自动退出（退出码 0），用于无头连通自检。
- `--self-test-actions`：打开自身控制台，把「清空日志」按钮坐标换算为 0..1000 归一化坐标并执行点击（优先 AXPress），验证坐标与动作闭环后输出结果并退出。
- `--probe-uia`：读取一次当前前台窗口 AX 控件树并打印数量与样例后退出。
- `--render-overlay-preview`：离屏渲染 `callout`/`annotate` 预览图到 `/tmp/qd_overlay_preview.png`（不截取桌面）。
- `--show-console`：启动时打开控制台窗口。
- `--submit-text "<文本>"`：连上网关后自动下发一次文本指令（**注意：默认 `annotate_only=false` 下会执行模型下发的真实桌面操作，仅用于明确知道指令后果的联调**）。

### 磁盘与资源回收

- 本地模型全机唯一存放在 `~/.qwendive/models/`（约 269 MB），App 直接读取不复制。
- App 日志写入 `~/.qwendive/logs/macos_app.log`（自动脱敏 token，超过 2 MB 自动截断）。
- `macos/.build` 为 SwiftPM 增量编译缓存（约 1.6 GB，已被 `.gitignore` 忽略）。保留它可以让后续重编只需 3–5 秒；若日后需要回收磁盘空间，可直接删除 `macos/.build`，下次执行 `build_app.sh` 会重新全量编译。

## 已知边界

- `AXPress` 优先路径对支持 `AXPress` 的原生 Cocoa / 网页按钮最稳；对自绘 Canvas、游戏界面等不暴露 AX 的区域会自动回退到物理鼠标坐标点击，此时精度取决于模型的视觉定位。
- 客户端未做系统级扬声器回声消除（AEC）。默认静音播报或佩戴耳机无影响；若开启外放语音播报又需要频繁边播边打断，后续可引入 `AVAudioEngine` VoiceProcessingIO。
- Strata 当前为单并发（`parallel=1`）FIFO 推理，规划循环与讲解请求同时到达时会排队依次生成，属于正常现象。

## 准确率与响应速度专项优化（2026-12-27）

- 键盘输入时序（`ActionPerformer.swift`）：`postHotkey` 确保所有修饰键 keyUp 发出并追加 20ms settle；`type` 在物理点击前做轻量 AX 输入框聚焦辅助（不使用 AXPress），点击后等待 120ms 焦点稳定；`clear:true` 按 `cmd+a` → 40ms → `backspace` → 40ms 清空；文本按 Character 边界切分为不超过 16 字符的小批注入（批间 15ms），注完等待 60ms 再回车，回车后等待 120ms，全程检查 `abortFlag`。
- 中文 URL 直达（`PlatformPureHelpers.swift` / `ActionPerformer.swift`）：`open_app` 遇到含中文或空格的 http(s) URL 时，先保留 `:/?&=%+#` 等结构字符做百分号编码，再用 `NSWorkspace.shared.open` 打开并以 `/usr/bin/open` 兜底。
- 网关规划提速与搜索准确性（`server/gateway.py`）：Mac 提示词要求 FAST 单步任务只输出必需字段（`addressed/done/sensitive/speak/actions`），搜索合并为单次 `type(clear:true, press_enter:true)` 原子批处理，严禁把 `UIA_CONTROLS` / 截图中的默认推荐词、占位提示当作 `text`；`max_tokens` fast 由 360 降到 220、plan 由 580 降到 480；修复省略 `plan` 时旧 `goal_plan` 账本误压 `done` 的守卫缺陷，并收紧 `_is_compound_goal` 对单目标搜索（含「再见」「并蒂莲」等词）的误判。
- 碎片语音门控（`server/voice_pipeline.py`）：`fast_addressee_screen` 在 smart 非追问、非通话场景下忽略去标点不超过 7 字且无动作/交互信号词的纯名词短语碎片（如「我的谷歌浏览器。」），不误伤停止/确认/取消/打开浏览器/回到首页等短指令与追问场景。

## 刘海灵动岛与全双工交互（2026-12-27 更新）

- **刘海灵动岛**：平时紧凑态完全融入物理刘海（黑块内缩在摄像头孔区域内），仅刘海下巴下有一颗 4.5pt 呼吸状态灯（灰蓝休眠 / 青蓝聆听 / 橙执行中），不遮挡网页。鼠标悬停 0.18s 或单击即展开交互卡片（带输入框与 SF Symbol 图标按钮）；语音唤醒时显示随真实麦克风电平跳动的声波与实时流式转写文字。菜单栏「刘海灵动岛模式」可一键切回普通悬浮胶囊。
- **边说边出字**：本地新增 sherpa-onnx 流式 Zipformer 中英双语 int8 模型（位于 `~/.qwendive/models/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20/`），实时出 partial 字幕；整句结束后仍由 SenseVoice-Small 精修文本并提取 CAM++ 声纹向量，保证发送给大脑的最终识别准确率。
- **随时插话打断（Partial 抢占）**：客户端将流式 partial 以约 180ms 节流通过 `local_partial` 上行（不传音频、不额外调 LLM）。
  - 说「停一下 / 别动 / 暂停」：客户端本地立即停物理动作与播报（无需等网络往返），同时网关下发 `barge_in(partial_stop)` 双保险。
  - 在模型正在思考规划时改主意（如「不是，改成搜…」）：客户端上行 partial 触发网关「软抢占」，网关立刻关闭正在生成的 Strata HTTP 连接（Strata 的 0.5s 断连监听会立即取消解码释放单并发槽），随后 2 秒内到达的最终精确转写直接开启新一轮规划，不再把旧错误动作执行出来。
- **流式紧凑规划（绕开整段缓冲）**：Mac 客户端的规划请求默认启用流式紧凑 JSON（`QWENDIVE_STREAM_PLAN=1`），不传 `response_format` 走 Strata 原生逐 token SSE，网关用括号配对提取器在 JSON 闭合瞬间立即解析并关闭流（实测完整规划比原 `json_schema` 全缓冲快约 40%）。流式异常时自动回退一次 `json_schema`。如需一键关闭，在 local1 `/home/zcl/apps/qwendive/.env` 设 `QWENDIVE_STREAM_PLAN=0` 后 `systemctl --user restart qwendive-gateway.service`。
- **语音播报 AEC 双工（默认开启语音播报时启用）**：在菜单栏打开「语音播报」会自动开启 macOS 系统 VoiceProcessingIO 回声消除（AEC）并重启收音管线，播报时不再硬锁麦克风；为防回声自激，播报中只对明确打断词（如「停一下」「不是，换一个」）停嘴打断，旁人声音和纯语气噪声不打断。开启后实际外放消回声效果与听感受环境音箱音量影响，请自行试听确认。
