"""Full-duplex helpers: incremental JSON extraction, partial intent rules, and Strata slot gate.

Pure-Python and side-effect-light so gateway.py stays readable and unit tests need no GPU/network.
"""
from __future__ import annotations

import asyncio
import re
import time
from typing import Callable

# Explicit emergency-stop phrases matched on punctuation-stripped text.
STOP_WORDS = ("停一下", "暂停", "立刻停", "别动", "别点", "停止", "停下", "取消", "算了")

# Correction / new-intent signals that justify cancelling an in-flight LLM plan.
PREEMPT_SIGNALS = ("不是", "别", "不要", "换", "改成", "搜", "搜索", "打开", "点", "回到", "别说了", "等等")

_PUNCT_RE = re.compile(r"[\s，。！？、,.!?;；：:~…\"'‘’“”()（）\[\]【】\-—_]+")
_ALNUM_CJK_RE = re.compile(r"[a-z0-9\u4e00-\u9fff]")
_PURE_NOISE = {"嗯", "嗯嗯", "哦", "哦哦", "啊", "啊啊", "呃", "额", "哎", "唉"}


def compact_utterance(text: str) -> str:
    """Strip whitespace/punctuation and lowercase for robust partial matching."""
    return _PUNCT_RE.sub("", (text or "")).lower()


def is_noise_utterance(text: str) -> bool:
    """True for pure punctuation, single-char noise, or trivial fillers."""
    raw = (text or "").strip().lower().strip("。！？.!? ")
    compact = compact_utterance(text)
    if not compact or len(compact) < 2:
        return True
    if not _ALNUM_CJK_RE.search(compact):
        return True
    return compact in _PURE_NOISE or raw in _PURE_NOISE


def is_partial_of_goal(partial_compact: str, goal_text: str) -> bool:
    """True when partial is a prefix of (or highly contained in) the active goal utterance."""
    g = compact_utterance(goal_text)
    if not partial_compact or not g:
        return False
    if g.startswith(partial_compact):
        return True
    return len(partial_compact) >= 4 and partial_compact in g


def classify_partial(
    text: str,
    *,
    is_active: bool,
    planning_in_flight: bool,
    goal_text: str = "",
    is_speaking: bool = False,
    early_preempt_fn: Callable[[str], bool] | None = None,
) -> str:
    """Pure local partial-ASR gate: returns `"ignore"`, `"stop"`, or `"preempt"`.

    Never calls an LLM. `stop` only when a turn is active or TTS is speaking;
    `preempt` only during in-flight LLM planning and never for the active goal's own prefix.
    """
    raw = (text or "").strip()
    compact = compact_utterance(raw)
    if len(compact) < 2 or is_noise_utterance(raw):
        return "ignore"

    same_as_goal = is_partial_of_goal(compact, goal_text)
    stop_hit = any(w in compact for w in STOP_WORDS) or (
        early_preempt_fn is not None and early_preempt_fn(raw) and len(compact) <= 8
    )
    if stop_hit and (is_active or is_speaking):
        if is_active and same_as_goal:
            return "ignore"
        return "stop"

    if is_active and planning_in_flight and not same_as_goal:
        if len(compact) >= 4 and any(sig in compact for sig in PREEMPT_SIGNALS):
            return "preempt"
    return "ignore"


class IncrementalJSONObjectExtractor:
    """Incrementally extract the first balanced top-level JSON object from streamed text.

    Skips string literals (including `\\"` escapes) and ignores markdown fences or prose
    before the first `{` and after the matching `}`. `feed()` returns the JSON substring
    the moment outer depth returns to 0 and sets `done=True`.
    """

    def __init__(self, max_chars: int = 32768) -> None:
        self.max_chars = max_chars
        self.done = False
        self.failed = False
        self.result: str | None = None
        self._buf = ""
        self._pos = 0
        self._started = False
        self._start_idx = -1
        self._depth = 0
        self._in_str = False
        self._esc = False

    def feed(self, delta_text: str) -> str | None:
        if self.done or self.failed:
            return None
        if delta_text:
            self._buf += delta_text
        if len(self._buf) > self.max_chars:
            self.failed = True
            return None

        buf = self._buf
        n = len(buf)
        i = self._pos
        while i < n:
            ch = buf[i]
            if self._in_str:
                if self._esc:
                    self._esc = False
                elif ch == "\\":
                    self._esc = True
                elif ch == '"':
                    self._in_str = False
            else:
                if ch == '"':
                    self._in_str = True
                elif not self._started:
                    if ch == "{":
                        self._started = True
                        self._start_idx = i
                        self._depth = 1
                elif ch == "{":
                    self._depth += 1
                elif ch == "}":
                    self._depth -= 1
                    if self._depth < 0:
                        self.failed = True
                        return None
                    if self._depth == 0:
                        self.result = buf[self._start_idx : i + 1]
                        self.done = True
                        self._pos = i + 1
                        return self.result
            i += 1
        self._pos = i
        return None

    def finish(self) -> str | None:
        """End-of-stream check: returns result if done, otherwise marks failed and returns None."""
        if self.done:
            return self.result
        self.failed = True
        return None


class StrataSlotGate:
    """Serialize post-cancel cooldown so a new request never queues behind a dying generation.

    Strata watches client socket EOF every 0.5s. After closing/cancelling an HTTP stream we
    briefly wait up to `cooldown_s` (default 0.55s) once; concurrent callers share one sleep
    under a lock instead of stacking sleeps.
    """

    def __init__(self, cooldown_s: float = 0.55) -> None:
        self.cooldown_s = cooldown_s
        self._lock = asyncio.Lock()
        self._last_cancel_mono = 0.0

    def note_cancel(self) -> None:
        self._last_cancel_mono = max(self._last_cancel_mono, time.perf_counter())

    async def wait_turn(self) -> float:
        async with self._lock:
            now = time.perf_counter()
            remaining = (self.cooldown_s - (now - self._last_cancel_mono)) if self._last_cancel_mono > 0.0 else 0.0
            if remaining > 0.0:
                await asyncio.sleep(remaining)
                return remaining
            return 0.0
