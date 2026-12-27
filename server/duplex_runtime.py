"""Full-duplex helpers: zero-copy O(N) JSON extractor, partial classifier, and Strata slot gate."""
from __future__ import annotations

import asyncio, json, re, time
from typing import Callable

STOP_WORDS = ("停一下", "暂停", "立刻停", "别动", "别点", "停止", "停下", "取消", "算了")
PREEMPT_SIGNALS = ("不是", "别", "不要", "换", "改成", "搜", "搜索", "打开", "点", "回到", "别说了", "等等")
_PUNCT_TRANS = str.maketrans("", "", " \t\r\n，。！？、,.!?;；：:~…\"'‘’“”()（）[]【】-—_")
_ALNUM_CJK_RE = re.compile(r"[a-z0-9\u4e00-\u9fff]")
_STOP_RE = re.compile("|".join(STOP_WORDS))
_PREEMPT_RE = re.compile("|".join(PREEMPT_SIGNALS))
_PURE_NOISE = frozenset({"嗯", "嗯嗯", "哦", "哦哦", "啊", "啊啊", "呃", "额", "哎", "唉"})
_DELIM_RE = re.compile(r'["{}\[\]]')
_STR_END_RE = re.compile(r'["\\]')


def compact_utterance(text: str) -> str:
    return (text or "").translate(_PUNCT_TRANS).lower()


def is_noise_utterance(text: str) -> bool:
    c = compact_utterance(text)
    return len(c) < 2 or not _ALNUM_CJK_RE.search(c) or c in _PURE_NOISE


def is_partial_of_goal(partial_compact: str, goal_text: str) -> bool:
    g = compact_utterance(goal_text)
    return bool(partial_compact and g) and (g.startswith(partial_compact) or (len(partial_compact) >= 4 and partial_compact in g))


def classify_partial(
    text: str, *, is_active: bool, planning_in_flight: bool, goal_text: str = "",
    is_speaking: bool = False, early_preempt_fn: Callable[[str], bool] | None = None,
) -> str:
    """Pure local partial-ASR gate returning 'ignore', 'stop', or 'preempt'."""
    raw = (text or "").strip()
    c = compact_utterance(raw)
    if len(c) < 2 or not _ALNUM_CJK_RE.search(c) or c in _PURE_NOISE:
        return "ignore"
    same = is_partial_of_goal(c, goal_text)
    if (is_active or is_speaking) and (_STOP_RE.search(c) or (early_preempt_fn is not None and len(c) <= 8 and early_preempt_fn(raw))):
        return "ignore" if (is_active and same) else "stop"
    if is_active and planning_in_flight and not same and len(c) >= 4 and _PREEMPT_RE.search(c):
        return "preempt"
    return "ignore"


class IncrementalJSONObjectExtractor:
    """Chunk-invariant O(N) extractor scanning each incoming delta in-place."""

    def __init__(self, max_chars: int = 32768) -> None:
        self.max_chars, self.done, self.failed, self.result = max_chars, False, False, None
        self._seen, self._parts, self._stack, self._in_str, self._esc = 0, [], [], False, False

    def _scan(self, text: str) -> str | None:
        pos, n = 0, len(text)
        while pos < n:
            if not self._stack:
                idx = text.find("{", pos)
                if idx < 0:
                    return None
                self._parts, self._stack, self._in_str, self._esc = [], ["}"], False, False
                seg_start, pos = idx, idx + 1
            else:
                seg_start = pos
            while pos < n and self._stack:
                if self._in_str:
                    if self._esc:
                        self._esc, pos = False, pos + 1
                        continue
                    m = _STR_END_RE.search(text, pos)
                    if m is None:
                        pos = n
                        break
                    pos = m.start()
                    if text[pos] == "\\":
                        self._esc = True
                    else:
                        self._in_str = False
                    pos += 1
                    continue
                m = _DELIM_RE.search(text, pos)
                if m is None:
                    pos = n
                    break
                pos = m.start()
                ch, pos = text[pos], pos + 1
                if ch == '"':
                    self._in_str = True
                elif ch == "{":
                    self._stack.append("}")
                elif ch == "[":
                    self._stack.append("]")
                elif self._stack[-1] != ch:
                    self._parts.append(text[seg_start:pos])
                    bad = "".join(self._parts)
                    self._parts.clear(); self._stack.clear(); self._in_str = self._esc = False
                    return self._scan(bad[1:] + text[pos:])
                else:
                    self._stack.pop()
                    if not self._stack:
                        self._parts.append(text[seg_start:pos])
                        cand = "".join(self._parts)
                        self._parts.clear()
                        try:
                            obj = json.loads(cand)
                        except Exception:
                            obj = None
                        if isinstance(obj, dict):
                            self.result, self.done = cand, True
                            return cand
                        return self._scan(cand[1:] + text[pos:])
            if self._stack:
                self._parts.append(text[seg_start:pos])
        return None

    def feed(self, delta_text: str) -> str | None:
        if self.done or self.failed or not delta_text:
            return None
        self._seen += len(delta_text)
        if self._seen > self.max_chars:
            self.failed = True
            return None
        return self._scan(delta_text)

    def finish(self) -> str | None:
        if self.done:
            return self.result
        self.failed = True
        return None


class StrataSlotGate:
    """Serialize post-cancel cooldown so new requests wait out Strata's 0.5s EOF cancel window."""

    def __init__(self, cooldown_s: float = 0.55) -> None:
        self.cooldown_s, self._lock, self._last_cancel_mono = cooldown_s, asyncio.Lock(), None

    def note_cancel(self) -> None:
        now = time.perf_counter()
        self._last_cancel_mono = now if self._last_cancel_mono is None else max(self._last_cancel_mono, now)

    async def wait_turn(self) -> float:
        async with self._lock:
            if self._last_cancel_mono is None:
                return 0.0
            rem = self.cooldown_s - (time.perf_counter() - self._last_cancel_mono)
            if rem > 0.0:
                await asyncio.sleep(rem)
                return rem
            return 0.0
