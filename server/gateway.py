"""QwenDive-Gateway v5.1 — Lean 0-GPU Full-Duplex Desktop Co-Pilot Gateway (:8151 HTTPS/WSS)."""
from __future__ import annotations

import asyncio, base64, hmac, io, json, math, os, re, struct, time, uuid, zlib
from typing import Any

import httpx, numpy as np
from PIL import Image
from fastapi import FastAPI, WebSocket, WebSocketDisconnect
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse

if __package__:
    from .approval import contains_sensitive_command, voice_decision
    from .duplex_runtime import IncrementalJSONObjectExtractor, StrataSlotGate, classify_partial, compact_utterance, is_noise_utterance
    from .jev_router import (
        JevRouter, action_display_label, build_search_url, close_jev_router, get_jev_router, has_page_input,
        is_explicit_page_box_request, match_direct_focus_window, match_direct_open_app, match_direct_uia_click,
        match_direct_uia_type, needs_vlm_for_utterance, sanitize_actions, split_compound_steps,
    )
    from .voice_pipeline import PURE_FILLER_EXACT, fast_addressee_screen, has_early_preempt, is_in_call_app
else:
    from approval import contains_sensitive_command, voice_decision
    from duplex_runtime import IncrementalJSONObjectExtractor, StrataSlotGate, classify_partial, compact_utterance, is_noise_utterance
    from jev_router import (
        JevRouter, action_display_label, build_search_url, close_jev_router, get_jev_router, has_page_input,
        is_explicit_page_box_request, match_direct_focus_window, match_direct_open_app, match_direct_uia_click,
        match_direct_uia_type, needs_vlm_for_utterance, sanitize_actions, split_compound_steps,
    )
    from voice_pipeline import PURE_FILLER_EXACT, fast_addressee_screen, has_early_preempt, is_in_call_app

SYSTEM2_VLLM_URL = os.environ.get("QWENDIVE_VLLM_URL", "http://127.0.0.1:8145/v1").rstrip("/")
SYSTEM2_MODEL = os.environ.get("QWENDIVE_VLLM_MODEL", "Qwen4-35B-A3B-FP8")
SYSTEM2_VLLM_API_KEY = os.environ.get("QWENDIVE_VLLM_API_KEY") or os.environ.get("STRATA_API_KEY") or ""
SYSTEM2_VLLM_TRUST_ENV = os.environ.get("QWENDIVE_VLLM_TRUST_ENV", "") == "1"
LAPTOP_AGENT_TOKEN = os.environ.get("QWENDIVE_TOKEN", os.environ.get("SKYDIVE_AGENT_TOKEN", "qwendive-dev-token"))
CPU_GATEWAY_ONLY = os.environ.get("QWENDIVE_CPU_GATEWAY", "1") == "1"
_FAST_STREAM_EXTRACTOR_USED = True

app = FastAPI(title="QwenDive-Gateway", version="5.1.0")
app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"])
_http = httpx.AsyncClient(
    timeout=httpx.Timeout(45.0, connect=5.0),
    headers=({"Authorization": f"Bearer {SYSTEM2_VLLM_API_KEY}"} if SYSTEM2_VLLM_API_KEY else {}),
    trust_env=SYSTEM2_VLLM_TRUST_ENV,
)
_native_sessions: dict[str, "NativeSkydiveSession"] = {}
_STRATA_SLOT_GATE = StrataSlotGate(cooldown_s=0.55)
_BG_TASKS: set[asyncio.Task] = set()

_SPEAK_CLEAN_RE, _EXPLAIN_STRIP_RE = re.compile(r"[`*_#\[\]<>|~]+"), re.compile(r"[`*_#]+")
_ABORT_WORDS = ("停一下", "暂停", "立刻停", "别动", "别点", "停止", "取消", "我操", "算了", "停下", "停止修改")
_CHAIN_PREFIXES = ("然后", "等会", "顺便", "接下来", "再打开", "再帮我", "再把", "再搜")
_STEER_MARKERS = ("点左", "点右", "往左", "往右", "往上", "往下", "不是那个", "改成", "换成")
_FATAL_EXEC_MARKERS = ("focus_not_input", "focus_not_found", "open_app_failed", "前台", "窗口", "已急停", "已中断", "坐标环境不可靠")
_COMPLAINT_CHAT_MARKERS = ("没成功", "干什么", "错了", "不对", "失败", "不好使", "怎么回事", "为啥")
_PHYSICAL_KINDS = frozenset({"click", "double_click", "right_click", "type", "hotkey"})
_SOF_MARKERS = frozenset({0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF})
_MAX_ULAW_BYTES = 512 * 1024
_u = (~np.arange(256, dtype=np.int32)) & 0xFF
_t = (((_u & 0x0F) << 3) + 0x84) << ((_u >> 4) & 0x07)
_ULAW_TO_PCM16 = np.where((_u & 0x80) != 0, 0x84 - _t, _t - 0x84).astype(np.int16)


def decode_compressed_ulaw_to_pcm16(payload: bytes) -> bytes:
    decomp = zlib.decompressobj()
    raw_u = decomp.decompress(payload, _MAX_ULAW_BYTES)
    if decomp.unconsumed_tail:
        raise ValueError("ulaw payload exceeds maximum allowed size")
    return _ULAW_TO_PCM16[np.frombuffer(raw_u, dtype=np.uint8)].tobytes()


def _jpeg_dimensions(data: bytes) -> tuple[int, int] | None:
    n = len(data)
    if n < 4 or data[0] != 0xFF or data[1] != 0xD8: return None
    i = 2
    while i + 3 < n and data[i] == 0xFF:
        while i < n and data[i] == 0xFF: i += 1
        if i >= n: return None
        m, i = data[i], i + 1
        if m in (0xD9, 0xDA): return None
        if 0xD0 <= m <= 0xD7 or m == 0x01: continue
        if i + 2 > n: return None
        seg = (data[i] << 8) | data[i + 1]
        if seg < 2 or i + seg > n: return None
        if m in _SOF_MARKERS:
            return (struct.unpack_from(">HH", data, i + 3)[::-1]) if seg >= 7 else None
        i += seg
    return None


def _get_jev_router() -> JevRouter | None: return get_jev_router()
def _token_valid(token: str) -> bool: return not LAPTOP_AGENT_TOKEN or hmac.compare_digest(token, LAPTOP_AGENT_TOKEN)


def _safe_int(v: Any, default: int = 500) -> int:
    if isinstance(v, bool) or v is None or (isinstance(v, float) and not math.isfinite(v)): return default
    try: return int(v)
    except (TypeError, ValueError, OverflowError): return default


@app.on_event("startup")
async def on_startup() -> None:
    router = _get_jev_router()
    if router is not None:
        t = asyncio.create_task(asyncio.to_thread(router.warmup))
        _BG_TASKS.add(t); t.add_done_callback(_BG_TASKS.discard)


@app.on_event("shutdown")
async def on_shutdown() -> None:
    await _http.aclose()
    await asyncio.to_thread(close_jev_router)


def _extract_json_object(raw: str) -> dict[str, Any] | None:
    ext = IncrementalJSONObjectExtractor(max_chars=max(32768, len(raw) + 1))
    cand = ext.feed(raw) or ext.finish()
    if not cand: return None
    try:
        obj = json.loads(cand)
        return obj if isinstance(obj, dict) else None
    except Exception:
        return None


ACTION_TYPES = ["focus_window", "open_app", "click", "double_click", "right_click", "type", "hotkey", "scroll", "wait", "annotate", "callout", "bg_subtask", "recall_memory"]
_STR, _INT, _BOOL, _STR_ARR = {"type": "string"}, {"type": "integer"}, {"type": "boolean"}, {"type": "array", "items": {"type": "string"}}
QWENDIVE_STEP_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "addressed": _BOOL, "reason": _STR, "plan": _STR_ARR, "completed": _STR_ARR, "next_step": _STR, "progress": _STR,
        "done": _BOOL, "sensitive": _BOOL, "speak": _STR, "explanation": _STR,
        "actions": {"type": "array", "items": {"type": "object", "required": ["act"], "properties": {
            "act": {"type": "string", "enum": ACTION_TYPES}, "app": _STR, "x": _INT, "y": _INT, "text": _STR, "title": _STR,
            "clear": _BOOL, "press_enter": _BOOL, "click_first": _BOOL, "keys": _STR_ARR, "dy": _INT, "ms": _INT,
            "circle": _BOOL, "duration_ms": _INT, "cmd": _STR, "query": _STR, "minutes": {"type": "number"}, "label": _STR,
        }}},
    },
    "required": ["addressed", "done", "sensitive", "speak", "actions"],
}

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
_SKYDIVE_SYSTEM_BASE_MAC = (
    "You are QwenDive (千跃), a fast macOS voice-and-screen co-pilot. Decide addressed=true vs false (talking to others / on a call / muttering).\n"
    "SPEED CRITICAL & MINIMAL JSON OUTPUT RULE: FAST 1-4-action tasks output ONLY addressed, done, sensitive, speak, actions (DO NOT output plan, completed, next_step, progress, explanation). speak is \"\" when done:false and <=12字 when done:true; omit next_step when done:true. Only >3-stage tasks write short plan/completed/next_step; explanation only for 讲解/解释/总结/介绍.\n"
    "- Not addressed: {\"addressed\":false,\"done\":true,\"sensitive\":false,\"speak\":\"\",\"actions\":[]}\n"
    "- Type structure (x,y 必须填目标控件真实整数坐标): {\"act\":\"type\",\"x\":<int>,\"y\":<int>,\"text\":\"关键词\",\"clear\":true,\"press_enter\":true,\"click_first\":true}\n"
    "Valid actions (坐标必须取 UIA_CONTROLS 里目标控件的中心坐标或截图中目标控件中心的 0..1000 归一化值，禁止照搬任何示例数字！下列 click/double_click/right_click/type/scroll/annotate/callout 调用时都必须自行补上真实整数 x 和 y):\n"
    '  {"act":"focus_window","app":"Safari|Finder|Notes|TextEdit|Terminal|Preview|WeChat|..."} {"act":"open_app","app":"App或中文名(备忘录/访达/计算器/终端/系统设置/微信)|https://..."}\n'
    '  {"act":"click","x":<int>,"y":<int>} {"act":"double_click","x":<int>,"y":<int>} {"act":"right_click","x":<int>,"y":<int>} {"act":"type","x":<int>,"y":<int>,"text":"内容","clear":true,"press_enter":true,"click_first":true} {"act":"hotkey","keys":["cmd","c"]} {"act":"scroll","x":<int>,"y":<int>,"dy":-450} {"act":"wait","ms":500}\n'
    '  {"act":"annotate","x":<int>,"y":<int>,"label":"短标记"} {"act":"callout","x":<int>,"y":<int>,"title":"标题","text":"60~180字基于屏幕真实内容的干货讲解","circle":true,"duration_ms":14000} {"act":"bg_subtask","title":"任务","cmd":"/bin/zsh只读命令"} {"act":"recall_memory","query":"关键词","minutes":60}\n'
    'macOS semantics: modifiers cmd/option/ctrl/shift (e.g. ["cmd","space"], ["cmd","c"]); clear:true uses cmd+a then backspace; scroll dy < 0 DOWN, dy > 0 UP; bg_subtask uses /bin/zsh -c (read-only unless sensitive:true).\n'
    "Rules:\n"
    "1. focus_window FIRST for apps already open in WINS (`App | Title`); never guess fake URLs. Bare 「打开/帮我打开」 with no target -> actions:[], ask via speak.\n"
    "2. LIVE_USER_STEERING has highest priority: obey immediately and abandon wrong path.\n"
    "3. FAST DONE: Single-goal tasks (search, open, click, type, reply, scroll, hotkey) batch ALL needed actions into THIS ONE list and set done:true immediately (no next_step; NEVER done:false merely to re-check screen; wait <=800ms or <=1200ms after URL).\n"
    "4. REAL EXPLANATIONS ONLY: For 讲解/总结/解释/介绍, read actual screen text, write real 60-160 Chinese chars in BOTH explanation AND callout.text with real x,y, then done:true.\n"
    "5. SEARCH & INPUT RULES (关键词忠实性 + 原子输入):\n"
    "   - ATOMIC TYPE: 输入/搜索/回复必须一次完成：单个 type 带真实 (x,y)、text、clear:true、press_enter:true、click_first:true（必要时前加 focus_window；严禁拆成 click 一轮、type 一轮或省略 type 坐标）。\n"
    "   - KEYWORD FIDELITY (仅限搜索关键词): 搜索 type.text 必须取自 GOAL_UTTERANCE，严禁把 UIA_CONTROLS 框内默认推荐词、占位提示（如 笔吧评测室·14小时前更新）当搜索词；但「帮我回复一下他/回消息/写评论/填表」等代写输入任务必须根据屏幕上下文代拟简短得体内容放进 type.text 并 press_enter:true 一次发完，严禁只 click 不 type。\n"
    "   - PAGE BOX vs URL: 明确说「用这个搜索框/输入框/页面里搜」必用页内框 type；未指定框时前台已在目标站且 UIA_CONTROLS 有页内 Input/Combo 优先页内 type，否则 open_app 直达 URL（Bilibili: https://search.bilibili.com/all?keyword=<kw>，GitHub: https://github.com/search?q=<kw>&type=repositories，Baidu: https://www.baidu.com/s?wd=<kw>）。\n"
    "   - COORDS: 输入框优先取 UIA_CONTROLS 页内 Input/Combo 中心 (x,y)，不要用视频标题或按钮坐标；n 含「浏览器地址栏」或 y<75 非页内搜索框，严禁往顶部栏 type。\n"
    "6. SELECTIVE EXECUTION & COMPLAINT SAFETY: Only addressed:false on unmistakable third-party chat/meeting talk. 纯情绪抱怨或无明确新动作的指责（如「你没成功啊」「你没回复成功」「你就点了这个按钮」「你在干什么」）必须直接输出 {\"addressed\":true,\"done\":true,\"sensitive\":false,\"speak\":\"抱歉刚才没做好，你想让我点哪里？\",\"actions\":[]}，严禁点击或打字回应抱怨，更严禁把抱怨句子当 text 输入框内容。退下/停止设 actions:[], done:true，严禁 cmd+w。\n"
    "7. UIA GROUNDING & STUCK RECOVERY: Prefer exact (x,y) from UIA_CONTROLS; on STUCK_WARNING switch strategy immediately."
)
SKYDIVE_SYSTEM_CONTROL = _SKYDIVE_SYSTEM_BASE + "\nMODE: LIVE CONTROL — act fast with 1-4 batched actions when addressed=true."
SKYDIVE_SYSTEM_ANNOTATE = _SKYDIVE_SYSTEM_BASE + "\nMODE: ANNOTATE-ONLY — DO NOT click or type! Only use `annotate` and `speak` when addressed=true."
SKYDIVE_SYSTEM_CONTROL_MAC = _SKYDIVE_SYSTEM_BASE_MAC + "\nMODE: LIVE CONTROL — act fast with 1-4 batched actions when addressed=true."
SKYDIVE_SYSTEM_ANNOTATE_MAC = _SKYDIVE_SYSTEM_BASE_MAC + "\nMODE: ANNOTATE-ONLY — DO NOT click or type! Only use `annotate` and `speak` when addressed=true."

COMPOUND_GOAL_HINTS = ("并", "然后", "接着", "再", "点进", "点开", "进去", "播放", "全屏", "找到", "下载", "写进", "总结", "发给", "回复", "选择", "第一个", "第二个")
SEARCH_INTENT_KEYWORDS = ("搜", "查一下", "查找")
SEARCH_CHAIN_CONNECTORS = ("然后", "接着", "之后", "随后", "顺便", "并且", "再打开", "再帮我", "再点", "再搜", "并播放", "并打开", "并点进", "并下载", "并总结", "后播放", "后打开", "后点", "搜完", "搜到后", "查到后", "第一个", "第二个")
PLAN_MODE_KEYWORDS = ("后台", "整理", "分析", "查日志", "跑测试", "pytest", "git", "脚本", "代码", "文件", "目录", "排查", "回想", "分钟前", "刚才那个", "对比", "然后", "接着", "并且", "再把", "点进", "点开", "进去", "找到", "总结写")
_STREAM_JSON_FORMAT_HINT = "\n\n输出格式强制要求：只输出一个紧凑单行 JSON 对象，不要 markdown 代码块、不要解释文字；第一个字符是 {、最后一个字符是 }，输出完这个 JSON 立即停止。"


def _is_single_search_goal(text: str) -> bool:
    t = text or ""
    return any(k in t for k in SEARCH_INTENT_KEYWORDS) and not any(k in t for k in SEARCH_CHAIN_CONNECTORS)

def _is_compound_goal(text: str) -> bool: return False if _is_single_search_goal(text) else any(k in (text or "") for k in COMPOUND_GOAL_HINTS)
def _should_use_planning_mode(text: str, step: int = 1) -> bool: return step >= 2 or any(k in (text or "").lower() for k in PLAN_MODE_KEYWORDS)
def _is_explain_request(text: str) -> bool: return any(k in (text or "") for k in ("讲解", "解释", "总结", "介绍", "啥意思", "什么意思", "讲一下", "说说这个"))
def _is_lazy_meta_text(text: str) -> bool:
    s = (text or "").strip()
    return len(s) < 26 or (len(s) < 42 and any(p in s for p in ("已为你讲解", "已讲解", "已总结", "已解释", "已找到并讲解")))
def _stream_plan_enabled(platform: str) -> bool:
    return platform == "macos" and os.environ.get("QWENDIVE_STREAM_PLAN", "1").strip().lower() not in ("0", "false", "off", "no")


def _normalize_actions(raw_actions: Any) -> list[dict[str, Any]]:
    if not isinstance(raw_actions, list): return []
    out: list[dict[str, Any]] = []
    for item in raw_actions:
        if not isinstance(item, dict): continue
        if item.get("act"): out.append(item); continue
        for k in ACTION_TYPES:
            if k in item:
                a = dict(item); val = a.pop(k); a["act"] = k
                if isinstance(val, dict):
                    for dk, dv in val.items(): a.setdefault(dk, dv)
                elif k == "open_app" and isinstance(val, str): a.setdefault("app", val)
                elif k == "type" and isinstance(val, str): a.setdefault("text", val)
                elif k == "wait" and isinstance(val, (int, float)): a.setdefault("ms", int(val))
                elif k == "hotkey" and isinstance(val, list): a.setdefault("keys", val)
                elif k == "hotkey" and isinstance(val, str): a.setdefault("keys", [x.strip() for x in val.split("+") if x.strip()])
                elif isinstance(val, (list, tuple)) and len(val) >= 2: a.setdefault("x", val[0]); a.setdefault("y", val[1])
                out.append(a); break
    return out


async def _generate_real_screen_explanation(frame_b64: str, user_text: str, fg: str) -> str:
    payload = {
        "model": SYSTEM2_MODEL, "temperature": 0.2, "max_tokens": 260, "stream": False,
        "reasoning_effort": "none", "chat_template_kwargs": {"enable_thinking": False},
        "messages": [
            {"role": "system", "content": "你是 QwenDive 桌面视觉讲解助手。直接根据截图真实内容用 80~160 字干练中文讲清是什么与关键亮点，禁止空话。"},
            {"role": "user", "content": [{"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{frame_b64}"}}, {"type": "text", "text": f"当前窗口：{fg}\n用户想了解：{user_text}\n请直接基于屏幕内容给出干货讲解："}]},
        ],
    }
    try:
        r = await _http.post(f"{SYSTEM2_VLLM_URL}/chat/completions", json=payload, timeout=30.0); r.raise_for_status()
        return _EXPLAIN_STRIP_RE.sub("", (r.json()["choices"][0]["message"].get("content") or "").strip())[:220]
    except Exception:
        return ""


async def _stream_extract_plan(payload: dict[str, Any], track: str, slot_gate: StrataSlotGate | None) -> tuple[dict[str, Any], float, str] | None:
    if slot_gate is not None: await slot_gate.wait_turn()
    t0, ext, closed_cleanly = time.perf_counter(), IncrementalJSONObjectExtractor(), False
    try:
        async with _http.stream("POST", f"{SYSTEM2_VLLM_URL}/chat/completions", json=payload) as resp:
            resp.raise_for_status()
            async for line in resp.aiter_lines():
                if not line or not line.startswith("data:"): continue
                ds = line[5:].strip()
                if ds == "[DONE]": closed_cleanly = True; break
                try:
                    choices = json.loads(ds).get("choices") or []
                    delta = (choices[0].get("delta") or {}).get("content") or "" if choices else ""
                except Exception:
                    continue
                if delta and (cand := ext.feed(delta)) is not None:
                    parsed = json.loads(cand); parsed["actions"] = _normalize_actions(parsed.get("actions"))
                    return parsed, (time.perf_counter() - t0) * 1000.0, track
            closed_cleanly = True
    except asyncio.CancelledError:
        raise
    finally:
        if slot_gate is not None and not closed_cleanly: slot_gate.note_cancel()
    return None


async def _plan_skydive_windows_batch(
    frame_b64: str, user_text: str, history: list[str], win_ctx: dict[str, Any],
    annotate_only: bool = False, addressee_ctx: dict[str, Any] | None = None,
    platform: str = "windows", stream_json: bool | None = None,
) -> tuple[dict[str, Any] | None, float, str]:
    actx = addressee_ctx or {}
    sw, sh, fg = _safe_int(win_ctx.get("screen_w"), 2560), _safe_int(win_ctx.get("screen_h"), 1440), win_ctx.get("foreground_title", "(unknown)")
    open_wins = (win_ctx.get("open_windows") or [])[:8]
    uia_str = " ".join(f"#{e.get('id')}{e.get('t')}\"{str(e.get('n', ''))[:18]}\"({e.get('x')},{e.get('y')})" for e in (win_ctx.get("uia") or [])[:32]) or "none"
    step_num = _safe_int(actx.get("step"), 1)
    use_plan = _should_use_planning_mode(user_text, step=step_num)
    track = "plan" if use_plan else "fast"
    call_app = is_in_call_app(fg) or any(is_in_call_app(w) for w in open_wins[:3])
    sys_prompt = (SKYDIVE_SYSTEM_ANNOTATE_MAC if annotate_only else SKYDIVE_SYSTEM_CONTROL_MAC) if platform == "macos" else (SKYDIVE_SYSTEM_ANNOTATE if annotate_only else SKYDIVE_SYSTEM_CONTROL)
    live_steer, stuck_hint, coord_warn = actx.get("live_steering") or [], str(actx.get("stuck_hint", "")), str(win_ctx.get("coord_warning") or "").strip()
    user_prompt = (
        f"STEP:{step_num}/10 MODE:{track} SCREEN:{sw}x{sh} FG:{fg} CALL_APP:{str(call_app).lower()} USER_DREW_INK:{str(bool(actx.get('user_drew_ink', False))).lower()}\n"
        f"WINS:{json.dumps(open_wins, ensure_ascii=False)}\nUIA_CONTROLS:{uia_str}\n"
        f"STATE_LEDGER: plan={json.dumps(actx.get('goal_plan') or [], ensure_ascii=False)} completed={json.dumps(actx.get('goal_completed') or [], ensure_ascii=False)}\n"
        f"CONV: last_ai_age={float(actx.get('last_turn_age_s', 999.0)):.1f}s last_ai={actx.get('last_ai_said', '')!r} proximity={actx.get('proximity', 'close')} vp={actx.get('voiceprint_zone', 'owner')} aed={actx.get('aed_tags') or []} force_addressed={str(bool(actx.get('force_addressed', False))).lower()}\n"
        f"MEMORY_RECENT:{' ; '.join((actx.get('memory_recent') or [])[-5:]) or 'none'}\nRECENT_HEARD:{' | '.join((actx.get('recent_overheard') or [])[-4:]) or 'none'}\nHIST:{' | '.join(history[-5:]) if history else 'none'}\n"
        f"{('URGENT_LIVE_USER_STEERING:' + ' | '.join(live_steer) + chr(10)) if live_steer else ''}"
        f"{('STUCK_WARNING:' + stuck_hint + chr(10)) if stuck_hint else ''}{('COORD_WARNING:' + coord_warn[:120] + chr(10)) if coord_warn else ''}GOAL_UTTERANCE:{user_text}"
    )
    img_item = {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{frame_b64}"}}
    payload: dict[str, Any] = {
        "model": SYSTEM2_MODEL, "temperature": 0.1, "max_tokens": 480 if use_plan else 220, "stream": True,
        "reasoning_effort": "none", "chat_template_kwargs": {"enable_thinking": False},
        "messages": [{"role": "system", "content": sys_prompt}, {"role": "user", "content": [img_item, {"type": "text", "text": user_prompt}]}],
        "response_format": {"type": "json_schema", "json_schema": {"name": "qwendive_step", "schema": QWENDIVE_STEP_SCHEMA}},
    }
    if stream_json is True:
        sp = {**payload, "stop": ["\n\n\n"], "messages": [payload["messages"][0], {"role": "user", "content": [img_item, {"type": "text", "text": user_prompt + _STREAM_JSON_FORMAT_HINT}]}]}
        sp.pop("response_format", None)
        if (streamed := await _stream_extract_plan(sp, track, _STRATA_SLOT_GATE)) is not None:
            return streamed
        print(f"[STREAM-PLAN-FALLBACK] track={track} falling back to json_schema", flush=True)
        await _STRATA_SLOT_GATE.wait_turn()
    return (await _stream_extract_plan(payload, track, None)) or (None, 0.0, track)


@app.get("/api/health")
@app.get("/api/skydive/health")
async def api_health():
    try: vlm_ok = (await _http.get(f"{SYSTEM2_VLLM_URL}/models", timeout=2.0)).status_code == 200
    except Exception: vlm_ok = False
    return JSONResponse({
        "status": "ok", "service": "QwenDive-Gateway", "version": "5.1.0", "asr_mode": "edge_sensevoice_int8 + cam++_voiceprint",
        "gateway_gpu_usage": "0 MiB (CPU Gateway — Edge SenseVoice + CAM++ on Laptop)",
        "vlm_url": SYSTEM2_VLLM_URL, "vlm_model": SYSTEM2_MODEL, "vlm_ok": vlm_ok, "nat_port_required": "8151/TCP (HTTPS + WSS)",
    })


class NativeSkydiveSession:
    """Full-Duplex Native Desktop Session (Edge Voice + Vision + Direct OS Actions)."""

    def __init__(self, ws: WebSocket, asr: Any = None, tts: Any = None):
        self.ws, self.asr, self.tts, self.vad = ws, asr, tts, None
        self.send_lock, self._frame_event = asyncio.Lock(), asyncio.Event()
        self.safety_mode, self.listen_mode, self.annotate_only = "smart", "smart", False
        self.tts_engine, self.client_platform, self.voice_key = "client_sapi", "windows", "xiaoxiao"
        self.last_addressed_ts = self.canvas_ts = self.last_partial_ts = self.last_preempt_ts = self.last_speak_ts = 0.0
        self.last_ai_said = self.latest_frame_b64 = self.goal_text = self.last_partial_text = ""
        self.turn_id = self._plan_seq = self.keyframes_rx = self.bytes_rx = 0
        self.closed = self.canvas_dirty = self.planning_in_flight = self.tts_playing = self.pending_approval_ok = False
        self.active_task: asyncio.Task | None = None
        self.pending_frame_fut: asyncio.Future | None = None
        self.pending_approval_ev: asyncio.Event | None = None
        self._raw_keyframe_bytes: bytes | None = None
        self._canvas_size: tuple[int, int] | None = None
        self.canvas_im: Image.Image | None = None
        self.recent_overheard: list[str] = []
        self.turn_queue: list[dict[str, Any]] = []
        self.live_steering: list[str] = []
        self.pending_exec: dict[str, asyncio.Future] = {}
        self.win_ctx: dict[str, Any] = {"screen_w": 2560, "screen_h": 1440}
        self.history: list[str] = []
        self.slot_gate: StrataSlotGate = _STRATA_SLOT_GATE
        self.jev_router: Any = None

    def _merge_win_ctx(self, new_wc: Any) -> None:
        if not isinstance(new_wc, dict) or not new_wc: return
        old = self.win_ctx if isinstance(self.win_ctx, dict) else {}
        merged = {**old, **new_wc}
        if "uia" not in new_wc and old.get("uia"): merged["uia"] = old["uia"]
        if "coord_warning" not in new_wc: merged.pop("coord_warning", None)
        self.win_ctx = merged
        if merged.get("platform") == "macos": self.client_platform = "macos"

    def _notify_frame_arrived(self) -> None:
        self._frame_event.set()
        if self.pending_frame_fut is not None and not self.pending_frame_fut.done():
            self.pending_frame_fut.set_result({"image_b64": self.get_canvas_b64(), "win_ctx": self.win_ctx})
            self.pending_frame_fut = None

    def _cancel_active_task(self) -> None:
        if self.active_task is not None and not self.active_task.done(): self.active_task.cancel()
        self.active_task = None

    async def send_json(self, payload: dict[str, Any]) -> None:
        if self.closed: return
        async with self.send_lock:
            try: await self.ws.send_json(payload)
            except Exception: self.closed = True

    async def _set_state(self, state: str, caption: str) -> None:
        await self.send_json({"type": "state", "state": state, "caption": caption})

    async def _emit_ignored(self, text: str, reason: str, llm_ms: float = 0.0, record: bool = True) -> None:
        if record: self.recent_overheard = (self.recent_overheard + [f"[旁白:{reason}] {text}"])[-6:]
        await self.send_json({"type": "ignored", "text": text, "reason": reason, "llm_ms": round(llm_ms, 1)})

    async def _send_direct_reply(self, text: str, caption: str | None = None) -> None:
        clean_txt = str(text or "").strip()
        if clean_txt and not self.closed:
            self.last_ai_said = clean_txt
            await self.send_json({"type": "speak_text", "turn_id": self.turn_id, "text": clean_txt})
            await self._set_state("listening", (caption or clean_txt)[:60])

    async def _classify_with_jev(self, text: str, fg: str = "") -> dict[str, Any]:
        router = self.jev_router if self.jev_router is not None else _get_jev_router()
        if not router: return {"intent": "fallback", "intent_prob": 0.0, "space": "", "space_prob": 0.0}
        try:
            res = await router.classify(text, fg=fg)
            return res if isinstance(res, dict) else {"intent": "fallback"}
        except Exception:
            return {"intent": "fallback", "intent_prob": 0.0, "space": "", "space_prob": 0.0}

    def _launch_jev_direct_action(self, text: str, action: dict[str, Any], asr_ms: float = 0.0, *, ok_text: str, acting_caption: str, fail_prefix: str = "操作没成功", tag: str = "JEV-DIRECT") -> None:
        self._cancel_active_task()
        self.turn_id += 1
        my_turn, self.goal_text, self.history = self.turn_id, text, []

        async def _job() -> None:
            try:
                await self.send_json({"type": "transcript_final", "turn_id": my_turn, "text": text, "asr_ms": round(asr_ms, 1)})
                await self._emit_overlays([action], "", ok_text)
                await self._set_state("acting", acting_caption)
                res = await self.execute_batch_on_client([action], mode="fast")
                if my_turn != self.turn_id or self.closed: return
                if isinstance(res, dict) and res.get("win_ctx"): self._merge_win_ctx(res["win_ctx"])
                if isinstance(res, dict) and res.get("ok"):
                    print(f"[{tag}] ok=True action={action}", flush=True)
                    self.history.append(f"{tag}: {action.get('act')} {action.get('app') or action.get('label', '')} -> ok=True")
                    await self._send_direct_reply(ok_text)
                else:
                    err = str(res.get("error") or res.get("detail") or "执行失败")[:30] if isinstance(res, dict) else "执行失败"
                    print(f"[EXEC-FAILED] {tag} ok=False error={err!r} action={action}", flush=True)
                    self.history.append(f"{tag}: ok=False error={err}"); await self._send_direct_reply(f"{fail_prefix}：{err}"[:40])
            except asyncio.CancelledError: raise
            except Exception as e:
                if my_turn == self.turn_id: await self._set_state("listening", f"操作异常: {str(e)[:24]}")
            finally:
                if my_turn == self.turn_id: self.goal_text = ""

        self.active_task = asyncio.create_task(_job())

    def _launch_jev_direct_url(self, text: str, url: str, asr_ms: float = 0.0, *, label: str = "打开搜索", ok_text: str = "已为你打开搜索结果", acting_caption: str = "正在打开搜索结果") -> None:
        self._launch_jev_direct_action(text, {"act": "open_app", "app": url, "label": label}, asr_ms=asr_ms, ok_text=ok_text, acting_caption=acting_caption, fail_prefix="打开搜索没成功", tag="JEV-DIRECT-URL")

    async def _try_ax_jev_direct_step(self, step_text: str, fg_now: str, js: str = "") -> tuple[dict[str, Any], str, str, str, str] | None:
        """Resolve one sub-step via AX tree / Jev fast lanes (zero VLM) returning (action, ok_text, acting_caption, fail_prefix, tag)."""
        has_search = any(k in step_text for k in SEARCH_INTENT_KEYWORDS)
        explicit_box, coord_bad = is_explicit_page_box_request(step_text), bool(self.win_ctx.get("coord_warning"))
        if not _is_compound_goal(step_text):
            url = build_search_url(step_text, fg_now)
            if url and has_search and not explicit_box and (js != "page_input" or not has_page_input(self.win_ctx.get("uia"))):
                return {"act": "open_app", "app": url, "label": "打开搜索"}, "已为你打开搜索结果", "正在打开搜索结果", "打开搜索没成功", "JEV-DIRECT-URL"
            if not coord_bad and (uia_type := match_direct_uia_type(step_text, self.win_ctx.get("uia"))):
                bname = uia_type.pop("box_name")
                return uia_type, f"已在{bname}输入", f"正在输入 {uia_type['text'][:10]}", "输入没成功", "JEV-UIA-TYPE"
            if not has_search and (win_app := match_direct_focus_window(step_text, self.win_ctx.get("open_windows"))):
                return {"act": "focus_window", "app": win_app, "label": f"切换到{win_app}"}, f"已切换到{win_app}", f"正在切换到{win_app}", "切换窗口没成功", "JEV-FOCUS-WIN"
            if not has_search and (app_alias := match_direct_open_app(step_text)):
                return {"act": "open_app", "app": app_alias, "label": f"打开{app_alias}"}, f"已为你打开{app_alias}", f"正在打开{app_alias}", "打开搜索没成功", "JEV-DIRECT-URL"
        if not has_search and not explicit_box and not coord_bad:
            if uia_hit := match_direct_uia_click(step_text, self.win_ctx.get("uia")):
                mname = uia_hit.pop("matched_name")
                return uia_hit, f"已点击{mname}", f"正在点击{mname}", "点击没成功", "JEV-UIA-CLICK"
            router = self.jev_router if self.jev_router is not None else _get_jev_router()
            if router is not None and hasattr(router, "select_uia_control") and not needs_vlm_for_utterance(step_text):
                if sem_hit := await router.select_uia_control(step_text, self.win_ctx.get("uia"), fg=fg_now):
                    mname, _ = sem_hit.pop("matched_name"), sem_hit.pop("prob", 0.0)
                    return sem_hit, f"已点击{mname}", f"正在点击{mname}", "点击没成功", "JEV-UIA-SEM"
        return None

    def _launch_compound_pipeline(self, full_text: str, steps: list[str], first_hit: tuple[dict[str, Any], str, str, str, str], item_ctx: dict[str, Any]) -> None:
        """Execute decomposed compound steps via AX/Jev fast lanes and hand off any remaining VLM-only step seamlessly."""
        self._cancel_active_task(); self.turn_id += 1
        my_turn, self.goal_text, self.history = self.turn_id, full_text, []

        async def _pipe() -> None:
            try:
                await self.send_json({"type": "transcript_final", "turn_id": my_turn, "text": full_text, "asr_ms": round(float(item_ctx.get("asr_ms", 0.0)), 1)})
                last_ok_text = "已完成"
                for idx, st in enumerate(steps):
                    if my_turn != self.turn_id or self.closed: return
                    fg_cur = str(self.win_ctx.get("foreground_title", ""))
                    hit = first_hit if idx == 0 else await self._try_ax_jev_direct_step(st, fg_cur)
                    if hit is None:
                        rem = "，然后".join(steps[idx:])
                        print(f"[JEV-COMPOUND] step {idx + 1}/{len(steps)} handoff to VLM: {rem!r}", flush=True)
                        await self.run_turn(my_turn, rem, True, item_ctx.get("rms_peak"), None, item_ctx.get("aed_tags"), item_ctx.get("memory_recent"), str(item_ctx.get("utt_id", "")), str(item_ctx.get("voiceprint_zone", "owner")))
                        return
                    action, ok_text, acting_caption, fail_prefix, tag = hit
                    await self._emit_overlays([action], "", ok_text)
                    await self._set_state("acting", f"[{idx + 1}/{len(steps)}] {acting_caption}")
                    res = await self.execute_batch_on_client([action], mode="fast")
                    if my_turn != self.turn_id or self.closed: return
                    if isinstance(res, dict) and res.get("win_ctx"): self._merge_win_ctx(res["win_ctx"])
                    if isinstance(res, dict) and res.get("ok"):
                        print(f"[JEV-COMPOUND {idx + 1}/{len(steps)} {tag}] ok=True step={st!r} action={action}", flush=True)
                        self.history.append(f"Step {idx + 1} ({tag}): {action.get('label') or action.get('act')} -> ok=True")
                        last_ok_text = ok_text
                        if idx < len(steps) - 1: await asyncio.sleep(0.22)
                    else:
                        err = str(res.get("error") or res.get("detail") or "执行失败")[:30] if isinstance(res, dict) else "执行失败"
                        print(f"[EXEC-FAILED] compound step {idx + 1} ok=False error={err!r}", flush=True)
                        await self._send_direct_reply(f"{fail_prefix}：{err}"[:40]); return
                await self._send_direct_reply(last_ok_text)
            except asyncio.CancelledError: raise
            except Exception as e:
                if my_turn == self.turn_id: await self._set_state("listening", f"执行异常: {str(e)[:24]}")
            finally:
                if my_turn == self.turn_id: self.goal_text = ""

        self.active_task = asyncio.create_task(_pipe())

    async def speak(self, turn_id: int, text: str) -> None:
        if self.closed or turn_id != self.turn_id: return
        clean_txt = _SPEAK_CLEAN_RE.sub("", (text or "")).strip()
        if not clean_txt: return
        self.last_ai_said, self.last_speak_ts = clean_txt, time.perf_counter()
        await self._set_state("speaking", clean_txt)
        await self.send_json({"type": "speak_text", "turn_id": turn_id, "text": clean_txt})

    def apply_binary_keyframe(self, payload: bytes) -> None:
        if len(payload) < 5: return
        w, h = struct.unpack(">HH", payload[:4])
        img_bytes = payload[4:]
        if _jpeg_dimensions(img_bytes) == (w, h):
            self._raw_keyframe_bytes, self._canvas_size, self.canvas_im, self.canvas_dirty = img_bytes, (w, h), None, False
            self.latest_frame_b64 = base64.b64encode(img_bytes).decode("ascii")
        else:
            im = Image.open(io.BytesIO(img_bytes)).convert("RGB")
            resized = im.size != (w, h)
            if resized: im = im.resize((w, h), Image.Resampling.BILINEAR)
            self.canvas_im, self._raw_keyframe_bytes, self._canvas_size, self.canvas_dirty = im, None, (w, h), resized
            self.latest_frame_b64 = "" if resized else base64.b64encode(img_bytes).decode("ascii")
        self.canvas_ts = time.perf_counter(); self.keyframes_rx += 1; self.bytes_rx += len(payload)
        self._notify_frame_arrived()

    def get_canvas_b64(self) -> str:
        if self.canvas_im is not None and (self.canvas_dirty or not self.latest_frame_b64):
            buf = io.BytesIO(); self.canvas_im.save(buf, format="JPEG", quality=82)
            self.latest_frame_b64, self.canvas_dirty = base64.b64encode(buf.getvalue()).decode("ascii"), False
        return self.latest_frame_b64

    async def request_fresh_frame(self, timeout_s: float = 3.5, min_ts: float = 0.0) -> tuple[str, dict[str, Any]]:
        has_canvas = self.canvas_im is not None or self._raw_keyframe_bytes is not None
        if min_ts > 0.0 and has_canvas:
            deadline = time.perf_counter() + 1.1
            while self.canvas_ts < min_ts and (rem := deadline - time.perf_counter()) > 0.0:
                self._frame_event.clear()
                if self.canvas_ts >= min_ts: break
                try: await asyncio.wait_for(self._frame_event.wait(), timeout=rem)
                except asyncio.TimeoutError: break
            return self.get_canvas_b64(), self.win_ctx
        if (has_canvas and (time.perf_counter() - self.canvas_ts) < 30.0) or (self.latest_frame_b64 and not has_canvas):
            return self.get_canvas_b64(), self.win_ctx
        fut = asyncio.get_running_loop().create_future()
        self.pending_frame_fut = fut
        await self.send_json({"type": "capture_now"})
        try:
            res = await asyncio.wait_for(fut, timeout=timeout_s)
            return res.get("image_b64", self.get_canvas_b64()), res.get("win_ctx", self.win_ctx)
        except asyncio.TimeoutError:
            self.pending_frame_fut = None
            return self.get_canvas_b64(), self.win_ctx

    async def execute_batch_on_client(self, actions: list[dict[str, Any]], mode: str = "fast", timeout_s: float = 18.0) -> dict[str, Any]:
        req_id, fut = uuid.uuid4().hex[:10], asyncio.get_running_loop().create_future()
        self.pending_exec[req_id] = fut
        await self.send_json({"type": "exec_batch", "req_id": req_id, "mode": mode, "actions": actions})
        try: return await asyncio.wait_for(fut, timeout=timeout_s)
        except asyncio.TimeoutError:
            self.pending_exec.pop(req_id, None)
            return {"ok": False, "error": "client_timeout"}

    async def trigger_barge_in(self, reason: str) -> None:
        was_planning = self.planning_in_flight
        self.turn_id += 1; self._plan_seq += 1
        self.planning_in_flight = self.tts_playing = False
        self.goal_text, self.last_speak_ts = "", 0.0
        self.turn_queue.clear(); self.live_steering.clear()
        if reason in ("partial_stop", "preempt_partial"): self.last_preempt_ts = time.perf_counter()
        if was_planning: self.slot_gate.note_cancel()
        if self.pending_approval_ev is not None: self.pending_approval_ok = False; self.pending_approval_ev.set()
        self._cancel_active_task()
        for fut in list(self.pending_exec.values()):
            if not fut.done(): fut.set_result({"ok": False, "error": "aborted"})
        self.pending_exec.clear()
        await self.send_json({"type": "barge_in", "turn_id": self.turn_id, "reason": reason})
        await self._set_state("interrupted", f"已中断 ({reason})")

    async def handle_partial_utterance(self, text: str) -> str:
        clean = (text or "").strip()
        self.last_partial_text, self.last_partial_ts = clean, time.perf_counter()
        if not clean: return "ignore"
        is_active = (self.active_task is not None and not self.active_task.done()) or self.planning_in_flight
        is_speaking = self.tts_playing or (self.last_speak_ts > 0.0 and (time.perf_counter() - self.last_speak_ts) < 3.0)
        action = classify_partial(clean, is_active=is_active, planning_in_flight=self.planning_in_flight, goal_text=self.goal_text, is_speaking=is_speaking, early_preempt_fn=has_early_preempt)
        if action in ("stop", "preempt"):
            await self.trigger_barge_in("partial_stop" if action == "stop" else "preempt_partial")
        return action

    async def _emit_overlays(self, clean_actions: list[dict[str, Any]], explain_txt: str, speak_txt: str) -> None:
        for a in clean_actions:
            act_k = str(a.get("act", "")).lower()
            if act_k == "callout":
                await self.send_json({"type": "callout", "x": _safe_int(a.get("x"), 500), "y": _safe_int(a.get("y"), 500), "title": str(a.get("title") or a.get("label") or "QwenDive 讲解")[:32], "text": str(a.get("text") or explain_txt or speak_txt)[:240], "circle": bool(a.get("circle", True)), "duration_ms": max(5000, min(25000, _safe_int(a.get("duration_ms"), 14000)))})
            elif act_k in ("click", "double_click", "right_click", "type", "annotate", "scroll"):
                await self.send_json({"type": "annotate", "x": _safe_int(a.get("x"), 500), "y": _safe_int(a.get("y"), 500), "label": action_display_label(a)[:44], "kind": "circle" if act_k == "annotate" else "click", "duration_ms": 3800 if act_k == "annotate" else 1800})

    async def _request_approval(self, turn_id: int, exec_actions: list[dict[str, Any]], sensitive: bool) -> bool:
        ev = asyncio.Event(); self.pending_approval_ev, self.pending_approval_ok = ev, False
        summary = " → ".join(action_display_label(a) for a in exec_actions[:3])
        await self.send_json({"type": "approval_request", "summary": summary, "sensitive": sensitive})
        await self.speak(turn_id, f"涉及敏感操作：{summary}，确认执行吗？")
        try: await asyncio.wait_for(ev.wait(), timeout=25.0)
        except asyncio.TimeoutError: self.pending_approval_ok = False
        finally: self.pending_approval_ev = None
        await self.send_json({"type": "approval_closed"})
        if not self.pending_approval_ok or turn_id != self.turn_id:
            await self.speak(turn_id, "好的，已取消。"); return False
        return True

    async def run_turn(
        self, turn_id: int, user_text: str, force_addressed: bool = False, rms_peak: float | None = None,
        override_frame_b64: str | None = None, aed_tags: list[str] | None = None,
        memory_recent: list[str] | None = None, utt_id: str = "", voiceprint_zone: str = "owner",
    ) -> None:
        self.history, self.goal_text = [], user_text; self.live_steering.clear()
        goal_plan: list[str] = []; goal_completed: list[str] = []
        last_action_sig = stuck_hint = ""
        last_exec_end_ts, exec_fail_streak, repeat_clicks, last_click_pos = 0.0, 0, 0, None
        max_steps, spoken = (6 if self.client_platform == "macos" else 10), False
        if force_addressed: await self._set_state("acting", f"正在处理：{user_text}")

        for step in range(1, max_steps + 1):
            if turn_id != self.turn_id: return
            t_f0 = time.perf_counter()
            frame_b64, ctx = (override_frame_b64, self.win_ctx) if (step == 1 and override_frame_b64) else await self.request_fresh_frame(min_ts=last_exec_end_ts if step >= 2 else 0.0)
            frame_ms = (time.perf_counter() - t_f0) * 1000.0
            if not frame_b64: await self.speak(turn_id, "还没拿到桌面画面，请稍试一下。"); return
            steer_batch = list(self.live_steering); self.live_steering.clear()
            actx = {
                "step": step, "stuck_hint": stuck_hint, "live_steering": steer_batch, "goal_plan": goal_plan, "goal_completed": goal_completed,
                "last_turn_age_s": (time.perf_counter() - self.last_addressed_ts) if self.last_addressed_ts > 0 else 999.0,
                "last_ai_said": self.last_ai_said, "recent_overheard": self.recent_overheard, "memory_recent": memory_recent or [],
                "aed_tags": aed_tags or [], "voiceprint_zone": voiceprint_zone, "user_drew_ink": bool(step == 1 and override_frame_b64),
                "proximity": "close" if (rms_peak is None or rms_peak >= 0.032) else "medium",
                "force_addressed": force_addressed or step > 1 or self.listen_mode == "always" or bool(override_frame_b64),
            }
            use_stream = os.environ.get("QWENDIVE_STREAM_PLAN", "0").strip().lower() in ("1", "true", "on")
            await self.slot_gate.wait_turn()
            if turn_id != self.turn_id: return
            self._plan_seq += 1; my_seq, self.planning_in_flight = self._plan_seq, True
            try:
                plan, plan_ms, track = await _plan_skydive_windows_batch(
                    frame_b64=frame_b64, user_text=user_text, history=self.history, win_ctx=ctx,
                    annotate_only=self.annotate_only, addressee_ctx=actx, platform=self.client_platform, stream_json=use_stream,
                )
                if plan is None and turn_id == self.turn_id:
                    await self.slot_gate.wait_turn()
                    plan, plan_ms, track = await _plan_skydive_windows_batch(
                        frame_b64=frame_b64, user_text=user_text, history=self.history, win_ctx=ctx,
                        annotate_only=self.annotate_only, addressee_ctx=actx, platform=self.client_platform, stream_json=use_stream,
                    )
            except asyncio.CancelledError:
                self.slot_gate.note_cancel(); raise
            finally:
                if self._plan_seq == my_seq: self.planning_in_flight = False

            if plan is None or turn_id != self.turn_id: await self.speak(turn_id, "这步没解析出来，你可以换种说法告诉我。"); return
            if step == 1 and not actx["force_addressed"] and plan.get("addressed") is False:
                await self._emit_ignored(user_text, str(plan.get("reason") or "非对QwenDive说话")[:24], plan_ms); return
            if step == 1:
                if force_addressed: self.last_addressed_ts = time.perf_counter()
                self.recent_overheard = (self.recent_overheard + [f"[用户指令] {user_text}"])[-6:]
                if utt_id: await self.send_json({"type": "command_confirmed", "utt_id": utt_id})

            actions = _normalize_actions(plan.get("actions") or [])
            speak_txt, explain_txt, progress_txt, next_step_txt = (str(plan.get(k) or "").strip() for k in ("speak", "explanation", "progress", "next_step"))
            has_new_plan = isinstance(plan.get("plan"), list) and bool(plan["plan"])
            if has_new_plan: goal_plan = [str(x)[:48] for x in plan["plan"][:6]]
            if isinstance(plan.get("completed"), list) and plan["completed"]: goal_completed = [str(x)[:48] for x in plan["completed"][:6]]
            done, sensitive = bool(plan.get("done", False)), bool(plan.get("sensitive", False))
            has_next = bool(next_step_txt) and next_step_txt.lower() not in ("none", "无", "已完成", "done")
            if done and not has_next: goal_plan, goal_completed = [], []
            elif not has_new_plan: goal_plan = []
            if has_next or (has_new_plan and len(goal_plan) >= 2 and len(goal_completed) < len(goal_plan) and step < len(goal_plan)): done = False
            act_types = {str(a.get("act", "")).lower() for a in actions}
            if step == 1 and done and _is_compound_goal(user_text) and act_types and act_types.issubset({"open_app", "wait"}):
                done, speak_txt, progress_txt = False, "", (progress_txt or f"1/{max(2, len(goal_plan))} 已打开目标页")

            if _is_explain_request(user_text) and (done or not any(str(a.get("act", "")).lower() not in ("annotate", "callout") for a in actions) or any(str(a.get("act", "")).lower() == "callout" for a in actions)):
                best_co = next((a for a in actions if str(a.get("act", "")).lower() == "callout"), None)
                if _is_lazy_meta_text(str((best_co or {}).get("text") or explain_txt or "").strip()):
                    real_exp = await _generate_real_screen_explanation(frame_b64, user_text, str(ctx.get("foreground_title", "")))
                    if real_exp:
                        if best_co is not None: best_co["text"] = real_exp
                        else: actions.append({"act": "callout", "x": 520, "y": 360, "title": "屏幕内容讲解", "text": real_exp, "circle": False, "duration_ms": 15000})
                        explain_txt, done, speak_txt = real_exp, True, (speak_txt or real_exp[:22])

            if not done: speak_txt = ""
            clean_actions, drop_reasons = sanitize_actions(actions, ctx.get("uia") or self.win_ctx.get("uia"), user_text)
            if drop_reasons: print(f"[SANITIZE] turn={turn_id} step={step} dropped={len(drop_reasons)} reasons={drop_reasons}", flush=True)
            await self._emit_overlays(clean_actions, explain_txt, speak_txt)
            had_physical = any(str(a.get("act", "")).lower() in _PHYSICAL_KINDS for a in actions)
            exec_actions = [a for a in clean_actions if str(a.get("act", "")).lower() not in ("annotate", "callout")]
            if had_physical and not exec_actions:
                honest = "没找到可靠的输入位置，已停止盲操作，请告诉我关键词"
                print(f"[SANITIZE-ABORT] turn={turn_id} step={step} reasons={drop_reasons} req={user_text!r}", flush=True)
                self.history.append(f"Step {step}: sanitized dropped all physical actions ({'; '.join(drop_reasons)[:100]}) -> stop")
                if turn_id == self.turn_id: await self.speak(turn_id, honest); await self._set_state("listening", honest)
                return

            sensitive = sensitive or contains_sensitive_command(exec_actions)
            spoken = False
            if exec_actions and not self.annotate_only:
                if (self.safety_mode == "strict" or (self.safety_mode == "smart" and sensitive)) and not await self._request_approval(turn_id, exec_actions, sensitive):
                    return
                await self._set_state("acting", (f"[{progress_txt}] " if progress_txt else f"[{step}] ") + " → ".join(action_display_label(a) for a in exec_actions[:3]))
                is_click_only = all(str(a.get("act", "")).lower() == "click" for a in exec_actions)
                cx, cy = _safe_int(exec_actions[0].get("x"), -999), _safe_int(exec_actions[0].get("y"), -999)
                repeat_clicks = (repeat_clicks + 1) if (is_click_only and last_click_pos is not None and abs(cx - last_click_pos[0]) <= 40 and abs(cy - last_click_pos[1]) <= 40) else 0
                last_click_pos = (cx, cy) if is_click_only else None

                t_e0 = time.perf_counter()
                res = await self.execute_batch_on_client(exec_actions, mode=track)
                exec_ms, last_exec_end_ts = (time.perf_counter() - t_e0) * 1000.0, time.perf_counter()
                print(f"[TURN {turn_id}.{step} {track.upper()}] frame={frame_ms:.0f}ms llm={plan_ms:.0f}ms exec={exec_ms:.0f}ms uia={len(ctx.get('uia') or [])} done={done} acts={[action_display_label(a) for a in exec_actions]} req={user_text!r}", flush=True)
                if res.get("image_b64"): self.latest_frame_b64 = res["image_b64"]
                prev_fg = str(self.win_ctx.get("foreground_title", ""))
                if res.get("win_ctx"): self._merge_win_ctx(res["win_ctx"])
                new_fg = str(self.win_ctx.get("foreground_title", ""))
                cur_sig = json.dumps([(a.get("act"), a.get("x"), a.get("y"), a.get("app"), a.get("text")) for a in exec_actions], ensure_ascii=False)
                stuck_hint = f"Repeated action {cur_sig[:60]} did not change window ({new_fg}). Switch strategy!" if (cur_sig == last_action_sig and prev_fg == new_fg) else ""
                last_action_sig = cur_sig

                if res.get("ok"):
                    exec_fail_streak = 0
                    self.history.append(f"Step {step} ({progress_txt or track}): {[action_display_label(a) for a in exec_actions]} -> ok=True fg={new_fg[:24]} ({str(res.get('detail', ''))[:80]})")
                    if is_click_only and repeat_clicks >= 1 and turn_id == self.turn_id:
                        honest = "连续点击同一位置没有进展，已安全停下，请告诉我具体要输入什么"
                        print(f"[LOOP-BREAK] turn={turn_id} step={step} near ({cx},{cy})", flush=True)
                        await self.speak(turn_id, honest); await self._set_state("listening", honest[:50]); return
                else:
                    err_txt = str(res.get("error") or res.get("detail") or "执行失败").strip()
                    self.history.append(f"Step {step}: ok=False error={err_txt[:30]}")
                    print(f"[EXEC-FAILED] turn={turn_id} step={step} ok=False error={err_txt[:30]!r}", flush=True)
                    if turn_id == self.turn_id: await self._set_state("listening", f"这步没做成，已停下：{err_txt[:30]}"[:50])
                    exec_fail_streak += 1
                    if any(k in err_txt for k in _FATAL_EXEC_MARKERS) or exec_fail_streak >= 2: return
                    await asyncio.sleep(0.20); continue
            else:
                print(f"[TURN {turn_id}.{step} {track.upper()}] frame={frame_ms:.0f}ms llm={plan_ms:.0f}ms qa_or_callout uia={len(ctx.get('uia') or [])} req={user_text!r}", flush=True)

            if done or not exec_actions:
                if speak_txt and not spoken: await self.speak(turn_id, speak_txt); spoken = True
                break
            await asyncio.sleep(0.20)
        if turn_id == self.turn_id and not spoken: await self._set_state("listening", "聆听中")

    async def dispatch_utterance(
        self, text: str, asr_ms: float = 0.0, rms_peak: float | None = None, force_direct: bool = False,
        override_frame_b64: str | None = None, aed_tags: list[str] | None = None,
        memory_recent: list[str] | None = None, utt_id: str = "", voiceprint_zone: str = "owner",
    ) -> None:
        clean = (text or "").strip()
        if not clean: return
        if self.pending_approval_ev is not None:
            decision = voice_decision(clean)
            if decision is not None:
                self.pending_approval_ok = decision; self.pending_approval_ev.set()
                await self.send_json({"type": "transcript_final", "text": clean, "asr_ms": round(asr_ms, 1)}); return

        is_acting = self.active_task is not None and not self.active_task.done()
        if is_acting and ((has_early_preempt(clean) and len(clean) <= 8) or any(aw in clean for aw in _ABORT_WORDS)):
            await self.trigger_barge_in("voice_stop"); return

        compact_clean = compact_utterance(clean)
        recently_preempted = self.last_preempt_ts > 0.0 and (time.perf_counter() - self.last_preempt_ts) <= 2.0
        force_addr = False
        if recently_preempted:
            if (has_early_preempt(clean) and len(compact_clean) <= 8) or any(aw in clean for aw in _ABORT_WORDS) or is_noise_utterance(clean): return
            force_addr = True

        in_followup = self.last_addressed_ts > 0 and (time.perf_counter() - self.last_addressed_ts) <= 15.0
        fg_now = str(self.win_ctx.get("foreground_title", ""))
        if not force_direct and not override_frame_b64 and not recently_preempted and self.listen_mode != "always":
            if voiceprint_zone == "stranger": await self._emit_ignored(clean, "陌生声纹拦截", record=False); return
            if rms_peak is not None and (not math.isfinite(rms_peak) or (rms_peak < 0.020 and not in_followup and not is_acting)):
                await self._emit_ignored(clean, "远处低音量旁白", record=False); return

        jev_command = False
        if (self.client_platform == "macos" and self.listen_mode == "smart" and not force_direct and not override_frame_b64
                and not recently_preempted and self.pending_approval_ev is None and voice_decision(clean) is None and compact_clean not in PURE_FILLER_EXACT):
            jres = await self._classify_with_jev(clean, fg_now)
            ji, jp, js = str(jres.get("intent") or "fallback"), float(jres.get("intent_prob") or 0.0), str(jres.get("space") or "")
            print(f"[JEV-GATE] decision={ji} space={js} iprob={jp:.3f} text={clean!r}", flush=True)
            if ji == "stop" and jp >= 0.55:
                if is_acting or self.planning_in_flight: await self.trigger_barge_in("voice_stop")
                await self._send_direct_reply("好的，已停止当前操作"); return
            if ji == "chat" and jp >= 0.5:
                await self._send_direct_reply("抱歉刚才没操作好，请告诉我你想让我搜什么或点哪里" if any(k in clean for k in _COMPLAINT_CHAT_MARKERS) else "我在呢，需要我帮你搜什么或点哪里吗？"); return
            if ji == "command" and jp >= 0.5:
                if not self.annotate_only and self.safety_mode != "strict":
                    steps = [clean] if _is_single_search_goal(clean) else split_compound_steps(clean)
                    if len(steps) >= 2:
                        if first_hit := await self._try_ax_jev_direct_step(steps[0], fg_now, js):
                            print(f"[JEV-GATE] compound_split={steps} first={first_hit[4]}", flush=True)
                            self._launch_compound_pipeline(clean, steps, first_hit, {"asr_ms": asr_ms, "rms_peak": rms_peak, "aed_tags": aed_tags, "memory_recent": memory_recent, "utt_id": utt_id, "voiceprint_zone": voiceprint_zone})
                            return
                    elif hit := await self._try_ax_jev_direct_step(clean, fg_now, js):
                        action, ok_text, acting_caption, fail_prefix, tag = hit
                        print(f"[JEV-GATE] shortcut={tag} action={action} text={clean!r}", flush=True)
                        self._launch_jev_direct_action(clean, action, asr_ms=asr_ms, ok_text=ok_text, acting_caption=acting_caption, fail_prefix=fail_prefix, tag=tag)
                        return
                jev_command = force_addr = True

        if not force_direct and not override_frame_b64 and not recently_preempted and not jev_command:
            dec, reason = fast_addressee_screen(clean, rms_peak=rms_peak, in_followup=in_followup or is_acting, pending_approval=self.pending_approval_ev is not None, is_acting=is_acting, listen_mode=self.listen_mode, voiceprint_zone=voiceprint_zone, in_call=is_in_call_app(fg_now))
            if dec == "ignore": await self._emit_ignored(clean, reason); return
            force_addr = dec == "pass"
        elif force_direct or override_frame_b64:
            force_addr = True

        item = {"text": clean, "asr_ms": asr_ms, "rms_peak": rms_peak, "force_addr": force_addr, "override_frame_b64": override_frame_b64, "aed_tags": aed_tags, "memory_recent": memory_recent, "utt_id": utt_id, "voiceprint_zone": voiceprint_zone}
        if is_acting:
            if not force_direct and self.goal_text and any(clean.startswith(cp) for cp in _CHAIN_PREFIXES):
                self.turn_queue.append(item); await self.send_json({"type": "queued", "text": clean, "queue_len": len(self.turn_queue)})
            elif not force_direct and len(compact_clean) <= 16 and any(m in clean for m in _STEER_MARKERS):
                self.live_steering = (self.live_steering + [clean])[-4:]; await self.send_json({"type": "steering_ack", "text": clean})
            else:
                self._cancel_active_task(); self.live_steering.clear(); self._launch_turn_chain(item)
            return
        self._launch_turn_chain(item)

    def _launch_turn_chain(self, first_item: dict[str, Any]) -> None:
        self._cancel_active_task(); self.turn_id += 1
        my_turn, self.goal_text = self.turn_id, str(first_item.get("text", ""))

        async def _chain() -> None:
            cur: dict[str, Any] | None = first_item
            try:
                while cur is not None and my_turn == self.turn_id and not self.closed:
                    self.goal_text = str(cur["text"])
                    try:
                        if cur["force_addr"]:
                            await self.send_json({"type": "transcript_final", "turn_id": my_turn, "text": cur["text"], "asr_ms": round(cur["asr_ms"], 1)})
                        await self.run_turn(my_turn, cur["text"], cur["force_addr"], cur["rms_peak"], cur["override_frame_b64"], cur["aed_tags"], cur["memory_recent"], cur.get("utt_id", ""), cur.get("voiceprint_zone", "owner"))
                    except asyncio.CancelledError: return
                    except Exception as e: await self._set_state("listening", f"异常: {e}")
                    cur = self.turn_queue.pop(0) if self.turn_queue else None
            finally:
                if my_turn == self.turn_id: self.goal_text = ""

        self.active_task = asyncio.create_task(_chain())

    def apply_config(self, data: dict[str, Any]) -> None:
        if data.get("safety_mode") in ("smart", "strict", "auto"): self.safety_mode = data["safety_mode"]
        if data.get("listen_mode") in ("smart", "wake", "always"): self.listen_mode = data["listen_mode"]
        if "annotate_only" in data: self.annotate_only = bool(data["annotate_only"])
        if data.get("tts_engine") in ("client_sapi", "local", "edge"): self.tts_engine = data["tts_engine"]
        if "voice_key" in data: self.voice_key = str(data["voice_key"])
        if data.get("platform") in ("macos", "windows"): self.client_platform = data["platform"]


@app.websocket("/ws/skydive-native")
async def ws_skydive_native(ws: WebSocket):
    if not _token_valid(ws.query_params.get("token", "")): await ws.close(code=4401); return
    sid = ws.query_params.get("session", "") or uuid.uuid4().hex[:12]
    await ws.accept()
    sess = NativeSkydiveSession(ws)
    _native_sessions[sid] = sess
    await sess.send_json({"type": "ready", "session": sid, "asr_model": "Edge SenseVoice-Small int8 + CAM++ Voiceprint", "local_tts": False, "safety_mode": sess.safety_mode, "tts_engine": sess.tts_engine, "video_transport": "QwenDive Binary Keyframe + UIA Tree"})
    try:
        while True:
            msg = await ws.receive()
            if msg.get("type") == "websocket.disconnect": break
            if (raw_b := msg.get("bytes")):
                if raw_b[0] == 0x01 and len(raw_b) > 8: sess.apply_binary_keyframe(raw_b[1:])
                continue
            if not (txt := msg.get("text")): continue
            try: data = json.loads(txt)
            except Exception: continue
            mt = data.get("type", "")
            if mt == "win_ctx" and data.get("win_ctx"): sess._merge_win_ctx(data["win_ctx"])
            elif mt == "frame":
                if data.get("image_b64"): sess.latest_frame_b64, sess.canvas_ts = data["image_b64"], time.perf_counter()
                if data.get("win_ctx"): sess._merge_win_ctx(data["win_ctx"])
                sess._notify_frame_arrived()
            elif mt == "exec_result" and (fut := sess.pending_exec.pop(data.get("req_id", ""), None)) is not None and not fut.done():
                fut.set_result(data)
            elif mt == "tts_state": sess.tts_playing = bool(data.get("playing", False))
            elif mt == "local_partial" and (pt := str(data.get("text", "")).strip()): await sess.handle_partial_utterance(pt)
            elif mt == "local_transcript":
                if data.get("win_ctx"): sess._merge_win_ctx(data["win_ctx"])
                if (ut := str(data.get("text", "")).strip()):
                    print(f"[EDGE-ASR] {data.get('asr_ms', 0)}ms vp={data.get('voiceprint_zone')}({data.get('voiceprint_score')}) aed={data.get('aed_tags')} text={ut!r}", flush=True)
                    await sess.dispatch_utterance(ut, float(data.get("asr_ms", 0.0)), data.get("rms_peak"), False, data.get("draw_overlay_b64"), data.get("aed_tags"), data.get("memory_recent"), str(data.get("utt_id", "")), str(data.get("voiceprint_zone", "owner")))
            elif mt == "text_input" and (ti := str(data.get("text", "")).strip()): await sess.dispatch_utterance(ti, force_direct=True)
            elif mt == "manual_barge_in": await sess.trigger_barge_in("user_esc")
            elif mt == "approval_decision" and sess.pending_approval_ev is not None:
                sess.pending_approval_ok = data.get("approved") is True; sess.pending_approval_ev.set()
            elif mt == "config": sess.apply_config(data)
    except WebSocketDisconnect:
        pass
    finally:
        sess.closed = True
        if _native_sessions.get(sid) is sess: _native_sessions.pop(sid, None)
        sess._cancel_active_task()


@app.get("/")
async def root_info(): return JSONResponse({"status": "ok", "service": "QwenDive-Gateway", "version": "5.1.0", "health": "/api/health"})
