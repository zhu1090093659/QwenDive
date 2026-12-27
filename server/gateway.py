"""QwenDive-Gateway v5.0 — Ultra-Lean 0-GPU Full-Duplex Desktop Co-Pilot Gateway (`:8151` HTTPS/WSS).

Core Capabilities:
  1. Single NAT Port (`8151/TCP`) Dual-WSS Transport:
       - `/ws/skydive-native`: Full-duplex control, edge ASR transcripts, UIA trees, episodic memory & actions
       - `/ws/skydive-video` : Dedicated parallel 1080p H.264 AUD stream (zero head-of-line blocking)
  2. Native vLLM XGrammar `json_schema` decoding with `enable_thinking: False` -> 100% valid JSON
  3. StructAgent / Agent-S2 Causal State Ledger (`plan / completed / next_step`) + Post-Action Fresh Frame Sync
  4. Anti-Fake-Explain Guard + Live Mid-Flight Steering (`live_steering`) vs Chained Task Queuing (`turn_queue`)
  5. 0 MiB GPU footprint in default CPU-gateway mode (`QWENDIVE_CPU_GATEWAY=1`) when ASR/VAD/CAM++ run on laptop edge.
"""
from __future__ import annotations

import asyncio
import base64
import io
import json
import os
import re
import struct
import time
import uuid
import zlib
from typing import Any

import av
import httpx
import numpy as np
from PIL import Image
from fastapi import FastAPI, WebSocket, WebSocketDisconnect
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse

if __package__:
    from .approval import contains_sensitive_command, voice_decision
    from .duplex_runtime import IncrementalJSONObjectExtractor, StrataSlotGate, classify_partial, is_noise_utterance
    from .voice_pipeline import (
        DualStreamingTTS,
        PURE_FILLER_EXACT,
        SenseVoiceASR,
        SileroStreamVAD,
        fast_addressee_screen,
        has_early_preempt,
        is_in_call_app,
    )
    from .jev_router import (
        JevRouter,
        action_display_label,
        build_search_url,
        close_jev_router,
        extract_search_keyword,
        get_jev_router,
        has_page_input,
        is_explicit_page_box_request,
        match_direct_open_app,
        sanitize_actions,
    )
else:
    from approval import contains_sensitive_command, voice_decision
    from duplex_runtime import IncrementalJSONObjectExtractor, StrataSlotGate, classify_partial, is_noise_utterance
    from voice_pipeline import (
        DualStreamingTTS,
        PURE_FILLER_EXACT,
        SenseVoiceASR,
        SileroStreamVAD,
        fast_addressee_screen,
        has_early_preempt,
        is_in_call_app,
    )
    from jev_router import (
        JevRouter,
        action_display_label,
        build_search_url,
        close_jev_router,
        extract_search_keyword,
        get_jev_router,
        has_page_input,
        is_explicit_page_box_request,
        match_direct_open_app,
        sanitize_actions,
    )

SYSTEM2_VLLM_URL = os.environ.get("QWENDIVE_VLLM_URL", "http://127.0.0.1:8145/v1").rstrip("/")
SYSTEM2_MODEL = os.environ.get("QWENDIVE_VLLM_MODEL", "Qwen4-35B-A3B-FP8")
SYSTEM2_VLLM_API_KEY = os.environ.get("QWENDIVE_VLLM_API_KEY") or os.environ.get("STRATA_API_KEY") or ""
SYSTEM2_VLLM_TRUST_ENV = os.environ.get("QWENDIVE_VLLM_TRUST_ENV", "") == "1"
LAPTOP_AGENT_TOKEN = os.environ.get("QWENDIVE_TOKEN", os.environ.get("SKYDIVE_AGENT_TOKEN", "qwendive-dev-token"))

app = FastAPI(title="QwenDive-Gateway", version="5.0.0")
app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"])
CPU_GATEWAY_ONLY = os.environ.get("QWENDIVE_CPU_GATEWAY", "1") == "1"

_asr: SenseVoiceASR | None = None
_tts: DualStreamingTTS | None = None
_http_headers = {"Authorization": f"Bearer {SYSTEM2_VLLM_API_KEY}"} if SYSTEM2_VLLM_API_KEY else {}
_http = httpx.AsyncClient(
    timeout=httpx.Timeout(45.0, connect=5.0),
    headers=_http_headers,
    trust_env=SYSTEM2_VLLM_TRUST_ENV,
)
_native_sessions: dict[str, "NativeSkydiveSession"] = {}
_STRATA_SLOT_GATE = StrataSlotGate(cooldown_s=0.55)

# Precomputed G.711 u-law -> int16 PCM lookup table (zero-dependency 0.1ms decode for 3x smaller voice!)
def _build_ulaw_table() -> np.ndarray:
    u = (~np.arange(256, dtype=np.int32)) & 0xFF
    sign = u & 0x80
    exp = (u >> 4) & 0x07
    mant = u & 0x0F
    t = ((mant << 3) + 0x84) << exp
    t = np.where(sign != 0, 0x84 - t, t - 0x84)
    return t.astype(np.int16)

_ULAW_TO_PCM16 = _build_ulaw_table()


def decode_compressed_ulaw_to_pcm16(payload: bytes) -> bytes:
    raw_u = zlib.decompress(payload)
    idx = np.frombuffer(raw_u, dtype=np.uint8)
    return _ULAW_TO_PCM16[idx].tobytes()


class H264LiveDecoder:
    """Zero-latency stateful PyAV H.264 Annex-B AU decoder (0-frame delay, <2 ms/frame at 1920x1080)."""

    AUD = b"\x00\x00\x00\x01\x09"

    def __init__(self) -> None:
        self.codec = av.CodecContext.create("h264", "r")
        # CRITICAL: thread_count=1 disables FF_THREAD_FRAME (which buffers 16+ frames on high-core servers!)
        self.codec.thread_count = 1
        self.frames_decoded = 0
        self.decode_errors = 0

    def feed(self, chunk: bytes) -> Image.Image | None:
        if not chunk:
            return None
        latest_im: Image.Image | None = None
        try:
            if chunk.startswith(self.AUD):
                # Clean complete Access Unit framed by client on AUD (00 00 00 01 09) -> zero parse fragmentation!
                for frame in self.codec.decode(av.Packet(chunk)):
                    self.frames_decoded += 1
                    latest_im = frame.to_image()
            else:
                for pkt in self.codec.parse(chunk):
                    for frame in self.codec.decode(pkt):
                        self.frames_decoded += 1
                        latest_im = frame.to_image()
        except Exception as e:
            self.decode_errors += 1
            if self.decode_errors <= 5:
                print(f"[H264] decode note #{self.decode_errors}: {e}", flush=True)
        return latest_im


def _ensure_voice_models() -> tuple[SenseVoiceASR | None, DualStreamingTTS | None]:
    global _asr, _tts
    if CPU_GATEWAY_ONLY:
        # QwenDive v5.0 Lean 2-GPU Architecture: ASR + VAD + Voiceprint run on laptop edge (~20 ms)!
        # Gateway uses 0 MiB GPU so ONLY GPU 6+7 (Qwen4-35B-A3B-FP8) are occupied!
        return None, None
    if _asr is None:
        _asr = SenseVoiceASR()
    if _tts is None:
        _tts = DualStreamingTTS()
    return _asr, _tts


_BG_TASKS: set[asyncio.Task] = set()


def _get_jev_router() -> JevRouter | None:
    return get_jev_router()


def _safe_int(v: Any, default: int = 500) -> int:
    try:
        if isinstance(v, bool):
            return default
        return int(v)
    except (TypeError, ValueError):
        return default


@app.on_event("startup")
async def on_startup() -> None:
    await asyncio.to_thread(_ensure_voice_models)
    router = _get_jev_router()
    if router is not None:
        t = asyncio.create_task(asyncio.to_thread(router.warmup))
        _BG_TASKS.add(t)
        t.add_done_callback(_BG_TASKS.discard)


@app.on_event("shutdown")
async def on_shutdown() -> None:
    await _http.aclose()
    await asyncio.to_thread(close_jev_router)


def _extract_json_object(raw: str) -> dict[str, Any] | None:
    """Robustly extract top-level JSON object (even with nested `actions: [...]` list)."""
    s = raw.strip()
    if s.startswith("```"):
        s = re.sub(r"^```(?:json)?\s*|\s*```$", "", s, flags=re.S).strip()
    start = s.find("{")
    if start < 0:
        return None
    depth = 0
    in_str = False
    esc = False
    for i in range(start, len(s)):
        ch = s[i]
        if in_str:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_str = False
        else:
            if ch == '"':
                in_str = True
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    try:
                        return json.loads(s[start : i + 1])
                    except Exception:
                        return None
    return None


# Keep schema decoding and shorthand normalization in sync.
ACTION_TYPES = [
    "focus_window", "open_app", "click", "double_click", "right_click", "type",
    "hotkey", "scroll", "wait", "annotate", "callout", "bg_subtask", "recall_memory",
]

# Constrain the planner response to the desktop action schema.
QWENDIVE_STEP_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "addressed": {"type": "boolean"},
        "reason": {"type": "string"},
        "plan": {"type": "array", "items": {"type": "string"}},
        "completed": {"type": "array", "items": {"type": "string"}},
        "next_step": {"type": "string"},
        "progress": {"type": "string"},
        "done": {"type": "boolean"},
        "sensitive": {"type": "boolean"},
        "speak": {"type": "string"},
        "explanation": {"type": "string"},
        "actions": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "act": {
                        "type": "string",
                        "enum": ACTION_TYPES,
                    },
                    "app": {"type": "string"},
                    "x": {"type": "integer"},
                    "y": {"type": "integer"},
                    "text": {"type": "string"},
                    "title": {"type": "string"},
                    "clear": {"type": "boolean"},
                    "press_enter": {"type": "boolean"},
                    "click_first": {"type": "boolean"},
                    "keys": {"type": "array", "items": {"type": "string"}},
                    "dy": {"type": "integer"},
                    "ms": {"type": "integer"},
                    "circle": {"type": "boolean"},
                    "duration_ms": {"type": "integer"},
                    "cmd": {"type": "string"},
                    "query": {"type": "string"},
                    "minutes": {"type": "number"},
                    "label": {"type": "string"},
                },
                "required": ["act"],
            },
        },
    },
    "required": ["addressed", "done", "sensitive", "speak", "actions"],
}

# Static prefix-cached system prompts (cached permanently in vLLM GPU HBM + XGrammar schema-enforced!)
# Combines StructAgent/Agent-S2 Causal State Ledger (`plan`/`completed`/`next_step`) + UIA + Callouts!
_SKYDIVE_SYSTEM_BASE = (
    "You are QwenDive (千跃), an autonomous full-duplex Windows voice-and-screen co-pilot capable of BOTH instant actions and multi-step long-horizon tasks.\n"
    "FIRST decide whether the user is speaking TO YOU (addressed=true) OR talking to another person / on a call / muttering to themselves (addressed=false).\n"
    "Follow the exact JSON schema strictly:\n"
    '- If NOT addressed to you: {"addressed":false,"reason":"简短原因","done":true,"sensitive":false,"speak":"","actions":[]}\n'
    '- If addressed to you: maintain a clear `plan` (2-4 concise milestones for multi-step goals), `completed` (finished milestones), `next_step` (what remains AFTER this step; "" ONLY when entire goal is visually complete!), `progress` (e.g. "1/3"), `done` (true ONLY when ALL milestones in `plan` are visually complete!), `sensitive`, `speak` (<=24字极简状态, empty "" during intermediate steps), and `actions`.\n'
    "Valid action objects (normalized coords 0..1000 — prefer exact UIA coordinates when matching UIA controls are listed!):\n"
    '  {"act":"focus_window","app":"Antigravity|msedge|Code|notepad|WeChat|...","label":"切换到已打开窗口"}\n'
    '  {"act":"open_app","app":"notepad|calc|msedge|chrome|explorer|cmd|powershell|settings|https://...","label":"打开应用或网页"}\n'
    '  {"act":"click","x":500,"y":500,"label":"点击"}\n'
    '  {"act":"double_click","x":500,"y":500,"label":"双击"}\n'
    '  {"act":"right_click","x":500,"y":500,"label":"右键"}\n'
    '  {"act":"type","x":500,"y":500,"text":"内容","clear":false,"press_enter":false,"click_first":true,"label":"输入"}\n'
    '  {"act":"hotkey","keys":["ctrl","c"],"label":"快捷键"}\n'
    '  {"act":"scroll","x":500,"y":500,"dy":-450,"label":"滚动"}\n'
    '  {"act":"wait","ms":500,"label":"等待加载"}\n'
    '  {"act":"annotate","x":500,"y":500,"label":"短标记"}\n'
    '  {"act":"callout","x":500,"y":500,"title":"卡片标题","text":"必填60~180字干货讲解，基于屏幕真实内容写清是什么/怎么用/核心特点，绝不能写空话！","circle":true,"duration_ms":14000}\n'
    '  {"act":"bg_subtask","title":"任务简名","cmd":"PowerShell只读/诊断命令","label":"后台执行"}\n'
    '  {"act":"recall_memory","query":"关键词","minutes":60,"label":"回溯记忆"}\n'
    "Rules:\n"
    "1. SWITCH TO EXISTING DESKTOP APPS WITH `focus_window` FIRST! ALWAYS inspect `WINS` (format: `ProcessName.exe | WindowTitle`) BEFORE guessing any URL! If the user mentions an app like `Antigravity` / `VS Code` / `Edge` / `WeChat` that is ALREADY open in `WINS` (e.g. `Antigravity.exe | ...`), NEVER open a fake website like `anti.gravity.engineering` — IMMEDIATELY call `{\"act\":\"focus_window\",\"app\":\"Antigravity\"}`!\n"
    "2. LIVE USER STEERING HAS HIGHEST PRIORITY: If `LIVE_USER_STEERING` is present, IMMEDIATELY obey the user's mid-flight correction and abandon any wrong path!\n"
    "3. AUTONOMOUS LONG-HORIZON STATE LEDGER: Maintain `plan`, `completed`, `next_step`. NEVER set `done:true` until EVERY milestone is VISIBLY COMPLETE on screen! Keep waits short (`<=800ms`, or `1200ms` after opening URLs).\n"
    "4. REAL EXPLANATIONS ONLY (NEVER FAKE-EXPLAIN!): When user asks to 讲解/总结/解释/介绍 what is on screen, DO NOT just say '已为你讲解' or keep scrolling endlessly! IMMEDIATELY read the actual visible content on screen and write a real 60-160 Chinese-char explanation in BOTH `explanation` AND `callout.text` placed beside the content (`x:520, y:360` or target coords), then set `done:true`!\n"
    "5. DIRECT URL JUMPS: GitHub search -> `https://github.com/search?q=<kw>&type=repositories`, Bilibili -> `https://search.bilibili.com/all?keyword=<kw>`, Baidu -> `https://www.baidu.com/s?wd=<kw>`.\n"
    "6. SELECTIVE EXECUTION: Only return `addressed:false` on unmistakable third-party human chat / meeting talk. NEVER ignore user corrections or complaints.\n"
    "7. UIA GROUNDING & STUCK RECOVERY: Prefer exact `(x,y)` from `UIA_CONTROLS`. If `STUCK_WARNING` appears, NEVER repeat the same failed action — switch strategy immediately!"
)

COMPOUND_GOAL_HINTS = (
    "并", "然后", "接着", "再", "点进", "点开", "进去", "播放", "全屏", "找到", "下载", "写进", "总结", "发给", "回复", "选择", "第一个", "第二个",
)

SEARCH_INTENT_KEYWORDS = ("搜", "查一下", "查找")
SEARCH_CHAIN_CONNECTORS = (
    "然后", "接着", "之后", "随后", "顺便", "并且", "再打开", "再帮我", "再点", "再搜",
    "并播放", "并打开", "并点进", "并下载", "并总结", "后播放", "后打开", "后点", "搜完", "搜到后", "查到后", "第一个", "第二个",
)


def _is_single_search_goal(text: str) -> bool:
    t = text or ""
    if not any(k in t for k in SEARCH_INTENT_KEYWORDS):
        return False
    return not any(k in t for k in SEARCH_CHAIN_CONNECTORS)


def _is_compound_goal(text: str) -> bool:
    # Single-goal searches (page type OR direct URL open) must not be forced into an extra LLM round
    # merely because the query word contains hint characters like 再 (再见) or 并 (并蒂莲).
    if _is_single_search_goal(text):
        return False
    return any(k in text for k in COMPOUND_GOAL_HINTS)

PLAN_MODE_KEYWORDS = (
    "后台", "整理", "分析", "查日志", "跑测试", "pytest", "git", "脚本", "代码", "文件", "目录", "排查",
    "回想", "分钟前", "刚才那个", "对比", "然后", "接着", "并且", "再把", "点进", "点开", "进去", "找到", "总结写",
)


def _should_use_planning_mode(text: str, step: int = 1) -> bool:
    if step >= 2:
        return True
    low = text.lower()
    return any(k in low for k in PLAN_MODE_KEYWORDS)

SKYDIVE_SYSTEM_CONTROL = _SKYDIVE_SYSTEM_BASE + "\nMODE: LIVE CONTROL — act fast with 1-4 batched actions when addressed=true."
SKYDIVE_SYSTEM_ANNOTATE = _SKYDIVE_SYSTEM_BASE + "\nMODE: ANNOTATE-ONLY — DO NOT click or type! Only use `annotate` and `speak` when addressed=true."

_SKYDIVE_SYSTEM_BASE_MAC = (
    "You are QwenDive (千跃), a fast macOS voice-and-screen co-pilot. FIRST decide addressed=true (speaking TO YOU) vs addressed=false (talking to others / on a call / muttering).\n"
    "SPEED CRITICAL: the gateway buffers your ENTIRE JSON before acting — fewer output tokens = faster response!\n"
    "MINIMAL JSON OUTPUT RULE:\n"
    "- FAST / 1-4-action tasks (search, open app/URL, click, type, hotkey, scroll): output ONLY required fields addressed, done, sensitive, speak, actions (reason <=6字 optional; action label short or omitted). DO NOT output plan, completed, next_step, progress, explanation!\n"
    "- speak is empty when done:false and <=12字 when done:true (e.g. 已为你搜索). When done:true omit next_step (or empty string). Only >3-stage long-horizon tasks may write short plan (2-4 items), completed, next_step (empty/omitted once complete). explanation only for 讲解/解释/总结/介绍.\n"
    "- Example not addressed: {\"addressed\":false,\"done\":true,\"sensitive\":false,\"speak\":\"\",\"actions\":[]}\n"
    "- Type structure (x,y 必须填目标控件真实整数坐标，示例故意省略坐标字段以免照抄): {\"act\":\"type\",\"text\":\"关键词\",\"clear\":true,\"press_enter\":true,\"click_first\":true}\n"
    "Valid action objects (坐标必须取 UIA_CONTROLS 里目标控件的中心坐标或截图中目标控件中心的 0..1000 归一化值，禁止照搬任何示例数字！下列 click/double_click/right_click/type/scroll/annotate/callout 调用时都必须自行补上真实整数 x 和 y):\n"
    "  {\"act\":\"focus_window\",\"app\":\"Safari|Finder|Notes|TextEdit|Terminal|Preview|WeChat|...\",\"label\":\"切换到已打开窗口\"}\n"
    "  {\"act\":\"open_app\",\"app\":\"Safari|Finder|Notes|TextEdit|Terminal|Calculator|Preview|System Settings|Mail|https://...\",\"label\":\"打开应用或网页\"}\n"
    "  {\"act\":\"click\",\"label\":\"点击\"}\n"
    "  {\"act\":\"double_click\",\"label\":\"双击\"}\n"
    "  {\"act\":\"right_click\",\"label\":\"右键\"}\n"
    "  {\"act\":\"type\",\"text\":\"内容\",\"clear\":false,\"press_enter\":false,\"click_first\":true,\"label\":\"输入\"}\n"
    "  {\"act\":\"hotkey\",\"keys\":[\"cmd\",\"c\"],\"label\":\"快捷键\"}\n"
    "  {\"act\":\"scroll\",\"dy\":-450,\"label\":\"滚动\"}\n"
    "  {\"act\":\"wait\",\"ms\":500,\"label\":\"等待加载\"}\n"
    "  {\"act\":\"annotate\",\"label\":\"短标记\"}\n"
    "  {\"act\":\"callout\",\"title\":\"卡片标题\",\"text\":\"必填60~180字干货讲解，基于屏幕真实内容写清是什么/怎么用/核心特点，绝不能写空话！\",\"circle\":true,\"duration_ms\":14000}\n"
    "  {\"act\":\"bg_subtask\",\"title\":\"任务简名\",\"cmd\":\"macOS /bin/zsh 只读/诊断 shell 命令\",\"label\":\"后台执行\"}\n"
    "  {\"act\":\"recall_memory\",\"query\":\"关键词\",\"minutes\":60,\"label\":\"回溯记忆\"}\n"
    "macOS platform semantics:\n"
    "- App names are macOS apps (use Chinese names like 备忘录/访达/文本编辑/终端/计算器/预览/系统设置/邮件 too): Safari, Finder (访达), Notes (备忘录), TextEdit (文本编辑), Terminal (终端), Calculator (计算器), Preview (预览), System Settings (系统设置), Mail (邮件), WeChat (微信).\n"
    "- `hotkey` modifier keys MUST be `cmd`, `option`, `ctrl`, `shift`. Common Mac combos: `[\"cmd\",\"space\"]` 聚焦搜索 Spotlight, `[\"cmd\",\"c\"]` 复制, `[\"cmd\",\"v\"]` 粘贴, `[\"cmd\",\"a\"]` 全选, `[\"cmd\",\"z\"]` 撤销, `[\"cmd\",\"s\"]` 保存, `[\"cmd\",\"w\"]` 关闭窗口, `[\"cmd\",\"q\"]` 退出应用, `[\"cmd\",\"tab\"]` 切换应用.\n"
    "- `type` with `clear:true` clears the field with `cmd+a` then backspace on macOS.\n"
    "- `scroll` `dy` direction contract: `dy < 0` scrolls DOWN (向下滚动), `dy > 0` scrolls UP (向上滚动).\n"
    "- `bg_subtask` `cmd` is a macOS `/bin/zsh -c` shell command (NOT PowerShell/CMD): prefer read-only commands (`ls`, `cat`, `find`, `grep`, `ps`, `df -h`, `sw_vers`); never run destructive commands without explicit user intent (`sensitive:true`).\n"
    "Rules:\n"
    "1. SWITCH TO EXISTING DESKTOP APPS WITH focus_window FIRST! Inspect WINS (format AppName | WindowTitle, e.g. Safari | Apple, 预览 | 测试窗口) BEFORE guessing URLs. If mentioned apps (Safari / 访达 / 备忘录 / 文本编辑 / 预览 / 微信 etc.) are ALREADY open in WINS, use focus_window (never fake websites). If app is not open, use open_app or Spotlight hotkey [\"cmd\",\"space\"]. If user only says 「打开」/「帮我打开」 with NO specific app/file/window target, do NOT guess a random window — return actions:[] and ask briefly via speak (如 想打开什么？).\n"
    "2. LIVE USER STEERING HAS HIGHEST PRIORITY: If LIVE_USER_STEERING is present, IMMEDIATELY obey it and abandon any wrong path!\n"
    "3. FAST DONE: For single-goal tasks (search once, open, click, type, scroll, hotkey), batch ALL needed actions into THIS ONE actions list and set done:true immediately with no next_step. NEVER set done:false merely to re-check screen after a complete search/open. Keep wait <=800ms (<=1200ms after URL open). Only use done:false when next step depends on unseen results (e.g. choosing from results after searching).\n"
    "4. REAL EXPLANATIONS ONLY: For 讲解/总结/解释/介绍 requests, NEVER just say 已为你讲解! Read actual screen text and write a real 60-160 Chinese-char explanation in explanation AND callout.text beside the content (坐标取被讲解内容旁的真实 0..1000 归一化整数 x,y), then done:true!\n"
    "5. SEARCH & INPUT RULES (关键词忠实性 + 原子输入):\n"
    "   - ATOMIC TYPE: 输入或搜索必须在同一个 actions 数组一次完成：一个 type 动作带坐标、text、clear:true、press_enter:true、click_first:true（必要时前面加一个 focus_window 确保前台，也可紧跟一个短 wait；严禁拆成 click 一轮、type 一轮、hotkey enter 一轮）。\n"
    "   - KEYWORD FIDELITY (仅限搜索关键词): 当任务是「搜索/查找 xxx」时，搜索 type 的 text 必须取自 GOAL_UTTERANCE 明确说的搜索关键词（如「帮我搜一下小姐姐跳舞的视频」-> text 为 小姐姐跳舞 或 小姐姐跳舞的视频），绝对禁止把截图或 UIA_CONTROLS 里 Input 的框内默认推荐词、占位提示（placeholder）或页面标题（如默认词 笔吧评测室·14小时前更新）当作搜索词！Input 名称常只是默认推荐词！用户要搜索但没给搜索词时才返回 actions:[] 并用 speak 问「想搜什么」。但「帮我回复一下他/帮我回消息/写一段评论/填表」等代写输入任务，GOAL_UTTERANCE 本来就不会给逐字内容——必须由你根据当前屏幕聊天/页面上下文代拟简短得体的内容，放进 type.text 一次完成输入，严禁因为用户没给原文就反复 click 而不 type！\n"
    "   - PAGE BOX vs URL: 用户明确说「用这个搜索框 / 搜索框 / 这个框 / 输入框 / 页面里搜」时，必须用该页内框 type(clear:true, press_enter:true)，不要用 open_app 绕过。用户只说「帮我搜一下 xxx」未指定框时：前台已在目标网站且 UIA_CONTROLS 有 t 为 Input（或 Combo）的搜索框，优先用页内框一次 type 提交；不在目标网站或无搜索框时可用 open_app 直达 URL（Bilibili: https://search.bilibili.com/all?keyword=<kw>，GitHub: https://github.com/search?q=<kw>&type=repositories，百度: https://www.baidu.com/s?wd=<kw>；中文关键词直接写中文，客户端自动百分号编码）。单一搜索/直达目标完成即 done:true。\n"
    "   - COORDS: 坐标必须取 UIA_CONTROLS 里目标控件的中心坐标或截图中目标控件中心的 0..1000 归一化值，禁止照搬任何示例数字。输入框坐标优先取 UIA_CONTROLS 中 t 为 Input（或 Combo）的页内控件中心 (x,y)，不要用视频标题或按钮坐标；n 含「浏览器地址栏」或 y 小于 75 的顶部地址栏/书签栏控件不是页内搜索框，除非用户明确要求用地址栏，否则严禁往顶部栏 type。\n"
    "6. SELECTIVE EXECUTION & COMPLAINT SAFETY: Only return addressed:false on unmistakable third-party human chat / meeting talk. 纯情绪抱怨或未带明确动作的疑问（如「你没成功啊」「你在干什么」）应设 addressed:true、actions:[]、done:true 并用 speak 简短追问下一步（如 想让我搜什么或点哪里），严禁点击或打字回应抱怨，更严禁把抱怨句子当 text 输入框内容。用户表达停止/退下意图（如「退下吧不用你了」「算了不用了」）时设 addressed:true、actions:[]、done:true 并用 speak 简短回应（如 好的），严禁执行 cmd+w 关闭窗口或标签！\n"
    "7. UIA GROUNDING & STUCK RECOVERY: Prefer exact (x,y) from UIA_CONTROLS (normalized 0..1000). If STUCK_WARNING appears, NEVER repeat the same failed action — switch strategy immediately!"
)

SKYDIVE_SYSTEM_CONTROL_MAC = _SKYDIVE_SYSTEM_BASE_MAC + "\nMODE: LIVE CONTROL — act fast with 1-4 batched actions when addressed=true."
SKYDIVE_SYSTEM_ANNOTATE_MAC = _SKYDIVE_SYSTEM_BASE_MAC + "\nMODE: ANNOTATE-ONLY — DO NOT click or type! Only use `annotate` and `speak` when addressed=true."


def _normalize_actions(raw_actions: Any) -> list[dict[str, Any]]:
    """Normalize both canonical `{"act": ...}` and compact shorthand dicts safely."""
    if not isinstance(raw_actions, list):
        return []
    out: list[dict[str, Any]] = []
    for item in raw_actions:
        if not isinstance(item, dict):
            continue
        if item.get("act"):
            out.append(item)
            continue
        for k in ACTION_TYPES:
            if k in item:
                a = dict(item)
                val = a.pop(k)
                a["act"] = k
                if isinstance(val, dict):
                    for dk, dv in val.items():
                        a.setdefault(dk, dv)
                elif k == "open_app" and isinstance(val, str):
                    a.setdefault("app", val)
                elif k == "type" and isinstance(val, str):
                    a.setdefault("text", val)
                elif k == "wait" and isinstance(val, (int, float)):
                    a.setdefault("ms", int(val))
                elif k == "hotkey" and isinstance(val, list):
                    a.setdefault("keys", val)
                elif k == "hotkey" and isinstance(val, str):
                    a.setdefault("keys", [x.strip() for x in val.split("+") if x.strip()])
                elif isinstance(val, (list, tuple)) and len(val) >= 2:
                    a.setdefault("x", val[0])
                    a.setdefault("y", val[1])
                out.append(a)
                break
    return out


def _is_explain_request(text: str) -> bool:
    return any(k in text for k in ("讲解", "解释", "总结", "介绍", "啥意思", "什么意思", "讲一下", "说说这个"))


def _is_lazy_meta_text(text: str) -> bool:
    s = (text or "").strip()
    if len(s) < 26:
        return True
    return any(p in s for p in ("已为你讲解", "已讲解", "已总结", "已解释", "已找到并讲解")) and len(s) < 42


async def _generate_real_screen_explanation(frame_b64: str, user_text: str, fg: str) -> str:
    """Guaranteed high-quality visual explanation directly grounded in the 1080p screen (ZERO fake meta-filler!)."""
    payload = {
        "model": SYSTEM2_MODEL,
        "messages": [
            {
                "role": "system",
                "content": (
                    "你是 QwenDive 桌面视觉讲解助手。直接根据截图里真实显示的文字、项目、代码或界面内容，"
                    "用 80~160 字干练中文讲清「它是什么、核心功能/架构、关键亮点」。禁止说「已为你讲解」「好的我来讲解」等空话，直接输出干货！"
                ),
            },
            {
                "role": "user",
                "content": [
                    {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{frame_b64}"}},
                    {"type": "text", "text": f"当前窗口：{fg}\n用户想了解：{user_text}\n请直接基于屏幕内容给出干货讲解："},
                ],
            },
        ],
        "temperature": 0.2,
        "max_tokens": 260,
        "stream": False,
        "reasoning_effort": "none",
        "chat_template_kwargs": {"enable_thinking": False},
    }
    try:
        r = await _http.post(f"{SYSTEM2_VLLM_URL}/chat/completions", json=payload, timeout=30.0)
        r.raise_for_status()
        txt = (r.json()["choices"][0]["message"].get("content") or "").strip()
        return re.sub(r"[`*_#]+", "", txt)[:220]
    except Exception:
        return ""


_STREAM_JSON_FORMAT_HINT = (
    "\n\n输出格式强制要求：只输出一个紧凑单行 JSON 对象，不要 markdown 代码块、不要解释文字；"
    "第一个字符是 {、最后一个字符是 }，输出完这个 JSON 立即停止，不要写第二个对象。"
)


def _stream_plan_enabled(platform: str) -> bool:
    """Production stream-JSON switch: macOS enabled by default unless QWENDIVE_STREAM_PLAN=0."""
    raw = os.environ.get("QWENDIVE_STREAM_PLAN", "1").strip().lower()
    if raw in ("0", "false", "off", "no"):
        return False
    return platform == "macos"


async def _plan_stream_compact_json(
    payload: dict[str, Any], track: str, slot_gate: StrataSlotGate
) -> tuple[dict[str, Any], float, str] | None:
    """Stream SSE without response_format and close the HTTP stream as soon as JSON closes."""
    await slot_gate.wait_turn()
    t0 = time.perf_counter()
    extractor = IncrementalJSONObjectExtractor()
    closed_cleanly = False
    try:
        async with _http.stream("POST", f"{SYSTEM2_VLLM_URL}/chat/completions", json=payload) as resp:
            resp.raise_for_status()
            async for line in resp.aiter_lines():
                if not line or not line.startswith("data:"):
                    continue
                ds = line[5:].strip()
                if ds == "[DONE]":
                    closed_cleanly = True
                    break
                try:
                    ch = json.loads(ds)
                    choices = ch.get("choices") or []
                    if not choices:
                        continue
                    delta = (choices[0].get("delta") or {}).get("content") or ""
                except Exception:
                    continue
                if delta:
                    candidate = extractor.feed(delta)
                    if candidate is not None and extractor.done:
                        try:
                            parsed = json.loads(candidate)
                        except Exception:
                            parsed = None
                        if isinstance(parsed, dict):
                            parsed["actions"] = _normalize_actions(parsed.get("actions"))
                            return parsed, (time.perf_counter() - t0) * 1000.0, track
                        return None
            closed_cleanly = True
    except asyncio.CancelledError:
        raise
    finally:
        if not closed_cleanly:
            slot_gate.note_cancel()
    return None


async def _plan_skydive_windows_batch(
    frame_b64: str,
    user_text: str,
    history: list[str],
    win_ctx: dict[str, Any],
    annotate_only: bool = False,
    addressee_ctx: dict[str, Any] | None = None,
    platform: str = "windows",
    stream_json: bool | None = None,
) -> tuple[dict[str, Any] | None, float, str]:
    """Plan a desktop step using the current UI tree, screen and conversation context.

    `stream_json=None` (default) preserves the json_schema contract for existing callers/tests.
    `stream_json=True` bypasses Strata `structured_chunks` full buffering and aborts the stream
    on the first complete JSON object; unclosed/invalid stream output falls back once to json_schema.
    `run_turn` passes `_stream_plan_enabled(self.client_platform)` (QWENDIVE_STREAM_PLAN=1 on macOS).
    """
    sw = int(win_ctx.get("screen_w", 2560))
    sh = int(win_ctx.get("screen_h", 1440))
    fg = win_ctx.get("foreground_title", "(unknown)")
    open_wins = win_ctx.get("open_windows", [])[:8]
    uia_raw = win_ctx.get("uia") or []
    uia_str = " ".join(
        f"#{e.get('id')}{e.get('t')}\"{str(e.get('n',''))[:18]}\"({e.get('x')},{e.get('y')})"
        for e in uia_raw[:32]
    ) or "none"
    hist_txt = " | ".join(history[-5:]) if history else "none"
    actx = addressee_ctx or {}
    call_app = is_in_call_app(fg) or any(is_in_call_app(w) for w in open_wins[:3])
    overheard = " | ".join(actx.get("recent_overheard", [])[-4:]) or "none"
    mem_recent = " ; ".join(actx.get("memory_recent", [])[-5:]) or "none"
    last_age = actx.get("last_turn_age_s", 999.0)
    last_ai = actx.get("last_ai_said", "")
    prox = actx.get("proximity", "close")
    vp_zone = actx.get("voiceprint_zone", "owner")
    force_addr = bool(actx.get("force_addressed", False))
    drew_ink = bool(actx.get("user_drew_ink", False))
    aed = actx.get("aed_tags") or []

    use_plan = _should_use_planning_mode(user_text, step=int(actx.get("step", 1)))
    track = "plan" if use_plan else "fast"

    if platform == "macos":
        sys_prompt = SKYDIVE_SYSTEM_ANNOTATE_MAC if annotate_only else SKYDIVE_SYSTEM_CONTROL_MAC
    else:
        sys_prompt = SKYDIVE_SYSTEM_ANNOTATE if annotate_only else SKYDIVE_SYSTEM_CONTROL
    step_num = int(actx.get("step", 1))
    stuck_hint = str(actx.get("stuck_hint", ""))
    ledger_plan = actx.get("goal_plan") or []
    ledger_done = actx.get("goal_completed") or []
    live_steer = actx.get("live_steering") or []
    coord_warn = str(win_ctx.get("coord_warning") or "").strip()
    user_prompt = (
        f"STEP:{step_num}/10 MODE:{track} SCREEN:{sw}x{sh} FG:{fg} CALL_APP:{str(call_app).lower()} USER_DREW_INK:{str(drew_ink).lower()}\n"
        f"WINS:{json.dumps(open_wins, ensure_ascii=False)}\n"
        f"UIA_CONTROLS:{uia_str}\n"
        f"STATE_LEDGER: plan={json.dumps(ledger_plan, ensure_ascii=False)} completed={json.dumps(ledger_done, ensure_ascii=False)}\n"
        f"CONV: last_ai_age={last_age:.1f}s last_ai={last_ai!r} proximity={prox} vp={vp_zone} aed={aed} force_addressed={str(force_addr).lower()}\n"
        f"MEMORY_RECENT:{mem_recent}\n"
        f"RECENT_HEARD:{overheard}\n"
        f"HIST:{hist_txt}\n"
        f"{('URGENT_LIVE_USER_STEERING:' + ' | '.join(live_steer) + chr(10)) if live_steer else ''}"
        f"{('STUCK_WARNING:' + stuck_hint + chr(10)) if stuck_hint else ''}"
        f"{('COORD_WARNING:' + coord_warn[:120] + chr(10)) if coord_warn else ''}"
        f"GOAL_UTTERANCE:{user_text}"
    )

    # Both tracks use structured decoding. Planning gets a larger output budget.
    payload: dict[str, Any] = {
        "model": SYSTEM2_MODEL,
        "messages": [
            {"role": "system", "content": sys_prompt},
            {
                "role": "user",
                "content": [
                    {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{frame_b64}"}},
                    {"type": "text", "text": user_prompt},
                ],
            },
        ],
        "temperature": 0.1,
        "max_tokens": 480 if use_plan else 220,
        "stream": True,
        "reasoning_effort": "none",
        "chat_template_kwargs": {"enable_thinking": False},
        "response_format": {
            "type": "json_schema",
            "json_schema": {"name": "qwendive_step", "schema": QWENDIVE_STEP_SCHEMA},
        },
    }
    if stream_json is True:
        stream_payload = dict(payload)
        stream_payload.pop("response_format", None)
        stream_payload["stream"] = True
        stream_payload["temperature"] = 0.1
        stream_payload["stop"] = ["\n\n\n"]
        # Keep system prompt byte-identical for prefix cache; append format rule to user text.
        stream_payload["messages"] = [
            payload["messages"][0],
            {
                "role": "user",
                "content": [
                    payload["messages"][1]["content"][0],
                    {"type": "text", "text": user_prompt + _STREAM_JSON_FORMAT_HINT},
                ],
            },
        ]
        streamed = await _plan_stream_compact_json(stream_payload, track, _STRATA_SLOT_GATE)
        if streamed is not None:
            return streamed
        print(f"[STREAM-PLAN-FALLBACK] track={track} falling back to json_schema", flush=True)
        await _STRATA_SLOT_GATE.wait_turn()

    t0 = time.perf_counter()
    buf = ""
    async with _http.stream("POST", f"{SYSTEM2_VLLM_URL}/chat/completions", json=payload) as resp:
        resp.raise_for_status()
        async for line in resp.aiter_lines():
            if not line.startswith("data: "):
                continue
            ds = line[6:].strip()
            if ds == "[DONE]":
                break
            try:
                ch = json.loads(ds)
                delta = ch["choices"][0]["delta"].get("content") or ""
            except Exception:
                continue
            if delta:
                buf += delta
                parsed = _extract_json_object(buf)
                if parsed is not None:
                    parsed["actions"] = _normalize_actions(parsed.get("actions"))
                    return parsed, (time.perf_counter() - t0) * 1000.0, track
    parsed = _extract_json_object(buf)
    if parsed is not None:
        parsed["actions"] = _normalize_actions(parsed.get("actions"))
    else:
        print(f"[PARSE-WARN] track={track} raw_len={len(buf)} preview={buf[:200]!r}", flush=True)
    return parsed, (time.perf_counter() - t0) * 1000.0, track


@app.get("/api/health")
@app.get("/api/skydive/health")
async def api_health():
    vlm_ok = False
    try:
        r = await _http.get(f"{SYSTEM2_VLLM_URL}/models", timeout=2.0)
        vlm_ok = r.status_code == 200
    except Exception:
        pass

    return JSONResponse(
        {
            "status": "ok",
            "service": "QwenDive-Gateway",
            "version": "5.0.0",
            "gateway_gpu_usage": "0 MiB (CPU Gateway — Edge SenseVoice + CAM++ on Laptop)" if CPU_GATEWAY_ONLY else "server_voice_enabled",
            "asr_mode": "edge_sensevoice_int8 + cam++_voiceprint" if CPU_GATEWAY_ONLY else (_asr.backend_name if _asr else "initializing"),
            "vlm_url": SYSTEM2_VLLM_URL,
            "vlm_model": SYSTEM2_MODEL,
            "vlm_ok": vlm_ok,
            "nat_port_required": "8151/TCP (HTTPS + WSS)",
        }
    )


class NativeSkydiveSession:
    """Unified Full-Duplex Native Windows Desktop Skydive Session (Voice + Vision + Direct OS Actions)."""

    def __init__(self, ws: WebSocket, asr: SenseVoiceASR | None, tts: DualStreamingTTS | None):
        self.ws = ws
        self.asr = asr
        self.tts = tts
        self.vad = SileroStreamVAD() if not CPU_GATEWAY_ONLY else None
        self.send_lock = asyncio.Lock()

        self.safety_mode: str = "smart"  # "smart" (sensitive-only) | "strict" (every batch) | "auto"
        self.listen_mode: str = "smart"  # "smart" (selective addressee gate!) | "wake" (wake-word) | "always"
        self.annotate_only: bool = False
        self.tts_engine: str = "client_sapi"  # Client-native TTS playback on laptop (<20ms, zero garble!)
        self.client_platform: str = "windows"  # "windows" (default) or "macos"
        self.voice_key: str = "xiaoxiao"
        self.ptt_active: bool = False
        self.last_addressed_ts: float = 0.0
        self.last_ai_said: str = ""
        self.recent_overheard: list[str] = []

        self.turn_id: int = 0
        self.active_task: asyncio.Task | None = None
        self.turn_queue: list[dict[str, Any]] = []  # Chained next tasks
        self.live_steering: list[str] = []  # INSTANT mid-flight user corrections injected into step+1!
        self.pending_exec: dict[str, asyncio.Future] = {}
        self.pending_frame_fut: asyncio.Future | None = None
        self.pending_approval_ev: asyncio.Event | None = None
        self.pending_approval_ok: bool = False
        self.latest_frame_b64: str = ""
        self.canvas_im: Image.Image | None = None
        self.canvas_ts: float = 0.0
        self.canvas_dirty: bool = False
        self.keyframes_rx: int = 0
        self.patches_rx: int = 0
        self.h264_frames_rx: int = 0
        self.bytes_rx: int = 0
        self.h264_dec = H264LiveDecoder()
        self.win_ctx: dict[str, Any] = {"screen_w": 2560, "screen_h": 1440}
        self.history: list[str] = []
        self.closed = False
        self.early_preempt_fired = False
        self._ptt_chunks: list[np.ndarray] = []
        self.planning_in_flight: bool = False
        self._plan_seq: int = 0
        self.goal_text: str = ""
        self.last_partial_text: str = ""
        self.last_partial_ts: float = 0.0
        self.last_preempt_ts: float = 0.0
        self.tts_playing: bool = False
        self.last_speak_ts: float = 0.0
        self.slot_gate: StrataSlotGate = _STRATA_SLOT_GATE
        self.jev_router: Any = None  # Optional per-session router override (None -> shared lazy singleton)

    def _merge_win_ctx(self, new_wc: Any) -> None:
        """Merge incoming win_ctx without losing UIA (or coord_warning) on heartbeats that omit them."""
        if not isinstance(new_wc, dict) or not new_wc:
            return
        old = self.win_ctx if isinstance(self.win_ctx, dict) else {}
        merged = {**old, **new_wc}
        if "uia" not in new_wc and old.get("uia"):
            merged["uia"] = old["uia"]
        # Swift WinContext.toJSONObject omits coord_warning iff coordWarning == nil (healthy now).
        if "coord_warning" not in new_wc:
            merged.pop("coord_warning", None)
        self.win_ctx = merged

    async def _send_direct_reply(self, text: str, caption: str | None = None) -> None:
        clean_txt = str(text or "").strip()
        if not clean_txt or self.closed:
            return
        self.last_ai_said = clean_txt
        await self.send_json({"type": "speak_text", "turn_id": self.turn_id, "text": clean_txt})
        await self.send_json({"type": "state", "state": "listening", "caption": (caption or clean_txt)[:60]})

    async def _classify_with_jev(self, text: str, fg: str = "") -> dict[str, Any]:
        router = self.jev_router if self.jev_router is not None else _get_jev_router()
        if router is None:
            return {"intent": "fallback", "intent_prob": 0.0, "space": "", "space_prob": 0.0}
        try:
            res = await router.classify(text, fg=fg)
            return res if isinstance(res, dict) else {"intent": "fallback"}
        except Exception as e:
            print(f"[JEV] session classify error: {type(e).__name__}: {e}", flush=True)
            return {"intent": "fallback", "intent_prob": 0.0, "space": "", "space_prob": 0.0}

    def _launch_jev_direct_url(
        self,
        text: str,
        url: str,
        asr_ms: float = 0.0,
        *,
        label: str = "打开搜索",
        ok_text: str = "已为你打开搜索结果",
        acting_caption: str = "正在打开搜索结果",
    ) -> None:
        """Run direct open_app (search URL or whitelisted app alias) asynchronously so WS loop stays free."""
        self.turn_id += 1
        my_turn = self.turn_id
        self.goal_text = text
        self.history = []

        async def _job() -> None:
            try:
                await self.send_json({"type": "transcript_final", "turn_id": my_turn, "text": text, "asr_ms": round(asr_ms, 1)})
                await self.send_json({"type": "state", "state": "acting", "caption": acting_caption})
                actions = [{"act": "open_app", "app": url, "label": label}]
                t0 = time.perf_counter()
                res = await self.execute_batch_on_client(actions, mode="fast")
                exec_ms = (time.perf_counter() - t0) * 1000.0
                if my_turn != self.turn_id or self.closed:
                    return
                if isinstance(res, dict) and res.get("win_ctx"):
                    self._merge_win_ctx(res["win_ctx"])
                if isinstance(res, dict) and res.get("ok"):
                    msg = ok_text
                    self.history.append(f"JevDirectURL: open_app {url} -> ok=True ({exec_ms:.0f}ms)")
                    print(f"[JEV-DIRECT-URL] ok=True exec_ms={exec_ms:.0f}ms url={url}", flush=True)
                    await self._send_direct_reply(msg)
                else:
                    err = str(res.get("error") or res.get("detail") or "执行失败")[:30] if isinstance(res, dict) else "执行失败"
                    msg = f"打开搜索没成功：{err}"[:40]
                    self.history.append(f"JevDirectURL: open_app {url} -> ok=False error={err}")
                    print(f"[EXEC-FAILED] direct_url ok=False error={err!r} url={url}", flush=True)
                    await self._send_direct_reply(msg, caption=msg)
            except asyncio.CancelledError:
                raise
            except Exception as e:
                print(f"[JEV-DIRECT-URL] exception: {type(e).__name__}: {e}", flush=True)
                if my_turn == self.turn_id:
                    await self.send_json({"type": "state", "state": "listening", "caption": f"打开异常: {str(e)[:24]}"})
            finally:
                if my_turn == self.turn_id:
                    self.goal_text = ""

        self.active_task = asyncio.create_task(_job())

    async def send_json(self, payload: dict[str, Any]) -> None:
        if self.closed:
            return
        async with self.send_lock:
            try:
                await self.ws.send_json(payload)
            except Exception:
                self.closed = True

    async def speak(self, turn_id: int, text: str) -> None:
        if self.closed or turn_id != self.turn_id or not text.strip():
            return
        clean_txt = re.sub(r"[`*_#\[\]<>|~]+", "", text).strip()
        if not clean_txt:
            return
        self.last_ai_said = clean_txt
        await self.send_json({"type": "state", "state": "speaking", "caption": clean_txt})
        # Lock echo gate immediately before client plays voice so speakers can NEVER re-trigger mic!
        if self.vad is not None:
            self.vad.set_ai_speaking(True)
        if self.tts_engine == "client_sapi" or self.tts is None:
            # Instant (<20ms) zero-garble local Windows SAPI5 playback directly on the user's laptop!
            self.last_speak_ts = time.perf_counter()
            await self.send_json({"type": "speak_text", "turn_id": turn_id, "text": clean_txt})
            return
        ab, mime, ms = await self.tts.synthesize_clause(clean_txt, engine=self.tts_engine, voice_key=self.voice_key)
        if ab and turn_id == self.turn_id:
            await self.send_json(
                {
                    "type": "tts_audio",
                    "turn_id": turn_id,
                    "mime": mime,
                    "audio_b64": base64.b64encode(ab).decode("ascii"),
                    "text": clean_txt,
                    "tts_ms": round(ms, 1),
                }
            )
        else:
            self.vad.set_ai_speaking(False, tail_cooldown_s=0.1)

    def apply_binary_keyframe(self, payload: bytes) -> None:
        """Apply raw binary Full-HD keyframe (0x01 + <HH w,h + JPEG bytes) — ZERO Base64!"""
        if len(payload) < 5:
            return
        w, h = struct.unpack(">HH", payload[:4])
        img_bytes = payload[4:]
        im = Image.open(io.BytesIO(img_bytes)).convert("RGB")
        if im.size != (w, h):
            im = im.resize((w, h), Image.Resampling.BILINEAR)
        self.canvas_im = im
        self.canvas_ts = time.perf_counter()
        self.canvas_dirty = False
        # Zero re-encode cost when sending keyframe directly to local 127.0.0.1 vLLM!
        self.latest_frame_b64 = base64.b64encode(img_bytes).decode("ascii")
        self.keyframes_rx += 1
        self.bytes_rx += len(payload)
        if self.pending_frame_fut is not None and not self.pending_frame_fut.done():
            self.pending_frame_fut.set_result({"image_b64": self.latest_frame_b64, "win_ctx": self.win_ctx})
            self.pending_frame_fut = None

    def apply_binary_patch(self, payload: bytes) -> None:
        """Patch ONLY the changed dirty rectangle onto the live Full-HD canvas in <1 ms!"""
        if len(payload) < 9 or self.canvas_im is None:
            return
        x, y, pw, ph = struct.unpack(">HHHH", payload[:8])
        patch = Image.open(io.BytesIO(payload[8:])).convert("RGB")
        if patch.size != (pw, ph):
            patch = patch.resize((pw, ph), Image.Resampling.BILINEAR)
        self.canvas_im.paste(patch, (x, y))
        self.canvas_ts = time.perf_counter()
        self.canvas_dirty = True
        self.patches_rx += 1
        self.bytes_rx += len(payload)
        if self.pending_frame_fut is not None and not self.pending_frame_fut.done():
            self.pending_frame_fut.set_result({"image_b64": self.get_canvas_b64(), "win_ctx": self.win_ctx})
            self.pending_frame_fut = None

    def apply_binary_tiles(self, payload: bytes) -> None:
        """Apply 8x4 Full-HD Multi-Tile Delta Batch (0x03 + uint8 count + [uint8 idx, uint32 len, jpeg]...)."""
        if len(payload) < 2 or self.canvas_im is None:
            return
        w, h = self.canvas_im.size
        cols, rows = 8, 4
        tw, th = w // cols, h // rows
        n_tiles = payload[0]
        off = 1
        applied = 0
        for _ in range(n_tiles):
            if off + 5 > len(payload):
                break
            tidx, tlen = struct.unpack(">BI", payload[off : off + 5])
            off += 5
            if off + tlen > len(payload):
                break
            tile_bytes = payload[off : off + tlen]
            off += tlen
            r, c = divmod(tidx, cols)
            if 0 <= r < rows and 0 <= c < cols:
                tile = Image.open(io.BytesIO(tile_bytes)).convert("RGB")
                self.canvas_im.paste(tile, (c * tw, r * th))
                applied += 1
        if applied:
            self.canvas_ts = time.perf_counter()
            self.canvas_dirty = True
            self.patches_rx += applied
            self.bytes_rx += len(payload)
            if self.pending_frame_fut is not None and not self.pending_frame_fut.done():
                self.pending_frame_fut.set_result({"image_b64": self.get_canvas_b64(), "win_ctx": self.win_ctx})
                self.pending_frame_fut = None

    def apply_h264_chunk(self, chunk: bytes) -> None:
        """Decode raw H.264 Full-HD Annex-B NAL chunk into live 1920x1080 canvas in <3 ms."""
        im = self.h264_dec.feed(chunk)
        self.bytes_rx += len(chunk)
        if im is not None:
            self.canvas_im = im
            self.canvas_ts = time.perf_counter()
            self.canvas_dirty = True
            self.h264_frames_rx += 1
            if self.pending_frame_fut is not None and not self.pending_frame_fut.done():
                self.pending_frame_fut.set_result({"image_b64": self.get_canvas_b64(), "win_ctx": self.win_ctx})
                self.pending_frame_fut = None

    def get_canvas_b64(self) -> str:
        """Return crisp Full-HD 1920x1080 JPEG base64 for loopback 127.0.0.1 vLLM (zero WAN overhead!)."""
        if self.canvas_im is not None and (self.canvas_dirty or not self.latest_frame_b64):
            buf = io.BytesIO()
            self.canvas_im.save(buf, format="JPEG", quality=82)
            self.latest_frame_b64 = base64.b64encode(buf.getvalue()).decode("ascii")
            self.canvas_dirty = False
        return self.latest_frame_b64

    async def request_fresh_frame(self, timeout_s: float = 3.5, min_ts: float = 0.0) -> tuple[str, dict[str, Any]]:
        """ZERO-WAIT on step 1 if warm; on step >= 2 (`min_ts > 0`), waits cleanly for a POST-ACTION H.264 frame
        so long-horizon multi-step tasks ALWAYS see the real updated UI instead of a stale pre-click frame!"""
        if min_ts > 0.0 and self.canvas_im is not None:
            deadline = time.perf_counter() + 1.1
            while self.canvas_ts < min_ts and time.perf_counter() < deadline:
                await asyncio.sleep(0.05)
            return self.get_canvas_b64(), self.win_ctx

        if self.canvas_im is not None and (time.perf_counter() - self.canvas_ts) < 30.0:
            return self.get_canvas_b64(), self.win_ctx
        if self.latest_frame_b64 and self.canvas_im is None:
            return self.latest_frame_b64, self.win_ctx
        loop = asyncio.get_running_loop()
        fut: asyncio.Future = loop.create_future()
        self.pending_frame_fut = fut
        await self.send_json({"type": "capture_now"})
        try:
            res = await asyncio.wait_for(fut, timeout=timeout_s)
            return res.get("image_b64", self.get_canvas_b64()), res.get("win_ctx", self.win_ctx)
        except asyncio.TimeoutError:
            self.pending_frame_fut = None
            return self.get_canvas_b64(), self.win_ctx

    async def execute_batch_on_client(self, actions: list[dict[str, Any]], mode: str = "fast", timeout_s: float = 18.0) -> dict[str, Any]:
        req_id = uuid.uuid4().hex[:10]
        loop = asyncio.get_running_loop()
        fut: asyncio.Future = loop.create_future()
        self.pending_exec[req_id] = fut
        await self.send_json({"type": "exec_batch", "req_id": req_id, "mode": mode, "actions": actions})
        try:
            return await asyncio.wait_for(fut, timeout=timeout_s)
        except asyncio.TimeoutError:
            self.pending_exec.pop(req_id, None)
            return {"ok": False, "error": "client_timeout"}

    async def trigger_barge_in(self, reason: str) -> None:
        was_planning = self.planning_in_flight
        self.turn_id += 1
        self._plan_seq += 1
        self.planning_in_flight = False
        self.goal_text = ""
        self.tts_playing = False
        self.last_speak_ts = 0.0
        self.turn_queue.clear()
        self.live_steering.clear()
        if reason in ("partial_stop", "preempt_partial"):
            self.last_preempt_ts = time.perf_counter()
        if was_planning:
            self.slot_gate.note_cancel()
        if self.pending_approval_ev is not None:
            self.pending_approval_ok = False
            self.pending_approval_ev.set()
        if self.active_task is not None and not self.active_task.done():
            self.active_task.cancel()
        self.active_task = None
        for fut in list(self.pending_exec.values()):
            if not fut.done():
                fut.set_result({"ok": False, "error": "aborted"})
        self.pending_exec.clear()
        await self.send_json({"type": "barge_in", "turn_id": self.turn_id, "reason": reason})
        await self.send_json({"type": "state", "state": "interrupted", "caption": f"⚡ 已中断 ({reason})"})

    async def handle_partial_utterance(self, text: str) -> str:
        """Local-only partial ASR gate (zero LLM calls); returns `"ignore"`, `"stop"`, or `"preempt"`."""
        clean = (text or "").strip()
        self.last_partial_text = clean
        self.last_partial_ts = time.perf_counter()
        if not clean:
            return "ignore"
        is_active = (self.active_task is not None and not self.active_task.done()) or self.planning_in_flight
        now = time.perf_counter()
        is_speaking = self.tts_playing or (self.last_speak_ts > 0.0 and (now - self.last_speak_ts) < 3.0)
        action = classify_partial(
            clean,
            is_active=is_active,
            planning_in_flight=self.planning_in_flight,
            goal_text=self.goal_text,
            is_speaking=is_speaking,
            early_preempt_fn=has_early_preempt,
        )
        print(
            f"[LOCAL-PARTIAL] action={action} planning={int(self.planning_in_flight)} active={int(is_active)} "
            f"text={clean[:60]!r} t={time.time():.3f}",
            flush=True,
        )
        if action == "stop":
            await self.trigger_barge_in("partial_stop")
        elif action == "preempt":
            await self.trigger_barge_in("preempt_partial")
        return action

    async def run_turn(
        self,
        turn_id: int,
        user_text: str,
        force_addressed: bool = False,
        rms_peak: float | None = None,
        override_frame_b64: str | None = None,
        aed_tags: list[str] | None = None,
        memory_recent: list[str] | None = None,
        utt_id: str = "",
        voiceprint_zone: str = "owner",
    ) -> None:
        """Autonomous long-horizon loop (up to 12 steps) with post-action fresh-frame sync, UIA, callouts & stuck recovery."""
        self.history = []
        self.live_steering.clear()
        self.goal_text = user_text
        goal_plan: list[str] = []
        goal_completed: list[str] = []
        last_action_sig = ""
        stuck_hint = ""
        last_exec_end_ts = 0.0
        exec_fail_streak = 0
        last_click_pos: tuple[int, int] | None = None
        repeat_click_only_steps = 0
        max_turn_steps = 6 if self.client_platform == "macos" else 10
        if force_addressed:
            await self.send_json({"type": "state", "state": "acting", "caption": f"正在处理：{user_text}"})

        for step in range(1, max_turn_steps + 1):
            if turn_id != self.turn_id:
                return
            t_f0 = time.perf_counter()
            if step == 1 and override_frame_b64:
                frame_b64, ctx = override_frame_b64, self.win_ctx
            else:
                frame_b64, ctx = await self.request_fresh_frame(min_ts=last_exec_end_ts if step >= 2 else 0.0)
            frame_ms = (time.perf_counter() - t_f0) * 1000.0
            if not frame_b64:
                await self.speak(turn_id, "还没拿到桌面画面，请稍试一下。")
                return

            now_t = time.perf_counter()
            last_age = (now_t - self.last_addressed_ts) if self.last_addressed_ts > 0 else 999.0
            prox = "close" if (rms_peak is None or rms_peak >= 0.032) else "medium"
            steer_batch = list(self.live_steering)
            self.live_steering.clear()
            actx = {
                "step": step,
                "stuck_hint": stuck_hint,
                "live_steering": steer_batch,
                "goal_plan": goal_plan,
                "goal_completed": goal_completed,
                "last_turn_age_s": last_age,
                "last_ai_said": self.last_ai_said,
                "recent_overheard": self.recent_overheard,
                "memory_recent": memory_recent or [],
                "aed_tags": aed_tags or [],
                "voiceprint_zone": voiceprint_zone,
                "user_drew_ink": bool(step == 1 and override_frame_b64),
                "proximity": prox,
                "force_addressed": force_addressed or (step > 1) or (self.listen_mode == "always") or bool(override_frame_b64),
            }

            use_stream = os.environ.get("QWENDIVE_STREAM_PLAN", "0").strip().lower() in ("1", "true", "on")
            await self.slot_gate.wait_turn()
            if turn_id != self.turn_id:
                return
            self._plan_seq += 1
            my_plan_seq = self._plan_seq
            self.planning_in_flight = True
            t_p0 = time.perf_counter()
            print(
                f"[PLAN-BEGIN] turn={turn_id} step={step} stream={int(use_stream)} "
                f"t={time.time():.3f} goal={user_text[:40]!r}",
                flush=True,
            )
            try:
                plan, plan_ms, track = await _plan_skydive_windows_batch(
                    frame_b64=frame_b64,
                    user_text=user_text,
                    history=self.history,
                    win_ctx=ctx,
                    annotate_only=self.annotate_only,
                    addressee_ctx=actx,
                    platform=self.client_platform,
                    stream_json=use_stream,
                )
                if plan is None and turn_id == self.turn_id:
                    # 1-time automatic recovery retry if ever truncated
                    await self.slot_gate.wait_turn()
                    plan, plan_ms, track = await _plan_skydive_windows_batch(
                        frame_b64=frame_b64,
                        user_text=user_text,
                        history=self.history,
                        win_ctx=ctx,
                        annotate_only=self.annotate_only,
                        addressee_ctx=actx,
                        platform=self.client_platform,
                        stream_json=use_stream,
                    )
            except asyncio.CancelledError:
                self.slot_gate.note_cancel()
                print(
                    f"[PLAN-CANCEL] turn={turn_id} step={step} elapsed_ms={(time.perf_counter() - t_p0) * 1000.0:.0f} "
                    f"t={time.time():.3f}",
                    flush=True,
                )
                raise
            finally:
                if self._plan_seq == my_plan_seq:
                    self.planning_in_flight = False
            if plan is not None and turn_id == self.turn_id:
                print(
                    f"[PLAN-OK] turn={turn_id} step={step} track={track} llm={plan_ms:.0f}ms "
                    f"stream={int(use_stream)} t={time.time():.3f}",
                    flush=True,
                )
            if plan is None or turn_id != self.turn_id:
                await self.speak(turn_id, "这步没解析出来，你可以换种说法告诉我。")
                return

            # Layer-3 Selective Execution Gate: silently ignore non-addressed side-talk / muttering!
            if step == 1 and not actx["force_addressed"] and plan.get("addressed") is False:
                reason = str(plan.get("reason") or "非对QwenDive说话")[:24]
                self.recent_overheard.append(f"[旁白:{reason}] {user_text}")
                self.recent_overheard = self.recent_overheard[-6:]
                print(
                    f"[IGNORED-L3] track={track} llm={plan_ms:.0f}ms reason={reason!r} rms={rms_peak} text={user_text!r}",
                    flush=True,
                )
                await self.send_json({"type": "ignored", "text": user_text, "reason": reason, "llm_ms": round(plan_ms, 1)})
                return

            if step == 1:
                if force_addressed:
                    self.last_addressed_ts = time.perf_counter()
                self.recent_overheard.append(f"[用户指令] {user_text}")
                self.recent_overheard = self.recent_overheard[-6:]
                if utt_id:
                    await self.send_json({"type": "command_confirmed", "utt_id": utt_id})

            actions = _normalize_actions(plan.get("actions") or [])
            speak_txt = str(plan.get("speak") or "").strip()
            explain_txt = str(plan.get("explanation") or "").strip()
            progress_txt = str(plan.get("progress") or "").strip()
            next_step_txt = str(plan.get("next_step") or "").strip()
            has_new_plan = isinstance(plan.get("plan"), list) and bool(plan["plan"])
            if has_new_plan:
                goal_plan = [str(x)[:48] for x in plan["plan"][:6]]
            if isinstance(plan.get("completed"), list) and plan["completed"]:
                goal_completed = [str(x)[:48] for x in plan["completed"][:6]]
            done = bool(plan.get("done", False))
            sensitive = bool(plan.get("sensitive", False))
            has_next_step = bool(next_step_txt) and next_step_txt.lower() not in ("none", "无", "已完成", "done")

            # Ledger hygiene: FAST steps may omit `plan`. A stale goal_plan from an earlier step must
            # never veto a model response that finishes (done=True, no next_step) or omits `plan`.
            if done and not has_next_step:
                goal_plan = []
                goal_completed = []
            elif not has_new_plan:
                goal_plan = []

            # STRUCTAGENT DETERMINISTIC LONG-HORIZON STATE-LEDGER GUARD:
            # Only explicit non-empty `next_step` or an explicit in-progress `plan` holds `done` back.
            if has_next_step:
                done = False
            elif has_new_plan and goal_plan and len(goal_plan) >= 2 and len(goal_completed) < len(goal_plan) and step < len(goal_plan):
                done = False
            act_types = {str(a.get("act", "")).lower() for a in actions}
            if step == 1 and done and _is_compound_goal(user_text) and act_types and act_types.issubset({"open_app", "wait"}):
                done = False
                speak_txt = ""
                if not progress_txt:
                    progress_txt = f"1/{max(2, len(goal_plan))} 已打开目标页"

            # ANTI-FAKE-EXPLAIN GUARD: If user asked to explain/summarize and we are finishing (or have no real text),
            # GUARANTEE a real 80-180 char screen-grounded callout card instead of lazy "已为你讲解"!
            exec_preview = [a for a in actions if str(a.get("act", "")).lower() not in ("annotate", "callout")]
            has_callout = any(str(a.get("act", "")).lower() == "callout" for a in actions)
            if _is_explain_request(user_text) and (done or not exec_preview or (has_callout)):
                best_co = next((a for a in actions if str(a.get("act", "")).lower() == "callout"), None)
                cur_text = str((best_co or {}).get("text") or explain_txt or "").strip()
                if _is_lazy_meta_text(cur_text):
                    real_exp = await _generate_real_screen_explanation(frame_b64, user_text, str(ctx.get("foreground_title", "")))
                    if real_exp:
                        if best_co is not None:
                            best_co["text"] = real_exp
                        else:
                            actions.append(
                                {
                                    "act": "callout",
                                    "x": 520,
                                    "y": 360,
                                    "title": "屏幕内容讲解",
                                    "text": real_exp,
                                    "circle": False,
                                    "duration_ms": 15000,
                                }
                            )
                        explain_txt = real_exp
                        done = True
                        if not speak_txt:
                            speak_txt = real_exp[:22]

            if not done:
                speak_txt = ""
            clean_actions, drop_reasons = sanitize_actions(actions, ctx.get("uia") or self.win_ctx.get("uia"), user_text)
            if drop_reasons:
                print(f"[SANITIZE] turn={turn_id} step={step} dropped={len(drop_reasons)} reasons={drop_reasons}", flush=True)

            # Render visual annotations AND anywhere-on-screen contextual callout cards (surviving actions only).
            for a in clean_actions:
                act_k = str(a.get("act", "")).lower()
                if act_k == "callout":
                    co_body = str(a.get("text") or explain_txt or speak_txt)[:240]
                    await self.send_json(
                        {
                            "type": "callout",
                            "x": _safe_int(a.get("x"), 500),
                            "y": _safe_int(a.get("y"), 500),
                            "title": str(a.get("title") or a.get("label") or "QwenDive 讲解")[:32],
                            "text": co_body,
                            "circle": bool(a.get("circle", True)),
                            "duration_ms": max(5000, min(25000, _safe_int(a.get("duration_ms"), 14000))),
                        }
                    )
                elif act_k in ("click", "double_click", "right_click", "type", "annotate", "scroll"):
                    await self.send_json(
                        {
                            "type": "annotate",
                            "x": _safe_int(a.get("x"), 500),
                            "y": _safe_int(a.get("y"), 500),
                            "label": action_display_label(a)[:44],
                            "kind": "circle" if act_k == "annotate" else "click",
                            "duration_ms": 3800 if act_k == "annotate" else 1800,
                        }
                    )

            physical_kinds = ("click", "double_click", "right_click", "type", "hotkey")
            had_physical = any(str(a.get("act", "")).lower() in physical_kinds for a in actions)
            exec_actions = [a for a in clean_actions if str(a.get("act", "")).lower() not in ("annotate", "callout")]
            if had_physical and not exec_actions:
                honest = "没找到可靠的输入位置，已停止盲操作，请告诉我关键词"
                self.history.append(
                    f"Step {step} ({progress_txt or track}): sanitized dropped all physical actions ({'; '.join(drop_reasons)[:100]}) -> stop"
                )
                print(f"[SANITIZE-ABORT] turn={turn_id} step={step} reasons={drop_reasons} req={user_text!r}", flush=True)
                if turn_id == self.turn_id:
                    await self.speak(turn_id, honest)
                    await self.send_json({"type": "state", "state": "listening", "caption": honest})
                return

            # Command rules can add an approval requirement, never clear a planner flag.
            sensitive = sensitive or contains_sensitive_command(exec_actions)
            spoken = False
            if exec_actions and not self.annotate_only:
                need_gate = (self.safety_mode == "strict") or (self.safety_mode == "smart" and sensitive)
                if need_gate:
                    ev = asyncio.Event()
                    self.pending_approval_ev = ev
                    self.pending_approval_ok = False
                    summary = " → ".join(action_display_label(a) for a in exec_actions[:3])
                    await self.send_json({"type": "approval_request", "summary": summary, "sensitive": sensitive})
                    await self.speak(turn_id, f"涉及敏感操作：{summary}，确认执行吗？")
                    try:
                        await asyncio.wait_for(ev.wait(), timeout=25.0)
                    except asyncio.TimeoutError:
                        self.pending_approval_ok = False
                    finally:
                        self.pending_approval_ev = None
                    # Voice decisions and timeouts must dismiss the same UI as a click.
                    await self.send_json({"type": "approval_closed"})
                    if not self.pending_approval_ok or turn_id != self.turn_id:
                        await self.speak(turn_id, "好的，已取消。")
                        return

                cap_prefix = f"[{progress_txt}] " if progress_txt else f"[{step}] "
                await self.send_json(
                    {
                        "type": "state",
                        "state": "acting",
                        "caption": cap_prefix + " → ".join(action_display_label(a) for a in exec_actions[:3]),
                    }
                )
                # Hard loop-breaker (server-side, not reliant on model obeying STUCK_WARNING):
                # 3 consecutive click-only batches at nearly the same spot without typing progress -> stop.
                is_click_only = bool(exec_actions) and all(str(a.get("act", "")).lower() == "click" for a in exec_actions)
                cx, cy = _safe_int(exec_actions[0].get("x"), -999), _safe_int(exec_actions[0].get("y"), -999)
                if is_click_only and last_click_pos is not None and abs(cx - last_click_pos[0]) <= 40 and abs(cy - last_click_pos[1]) <= 40:
                    repeat_click_only_steps += 1
                else:
                    repeat_click_only_steps = 0
                last_click_pos = (cx, cy) if is_click_only else None
                t_e0 = time.perf_counter()
                res = await self.execute_batch_on_client(exec_actions, mode=track)
                exec_ms = (time.perf_counter() - t_e0) * 1000.0
                last_exec_end_ts = time.perf_counter()
                print(
                    f"[TURN {turn_id}.{step} {track.upper()}] frame={frame_ms:.0f}ms llm={plan_ms:.0f}ms exec={exec_ms:.0f}ms uia={len(ctx.get('uia') or [])} done={done} h264_rx={self.h264_frames_rx} err={self.h264_dec.decode_errors} req={user_text!r}",
                    flush=True,
                )
                if res.get("image_b64"):
                    self.latest_frame_b64 = res["image_b64"]
                prev_fg = str(self.win_ctx.get("foreground_title", ""))
                if res.get("win_ctx"):
                    self._merge_win_ctx(res["win_ctx"])
                new_fg = str(self.win_ctx.get("foreground_title", ""))

                cur_sig = json.dumps([(a.get("act"), a.get("x"), a.get("y"), a.get("app"), a.get("text")) for a in exec_actions], ensure_ascii=False)
                if cur_sig == last_action_sig and prev_fg == new_fg:
                    stuck_hint = f"Repeated action {cur_sig[:60]} did not change window ({new_fg}). Try different UIA coordinates, scroll, hotkey, or direct URL!"
                else:
                    stuck_hint = ""
                last_action_sig = cur_sig

                if res.get("ok"):
                    exec_fail_streak = 0
                    self.history.append(
                        f"Step {step} ({progress_txt or track}): {[action_display_label(a) for a in exec_actions]} -> ok=True fg={new_fg[:24]} ({str(res.get('detail', ''))[:80]})"
                    )
                    if is_click_only and repeat_click_only_steps >= 1 and turn_id == self.turn_id:
                        honest = "连续点击同一位置没有进展，已安全停下，请告诉我具体要输入什么"
                        print(f"[LOOP-BREAK] turn={turn_id} step={step} stopped after repeated click-only near ({cx},{cy}) req={user_text!r}", flush=True)
                        self.history.append(f"LoopBreak: repeated click-only near ({cx},{cy}) stopped after step {step}")
                        await self.speak(turn_id, honest)
                        await self.send_json({"type": "state", "state": "listening", "caption": honest[:50]})
                        spoken = True
                        return
                else:
                    err_txt = str(res.get("error") or res.get("detail") or "执行失败").strip()
                    short_err = err_txt[:30]
                    self.history.append(
                        f"Step {step} ({progress_txt or track}): {[a.get('label') or a.get('act') for a in exec_actions]} -> ok=False error={short_err} fg={new_fg[:24]}"
                    )
                    print(f"[EXEC-FAILED] turn={turn_id} step={step} ok=False error={short_err!r} req={user_text!r}", flush=True)
                    cap = (f"这步没做成，已停下：{short_err}" if short_err else "这步没做成，已停下")[:50]
                    if turn_id == self.turn_id:
                        await self.send_json({"type": "state", "state": "listening", "caption": cap})
                    if any(k in err_txt for k in ("focus_not_input", "focus_not_found", "open_app_failed", "前台", "窗口", "已急停", "已中断", "坐标环境不可靠")):
                        return
                    exec_fail_streak += 1
                    if exec_fail_streak >= 2:
                        return
                    await asyncio.sleep(0.20)
                    continue
            else:
                print(
                    f"[TURN {turn_id}.{step} {track.upper()}] frame={frame_ms:.0f}ms llm={plan_ms:.0f}ms qa_or_callout h264_rx={self.h264_frames_rx} err={self.h264_dec.decode_errors} req={user_text!r}",
                    flush=True,
                )

            if done or not exec_actions:
                if speak_txt and not spoken:
                    await self.speak(turn_id, speak_txt)
                    spoken = True
                break
            await asyncio.sleep(0.20)

        if turn_id == self.turn_id and not spoken:
            await self.send_json({"type": "state", "state": "listening", "caption": "聆听中"})

    async def dispatch_utterance(
        self,
        text: str,
        asr_ms: float = 0.0,
        rms_peak: float | None = None,
        force_direct: bool = False,
        override_frame_b64: str | None = None,
        aed_tags: list[str] | None = None,
        memory_recent: list[str] | None = None,
        utt_id: str = "",
        voiceprint_zone: str = "owner",
    ) -> None:
        clean = text.strip()
        if not clean:
            return
        if self.pending_approval_ev is not None:
            decision = voice_decision(clean)
            if decision is not None:
                self.pending_approval_ok = decision
                self.pending_approval_ev.set()
                await self.send_json({"type": "transcript_final", "text": clean, "asr_ms": round(asr_ms, 1)})
                return

        is_acting = self.active_task is not None and not self.active_task.done()
        # 1. Mid-execution STOP / FRUSTRATED ABORT -> instant barge-in!
        abort_words = ("停一下", "暂停", "立刻停", "别动", "别点", "停止", "取消", "我操", "算了", "停下", "停止修改")
        if is_acting and ((has_early_preempt(clean) and len(clean) <= 8) or any(aw in clean for aw in abort_words)):
            await self.trigger_barge_in("voice_stop")
            return

        # 2. Layer 1 + Layer 2 Fast Addressee Gate (<0.2 ms), bypassed briefly right after partial preempt
        #    so the final transcript arriving tens/hundreds of ms after partial preempt is never eaten
        #    by fragment/followup gating; late stop-word echoes and pure noise are dropped locally.
        recently_preempted = self.last_preempt_ts > 0.0 and (time.perf_counter() - self.last_preempt_ts) <= 2.0
        force_addr = False
        if recently_preempted:
            compact = re.sub(r"[\W_]+", "", clean).lower()
            stop_echo = (has_early_preempt(clean) and len(compact) <= 8) or any(aw in clean for aw in abort_words)
            if stop_echo or is_noise_utterance(clean):
                print(f"[PREEMPT-FINAL-SUPPRESS] text={clean!r}", flush=True)
                return
            force_addr = True
        in_followup = (self.last_addressed_ts > 0) and ((time.perf_counter() - self.last_addressed_ts) <= 15.0)
        fg_now = str(self.win_ctx.get("foreground_title", ""))
        in_call_now = is_in_call_app(fg_now)

        # 1.5 Jev CPU front-stage intent & execution-space router (macOS smart mode only).
        #     Approvals, barge-in/preempt echoes and short confirm/filler fast paths above stay untouched.
        jev_command = False
        compact_clean = re.sub(r"[\W_]+", "", clean).lower()
        jev_eligible = (
            self.client_platform == "macos"
            and self.listen_mode == "smart"
            and not force_direct
            and not override_frame_b64
            and not recently_preempted
            and self.pending_approval_ev is None
            and voice_decision(clean) is None
            and compact_clean not in PURE_FILLER_EXACT
        )
        if jev_eligible:
            t_j0 = time.perf_counter()
            jres = await self._classify_with_jev(clean, fg_now)
            jev_ms = (time.perf_counter() - t_j0) * 1000.0
            j_intent = str(jres.get("intent") or "fallback")
            j_iprob = float(jres.get("intent_prob") or 0.0)
            j_space = str(jres.get("space") or "") if j_intent == "command" else ""
            j_sprob = float(jres.get("space_prob") or 0.0) if j_space else 0.0
            if j_intent == "stop" and j_iprob >= 0.55:
                print(f"[JEV-GATE] decision=stop iprob={j_iprob:.3f} jev_ms={jev_ms:.0f} text={clean!r}", flush=True)
                if (self.active_task is not None and not self.active_task.done()) or self.planning_in_flight:
                    await self.trigger_barge_in("voice_stop")
                await self._send_direct_reply("好的，已停止当前操作", caption="好的，已停止当前操作")
                return
            if j_intent == "chat" and j_iprob >= 0.5:
                is_complaint = any(k in clean for k in ("没成功", "干什么", "错了", "不对", "失败", "不好使", "怎么回事", "为啥"))
                reply = "抱歉刚才没操作好，请告诉我你想让我搜什么或点哪里" if is_complaint else "我在呢，需要我帮你搜什么或点哪里吗？"
                print(f"[JEV-GATE] decision=chat iprob={j_iprob:.3f} jev_ms={jev_ms:.0f} reply={reply!r} text={clean!r}", flush=True)
                await self._send_direct_reply(reply, caption=reply)
                return
            if j_intent == "command" and j_iprob >= 0.5:
                explicit_box = is_explicit_page_box_request(clean)
                print(
                    f"[JEV-GATE] decision=command space={j_space} iprob={j_iprob:.3f} sprob={j_sprob:.3f} "
                    f"explicit_box={int(explicit_box)} jev_ms={jev_ms:.0f} text={clean!r}",
                    flush=True,
                )
                if not _is_compound_goal(clean):
                    url = build_search_url(clean, fg_now)
                    has_search_word = any(k in clean for k in ("搜", "查一下", "查找"))
                    # Non-explicit-box search with a clean site URL goes straight to the results page
                    # deterministically (avoids Jev space top-1 flipping between direct_url and page_input).
                    direct_hit = bool(url and has_search_word and not explicit_box)
                    page_fallback_hit = bool(
                        url
                        and has_search_word
                        and j_space == "page_input"
                        and not explicit_box
                        and not has_page_input(self.win_ctx.get("uia"))
                    )
                    if direct_hit or page_fallback_hit:
                        why = "direct_url" if direct_hit else "page_input_fallback_url"
                        print(f"[JEV-GATE] shortcut={why} url={url}", flush=True)
                        self._launch_jev_direct_url(clean, url, asr_ms=asr_ms)
                        return
                    if not has_search_word:
                        app_alias = match_direct_open_app(clean)
                        if app_alias:
                            print(f"[JEV-GATE] shortcut=app_open app={app_alias} sprob={j_sprob:.3f}", flush=True)
                            self._launch_jev_direct_url(
                                clean,
                                app_alias,
                                asr_ms=asr_ms,
                                label=f"打开{app_alias}",
                                ok_text=f"已为你打开{app_alias}",
                                acting_caption=f"正在打开{app_alias}",
                            )
                            return
                jev_command = True
                force_addr = True

        if not force_direct and not override_frame_b64 and not recently_preempted and not jev_command:
            dec, reason = fast_addressee_screen(
                clean,
                rms_peak=rms_peak,
                in_followup=in_followup or is_acting,
                pending_approval=self.pending_approval_ev is not None,
                is_acting=is_acting,
                listen_mode=self.listen_mode,
                voiceprint_zone=voiceprint_zone,
                in_call=in_call_now,
            )
            if dec == "ignore":
                self.recent_overheard.append(f"[旁白:{reason}] {clean}")
                self.recent_overheard = self.recent_overheard[-6:]
                print(f"[IGNORED-L2] reason={reason!r} rms={rms_peak} text={clean!r}", flush=True)
                await self.send_json({"type": "ignored", "text": clean, "reason": reason, "llm_ms": 0.0})
                return
            force_addr = dec == "pass"
        elif force_direct or override_frame_b64:
            force_addr = True

        item = {
            "text": clean,
            "asr_ms": asr_ms,
            "rms_peak": rms_peak,
            "force_addr": force_addr,
            "override_frame_b64": override_frame_b64,
            "aed_tags": aed_tags,
            "memory_recent": memory_recent,
            "utt_id": utt_id,
            "voiceprint_zone": voiceprint_zone,
        }

        # 3. TRUE FULL-DUPLEX MID-FLIGHT STEERING vs CHAINED QUEUING:
        #    - Explicit chained next task ("然后/等会再/顺便/接下来/再打开/再帮我") -> queue cleanly after current goal!
        #    - ANY live hint/correction while acting (e.g. "Antigravity在下面开着呢", "点左边", "你没讲解呀")
        #      -> INJECT IMMEDIATELY into `live_steering` so step+1 obeys it within <1 second!
        chain_prefixes = ("然后", "等会", "顺便", "接下来", "再打开", "再帮我", "再把", "再搜")
        steer_markers = ("点左", "点右", "往左", "往右", "往上", "往下", "不是那个", "改成", "换成")
        compact_len = len(compact_clean)
        if is_acting:
            if (not force_addr) and any(clean.startswith(cp) for cp in chain_prefixes) and self.goal_text:
                self.turn_queue.append(item)
                print(f"[FULL-DUPLEX QUEUED #{len(self.turn_queue)}] {clean!r}", flush=True)
                await self.send_json({"type": "queued", "text": clean, "queue_len": len(self.turn_queue)})
            elif (not force_direct) and compact_len <= 16 and any(m in clean for m in steer_markers):
                # Only short spatial/correction hints steer the current multi-step goal via live_steering.
                self.live_steering.append(clean)
                self.live_steering = self.live_steering[-4:]
                print(f"[LIVE-STEERING INJECTED] {clean!r}", flush=True)
                await self.send_json({"type": "steering_ack", "text": clean})
            else:
                # A complete new user command (voice command or typed text_input) must NEVER be swallowed
                # into live_steering (which single-step / direct-URL tasks never read). Supersede the old
                # turn by advancing turn_id (without barge_in, so client _abortFlag is not set for the new turn).
                print(f"[FULL-DUPLEX REPLACE] superseding active task with new command: {clean!r}", flush=True)
                self.turn_id += 1
                self.live_steering.clear()
                self._launch_turn_chain(item)
            return

        self._launch_turn_chain(item)

    def _launch_turn_chain(self, first_item: dict[str, Any]) -> None:
        self.turn_id += 1
        my_turn = self.turn_id
        self.goal_text = str(first_item.get("text", ""))

        async def _chain() -> None:
            cur: dict[str, Any] | None = first_item
            try:
                while cur is not None and my_turn == self.turn_id and not self.closed:
                    self.goal_text = str(cur["text"])
                    try:
                        if cur["force_addr"]:
                            await self.send_json(
                                {"type": "transcript_final", "turn_id": my_turn, "text": cur["text"], "asr_ms": round(cur["asr_ms"], 1)}
                            )
                        await self.run_turn(
                            my_turn,
                            cur["text"],
                            force_addressed=cur["force_addr"],
                            rms_peak=cur["rms_peak"],
                            override_frame_b64=cur["override_frame_b64"],
                            aed_tags=cur["aed_tags"],
                            memory_recent=cur["memory_recent"],
                            utt_id=cur.get("utt_id", ""),
                            voiceprint_zone=cur.get("voiceprint_zone", "owner"),
                        )
                    except asyncio.CancelledError:
                        return
                    except Exception as e:
                        await self.send_json({"type": "state", "state": "listening", "caption": f"异常: {e}"})
                    # Seamlessly drain any speech the user recorded WHILE we were executing!
                    cur = self.turn_queue.pop(0) if self.turn_queue else None
            finally:
                if my_turn == self.turn_id:
                    self.goal_text = ""

        self.active_task = asyncio.create_task(_chain())


@app.websocket("/ws/skydive-video")
async def ws_skydive_video(ws: WebSocket):
    """Dedicated parallel Video Channel on the SAME 8151/TCP NAT port — ZERO Head-of-Line blocking for voice!

    Accepts:
      - `0x05` + raw H.264 Annex-B zero-latency NAL chunks (1920x1080 Full-HD, ~0.7-4 KB P-frames!)
      - `0x01` / `0x02` / `0x03` binary Keyframe / Dirty-Rect / 8x4 Multi-Tile fallback packets
      - JSON `{"type": "win_ctx", ...}` foreground window context
    """
    token = ws.query_params.get("token", "")
    sid = ws.query_params.get("session", "")
    if LAPTOP_AGENT_TOKEN and token != LAPTOP_AGENT_TOKEN:
        await ws.close(code=4401)
        return
    await ws.accept()
    try:
        while True:
            msg = await ws.receive()
            if msg.get("type") == "websocket.disconnect":
                break
            sess = _native_sessions.get(sid)
            if sess is None:
                continue
            if msg.get("bytes") is not None:
                raw_b = msg["bytes"]
                if not raw_b:
                    continue
                tag = raw_b[0]
                if tag == 0x05 and len(raw_b) > 1:
                    await asyncio.to_thread(sess.apply_h264_chunk, raw_b[1:])
                elif tag == 0x01 and len(raw_b) > 8:
                    await asyncio.to_thread(sess.apply_binary_keyframe, raw_b[1:])
                elif tag == 0x02 and len(raw_b) > 12:
                    await asyncio.to_thread(sess.apply_binary_patch, raw_b[1:])
                elif tag == 0x03 and len(raw_b) > 6:
                    await asyncio.to_thread(sess.apply_binary_tiles, raw_b[1:])
            elif msg.get("text"):
                try:
                    d = json.loads(msg["text"])
                    if d.get("type") == "win_ctx" and d.get("win_ctx"):
                        sess._merge_win_ctx(d["win_ctx"])
                except Exception:
                    pass
    except WebSocketDisconnect:
        pass


@app.websocket("/ws/skydive-native")
async def ws_skydive_native(ws: WebSocket):
    """Unified Control & Voice Channel for the native Windows PyQt5 Skydive Floating App."""
    token = ws.query_params.get("token", "")
    sid = ws.query_params.get("session", "") or uuid.uuid4().hex[:12]
    if LAPTOP_AGENT_TOKEN and token != LAPTOP_AGENT_TOKEN:
        await ws.close(code=4401)
        return
    await ws.accept()
    asr, tts = await asyncio.to_thread(_ensure_voice_models)
    sess = NativeSkydiveSession(ws, asr, tts)
    _native_sessions[sid] = sess
    await sess.send_json(
        {
            "type": "ready",
            "session": sid,
            "asr_model": "Edge SenseVoice-Small int8 + CAM++ Voiceprint" if CPU_GATEWAY_ONLY else (asr.backend_name if asr else "edge"),
            "local_tts": bool(tts and tts.local_available),
            "safety_mode": sess.safety_mode,
            "tts_engine": sess.tts_engine,
            "video_transport": "QwenDive Dual-Channel H.264 1920x1080 AUD + Windows UIA Tree",
        }
    )

    try:
        while True:
            msg = await ws.receive()
            if msg.get("type") == "websocket.disconnect":
                break

            if msg.get("bytes") is not None:
                raw_b = msg["bytes"]
                if not raw_b:
                    continue
                # Multiplexed SkyStream Binary Protocol:
                #   0x01 = Full-HD Keyframe (raw JPEG, zero Base64!)
                #   0x02 = Full-HD Dirty-Rect Delta Patch (only changed pixels, ~4-15 KB!)
                #   0x00 = 16 kHz int16 PCM audio chunk (or legacy raw PCM without prefix)
                tag = raw_b[0]
                if tag == 0x01 and len(raw_b) > 8:
                    await asyncio.to_thread(sess.apply_binary_keyframe, raw_b[1:])
                    continue
                if tag == 0x02 and len(raw_b) > 12:
                    await asyncio.to_thread(sess.apply_binary_patch, raw_b[1:])
                    continue
                if tag == 0x03 and len(raw_b) > 6:
                    await asyncio.to_thread(sess.apply_binary_tiles, raw_b[1:])
                    continue
                if tag == 0x05 and len(raw_b) > 1:
                    await asyncio.to_thread(sess.apply_h264_chunk, raw_b[1:])
                    continue
                if tag == 0x04 and len(raw_b) > 2:
                    pcm_b = decode_compressed_ulaw_to_pcm16(raw_b[1:])
                elif tag == 0x00 and (len(raw_b) % 2 == 1):
                    pcm_b = raw_b[1:]
                else:
                    pcm_b = raw_b

                # Push-to-Talk mode: accumulate clean audio directly without VAD cutoffs
                if sess.ptt_active:
                    arr = np.frombuffer(pcm_b, dtype=np.int16).astype(np.float32) / 32768.0
                    sess._ptt_chunks.append(arr)
                    continue

                # Free-speech full-duplex mode with strict acoustic echo gate (only when server ASR active)
                if sess.vad is None or asr is None:
                    continue
                events = sess.vad.ingest_pcm16(pcm_b)
                for ev in events:
                    if ev.kind == "speech_start":
                        sess.early_preempt_fired = False
                        await sess.send_json({"type": "state", "state": "user_speaking", "caption": "🎙️ 正在听你说..."})
                    elif ev.kind == "speech_partial" and ev.audio_f32 is not None:
                        ptxt, pms = await asyncio.to_thread(asr.transcribe, ev.audio_f32, 16000, True)
                        if ptxt:
                            await sess.send_json({"type": "transcript_partial", "text": ptxt, "asr_ms": round(pms, 1)})
                            if not sess.early_preempt_fired and has_early_preempt(ptxt):
                                sess.early_preempt_fired = True
                                await sess.trigger_barge_in("mid_sentence_stop")
                    elif ev.kind == "speech_end" and ev.audio_f32 is not None:
                        ftxt, fms = await asyncio.to_thread(asr.transcribe, ev.audio_f32, 16000, False)
                        if ftxt:
                            await sess.dispatch_utterance(ftxt, asr_ms=fms)
                        else:
                            await sess.send_json({"type": "state", "state": "listening", "caption": "聆听中"})
                continue

            txt = msg.get("text")
            if not txt:
                continue
            try:
                data = json.loads(txt)
            except Exception:
                continue
            mtype = data.get("type", "")

            if mtype == "win_ctx":
                if data.get("win_ctx"):
                    sess._merge_win_ctx(data["win_ctx"])
                    if isinstance(sess.win_ctx, dict) and sess.win_ctx.get("platform") == "macos":
                        sess.client_platform = "macos"
            elif mtype == "frame":
                b64 = data.get("image_b64", "")
                if b64:
                    sess.latest_frame_b64 = b64
                    sess.canvas_ts = time.perf_counter()
                if data.get("win_ctx"):
                    sess._merge_win_ctx(data["win_ctx"])
                    if isinstance(sess.win_ctx, dict) and sess.win_ctx.get("platform") == "macos":
                        sess.client_platform = "macos"
                if sess.pending_frame_fut is not None and not sess.pending_frame_fut.done():
                    sess.pending_frame_fut.set_result({"image_b64": sess.latest_frame_b64, "win_ctx": sess.win_ctx})
                    sess.pending_frame_fut = None
            elif mtype == "exec_result":
                rid = data.get("req_id", "")
                fut = sess.pending_exec.pop(rid, None)
                if fut is not None and not fut.done():
                    fut.set_result(data)
            elif mtype == "tts_state":
                sess.tts_playing = bool(data.get("playing", False))
                if sess.vad is not None:
                    sess.vad.set_ai_speaking(sess.tts_playing, tail_cooldown_s=0.22)
            elif mtype == "local_partial":
                ptxt = str(data.get("text", "")).strip()
                if ptxt:
                    await sess.handle_partial_utterance(ptxt)
            elif mtype == "local_transcript":
                # QwenDive v5.0 Edge ASR path: laptop ran SenseVoice-Small int8 + Adaptive CAM++ locally!
                if data.get("win_ctx"):
                    sess._merge_win_ctx(data["win_ctx"])
                    if isinstance(sess.win_ctx, dict) and sess.win_ctx.get("platform") == "macos":
                        sess.client_platform = "macos"
                ut = str(data.get("text", "")).strip()
                if ut:
                    print(
                        f"[EDGE-ASR] {data.get('asr_ms', 0)}ms vp={data.get('voiceprint_zone')}({data.get('voiceprint_score')}) aed={data.get('aed_tags')} ink={bool(data.get('draw_overlay_b64'))} text={ut!r}",
                        flush=True,
                    )
                    await sess.dispatch_utterance(
                        ut,
                        asr_ms=float(data.get("asr_ms", 0.0)),
                        rms_peak=data.get("rms_peak"),
                        force_direct=False,
                        override_frame_b64=data.get("draw_overlay_b64"),
                        aed_tags=data.get("aed_tags"),
                        memory_recent=data.get("memory_recent"),
                        utt_id=str(data.get("utt_id", "")),
                        voiceprint_zone=str(data.get("voiceprint_zone", "owner")),
                    )
            elif mtype == "speech_eos":
                if not sess.ptt_active and sess.vad is not None and asr is not None:
                    rms_peak = data.get("rms_peak")
                    audio, _dur_ms = sess.vad.flush_utterance()
                    if audio is not None:
                        if rms_peak is None:
                            rms_peak = float(np.sqrt(np.mean(audio * audio) + 1e-12)) * 2.2
                        ftxt, fms = await asyncio.to_thread(asr.transcribe, audio, 16000, False)
                        print(f"[EOS-ASR] {fms:.0f}ms rms={rms_peak:.3f} text={ftxt!r}", flush=True)
                        if ftxt:
                            await sess.dispatch_utterance(ftxt, asr_ms=fms, rms_peak=float(rms_peak))
                        else:
                            await sess.send_json({"type": "state", "state": "listening", "caption": "聆听中"})
                    else:
                        await sess.send_json({"type": "state", "state": "listening", "caption": "聆听中"})
            elif mtype == "ptt_start":
                sess.ptt_active = True
                sess._ptt_chunks.clear()
                await sess.trigger_barge_in("ptt_press")
                await sess.send_json({"type": "state", "state": "user_speaking", "caption": "🎙️ 按住说话中（松开即执行）..."})
            elif mtype == "ptt_end":
                sess.ptt_active = False
                if sess._ptt_chunks:
                    audio = np.concatenate(sess._ptt_chunks)
                    sess._ptt_chunks.clear()
                    ftxt, fms = await asyncio.to_thread(asr.transcribe, audio, 16000, False)
                    if ftxt:
                        await sess.dispatch_utterance(ftxt, asr_ms=fms)
                    else:
                        await sess.send_json({"type": "state", "state": "listening", "caption": "没听清，请再说一次"})
                else:
                    await sess.send_json({"type": "state", "state": "listening", "caption": "就绪 · 直接说话或按住右Alt"})
            elif mtype == "text_input":
                ut = str(data.get("text", "")).strip()
                if ut:
                    await sess.dispatch_utterance(ut, asr_ms=0.0, force_direct=True)
            elif mtype == "manual_barge_in":
                await sess.trigger_barge_in("user_esc")
            elif mtype == "approval_decision":
                if sess.pending_approval_ev is not None:
                    sess.pending_approval_ok = data.get("approved") is True
                    sess.pending_approval_ev.set()
            elif mtype == "config":
                if data.get("safety_mode") in ("smart", "strict", "auto"):
                    sess.safety_mode = data["safety_mode"]
                if data.get("listen_mode") in ("smart", "wake", "always"):
                    sess.listen_mode = data["listen_mode"]
                if "annotate_only" in data:
                    sess.annotate_only = bool(data["annotate_only"])
                if data.get("tts_engine") in ("client_sapi", "local", "edge"):
                    sess.tts_engine = data["tts_engine"]
                if "voice_key" in data:
                    sess.voice_key = str(data["voice_key"])
                if data.get("platform") in ("macos", "windows"):
                    sess.client_platform = data["platform"]
    except WebSocketDisconnect:
        pass
    finally:
        sess.closed = True
        if _native_sessions.get(sid) is sess:
            _native_sessions.pop(sid, None)
        if sess.active_task and not sess.active_task.done():
            sess.active_task.cancel()


@app.get("/")
async def root_info():
    return JSONResponse({"status": "ok", "service": "QwenDive-Gateway", "version": "5.0.0", "health": "/api/health"})
