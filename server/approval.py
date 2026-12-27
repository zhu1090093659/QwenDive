"""Approval rules shared by fast and multi-step gateway plans."""
from __future__ import annotations

import re

DANGEROUS_PATTERNS = (
    r"\b(?:remove-item|rm|del|erase|rmdir|format-volume|shutdown|restart-computer|stop-process|taskkill"
    r"|invoke-expression|iex|sudo|diskutil|mkfs|killall|pkill|launchctl|reboot|osascript|shred|srm)\b",
    r"\bformat\s+[a-z]:",
    r"\b(?:reg\s+delete|net\s+user|set-executionpolicy)\b|\bdd\s+if=",
    r"\bchmod\s+(?:-[a-z]+\s+)?777\b",
    r"\b(?:curl|wget|iwr)\b[\s\S]*?\|",
    r"\bgit\b(?:\s+(?:-[a-zA-Z]|--\S+|\S+))*?\s+push\b[\s\S]*?(?:--force\b|\s-f(?:\s|$))",
    r"\bgit\b(?:\s+(?:-[a-zA-Z]|--\S+|\S+))*?\s+(?:reset\s+--hard\b|clean\s+-[a-z]*f)",
    r"\bfind\b[\s\S]*?\s-delete\b",
)

_DANGEROUS_RE = re.compile("|".join(f"(?:{p})" for p in DANGEROUS_PATTERNS), re.IGNORECASE)
_YES_EXACT = frozenset({"确认", "确认执行", "批准", "同意", "执行", "可以", "行", "好", "好的", "ok", "yes"})
_NO_EXACT = frozenset({"no", "cancel", "deny", "reject", "abort"})
_NO_CN_RE = re.compile(r"取消|拒绝|不要|停|算了|不行|不同意|不可以|别执行|不执行")
_NO_EN_RE = re.compile(r"\b(?:cancel|reject|abort|deny|refuse)\b")


def is_command_destructive(cmd: str) -> bool:
    return bool(cmd and _DANGEROUS_RE.search(cmd))


def contains_sensitive_command(actions: list[dict]) -> bool:
    return any(
        isinstance(a, dict)
        and str(a.get("act", "")).lower() == "bg_subtask"
        and is_command_destructive(str(a.get("cmd", "")))
        for a in actions
    )


def voice_decision(text: str) -> bool | None:
    """Only an explicit, standalone affirmative can authorize a pending batch."""
    reply = (text or "").casefold().strip(" \t\r\n。！.!，,")
    if not reply:
        return None
    if reply in _YES_EXACT:
        return True
    if reply in _NO_EXACT or _NO_CN_RE.search(reply) or _NO_EN_RE.search(reply):
        return False
    return None
