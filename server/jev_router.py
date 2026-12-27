"""Jev CPU decision-model router and pure action/search safety helpers.

Uses the local GGUF C++ scorer (jev-score-v2) via jev_style_decision_gguf.py on CPU only
(no PyTorch / transformers / GPU). Scoring runs in a worker thread behind a threading.Lock
with an async timeout so the gateway event loop never blocks and degrades cleanly to L2.
"""
from __future__ import annotations

import asyncio
import importlib.util
import math
import os
import re
import threading
import time
from pathlib import Path
from typing import Any
from urllib.parse import quote

JEV_MODEL_DIR = os.environ.get("QWENDIVE_JEV_MODEL_DIR", "/home/zcl/.local/share/decision-models/jev-gguf")
JEV_BINARY = os.environ.get("QWENDIVE_JEV_BINARY", f"{JEV_MODEL_DIR}/build/jev-score-v2")

CAT_OPTS = ("操作指令", "停止或退下", "闲聊或抱怨")
# Contrastive descriptions verified on real Jev Q4_K_M CPU scoring (top-1 on 10-case suite).
SPACE_OPTS = {
    "URL直达搜索": "直接打开搜索结果页网址，不在页面里点框打字；一般的“搜xxx”都用这个",
    "页内输入框输入": "点击当前网页里的输入框打字回车；仅当用户明确说“这个搜索框/输入框/某站搜索框”时用",
    "快捷键或打开应用": "打开应用、切换窗口或按快捷键，不是搜索",
    "视觉模型逐步点击": "在屏幕上逐步点击按钮、菜单或滚动",
}
INTENT_QUESTION = "这句话属于哪类？"
SPACE_QUESTION = "选择执行空间"

_INTENT_MAP = {"操作指令": "command", "停止或退下": "stop", "闲聊或抱怨": "chat"}
_SPACE_MAP = {
    "URL直达搜索": "direct_url",
    "页内输入框输入": "page_input",
    "快捷键或打开应用": "app_hotkey",
    "视觉模型逐步点击": "vision",
}

_SITE_PATTERN = r"(?:哔哩哔哩|bilibili|b站|百度|谷歌|google)"
_SITE_RE = re.compile(_SITE_PATTERN, re.I)
_SITE_PREFIX_RE = re.compile(r"^(?:在|用)?" + _SITE_PATTERN + r"(?:里面|里|上面|上)?", re.I)
_LEADING_POLITE_RE = re.compile(r"^(?:帮我|给我|请你|请|麻烦你|麻烦|帮忙|劳驾|我要|我想|替我)")
_LEADING_ZAI_RE = re.compile(r"^在(?=里面|里|上面|上|搜|查|找)", re.I)
_LEADING_LOC_RE = re.compile(r"^(?:里面|里|上面|上)(?=搜|查|找)")
_LEADING_VERB_RE = re.compile(r"^(?:搜索一下|搜一下|搜一搜|查找一下|搜索|查一下|查找|搜个|查查|找一下|找找|搜)")
_LEADING_QUANT_RE = re.compile(r"^(?:几个|一些|一点|有没有|那个|这个|相关的|相关|的)")
_TRAILING_PARTICLE_RE = re.compile(r"[吧呢啊呀嘛~～\s，。！？、,.!?;；：:]+$")
_EDGE_CHARS = " \t\r\n，。！？、,.!?;；：:~～\"'“”‘’"

# Whitelist of well-known apps for zero-VLM open_app shortcut (values are Swift AppMapping alias keys).
_NEGATED_OPEN_RE = re.compile(r"(?:不要|别|不用|无需)(?:再)?(?:打开|启动)")
# BLACKLIST (not whitelist): block dangerous system/destructive actions and non-app generic/filler targets only.
_APP_TARGET_BLACKLIST_WORDS = (
    "关机", "重启", "注销", "锁屏", "睡眠模式", "格式化", "删除", "清空", "卸载", "重置密码", "密码",
    "sudo ", "rm -", "mkfs", "dd ", "钥匙串密码",
    "什么", "这个", "那个", "一下", "东西",
)
_APP_GENERIC_ONLY = {"网站", "网页", "软件", "应用", "程序", "文件", "功能", "设置一下", "桌面", "窗口"}
_APP_SITE_ONLY_NAMES = {"哔哩哔哩", "b站", "bilibili", "百度", "baidu", "知乎", "微博", "淘宝", "抖音", "youtube"}


def match_direct_open_app(text: str) -> str | None:
    """Openly extract any named app target after 打开/启动, filtered ONLY by a safety/generic blacklist.

    App alias resolution is delegated to the client's native AppMapping (handles Chinese/English/bundle names).
    """
    t = (text or "").strip()
    if not t or ("打开" not in t and "启动" not in t):
        return None
    if _NEGATED_OPEN_RE.search(t):
        return None
    idx = max(t.rfind("打开"), t.rfind("启动"))
    if idx < 0:
        return None
    cand = t[idx + 2 :].strip(" ，。！？、,.!?;；：:哈吧呀呢啊啦嘛~～\"'“”‘’")
    for _ in range(4):
        prev = cand
        for pre in ("我的", "给我", "帮我", "一下", "那个", "这个"):
            if cand.startswith(pre) and len(cand) - len(pre) >= 1:
                cand = cand[len(pre) :]
        cand = cand.strip(" ，。！？、,.!?;；：:哈吧呀呢啊啦嘛~～")
        if cand == prev:
            break
    if len(cand) < 2 or len(cand) > 24:
        return None
    cl = cand.lower()
    if cl in _APP_GENERIC_ONLY or cand in _APP_GENERIC_ONLY or cl in _APP_SITE_ONLY_NAMES:
        return None
    if any(b in cand for b in _APP_TARGET_BLACKLIST_WORDS if not b.isascii()):
        return None
    if any(b in cl for b in _APP_TARGET_BLACKLIST_WORDS if b.isascii()):
        return None
    if any(v in cand for v in ("搜", "输入", "查一下", "查找", "回复", "发给")):
        return None
    return cand


def infer_command_space(text: str, fg: str = "") -> str:
    """Deterministic execution-space inference from text (no extra VLM/Jev scoring pass)."""
    if is_explicit_page_box_request(text):
        return "page_input"
    if any(k in (text or "") for k in SEARCH_HINT_WORDS):
        return "direct_url"
    if match_direct_open_app(text) is not None:
        return "app_hotkey"
    return "vision"

EXPLICIT_PAGE_BOX_PHRASES = (
    "这个搜索框", "搜索框里", "搜索框里面", "这个输入框", "输入框里", "输入框里面",
    "页面上这个框", "页面里这个框", "页内搜索框", "页面上的搜索框", "页面里的搜索框",
    "网页里的搜索框", "用这个搜索框", "用搜索框", "这个框", "搜索框搜",
)

COMPLAINT_TEXT_MARKERS = ("你在干什么", "你没成功", "你没有成功")
SEARCH_HINT_WORDS = ("搜", "查一下", "查找")
# Explicit other-site targets must be handled on their real page by the planner, not hijacked to B站/百度.
_UNSUPPORTED_SITE_RE = re.compile(
    r"(?:github|gitlab|知乎|zhihu|淘宝|taobao|天猫|tmall|京东|豆瓣|douban|小红书|xiaohongshu|youtube|youtu\.be)",
    re.I,
)
_RESIDUAL_VERB_RE = re.compile(r"(?:搜一下|搜索|搜一搜|查一下|查找一下|查找)")
_NON_KEYWORD_RE = {"打开", "开一下", "开", "进入", "进", "搜", "查"}


def _is_num(v: Any) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)


def is_page_input_control(el: Any) -> bool:
    """True for an in-page input/combo control, excluding browser address bar / top y<75 bar."""
    if not isinstance(el, dict):
        return False
    t = str(el.get("t") or "").strip().lower()
    if t not in ("input", "combo", "combobox", "edit", "textbox") and "input" not in t:
        return False
    n = str(el.get("n") or "")
    if "地址栏" in n or "address" in n.lower():
        return False
    y = el.get("y")
    if _is_num(y) and y < 75:
        return False
    return True


def has_page_input(uia: Any) -> bool:
    return isinstance(uia, list) and bool(uia) and any(is_page_input_control(e) for e in uia)


def extract_search_keyword(text: str) -> str:
    """Extract clean search keywords without shell words (site names, verbs, politeness)."""
    s = (text or "").strip(_EDGE_CHARS)
    if not s:
        return ""
    for _ in range(16):
        prev = s
        s = s.strip(_EDGE_CHARS)
        s = re.sub(r"有没有", "", s)
        s = _LEADING_POLITE_RE.sub("", s)
        s = _SITE_PREFIX_RE.sub("", s)
        s = _LEADING_ZAI_RE.sub("", s)
        s = _SITE_RE.sub("", s)
        s = s.strip(_EDGE_CHARS)
        s = _LEADING_LOC_RE.sub("", s)
        s = _LEADING_VERB_RE.sub("", s)
        s = _LEADING_QUANT_RE.sub("", s)
        s = _TRAILING_PARTICLE_RE.sub("", s)
        s = re.sub(r"\s+", " ", s).strip()
        s = s.strip(" 的，。！？、,.!?")
        if s == prev:
            break
    return s.strip()


def build_search_url(text: str, fg: str = "") -> str | None:
    """Build a search result URL for Baidu / Google / Bilibili (default Bilibili or fg hint)."""
    t, tl = (text or ""), (text or "").lower()
    if _UNSUPPORTED_SITE_RE.search(t):
        return None
    kw = extract_search_keyword(t)
    if not kw or kw in _NON_KEYWORD_RE or _RESIDUAL_VERB_RE.search(kw):
        return None
    f, fl = (fg or ""), (fg or "").lower()

    def _site_of(s_orig: str, s_low: str) -> str:
        if "百度" in s_orig or "baidu" in s_low:
            return "baidu"
        if "谷歌" in s_orig or "google" in s_low:
            return "google"
        if "哔哩哔哩" in s_orig or "b站" in s_low or "bilibili" in s_low:
            return "bilibili"
        return ""

    # For foreground window title (e.g. "Google Chrome | 哔哩哔哩"), match site on title part after '|'
    # so the browser name "Google Chrome" never gets mistaken for google.com search.
    f_title = (fg or "").split("|", 1)[-1]
    ftl = f_title.lower()
    fg_site = ""
    if "百度" in f_title or "baidu" in ftl:
        fg_site = "baidu"
    elif "哔哩哔哩" in f_title or "b站" in ftl or "bilibili" in ftl:
        fg_site = "bilibili"
    elif "谷歌" in f_title or "google.com" in ftl:
        fg_site = "google"
    site = _site_of(t, tl) or fg_site or "bilibili"
    q = quote(kw, safe="")
    if site == "baidu":
        return f"https://www.baidu.com/s?wd={q}"
    if site == "google":
        return f"https://www.google.com/search?q={q}"
    return f"https://search.bilibili.com/all?keyword={q}"


def is_explicit_page_box_request(text: str) -> bool:
    t = (text or "").strip()
    if not t:
        return False
    return any(p in t for p in EXPLICIT_PAGE_BOX_PHRASES)


def sanitize_actions(actions: Any, uia: Any, user_text: str) -> tuple[list[dict], list[str]]:
    """Pure action safety filter. Returns (kept_actions, drop_reasons) without mutating inputs."""
    kept: list[dict] = []
    reasons: list[str] = []
    if not isinstance(actions, list):
        return kept, reasons
    uia_list = uia if isinstance(uia, list) else []
    inpage_input = has_page_input(uia_list)
    utext = user_text or ""
    wants_web_search = any(k in utext for k in SEARCH_HINT_WORDS)

    for idx, item in enumerate(actions):
        if not isinstance(item, dict):
            reasons.append(f"第{idx}项非字典动作已丢弃")
            continue
        act = str(item.get("act") or "").strip().lower()
        if act == "type":
            txt = item.get("text")
            if not isinstance(txt, str) or not txt.strip():
                reasons.append("type 缺少非空 text 字符串，已丢弃")
                continue
            x, y = item.get("x"), item.get("y")
            has_x, has_y = _is_num(x), _is_num(y)
            if has_x != has_y:
                reasons.append("type 坐标只给了一个轴（不完整），已丢弃")
                continue
            if has_x and not (0 <= x <= 1000 and 0 <= y <= 1000):
                reasons.append("type 坐标超出 0..1000 归一化范围，已丢弃防误点")
                continue
            if not has_x:
                # No coords: only allow typing into ALREADY focused input (click_first=False or right after a click).
                # Client ActionPerformer always polls AX focused element and refuses keystrokes unless it is a text input.
                prev_is_click = bool(kept) and str(kept[-1].get("act", "")).lower() == "click"
                if item.get("click_first") is not False and not prev_is_click:
                    reasons.append("type 无坐标且非接续点击（防未聚焦盲打 clear/enter），已丢弃")
                    continue
            if any(m in txt and m in utext for m in COMPLAINT_TEXT_MARKERS):
                reasons.append("type 文本包含用户抱怨原话（防把抱怨打进输入框），已丢弃")
                continue
            if has_x and uia_list and inpage_input and y < 75 and wants_web_search and item.get("click_first") is not False:
                reasons.append("type 目标 y<75 落在顶部地址栏/书签栏且页内已有输入框，已丢弃盲打")
                continue
            kept.append(dict(item))
        elif act in ("click", "double_click", "right_click"):
            x, y = item.get("x"), item.get("y")
            if not (_is_num(x) and _is_num(y) and 0 <= x <= 1000 and 0 <= y <= 1000):
                reasons.append(f"{act} 缺少 0..1000 合法 x,y 坐标，已丢弃防盲点屏幕中心")
                continue
            kept.append(dict(item))
        elif act == "hotkey":
            keys = item.get("keys")
            if not isinstance(keys, list) or not keys:
                reasons.append("hotkey 的 keys 必须是非空列表，已丢弃")
                continue
            ks = [str(k).strip().lower() for k in keys if str(k).strip()]
            if not ks:
                reasons.append("hotkey 的 keys 无有效按键，已丢弃")
                continue
            if "w" in ks and any(m in ks for m in ("cmd", "ctrl", "command", "control")) and "关" not in utext:
                reasons.append("hotkey 含 cmd/ctrl+w 关闭组合键但用户未要求关闭，已丢弃")
                continue
            kept.append(dict(item))
        else:
            kept.append(dict(item))
    # Never execute half of an input plan: if any type action was dropped, cancel companion clicks too
    # (prevents "只点不打字" blind clicking on QQ/screen after the type step got sanitized).
    planned_types = sum(1 for a in actions if isinstance(a, dict) and str(a.get("act") or "").strip().lower() == "type")
    kept_types = sum(1 for a in kept if str(a.get("act") or "").lower() == "type")
    if planned_types > 0 and kept_types < planned_types:
        reasons.append("部分输入动作被安全丢弃，已取消整组配套点击/按键以防只点不打字")
        return [], reasons
    return kept, reasons


def action_display_label(a: dict) -> str:
    """Readable Chinese label for captions when the planner omits label."""
    if not isinstance(a, dict):
        return "操作"
    lbl = str(a.get("label") or "").strip()
    if lbl:
        return lbl[:40]
    act = str(a.get("act") or "").lower()
    if act == "type":
        t = str(a.get("text") or "").strip()[:6]
        return f"输入 {t}" if t else "输入"
    if act == "hotkey":
        ks = a.get("keys") if isinstance(a.get("keys"), list) else []
        return ("快捷键 " + "+".join(str(k) for k in ks[:3])) if ks else "快捷键"
    defaults = {
        "click": "点击", "double_click": "双击", "right_click": "右键",
        "open_app": "打开应用或网页", "focus_window": "切换窗口", "scroll": "滚动页面",
        "wait": "等待加载", "annotate": "标记", "callout": "讲解",
    }
    return defaults.get(act, act or "操作")


def _fallback_result() -> dict[str, Any]:
    return {"intent": "fallback", "intent_prob": 0.0, "space": "", "space_prob": 0.0}


class JevRouter:
    """Lazy resident CPU Jev decision model wrapper (thread-safe, non-blocking async classify)."""

    def __init__(
        self,
        model_dir: str = JEV_MODEL_DIR,
        quant: str = "Q4_K_M",
        binary: str = JEV_BINARY,
        threads: int = 8,
        timeout_s: float = 2.5,
        model: Any = None,
        make_question_fn: Any = None,
    ) -> None:
        self.model_dir = model_dir
        self.quant = quant
        self.binary = binary
        self.threads = threads
        self.timeout_s = timeout_s
        self._lock = threading.Lock()
        self._model = model
        self._make_question = make_question_fn
        self._permanent_unavailable = False
        self.cat_opts = list(CAT_OPTS)
        self.space_opts = dict(SPACE_OPTS)

    def _ensure_loaded(self) -> None:
        """Load runtime + GGUF subprocess once. Caller must hold self._lock."""
        if self._model is not None and self._make_question is not None:
            return
        if self._permanent_unavailable:
            raise RuntimeError("Jev model unavailable on this host")
        model_dir = Path(self.model_dir)
        py_path = model_dir / "jev_style_decision_gguf.py"
        gguf_path = model_dir / f"Jev-Style-2B-Decision-v4-{self.quant}.gguf"
        tok_path = model_dir / "tokenizer" / "tokenizer.json"
        if not (py_path.is_file() and gguf_path.is_file() and tok_path.is_file() and Path(self.binary).is_file()):
            self._permanent_unavailable = True
            raise FileNotFoundError(f"Jev files missing under {model_dir}")
        t0 = time.perf_counter()
        spec = importlib.util.spec_from_file_location("_qwendive_jev_style_decision_gguf", str(py_path))
        if spec is None or spec.loader is None:
            self._permanent_unavailable = True
            raise ImportError(f"cannot load spec for {py_path}")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        mdl = mod.JevStyleDecisionGGUF(
            model_dir=self.model_dir,
            quant=self.quant,
            binary=self.binary,
            n_gpu_layers=0,
            threads=self.threads,
        )
        self._model = mdl
        self._make_question = mod.make_question
        print(f"[JEV] loaded CPU model in {(time.perf_counter() - t0) * 1000:.0f}ms", flush=True)

    def warmup(self) -> bool:
        try:
            with self._lock:
                self._ensure_loaded()
            return True
        except Exception as e:
            print(f"[JEV] warmup skipped/failed: {type(e).__name__}: {e}", flush=True)
            return False

    def _score_sync(self, text: str, fg: str) -> list[dict[str, Any]]:
        state = f"当前窗口：{(fg or '')[:40]}；用户刚对助手说：「{text}」"
        with self._lock:
            self._ensure_loaded()
            # Single-question intent scoring halves CPU latency (~1.05s -> ~0.5s); space is inferred deterministically.
            qs = [
                self._make_question(INTENT_QUESTION, options=self.cat_opts, qtype="choice"),
            ]
            try:
                return self._model.score_many(state=state, questions=qs)
            except RuntimeError:
                if self._model is not None:
                    try:
                        self._model.close()
                    except Exception:
                        pass
                self._model = None
                raise

    async def classify(self, text: str, fg: str = "") -> dict[str, Any]:
        clean = (text or "").strip()
        if not clean:
            return _fallback_result()
        try:
            raw = await asyncio.wait_for(
                asyncio.to_thread(self._score_sync, clean, fg or ""),
                timeout=self.timeout_s,
            )
        except Exception as e:
            print(f"[JEV] classify fallback: {type(e).__name__}: {e}", flush=True)
            return _fallback_result()

        try:
            r_intent = raw[0] if isinstance(raw, (list, tuple)) and len(raw) >= 1 else {}
            r_space = raw[1] if isinstance(raw, (list, tuple)) and len(raw) >= 2 else {}
            ans_i = str((r_intent or {}).get("answer") or "")
            iprob = float((r_intent or {}).get("top_probability") or 0.0)
            intent = _INTENT_MAP.get(ans_i, "fallback")
            if intent == "fallback":
                return _fallback_result()
            if intent == "command":
                space = infer_command_space(clean)
                sprob = iprob
            else:
                space, sprob = "", 0.0
            return {
                "intent": intent,
                "intent_prob": iprob,
                "space": space,
                "space_prob": sprob,
            }
        except Exception as e:
            print(f"[JEV] parse fallback: {type(e).__name__}: {e}", flush=True)
            return _fallback_result()

    def close(self) -> None:
        with self._lock:
            mdl, self._model = self._model, None
        if mdl is not None:
            try:
                mdl.close()
            except Exception:
                pass


_DEFAULT_ROUTER: JevRouter | None = None
_DEFAULT_ROUTER_LOCK = threading.Lock()


def jev_enabled_by_env() -> bool:
    return os.environ.get("QWENDIVE_JEV", "1").strip().lower() not in ("0", "false", "off", "no")


def get_jev_router() -> JevRouter | None:
    if not jev_enabled_by_env():
        return None
    global _DEFAULT_ROUTER
    if _DEFAULT_ROUTER is None:
        with _DEFAULT_ROUTER_LOCK:
            if _DEFAULT_ROUTER is None:
                _DEFAULT_ROUTER = JevRouter()
    return _DEFAULT_ROUTER


def close_jev_router() -> None:
    global _DEFAULT_ROUTER
    with _DEFAULT_ROUTER_LOCK:
        r = _DEFAULT_ROUTER
        _DEFAULT_ROUTER = None
    if r is not None:
        r.close()
