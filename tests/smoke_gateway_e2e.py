#!/usr/bin/env python3
"""End-to-end WSS smoke test against the Strata-backed QwenDive gateway on local1.

Run with the local1 venv python: .venv/bin/python tests/smoke_gateway_e2e.py
Requires websockets, Pillow, httpx. Never prints tokens or API keys.
"""
from __future__ import annotations

import asyncio
import datetime as dt
import io
import json
import os
from pathlib import Path
import ssl
import struct
import subprocess
import time
import urllib.parse
import uuid

# Bypass environment HTTP/SOCKS proxies for loopback smoke connections.
for _k in list(os.environ):
    if _k.lower() in ("http_proxy", "https_proxy", "all_proxy") and not _k.lower().endswith("no_proxy"):
        os.environ.pop(_k, None)

import httpx
import websockets
from PIL import Image, ImageDraw, ImageFont


def load_env_file() -> tuple[dict[str, str], Path | None]:
    candidates = []
    if os.environ.get("QWENDIVE_ENV_FILE"):
        candidates.append(Path(os.environ["QWENDIVE_ENV_FILE"]))
    candidates.extend([
        Path("/home/zcl/apps/qwendive/.env"),
        Path(__file__).resolve().parent.parent / ".env",
    ])
    for p in candidates:
        if p.is_file():
            data: dict[str, str] = {}
            for line in p.read_text(encoding="utf-8").splitlines():
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                k = k.strip()
                v = v.strip().strip('"').strip("'")
                data[k] = v
            return data, p
    return {}, None


def _load_font(size: int, bold: bool = False):
    paths = [
        "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc" if bold else "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
        "/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf",
        "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
    ]
    for p in paths:
        if os.path.isfile(p):
            try:
                return ImageFont.truetype(p, size=size)
            except Exception:
                continue
    return ImageFont.load_default()


def render_desktop_jpeg(clicked: bool = False) -> bytes:
    im = Image.new("RGB", (1920, 1080), (232, 238, 247))
    d = ImageDraw.Draw(im)
    # macOS-style menu bar
    d.rectangle([0, 0, 1920, 38], fill=(48, 54, 68))
    f_menu = _load_font(22)
    d.text((24, 6), "访达   文件   编辑   显示   前往   窗口   帮助", font=f_menu, fill=(245, 245, 245))
    d.text((1580, 6), "Wi-Fi  100%  12:00", font=f_menu, fill=(245, 245, 245))

    # Preview window chrome
    d.rounded_rectangle([170, 80, 1750, 990], radius=18, fill=(255, 255, 255), outline=(140, 150, 165), width=3)
    d.rounded_rectangle([170, 80, 1750, 146], radius=18, fill=(232, 235, 240))
    d.rectangle([170, 125, 1750, 146], fill=(232, 235, 240))
    for cx, col in ((208, (237, 95, 87)), (244, (245, 190, 65)), (280, (98, 197, 84))):
        d.ellipse([cx - 10, 103, cx + 10, 123], fill=col)
    f_title = _load_font(28, bold=True)
    d.text((850, 98), "预览 — 测试窗口", font=f_title, fill=(40, 45, 55))

    # Content
    f_h1 = _load_font(44, bold=True)
    f_body = _load_font(30)
    d.text((260, 195), "QwenDive 本地多模态网关测试面板", font=f_h1, fill=(25, 35, 60))
    lines = [
        "本页面用于验证 macOS 客户端连接 local1 Strata 千问视觉模型的完整链路。",
        "网关接收 0x01 二进制关键帧、Accessibility 控件坐标与中文语音转写文本。",
        "左下方是取消按钮，画面正中央蓝色大按钮是「确定 OK」主按钮。",
        "点击确定后，客户端回传 exec_result 与最新截屏，模型确认状态并完成本轮。",
    ]
    for i, line in enumerate(lines):
        d.text((260, 275 + i * 48), line, font=f_body, fill=(55, 65, 85))

    # Buttons: Cancel on left, Confirm exactly at normalized (500, 500) -> pixel (960, 540)
    f_btn = _load_font(44, bold=True)
    d.rounded_rectangle([360, 478, 640, 602], radius=18, fill=(245, 245, 247), outline=(150, 155, 165), width=3)
    d.text((438, 510), "取消", font=f_btn, fill=(60, 65, 75))
    d.text((440, 626), "Cancel", font=_load_font(24), fill=(110, 115, 125))

    btn_fill = (34, 139, 78) if clicked else (32, 108, 238)
    d.rounded_rectangle([800, 468, 1120, 612], radius=24, fill=btn_fill, outline=(20, 60, 150), width=5)
    label = "已确定" if clicked else "确定 OK"
    d.text((872 if clicked else 856, 508), label, font=f_btn, fill=(255, 255, 255))

    d.rounded_rectangle([1340, 478, 1580, 602], radius=18, fill=(245, 245, 247), outline=(150, 155, 165), width=3)
    d.text((1418, 510), "帮助", font=f_btn, fill=(60, 65, 75))

    if clicked:
        d.rounded_rectangle([700, 700, 1220, 790], radius=16, fill=(224, 247, 232), outline=(34, 139, 78), width=4)
        d.text((756, 722), "状态：确定按钮已点击成功", font=_load_font(34, bold=True), fill=(22, 110, 60))

    buf = io.BytesIO()
    im.save(buf, format="JPEG", quality=85)
    return buf.getvalue()


def make_keyframe_packet(jpeg: bytes, w: int = 1920, h: int = 1080) -> bytes:
    return b"\x01" + struct.pack(">HH", w, h) + jpeg


ERROR_SPEAK_MARKERS = ("这步没解析出来", "还没拿到桌面画面", "操作暂停了", "已为你讲解")


def is_real_speak(text: str) -> bool:
    t = (text or "").strip()
    return len(t) >= 4 and not any(m in t for m in ERROR_SPEAK_MARKERS)


class SimClient:
    def __init__(self, ws) -> None:
        self.ws = ws
        self.clicked = False
        self.exec_batches: list[dict] = []
        self.exec_latencies_s: list[float] = []
        self.callouts: list[dict] = []
        self.annotates: list[dict] = []
        self.speaks: list[dict] = []
        self.states: list[dict] = []
        self.approvals: list[dict] = []
        self.ignored: list[dict] = []
        self.other_types: dict[str, int] = {}
        self.pending_execs = 0
        self.seen_acting = False
        self.last_state = ""
        self._tasks: set[asyncio.Task] = set()
        self._first_event_at: dict[str, float] = {}

    def win_ctx(self) -> dict:
        return {
            "screen_w": 1920,
            "screen_h": 1080,
            "foreground_title": "预览 | 测试窗口",
            "open_windows": ["预览 | 测试窗口", "访达 | 下载", "Safari | Apple"],
            "cursor_xy": [960, 540],
            "uia": [
                {"id": 1, "t": "Btn", "n": "确定", "x": 500, "y": 500},
                {"id": 2, "t": "Btn", "n": "取消", "x": 260, "y": 500},
                {"id": 3, "t": "Btn", "n": "帮助", "x": 760, "y": 500},
                {"id": 4, "t": "UI", "n": "状态提示", "x": 500, "y": 690},
            ],
            "platform": "macos",
        }

    async def push_keyframes(self, count: int = 1) -> None:
        for _ in range(count):
            pkt = make_keyframe_packet(render_desktop_jpeg(self.clicked))
            await self.ws.send(pkt)

    async def _delayed_frames(self) -> None:
        # Push fresh 0x01 frames after exec_result so canvas_ts advances past last_exec_end_ts.
        for delay in (0.08, 0.25, 0.50):
            await asyncio.sleep(delay)
            await self.push_keyframes(1)

    def _spawn(self, coro) -> None:
        t = asyncio.create_task(coro)
        self._tasks.add(t)
        t.add_done_callback(self._tasks.discard)

    async def handle_raw(self, raw) -> None:
        if isinstance(raw, bytes):
            return
        msg = json.loads(raw)
        t = str(msg.get("type", ""))
        now = time.perf_counter()
        if t not in self._first_event_at:
            self._first_event_at[t] = now

        if t == "exec_batch":
            self.exec_batches.append(msg)
            acts = msg.get("actions") or []
            details = []
            for a in acts:
                act = str(a.get("act", ""))
                if act in ("click", "double_click", "right_click"):
                    self.clicked = True
                    px = int(a.get("x", 500)) * 1920 // 1000
                    py = int(a.get("y", 500)) * 1080 // 1000
                    details.append(f"{act}({px},{py}) mocked")
                elif act == "type":
                    self.clicked = True
                    details.append(f"type:{str(a.get('text', ''))[:20]}")
                elif act == "hotkey":
                    details.append("hotkey:" + "+".join(str(k) for k in (a.get("keys") or [])))
                elif act in ("open_app", "focus_window"):
                    details.append(f"{act}:{a.get('app') or a.get('title') or ''}")
                elif act == "wait":
                    details.append(f"wait:{a.get('ms', 400)}ms")
                else:
                    details.append(f"{act}:mocked")
            self.pending_execs += 1
            try:
                await self.ws.send(json.dumps({
                    "type": "exec_result",
                    "req_id": msg.get("req_id", ""),
                    "ok": True,
                    "detail": ", ".join(details)[:400] or "click(...) mocked",
                    "memory_notes": "",
                    "win_ctx": self.win_ctx(),
                }, ensure_ascii=False))
            finally:
                self.pending_execs = max(0, self.pending_execs - 1)
            self._spawn(self._delayed_frames())
        elif t == "callout":
            self.callouts.append(msg)
        elif t == "annotate":
            self.annotates.append(msg)
        elif t == "speak_text":
            self.speaks.append(msg)
        elif t == "state":
            self.states.append(msg)
            st = str(msg.get("state", ""))
            self.last_state = st
            if st in ("acting", "thinking", "user_speaking"):
                self.seen_acting = True
        elif t == "approval_request":
            self.approvals.append(msg)
            await self.ws.send(json.dumps({"type": "approval_decision", "approved": True}))
        elif t == "ignored":
            self.ignored.append(msg)
        elif t == "capture_now":
            await self.push_keyframes(2)
        else:
            self.other_types[t] = self.other_types.get(t, 0) + 1

    async def drain(self, seconds: float) -> None:
        deadline = time.perf_counter() + seconds
        while time.perf_counter() < deadline:
            try:
                raw = await asyncio.wait_for(self.ws.recv(), timeout=max(0.05, deadline - time.perf_counter()))
            except asyncio.TimeoutError:
                break
            await self.handle_raw(raw)

    async def collect_until(self, predicate, budget_s: float = 60.0, quiet_s: float = 3.0) -> float:
        start = time.perf_counter()
        pred_since: float | None = None
        while True:
            now = time.perf_counter()
            if now - start >= budget_s:
                return now - start
            if self.pending_execs == 0 and predicate():
                if pred_since is None:
                    pred_since = now
                elif now - pred_since >= quiet_s:
                    return time.perf_counter() - start
            else:
                pred_since = None
            timeout = min(1.0, max(0.05, budget_s - (now - start)))
            try:
                raw = await asyncio.wait_for(self.ws.recv(), timeout=timeout)
            except asyncio.TimeoutError:
                continue
            await self.handle_raw(raw)


async def open_ws(url: str):
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    kwargs = dict(ssl=ctx, max_size=16 * 1024 * 1024, ping_interval=20, ping_timeout=20, open_timeout=15)
    try:
        return await websockets.connect(url, proxy=None, **kwargs)
    except TypeError:
        return await websockets.connect(url, **kwargs)


async def main() -> None:
    env, env_path = load_env_file()
    token = os.environ.get("QWENDIVE_TOKEN") or env.get("QWENDIVE_TOKEN") or ""
    if not token:
        raise RuntimeError("QWENDIVE_TOKEN missing (expected in /home/zcl/apps/qwendive/.env)")

    wall_start = dt.datetime.now() - dt.timedelta(seconds=1)
    health = httpx.get("https://127.0.0.1:8151/api/health", verify=False, trust_env=False, timeout=15.0)
    health.raise_for_status()
    hjson = health.json()
    print("[smoke] /api/health:", json.dumps(hjson, ensure_ascii=False), flush=True)
    assert hjson.get("vlm_ok") is True, f"vlm_ok is not True: {hjson}"

    base_url = f"wss://127.0.0.1:8151/ws/skydive-native?session=smoke-{uuid.uuid4().hex[:8]}"
    ws_url = f"{base_url}&token={urllib.parse.quote(token, safe='')}"

    ws = await open_ws(ws_url)
    async with ws:
        raw_ready = await asyncio.wait_for(ws.recv(), timeout=15.0)
        ready = json.loads(raw_ready)
        print("[smoke] ready:", json.dumps({k: ready.get(k) for k in ("type", "asr_model", "safety_mode", "tts_engine")}, ensure_ascii=False), flush=True)
        assert ready.get("type") == "ready", f"unexpected first message: {ready}"

        sim = SimClient(ws)
        await ws.send(json.dumps({
            "type": "config",
            "platform": "macos",
            "safety_mode": "smart",
            "listen_mode": "smart",
            "annotate_only": False,
            "tts_engine": "client_sapi",
            "voice_key": "xiaoxiao",
        }, ensure_ascii=False))

        # ---- Turn 1: click the center OK button (local_transcript path) ----
        t1_0 = time.perf_counter()
        await sim.push_keyframes(1)
        utt_id = uuid.uuid4().hex[:12]
        await ws.send(json.dumps({
            "type": "local_transcript",
            "utt_id": utt_id,
            "text": "点击画面中间的确定按钮",
            "asr_ms": 115.0,
            "aed_tags": [],
            "emotion": "NEUTRAL",
            "voiceprint_score": None,
            "voiceprint_zone": "owner",
            "rms_peak": 0.085,
            "win_ctx": sim.win_ctx(),
            "memory_recent": [],
        }, ensure_ascii=False))

        def t1_done() -> bool:
            got_reply = bool(sim.speaks) or bool(sim.callouts and not sim.exec_batches)
            back_idle = sim.seen_acting and sim.last_state == "listening" and bool(sim.exec_batches)
            return got_reply or back_idle

        t1_elapsed = await sim.collect_until(t1_done, budget_s=60.0, quiet_s=2.5)
        print(f"[smoke] turn1 finished in {t1_elapsed:.2f}s exec_batches={len(sim.exec_batches)} speaks={len(sim.speaks)} callouts={len(sim.callouts)} annotates={len(sim.annotates)}", flush=True)

        # Drain trailing frames/events before turn 2 so old states cannot trigger turn2 completion.
        await sim.drain(1.5)
        t1_execs = list(sim.exec_batches)
        t1_speaks = list(sim.speaks)
        t1_callouts = list(sim.callouts)
        t1_annotates = list(sim.annotates)

        # ---- Turn 2: text_input question about current screen ----
        s_idx, c_idx = len(sim.speaks), len(sim.callouts)
        sim.seen_acting = False
        sim.last_state = ""
        t2_0 = time.perf_counter()
        await sim.push_keyframes(1)
        await ws.send(json.dumps({"type": "text_input", "text": "讲解一下当前画面里写了什么"}, ensure_ascii=False))

        def t2_done() -> bool:
            new_sp = sim.speaks[s_idx:]
            new_co = sim.callouts[c_idx:]
            good_sp = any(is_real_speak(str(s.get("text") or "")) and len(str(s.get("text") or "")) >= 12 for s in new_sp)
            good_co = any(len(str(c.get("text") or "")) >= 20 for c in new_co)
            return good_sp or good_co

        t2_elapsed = await sim.collect_until(t2_done, budget_s=60.0, quiet_s=3.0)
        t2_speaks = sim.speaks[s_idx:]
        t2_callouts = sim.callouts[c_idx:]
        print(f"[smoke] turn2 finished in {t2_elapsed:.2f}s new_speaks={len(t2_speaks)} new_callouts={len(t2_callouts)} total_exec_batches={len(sim.exec_batches)}", flush=True)

    # Give asyncio a moment to finish close frames, then inspect gateway journal logs.
    await asyncio.sleep(0.5)
    since_str = wall_start.strftime("%Y-%m-%d %H:%M:%S")
    jp = subprocess.run(
        ["journalctl", "--user", "-u", "qwendive-gateway.service", "--since", since_str, "--no-pager"],
        capture_output=True, text=True, timeout=20,
    )
    jtext = jp.stdout or ""
    traceback_count = jtext.count("Traceback")
    parse_warn_count = jtext.count("[PARSE-WARN]")
    jlines = [ln for ln in jtext.splitlines() if "qwendive" in ln.lower() or "TURN" in ln or "EDGE-ASR" in ln or "ERROR" in ln]

    exec_summaries = [
        {
            "req_id": b.get("req_id"),
            "mode": b.get("mode"),
            "acts": [
                {k: a[k] for k in ("act", "x", "y", "app", "keys", "dy", "ms", "text", "label") if k in a}
                for a in (b.get("actions") or [])
            ],
        }
        for b in sim.exec_batches
    ]
    summary = {
        "ok": False,
        "turn1_elapsed_s": round(t1_elapsed, 2),
        "turn2_elapsed_s": round(t2_elapsed, 2),
        "exec_batch_count": len(sim.exec_batches),
        "turn1_exec_batches": len(t1_execs),
        "exec_summaries": exec_summaries[:8],
        "callout_summaries": [{"title": c.get("title"), "text": c.get("text")} for c in sim.callouts][:5],
        "annotate_count": len(sim.annotates),
        "speak_texts": [s.get("text") for s in sim.speaks],
        "turn2_speak_texts": [s.get("text") for s in t2_speaks],
        "approval_requests": len(sim.approvals),
        "ignored": sim.ignored,
        "other_event_counts": sim.other_types,
        "journal_tracebacks": traceback_count,
        "journal_parse_warns": parse_warn_count,
        "journal_tail": jlines[-18:],
    }

    has_model_output = bool(
        exec_summaries
        or any(len(str(c.get("text") or "")) >= 10 for c in sim.callouts)
        or t1_annotates
        or any(is_real_speak(str(s.get("text") or "")) for s in sim.speaks)
    )
    no_fake_parse_fail = not any("这步没解析出来" in str(s.get("text") or "") for s in sim.speaks)
    assert has_model_output, "No valid model output (exec_batch / callout / annotate / speak_text) received"
    assert no_fake_parse_fail, f"Planner failed JSON parse in turn: {summary['speak_texts']}"
    assert len(t2_speaks) > 0 or len(t2_callouts) > 0, "Turn 2 explanation produced no speak_text/callout"
    assert traceback_count == 0, f"Gateway journal contains {traceback_count} Tracebacks"

    summary["ok"] = True
    print("[smoke] SUMMARY_JSON_BEGIN")
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    print("[smoke] SUMMARY_JSON_END")


if __name__ == "__main__":
    asyncio.run(main())
