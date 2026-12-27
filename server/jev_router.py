"""Jev CPU decision-model router and pure action/search safety helpers."""
from __future__ import annotations

import asyncio, importlib.util, math, os, re, threading
from pathlib import Path
from typing import Any
from urllib.parse import quote

JEV_MODEL_DIR = os.environ.get("QWENDIVE_JEV_MODEL_DIR", "/home/zcl/.local/share/decision-models/jev-gguf")
JEV_BINARY = os.environ.get("QWENDIVE_JEV_BINARY", f"{JEV_MODEL_DIR}/build/jev-score-v2")
CAT_OPTS = ("操作指令", "停止或退下", "闲聊或抱怨")
INTENT_QUESTION = "这句话属于哪类？"
_INTENT_MAP = {"操作指令": "command", "停止或退下": "stop", "闲聊或抱怨": "chat"}
EXPLICIT_PAGE_BOX_PHRASES = (
    "这个搜索框", "搜索框里", "搜索框里面", "这个输入框", "输入框里", "输入框里面", "页面上这个框", "页面里这个框",
    "页内搜索框", "页面上的搜索框", "页面里的搜索框", "网页里的搜索框", "用这个搜索框", "用搜索框", "这个框", "搜索框搜",
)
COMPLAINT_TEXT_MARKERS = ("你在干什么", "你没成功", "你没有成功")
SEARCH_HINT_WORDS = ("搜", "查一下", "查找")

_SHELL_SITE_RE = re.compile(
    r"^(?:(?:帮我|给我|请你|请|麻烦你|麻烦|帮忙|劳驾|我要|我想|替我|在|用|到|去|上)|(?:哔哩哔哩|bilibili|b站|百度|谷歌|google)(?:里面|里|上面|上)?|(?:里面|里|上面|上)|[，。！？、\s])*",
    re.I,
)
_SEARCH_VERB_RE = re.compile(r"(?:搜索一下|搜一下|搜一搜|查找一下|搜索|查一下|查找|搜个|查查|找一下|找找|搜)")
_LEADING_QUANT_RE = re.compile(r"^(?:几个|一些|一点|有没有(?!那么|这样|一首|一天|可能)|那个|这个|相关的|相关|的)+")
_TRAILING_PARTICLE_RE = re.compile(r"[吧呢啊呀嘛~～\s，。！？、,.!?;；：:]+$")
_EDGE_CHARS = " \t\r\n，。！？、,.!?;；：:~～\"'“”‘’"
_WS_RE = re.compile(r"\s+")
_NEGATED_OPEN_RE = re.compile(r"(?:不要|别|不用|无需)[^，。！？]{0,4}(?:打开|启动)")
_COMPOUND_OPEN_RE = re.compile(r"然后|接着|并且|顺便|再打开|再启动")
_OPEN_VERB_RE = re.compile(r"打开|启动")
_OPEN_PREFIX_RE = re.compile(r"^(?:我的|给我|帮我|一下|那个|这个)+")
_APP_BLACKLIST_CN_RE = re.compile(r"关机|重启|注销|锁屏|睡眠模式|格式化|删除|清空|卸载|重置密码|密码|钥匙串密码|什么|这个|那个|一下|东西|搜|输入|查一下|查找|回复|发给")
_APP_BLACKLIST_ASCII_RE = re.compile(r"\b(?:sudo|rm|mkfs|dd)\b", re.I)
_APP_GENERIC = frozenset({"网站", "网页", "软件", "应用", "程序", "文件", "功能", "设置一下", "桌面", "窗口", "哔哩哔哩", "b站", "bilibili", "百度", "baidu", "知乎", "微博", "淘宝", "抖音", "youtube"})
_EXPLICIT_BOX_RE = re.compile("|".join(re.escape(p) for p in EXPLICIT_PAGE_BOX_PHRASES))
_UNSUPPORTED_SITE_RE = re.compile(r"(?:github|gitlab|知乎|zhihu|淘宝|taobao|天猫|tmall|京东|豆瓣|douban|小红书|xiaohongshu|youtube|youtu\.be)", re.I)
_RESIDUAL_VERB_RE = re.compile(r"(?:搜一下|搜索|搜一搜|查一下|查找一下|查找)")
_NON_KEYWORD_SET = frozenset({"打开", "开一下", "开", "进入", "进", "搜", "查"})
_CLOSE_INTENT_RE = re.compile(r"关闭|关掉|关了|关标签|关窗口|关一下|close")
_QUIT_INTENT_RE = re.compile(r"退出|彻底关|关闭应用|关闭软件|quit")
_MOD_KEYS = frozenset({"cmd", "ctrl", "command", "control"})
_INPUT_TYPES = frozenset({"input", "combo", "combobox", "edit", "textbox"})
_CLICKABLE_UIA_TYPES = frozenset({"btn", "button", "link", "tab", "menu", "menuitem", "item", "chk", "checkbox", "radio", "ui"})
_UIA_FORBID_UTT_RE = re.compile(r"不要|别|不用|无需|没点到|没成功|不对|错了|干什么|失败|然后|接着|并且|顺便|再点|再看|再搜|搜|查一下|查找|输入|写|打字|帮我回复|回复一下|回消息|回他|回她|关闭|关掉|退出|删除|清空|卸载|滚动|滑动|往下|往上|放大|缩小|第一个|第二个|第三个|最后一个|左边|右边|上面|下面|并")
_NEEDS_VLM_RE = re.compile(r"不要|别|不用|无需|没点到|没成功|不对|错了|干什么|失败|帮我回复|回复一下|回消息|回他|回她|评论|写一段|写个|帮我写|填表|讲解|解释|总结|介绍|啥意思|什么意思|讲一下|说说这个|分析|对比|后台|查日志|跑测试|回想|分钟前|刚才那个|然后|接着|并且|顺便|再点|再看|再搜|关闭|关掉|退出|删除|清空|卸载|滚动|滑动|往下|往上|第一个|第二个|第三个|最后一个|左边|右边|上面|下面|并")
_UIA_CLICK_VERB_RE = re.compile(r"^(?:帮我|给我|请你|请|麻烦你|麻烦|帮忙|把|[，。！？、\s])*(?:点击一下|点一下|点击|点开|点进|点|看一下|看一看|看看|查看一下|查看|切到|切换到|选择|打开一下|打开)(.+)$")
_FOCUS_WIN_VERB_RE = re.compile(r"^(?:帮我|给我|请你|请|麻烦你|麻烦|帮忙|[，。！？、\s])*(?:切换到|切到|切回|回到|转到|返回到|返回)(.+)$")
_EXPLICIT_TYPE_RE = re.compile(r"(?:输入|打字|打上|填上|填入|写上)\s*[:：]?\s*(.+)$")
_UIA_BODY_LEAD_RE = re.compile(r"^(?:一下|我的|这个|那个|页面里|页面上|里面|里|上面|上|的)+")
_UIA_SITE_LEAD_RE = re.compile(r"^(?:(?:哔哩哔哩|bilibili|b站|谷歌|google|百度|baidu|微信|qq)(?:里面|里|上面|上)?的?)+", re.I)
_COMPOUND_SPLIT_RE = re.compile(r"(?:\s*[，,。、；;]\s*)?(?:然后再|然后再|然后|接着再|接着|并且再|并且|顺便再|顺便|之后再|之后|随后|再帮我|再给我|再把|再(?=打开|启动|切|回|点|看|查|搜|输|写|发|播|滚|选)|并(?=打开|启动|切|回|点|看|查|搜|输|写|发|播|滚|选))")
_STEP_LEAD_RE = re.compile(r"^(?:首先|先帮我|先给我|先|请先|麻烦先|[，,。、\s])+")
_UIA_BODY_TAIL_RE = re.compile(r"(?:查看一下|查看|看一下|看一看|看看|一下|吧|呢|啊|呀|哈|嘛|啦|[，。！？、,.!?;；：:\s])+$")
_UIA_NORM_RE = re.compile(r"[\s，。！？、,.!?;；：:~～\"'“”‘’()（）\[\]【】·\-_/]+")
_UIA_BADGE_TAIL_RE = re.compile(r"(?:\d+\+?|new|hot)$", re.I)
_UIA_UNSAFE_BTN_RE = re.compile(r"地址栏|address|关闭|删除|清空|卸载|退出|注销|关机|重启|发送|提交|支付|付款|购买|下单|转账|确认支付|quit|close|delete|remove|pay|submit|send", re.I)
_UIA_GENERIC_TARGETS = frozenset({"按钮", "图标", "链接", "页面", "网页", "窗口", "菜单", "列表", "内容", "东西", "选项", "标签", "这个", "那个", "什么", "一下", "这里", "那里"})
_APP_ALIAS_CANON = {"谷歌浏览器": "google chrome", "chrome": "google chrome", "微信": "wechat", "备忘录": "notes", "访达": "finder", "终端": "terminal", "计算器": "calculator", "预览": "preview", "文本编辑": "textedit", "记事本": "textedit", "系统设置": "system settings", "设置": "system settings", "邮件": "mail", "飞书": "feishu"}
_UIA_SELECT_NONE = "都不匹配"
_UIA_SELECT_Q = "用户是否明确要点击下列某个界面控件？如果用户要打字/回复消息/总结讲解或找不到匹配控件，选「都不匹配」。"
_SITE_BAIDU_RE, _SITE_GOOGLE_RE, _SITE_BILI_RE = re.compile(r"百度|baidu", re.I), re.compile(r"谷歌|google", re.I), re.compile(r"哔哩哔哩|b站|bilibili", re.I)
_SEARCH_URLS = {"baidu": "https://www.baidu.com/s?wd={}", "google": "https://www.google.com/search?q={}", "bilibili": "https://search.bilibili.com/all?keyword={}"}
_ACT_LABELS = {"click": "点击", "double_click": "双击", "right_click": "右键", "open_app": "打开应用或网页", "focus_window": "切换窗口", "scroll": "滚动页面", "wait": "等待加载", "annotate": "标记", "callout": "讲解"}


def _is_num(v: Any) -> bool: return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)
def is_explicit_page_box_request(text: str) -> bool: return bool(text and _EXPLICIT_BOX_RE.search(text))


def match_direct_open_app(text: str) -> str | None:
    t = (text or "").strip()
    if not t or ("打开" not in t and "启动" not in t) or _NEGATED_OPEN_RE.search(t) or _COMPOUND_OPEN_RE.search(t) or len(_OPEN_VERB_RE.findall(t)) >= 2:
        return None
    idx = max(t.rfind("打开"), t.rfind("启动"))
    cand = _OPEN_PREFIX_RE.sub("", t[idx + 2 :].strip(" ，。！？、,.!?;；：:哈吧呀呢啊啦嘛~～\"'“”‘’")).strip(" ，。！？、,.!?;；：:哈吧呀呢啊啦嘛~～")
    cl = cand.lower()
    if not (2 <= len(cand) <= 24) or cl in _APP_GENERIC or _APP_BLACKLIST_CN_RE.search(cand) or _APP_BLACKLIST_ASCII_RE.search(cl):
        return None
    return cand


def needs_vlm_for_utterance(text: str) -> bool:
    t = (text or "").strip()
    return not t or len(t) > 36 or bool(_NEEDS_VLM_RE.search(t))


def safe_uia_click_candidates(uia: Any) -> list[tuple[str, str, str, str, int, int]]:
    """Extract deduplicated safe clickable non-input UIA controls: (type, norm, base, label, x, y)."""
    if not isinstance(uia, list) or not uia: return []
    out: list[tuple[str, str, str, str, int, int]] = []
    for e in uia:
        if not isinstance(e, dict): continue
        t_raw = str(e.get("t") or "").strip()
        if t_raw.lower() not in _CLICKABLE_UIA_TYPES: continue
        x, y, rn = e.get("x"), e.get("y"), str(e.get("n") or "").strip()
        if not (rn and _is_num(x) and _is_num(y) and 0 <= x <= 1000 and 40 <= y <= 1000) or _UIA_UNSAFE_BTN_RE.search(rn): continue
        if nn := _UIA_NORM_RE.sub("", rn).lower():
            out.append((t_raw, nn, _UIA_BADGE_TAIL_RE.sub("", nn) or nn, rn[:16], int(round(x)), int(round(y))))
    return out


def match_direct_focus_window(text: str, open_windows: Any) -> str | None:
    """Zero-VLM window switch when utterance targets an already-open window in WINS."""
    t = (text or "").strip()
    if not t or len(t) > 28 or not isinstance(open_windows, list) or not open_windows or _UIA_FORBID_UTT_RE.search(t) or not (m := _FOCUS_WIN_VERB_RE.match(t)):
        return None
    raw = _UIA_BODY_LEAD_RE.sub("", _UIA_BODY_TAIL_RE.sub("", m.group(1).strip(_EDGE_CHARS)).strip(_EDGE_CHARS)).strip(_EDGE_CHARS)
    q = _UIA_NORM_RE.sub("", raw).lower()
    if not (2 <= len(q) <= 18) or q in _UIA_GENERIC_TARGETS: return None
    needles = {q, _APP_ALIAS_CANON.get(q, q)}
    hits: list[str] = []
    for w in open_windows:
        if not isinstance(w, str) or not w.strip(): continue
        app = w.split("|", 1)[0].strip()
        app_l, full_l = app.lower(), w.lower()
        if any(n and (app_l == n or n in app_l or n in full_l) for n in needles) and app not in hits:
            hits.append(app)
    return hits[0] if len(hits) == 1 else None


def match_direct_uia_type(text: str, uia: Any) -> dict[str, Any] | None:
    """Zero-VLM atomic page-box type when user explicitly supplies search/input text and one unique page input exists."""
    t = (text or "").strip()
    if not t or len(t) > 48 or not isinstance(uia, list) or not uia or any(m in t for m in COMPLAINT_TEXT_MARKERS) or _NEGATED_OPEN_RE.search(t) or _COMPOUND_OPEN_RE.search(t):
        return None
    inputs: list[tuple[int, int, str]] = []
    for e in uia:
        if is_page_input_control(e) and _is_num(e.get("x")) and _is_num(e.get("y")) and 0 <= e["x"] <= 1000 and 75 <= e["y"] <= 1000:
            x, y = int(round(e["x"])), int(round(e["y"]))
            if not any(abs(x - ix) <= 25 and abs(y - iy) <= 25 for ix, iy, _ in inputs):
                inputs.append((x, y, str(e.get("n") or "输入框")[:14]))
    if len(inputs) != 1: return None
    x, y, box_name = inputs[0]
    kw = ""
    if is_explicit_page_box_request(t):
        no_box = _EXPLICIT_BOX_RE.sub("", t)
        if _SEARCH_VERB_RE.search(no_box):
            kw = extract_search_keyword(no_box)
            if not kw or kw in _NON_KEYWORD_SET or _RESIDUAL_VERB_RE.search(kw): return None
        elif mt := _EXPLICIT_TYPE_RE.search(no_box):
            kw = mt.group(1).strip(_EDGE_CHARS)
            if not (1 <= len(kw) <= 40) or any(m in kw for m in COMPLAINT_TEXT_MARKERS): return None
        else:
            return None
    else:
        return None
    return {"act": "type", "x": x, "y": y, "text": kw, "clear": True, "press_enter": True, "click_first": True, "label": f"输入 {kw[:6]}", "box_name": box_name}


def split_compound_steps(text: str) -> list[str]:
    """Split multi-step commands into <=4 clean ordered sub-steps for AX/Jev reuse without splitting inside search keywords."""
    t = (text or "").strip(_EDGE_CHARS)
    if not t or len(t) > 96 or _NEGATED_OPEN_RE.search(t): return [t] if t else []
    parts = [_STEP_LEAD_RE.sub("", p.strip(_EDGE_CHARS)).strip(_EDGE_CHARS) for p in _COMPOUND_SPLIT_RE.split(t)]
    parts = [p for p in parts if len(p) >= 2]
    return parts[:4] if 2 <= len(parts) <= 4 else [t]


def match_direct_uia_click(text: str, uia: Any) -> dict[str, Any] | None:
    """Zero-VLM direct click when a clean single-target utterance uniquely matches one safe UIA control."""
    t = (text or "").strip()
    if not t or len(t) > 32 or not isinstance(uia, list) or not uia or _UIA_FORBID_UTT_RE.search(t):
        return None
    controls = safe_uia_click_candidates(uia)
    if not controls: return None
    def _pick(hits: list[tuple[str, str, str, str, int, int]]) -> dict[str, Any] | None:
        uniq: list[tuple[str, str, str, str, int, int]] = []
        for h in hits:
            if not any(abs(h[4] - u[4]) <= 25 and abs(h[5] - u[5]) <= 25 for u in uniq): uniq.append(h)
        if len(uniq) != 1: return None
        _, _, _, rn, x, y = uniq[0]
        return {"act": "click", "x": x, "y": y, "label": f"点击{rn}", "matched_name": rn}
    m = _UIA_CLICK_VERB_RE.match(t)
    if not m:
        bare = _UIA_NORM_RE.sub("", _UIA_BODY_TAIL_RE.sub("", t)).lower()
        if 2 <= len(bare) <= 16 and bare not in _UIA_GENERIC_TARGETS and bare not in _APP_GENERIC:
            if hits := [c for c in controls if c[1] == bare or c[2] == bare]: return _pick(hits)
        return None
    raw_body = _UIA_BODY_TAIL_RE.sub("", m.group(1).strip(_EDGE_CHARS)).strip(_EDGE_CHARS)
    lead_stripped = _UIA_BODY_LEAD_RE.sub("", raw_body).strip(_EDGE_CHARS)
    site_stripped = _UIA_BODY_LEAD_RE.sub("", _UIA_SITE_LEAD_RE.sub("", lead_stripped).strip(_EDGE_CHARS)).strip(_EDGE_CHARS)
    queries = list(dict.fromkeys(
        q for cand in (raw_body, lead_stripped, site_stripped)
        if 2 <= len(q := _UIA_NORM_RE.sub("", cand).lower()) <= 18 and q not in _UIA_GENERIC_TARGETS and q not in _APP_GENERIC
    ))
    if not queries: return None
    for pred in (lambda q, c: c[1] == q or c[2] == q, lambda q, c: q in c[2] and len(q) * 2 >= len(c[2])):
        for q in queries:
            if hits := [c for c in controls if pred(q, c)]: return _pick(hits)
    return None


def infer_command_space(text: str, fg: str = "") -> str:
    if is_explicit_page_box_request(text): return "page_input"
    if any(k in (text or "") for k in SEARCH_HINT_WORDS): return "direct_url"
    return "app_hotkey" if match_direct_open_app(text) is not None else "vision"


def is_page_input_control(el: Any) -> bool:
    if not isinstance(el, dict): return False
    t = str(el.get("t") or "").strip().lower()
    if t not in _INPUT_TYPES and "input" not in t: return False
    n, y = str(el.get("n") or ""), el.get("y")
    return "地址栏" not in n and "address" not in n.lower() and not (_is_num(y) and y < 75)


def has_page_input(uia: Any) -> bool: return isinstance(uia, list) and any(is_page_input_control(e) for e in uia)


def extract_search_keyword(text: str) -> str:
    s = (text or "").strip(_EDGE_CHARS)
    if not s: return ""
    m_shell = _SHELL_SITE_RE.match(s)
    rest = s[m_shell.end() :] if m_shell else s
    mv = _SEARCH_VERB_RE.match(rest) or _SEARCH_VERB_RE.search(rest)
    kw = rest[mv.end() :] if (mv and (mv.start() == 0 or not _SHELL_SITE_RE.sub("", rest[: mv.start()]).strip(_EDGE_CHARS))) else rest
    kw = _TRAILING_PARTICLE_RE.sub("", _LEADING_QUANT_RE.sub("", kw.strip(_EDGE_CHARS)))
    return _WS_RE.sub(" ", kw).strip(" 的，。！？、,.!?")


def build_search_url(text: str, fg: str = "") -> str | None:
    t = text or ""
    if _UNSUPPORTED_SITE_RE.search(t) or not _SEARCH_VERB_RE.search(t): return None
    kw = extract_search_keyword(t)
    if not kw or kw in _NON_KEYWORD_SET or _RESIDUAL_VERB_RE.search(kw): return None
    mv = _SEARCH_VERB_RE.search(t)
    shell, f_title = (t[: mv.start()] if mv else t), (fg or "").split("|", 1)[-1]
    site = (
        "baidu" if _SITE_BAIDU_RE.search(shell) else "google" if _SITE_GOOGLE_RE.search(shell) else "bilibili" if _SITE_BILI_RE.search(shell)
        else "baidu" if _SITE_BAIDU_RE.search(f_title) else "bilibili" if _SITE_BILI_RE.search(f_title)
        else "google" if ("谷歌" in f_title or "google.com" in f_title.lower()) else "bilibili"
    )
    return _SEARCH_URLS[site].format(quote(kw, safe=""))


def sanitize_actions(actions: Any, uia: Any, user_text: str) -> tuple[list[dict], list[str]]:
    kept: list[dict] = []
    reasons: list[str] = []
    if not isinstance(actions, list): return kept, reasons
    uia_list = uia if isinstance(uia, list) else []
    inpage_input, utext = has_page_input(uia_list), user_text or ""
    wants_search = any(k in utext for k in SEARCH_HINT_WORDS)
    planned_types = kept_types = 0
    for idx, item in enumerate(actions):
        if not isinstance(item, dict):
            reasons.append(f"第{idx}项非字典动作已丢弃"); continue
        act = str(item.get("act") or "").strip().lower()
        if act == "type":
            planned_types += 1
            txt, x, y = item.get("text"), item.get("x"), item.get("y")
            hx, hy = _is_num(x), _is_num(y)
            if not isinstance(txt, str) or not txt.strip(): reasons.append("type 缺少非空 text 字符串，已丢弃"); continue
            if hx != hy or (hx and not (0 <= x <= 1000 and 0 <= y <= 1000)): reasons.append("type 坐标非法或不完整，已丢弃"); continue
            if not hx and item.get("click_first") is not False and not (kept and str(kept[-1].get("act", "")).lower() == "click"): reasons.append("type 无坐标且非接续点击，已丢弃"); continue
            if any(m in txt and m in utext for m in COMPLAINT_TEXT_MARKERS): reasons.append("type 文本包含用户抱怨原话，已丢弃"); continue
            if hx and uia_list and inpage_input and y < 75 and wants_search and item.get("click_first") is not False: reasons.append("type 目标 y<75 落在顶部地址栏且页内已有输入框，已丢弃"); continue
            kept_types += 1; kept.append(dict(item))
        elif act in ("click", "double_click", "right_click"):
            x, y = item.get("x"), item.get("y")
            if not (_is_num(x) and _is_num(y) and 0 <= x <= 1000 and 0 <= y <= 1000): reasons.append(f"{act} 缺少 0..1000 合法坐标，已丢弃"); continue
            kept.append(dict(item))
        elif act == "hotkey":
            ks = [str(k).strip().lower() for k in item.get("keys") if str(k).strip()] if isinstance(item.get("keys"), list) else []
            has_mod = any(m in _MOD_KEYS for m in ks)
            if not ks: reasons.append("hotkey keys 无效，已丢弃"); continue
            if has_mod and "w" in ks and not _CLOSE_INTENT_RE.search(utext): reasons.append("hotkey cmd/ctrl+w 未请求关闭，已丢弃"); continue
            if has_mod and "q" in ks and not _QUIT_INTENT_RE.search(utext): reasons.append("hotkey cmd/ctrl+q 未请求退出，已丢弃"); continue
            kept.append(dict(item))
        else:
            kept.append(dict(item))
    if planned_types > 0 and kept_types < planned_types:
        reasons.append("部分输入动作被安全丢弃，已取消整组配套点击/按键")
        return [], reasons
    return kept, reasons


def action_display_label(a: dict) -> str:
    if not isinstance(a, dict): return "操作"
    lbl = str(a.get("label") or "").strip()
    if lbl: return lbl[:40]
    act = str(a.get("act") or "").lower()
    if act == "type":
        t = str(a.get("text") or "").strip()[:6]
        return f"输入 {t}" if t else "输入"
    if act == "hotkey":
        ks = a.get("keys") if isinstance(a.get("keys"), list) else []
        return ("快捷键 " + "+".join(str(k) for k in ks[:3])) if ks else "快捷键"
    return _ACT_LABELS.get(act, act or "操作")


def _fallback_result() -> dict[str, Any]: return {"intent": "fallback", "intent_prob": 0.0, "space": "", "space_prob": 0.0}


class JevRouter:
    """Lazy resident CPU Jev decision model wrapper (thread-safe, non-blocking async classify)."""

    def __init__(self, model_dir: str = JEV_MODEL_DIR, quant: str = "Q4_K_M", binary: str = JEV_BINARY,
                 threads: int = 8, timeout_s: float = 2.5, model: Any = None, make_question_fn: Any = None) -> None:
        self.model_dir, self.quant, self.binary, self.threads, self.timeout_s = model_dir, quant, binary, threads, timeout_s
        self._lock, self._model, self._make_question, self._permanent_unavailable = threading.Lock(), model, make_question_fn, False
        self.cat_opts = list(CAT_OPTS)

    def _ensure_loaded(self) -> None:
        if self._model is not None and self._make_question is not None: return
        if self._permanent_unavailable: raise RuntimeError("Jev model unavailable on this host")
        mdir = Path(self.model_dir)
        py_path, gguf_path, tok_path = mdir / "jev_style_decision_gguf.py", mdir / f"Jev-Style-2B-Decision-v4-{self.quant}.gguf", mdir / "tokenizer" / "tokenizer.json"
        if not (py_path.is_file() and gguf_path.is_file() and tok_path.is_file() and Path(self.binary).is_file()):
            self._permanent_unavailable = True; raise FileNotFoundError(f"Jev files missing under {mdir}")
        spec = importlib.util.spec_from_file_location("_qwendive_jev_style_decision_gguf", str(py_path))
        if spec is None or spec.loader is None:
            self._permanent_unavailable = True; raise ImportError(f"cannot load spec for {py_path}")
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
        self._model = mod.JevStyleDecisionGGUF(model_dir=self.model_dir, quant=self.quant, binary=self.binary, n_gpu_layers=0, threads=self.threads)
        self._make_question = mod.make_question

    def warmup(self) -> bool:
        try:
            with self._lock: self._ensure_loaded()
            return True
        except Exception:
            return False

    def _score_sync(self, text: str, fg: str) -> list[dict[str, Any]]:
        state = f"当前窗口：{(fg or '')[:40]}；用户刚对助手说：「{text}」"
        with self._lock:
            self._ensure_loaded()
            try:
                return self._model.score_many(state=state, questions=[self._make_question(INTENT_QUESTION, options=self.cat_opts, qtype="choice")])
            except RuntimeError:
                if self._model is not None:
                    try: self._model.close()
                    except Exception: pass
                self._model = None; raise

    async def classify(self, text: str, fg: str = "") -> dict[str, Any]:
        clean = (text or "").strip()
        if not clean: return _fallback_result()
        try:
            raw = await asyncio.wait_for(asyncio.to_thread(self._score_sync, clean, fg or ""), timeout=self.timeout_s)
            r0 = raw[0] if isinstance(raw, (list, tuple)) and raw else {}
            intent = _INTENT_MAP.get(str((r0 or {}).get("answer") or ""), "fallback")
            if intent == "fallback": return _fallback_result()
            iprob = float((r0 or {}).get("top_probability") or 0.0)
            space = infer_command_space(clean, fg) if intent == "command" else ""
            return {"intent": intent, "intent_prob": iprob, "space": space, "space_prob": iprob if space else 0.0}
        except Exception:
            return _fallback_result()

    def _select_uia_sync(self, text: str, fg: str, options: list[str]) -> list[dict[str, Any]]:
        state = f"当前窗口：{(fg or '')[:40]}；用户对助手说：「{text}」；当前界面可见按钮/链接见选项。"
        with self._lock:
            self._ensure_loaded()
            return self._model.score_many(state=state, questions=[self._make_question(_UIA_SELECT_Q, options=options, qtype="choice")])

    async def select_uia_control(self, text: str, uia: Any, fg: str = "", min_prob: float = 0.65) -> dict[str, Any] | None:
        """Jev-2B CPU semantic selector over top-8 safe UIA controls (~0.7s vs ~5-7s VLM)."""
        clean = (text or "").strip()
        if needs_vlm_for_utterance(clean) or any(k in clean for k in SEARCH_HINT_WORDS): return None
        controls = safe_uia_click_candidates(uia)
        if not controls: return None
        qchars = set(_UIA_NORM_RE.sub("", clean).lower())
        ranked = sorted(controls, key=lambda c: (-len(qchars & set(c[2])), c[5], c[4]))
        chosen: list[tuple[str, str, str, str, int, int]] = []
        opt_map: dict[str, tuple[str, int, int]] = {}
        for c in ranked:
            if len(chosen) >= 8: break
            if any(abs(c[4] - u[4]) <= 25 and abs(c[5] - u[5]) <= 25 for u in chosen): continue
            key = f"{c[0]}:{c[3]}"
            if key in opt_map: continue
            chosen.append(c); opt_map[key] = (c[3], c[4], c[5])
        if not opt_map: return None
        options = list(opt_map.keys()) + [_UIA_SELECT_NONE]
        try:
            raw = await asyncio.wait_for(asyncio.to_thread(self._select_uia_sync, clean, fg or "", options), timeout=self.timeout_s)
            r0 = raw[0] if isinstance(raw, (list, tuple)) and raw else {}
            ans, prob = str((r0 or {}).get("answer") or ""), float((r0 or {}).get("top_probability") or 0.0)
            if ans == _UIA_SELECT_NONE or prob < min_prob or ans not in opt_map: return None
            rn, x, y = opt_map[ans]
            return {"act": "click", "x": x, "y": y, "label": f"点击{rn}", "matched_name": rn, "prob": prob}
        except Exception:
            return None

    def close(self) -> None:
        with self._lock: mdl, self._model = self._model, None
        if mdl is not None:
            try: mdl.close()
            except Exception: pass


_DEFAULT_ROUTER: JevRouter | None = None
_DEFAULT_ROUTER_LOCK = threading.Lock()

def jev_enabled_by_env() -> bool: return os.environ.get("QWENDIVE_JEV", "1").strip().lower() not in ("0", "false", "off", "no")

def get_jev_router() -> JevRouter | None:
    global _DEFAULT_ROUTER
    if not jev_enabled_by_env(): return None
    if _DEFAULT_ROUTER is None:
        with _DEFAULT_ROUTER_LOCK:
            if _DEFAULT_ROUTER is None: _DEFAULT_ROUTER = JevRouter()
    return _DEFAULT_ROUTER

def close_jev_router() -> None:
    global _DEFAULT_ROUTER
    with _DEFAULT_ROUTER_LOCK: r, _DEFAULT_ROUTER = _DEFAULT_ROUTER, None
    if r is not None: r.close()
