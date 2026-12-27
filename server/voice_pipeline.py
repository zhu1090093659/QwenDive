"""Low-latency addressee gating, call-app detection, hallucination filter, and TTS text helpers."""
from __future__ import annotations

import math, re

EARLY_PREEMPT_PATTERNS = ("停一下", "停下来", "暂停", "立刻停", "别动", "别点", "先停", "等一下", "停止", "取消", "停", "stop", "pause", "wait", "cancel", "halt", "abort")
HALLUCINATION_PHRASES = ("谢谢观看", "感谢观看", "请订阅", "字幕由", "字幕提供", "以下是中文", "谢谢大家", "thank you for watching", "subtitles by", "mbc", "amara.org")
WAKE_WORDS = ("qwendive", "qwen dive", "千跃", "问跃", "天问", "skydive", "sky dive", "小云", "助手", "小助手", "电脑助手", "人工智能", "ai助手", "hey qwendive", "hey skydive")
PURE_FILLER_EXACT = frozenset({
    "嗯", "嗯嗯", "哦", "哦哦", "啊", "啊啊", "呃", "额", "唉", "哎", "哎呀", "哇", "哈", "哈哈", "哈哈哈", "嘿", "喂", "卧槽", "我去",
    "好吧", "好的", "行", "行吧", "对", "对对", "对对对", "是", "是的", "不是", "没事", "没关系", "算了", "知道", "知道了", "明白",
    "了解了", "可以", "拜拜", "再见", "晚安", "ok", "okay", "yeah", "yes", "no", "hmm", "uh", "um", "oh", "ah", "wow", "haha",
})
BYSTANDER_PATTERNS = ("喂你好", "请问哪位", "你先忙", "回头联系", "一会儿见", "等会儿见", "去吃饭", "中午吃啥", "晚上吃啥", "拿外卖", "下楼拿", "过来一下", "你过来看", "你觉得呢", "你说的对", "笑死我了", "真搞笑")
DIRECT_INTENT_HINTS = (
    "我让你", "让你", "帮我", "给我", "麻烦你", "请你", "你给我", "你把", "你帮", "你这", "你开", "搜索", "搜一下", "搜个", "重搜", "查一下",
    "打开", "关掉", "关闭", "点一下", "点击", "双击", "右键", "写上", "写一个", "改成", "改一下", "换成", "重新", "删除", "复制", "粘贴",
    "保存", "放大", "缩小", "滑到", "滚动", "往上", "往下", "回到", "切换", "截图", "解释", "看看", "屏幕上", "圈出来", "后台", "已忽略",
    "不是这个", "开错了", "搜错了", "打错了", "点错了",
)
FRAGMENT_ACTION_SIGNALS = (
    "打开", "帮我", "给我", "搜", "点", "回到", "返回", "播放", "关闭", "关掉", "讲", "解释", "看", "停", "确认", "取消", "执行", "输入",
    "写", "滚", "截图", "查", "找", "开", "关", "切", "换", "删", "下载", "复制", "粘贴", "保存", "发送", "回复", "暂停", "继续", "刷新",
    "放大", "缩小", "下一", "上一", "安装", "登录", "分享", "收藏", "关注", "点赞", "为什么", "怎么", "什么", "吗", "呢", "好", "行", "对", "是", "不", "别", "要", "能",
)
FRAGMENT_NOUN_HINTS = (
    "浏览器", "电脑", "手机", "窗口", "页面", "网页", "应用", "软件", "程序", "视频", "音乐", "文件", "文档", "图片", "照片", "屏幕",
    "桌面", "图标", "按钮", "链接", "网址", "网站", "首页", "输入框", "搜索框", "键盘", "鼠标", "耳机", "麦克风", "摄像头", "chrome", "safari", "edge", "app",
)
FRAGMENT_POSSESSIVE_PREFIXES = ("我的", "这个", "那个", "他的", "她的")

_PUNCT_TRANS = str.maketrans("", "", " \t\r\n，。！？、,.!?;；：:~…\"'‘’“”()（）")
_NON_WORD_RE, _REPEAT_RE = re.compile(r"[\W_]+"), re.compile(r"(.)\1{4,}")
_WAKE_RE = re.compile("|".join(re.escape(w) for w in WAKE_WORDS), re.I)
_PREEMPT_RE = re.compile("|".join(re.escape(p) for p in EARLY_PREEMPT_PATTERNS), re.I)
_BYSTANDER_RE = re.compile("|".join(re.escape(p) for p in BYSTANDER_PATTERNS))
_DIRECT_RE = re.compile("|".join(re.escape(h) for h in DIRECT_INTENT_HINTS))
_NEGATED_DIRECT_RE = re.compile(r"(?:不要|先别|别|不用|无需)[^，。！？]{0,4}(?:打开|启动|搜|点|关|删|查|写|改|换|切)")
_HALLUC_RE = re.compile("|".join(re.escape(h) for h in HALLUCINATION_PHRASES), re.I)
_CALL_APP_RE = re.compile(r"腾讯会议|飞书会议|飞书|钉钉|语音通话|视频通话|wechat\s*call|google\s*meet|\b(?:zoom|teams|discord|tencentmeeting|wemeet|wemeetapp|feishu|facetime|dingtalk|webex|meet)\b", re.I)
_BENIGN_FRAG_RE = re.compile(r"开关|好看|热点|重点|特点|一点|正好|刚好|开会|好看的")
_FRAG_ACTION_RE = re.compile("|".join(re.escape(s) for s in FRAGMENT_ACTION_SIGNALS))
_FRAG_NOUN_RE = re.compile("|".join(re.escape(n) for n in FRAGMENT_NOUN_HINTS))
_CLAUSE_RE = re.compile(r"([。！？；!?\n]|，(?=.{6,})|,(?=.{12,}))")
_CODEBLOCK_RE, _INLINE_CODE_RE, _MD_STRIP_RE, _WS_RE = re.compile(r"```.*?```", re.S), re.compile(r"`([^`]+)`"), re.compile(r"[*#_~>|+\[\]]"), re.compile(r"\s+")
_OWNER_FOLLOWUP_ZONES = frozenset({"owner", "learning", "uncalibrated", "disabled", "short"})


def has_wake_word(text: str) -> bool: return bool(text and _WAKE_RE.search(text))
def is_in_call_app(fg_title: str) -> bool: return bool(fg_title and _CALL_APP_RE.search(fg_title))
def has_early_preempt(text: str) -> bool: return bool(text and _PREEMPT_RE.search(text))


def fast_addressee_screen(
    text: str, rms_peak: float | None = None, in_followup: bool = False, pending_approval: bool = False,
    is_acting: bool = False, listen_mode: str = "smart", voiceprint_zone: str = "owner", in_call: bool = False,
) -> tuple[str, str]:
    """Zero-latency Layer 1+2 addressee gate returning ('pass'|'llm_judge'|'ignore', reason)."""
    raw = (text or "").strip()
    cleaned = raw.translate(_PUNCT_TRANS).lower()
    if not cleaned: return "ignore", "空语音"
    if pending_approval: return "pass", "安全确认回复"
    if is_acting and len(cleaned) <= 6 and _PREEMPT_RE.search(raw): return "pass", "执行中急停指令"
    if listen_mode == "always": return "pass", "自由全听模式"
    if voiceprint_zone == "stranger": return "ignore", "陌生声纹拦截"
    if _WAKE_RE.search(raw): return "pass", "唤醒词直呼"
    if listen_mode == "wake":
        return (("ignore", "语气词") if cleaned in PURE_FILLER_EXACT else ("pass", "唤醒后连续对话")) if in_followup else ("ignore", "未含唤醒词")
    if cleaned in PURE_FILLER_EXACT: return "ignore", "语气词/附和"
    if rms_peak is not None:
        if not math.isfinite(rms_peak): return "ignore", "异常音量读数"
        if rms_peak < 0.020 and not in_followup: return "ignore", f"远处低音量旁白(rms={rms_peak:.3f})"
    if _BYSTANDER_RE.search(cleaned): return "ignore", "日常他人对话"
    if not in_call:
        if not _NEGATED_DIRECT_RE.search(cleaned) and _DIRECT_RE.search(cleaned): return "pass", "明确指令/纠错"
        if voiceprint_zone == "uncertain": return "ignore", "声纹不确定非明确指令"
        if in_followup and voiceprint_zone in _OWNER_FOLLOWUP_ZONES: return "pass", "连续对话追问/纠错"
    elif voiceprint_zone == "uncertain":
        return "ignore", "通话中声纹不确定"
    if not in_call and not in_followup and len(cleaned) <= 7 and not _FRAG_ACTION_RE.search(_BENIGN_FRAG_RE.sub("", cleaned)):
        if cleaned.startswith(FRAGMENT_POSSESSIVE_PREFIXES) or _FRAG_NOUN_RE.search(cleaned):
            return "ignore", "非追问短名词碎片"
    return "llm_judge", "多模态上下文判定"


def is_hallucination(text: str) -> bool:
    t = (text or "").strip()
    cleaned = _NON_WORD_RE.sub("", t)
    if not cleaned or _REPEAT_RE.search(cleaned): return True
    if len(cleaned) >= 4 and len(set(cleaned)) <= 1: return True
    if cleaned.isdigit() and len(cleaned) >= 5 and len(set(cleaned)) <= 2: return True
    return bool(_HALLUC_RE.search(t))


def split_clauses_streaming(buffer: str) -> tuple[list[str], str]:
    clauses, pos = [], 0
    for m in _CLAUSE_RE.finditer(buffer):
        piece, pos = buffer[pos : m.end()].strip(), m.end()
        if piece and _NON_WORD_RE.sub("", piece):
            clauses.append(piece)
    return clauses, buffer[pos:]


def clean_for_tts(text: str) -> str:
    return _WS_RE.sub(" ", _MD_STRIP_RE.sub(" ", _INLINE_CODE_RE.sub(r"\1", _CODEBLOCK_RE.sub("", text or "")))).strip()
