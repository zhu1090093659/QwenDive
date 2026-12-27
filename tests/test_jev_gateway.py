"""Mock-only unit tests for the Jev CPU router, action sanitizer and gateway safety gates.

Pure stdlib unittest: no real Jev subprocess, no Strata POST, no network or desktop actions.
"""
from __future__ import annotations

import asyncio
import contextlib
import io
import json
import os
import sys
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch
from urllib.parse import quote, unquote, urlparse, parse_qs

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

os.environ.setdefault("QWENDIVE_CPU_GATEWAY", "1")

from server import gateway  # noqa: E402
from server.duplex_runtime import StrataSlotGate  # noqa: E402
from server.jev_router import (  # noqa: E402
    JevRouter,
    build_search_url,
    extract_search_keyword,
    get_jev_router,
    is_explicit_page_box_request,
    match_direct_open_app,
    sanitize_actions,
)
from server.voice_pipeline import DIRECT_INTENT_HINTS, fast_addressee_screen  # noqa: E402


def _page_uia() -> list[dict]:
    return [
        {"id": 1, "t": "Input", "n": "搜索框", "x": 535, "y": 185},
        {"id": 2, "t": "Input", "n": "浏览器地址栏", "x": 500, "y": 42},
        {"id": 3, "t": "Button", "n": "搜索", "x": 610, "y": 185},
    ]


class _FakeJevRouter:
    def __init__(self, result: dict) -> None:
        self.result = result
        self.calls: list[tuple[str, str]] = []

    async def classify(self, text: str, fg: str = "") -> dict:
        self.calls.append((text, fg))
        return dict(self.result)


class _FakeWS:
    def __init__(self) -> None:
        self.sent: list[dict] = []
        self.query_params = {"token": gateway.LAPTOP_AGENT_TOKEN}
        self.on_send = None

    async def send_json(self, payload: dict) -> None:
        self.sent.append(payload)
        if self.on_send is not None:
            self.on_send(payload)

    async def accept(self) -> None:
        return None

    async def close(self, code: int = 1000) -> None:
        return None


def _make_session(jev_result: dict | None = None):
    with patch.object(gateway, "CPU_GATEWAY_ONLY", True):
        ws = _FakeWS()
        sess = gateway.NativeSkydiveSession(ws, None, None)
    sess.client_platform = "macos"
    sess.listen_mode = "smart"
    sess.slot_gate = StrataSlotGate(cooldown_s=0.0)
    sess.win_ctx = {
        "screen_w": 1920,
        "screen_h": 1080,
        "foreground_title": "Google Chrome | 哔哩哔哩",
        "platform": "macos",
        "open_windows": ["Google Chrome | 哔哩哔哩"],
        "uia": _page_uia(),
    }
    sess.latest_frame_b64 = "aGVsbG8="
    sess.request_fresh_frame = AsyncMock(return_value=(sess.latest_frame_b64, sess.win_ctx))
    if jev_result is not None:
        sess.jev_router = _FakeJevRouter(jev_result)
    return sess, ws


def _auto_reply_exec(sess, result: dict):
    def _hook(payload: dict) -> None:
        if payload.get("type") != "exec_batch":
            return
        rid = payload.get("req_id")
        fut = sess.pending_exec.get(rid)
        if fut is not None and not fut.done():
            data = {"type": "exec_result", "req_id": rid}
            data.update(result)
            fut.set_result(data)
    return _hook


class JevRouterUnitTests(unittest.IsolatedAsyncioTestCase):
    def _router_with_model(self, model, timeout_s=2.5):
        def fake_mq(q, options=None, qtype=None):
            return {"t": qtype, "ins": q, "crit": options}
        return JevRouter(model=model, make_question_fn=fake_mq, timeout_s=timeout_s)

    async def test_classify_maps_intent_and_space_only_for_command(self):
        class M:
            answers = ("操作指令", 0.996)
            q_lens = []
            def score_many(self, state, questions):
                self.q_lens.append(len(questions))
                return [{"answer": self.answers[0], "top_probability": self.answers[1]}]
        m = M()
        r = self._router_with_model(m)
        res = await r.classify("帮我在哔哩哔哩搜一下有没有小姐姐跳舞的视频", fg="B站")
        self.assertEqual(res["intent"], "command")
        self.assertEqual(res["space"], "direct_url")
        self.assertAlmostEqual(res["intent_prob"], 0.996)
        self.assertAlmostEqual(res["space_prob"], 0.996)
        self.assertEqual(m.q_lens, [1], "must score exactly ONE question to halve CPU latency")

        m.answers = ("停止或退下", 0.97)
        res_stop = await r.classify("退下吧不用你了")
        self.assertEqual(res_stop["intent"], "stop")
        self.assertEqual(res_stop["space"], "")
        self.assertEqual(res_stop["space_prob"], 0.0)

        m.answers = ("闲聊或抱怨", 0.72)
        res_chat = await r.classify("你没成功啊")
        self.assertEqual(res_chat["intent"], "chat")
        self.assertEqual(res_chat["space"], "")

    async def test_classify_fallback_on_exception_and_timeout(self):
        class Broken:
            def score_many(self, state, questions):
                raise RuntimeError("scorer died")
        r = self._router_with_model(Broken())
        res = await r.classify("帮我搜一下")
        self.assertEqual(res["intent"], "fallback")

        class Slow:
            def score_many(self, state, questions):
                time.sleep(0.35)
                return [{"answer": "操作指令", "top_probability": 0.9}] * 2
        r_slow = self._router_with_model(Slow(), timeout_s=0.05)
        t0 = time.perf_counter()
        res2 = await r_slow.classify("帮我搜一下")
        dt = time.perf_counter() - t0
        self.assertEqual(res2["intent"], "fallback")
        self.assertLess(dt, 0.2)
        await asyncio.sleep(0.36)  # let worker thread finish cleanly before test ends

    def test_env_switch_disables_router(self):
        with patch.dict(os.environ, {"QWENDIVE_JEV": "0"}):
            self.assertIsNone(get_jev_router())
            self.assertIsNone(gateway._get_jev_router())


class PureHelperTests(unittest.TestCase):
    def test_extract_search_keyword_strips_shell_words(self):
        cases = {
            "帮我在哔哩哔哩搜一下有没有小姐姐跳舞的视频": "小姐姐跳舞的视频",
            "请帮我在百度搜一下北京天气吧": "北京天气",
            "给我在B站搜几个原神攻略呀": "原神攻略",
            "用谷歌搜索一下 qwendive": "qwendive",
            "麻烦在哔哩哔哩里查找一下舞蹈视频呢": "舞蹈视频",
        }
        for raw, expected in cases.items():
            with self.subTest(raw=raw):
                kw = extract_search_keyword(raw)
                self.assertEqual(kw, expected)
                for shell in ("在", "给我", "帮我", "搜一下", "搜索", "哔哩哔哩", "B站", "有没有"):
                    self.assertNotIn(shell, kw)
        self.assertEqual(extract_search_keyword("帮我搜一下"), "")
        self.assertEqual(extract_search_keyword(""), "")

    def test_build_search_url_sites_and_empty_keyword(self):
        u_bili = build_search_url("帮我在哔哩哔哩搜一下有没有小姐姐跳舞的视频")
        self.assertIsNotNone(u_bili)
        self.assertTrue(u_bili.startswith("https://search.bilibili.com/all?keyword="))
        q = parse_qs(urlparse(u_bili).query)
        self.assertEqual(q["keyword"][0], "小姐姐跳舞的视频")
        self.assertIn(quote("小姐姐跳舞的视频", safe=""), u_bili)

        self.assertTrue(build_search_url("在百度搜一下北京天气").startswith("https://www.baidu.com/s?wd="))
        self.assertTrue(build_search_url("用Google搜 qwendive").startswith("https://www.google.com/search?q="))
        self.assertTrue(
            build_search_url("帮我搜一下原神", fg="www.baidu.com").startswith("https://www.baidu.com/s?wd=")
        )
        self.assertIsNone(build_search_url("帮我搜一下"))

    def test_is_explicit_page_box_request(self):
        for t in (
            "用这个搜索框搜一下",
            "在这个搜索框里输入",
            "在搜索框里面输入",
            "用这个输入框",
            "在输入框里打",
            "在输入框里面输入",
            "页面上这个框点一下",
            "在这个输入框里面输入你没有成功啊你在干什么",
        ):
            self.assertTrue(is_explicit_page_box_request(t), t)
        for t in ("帮我在哔哩哔哩搜一下有没有小姐姐跳舞的视频", "帮我搜一下周杰伦", ""):
            self.assertFalse(is_explicit_page_box_request(t), t)

    def test_normalize_actions_shorthands(self):
        raw = [
            {"type": "你好"},
            {"type": {"text": "abc", "x": 1}},
            {"hotkey": "cmd+a"},
            {"hotkey": ["cmd", "c"]},
            {"click": [300, 400]},
            {"open_app": "Safari"},
            {"wait": 500},
            {"act": "click", "x": 10, "y": 20},
            "bad-item",
        ]
        out = gateway._normalize_actions(raw)
        self.assertEqual(out[0], {"act": "type", "text": "你好"})
        self.assertEqual(out[1], {"act": "type", "text": "abc", "x": 1})
        self.assertEqual(out[2], {"act": "hotkey", "keys": ["cmd", "a"]})
        self.assertEqual(out[3], {"act": "hotkey", "keys": ["cmd", "c"]})
        self.assertEqual(out[4], {"act": "click", "x": 300, "y": 400})
        self.assertEqual(out[5], {"act": "open_app", "app": "Safari"})
        self.assertEqual(out[6], {"act": "wait", "ms": 500})
        self.assertEqual(out[7], {"act": "click", "x": 10, "y": 20})
        self.assertEqual(len(out), 8)

    def test_sanitize_actions_rules(self):
        # Complaint echoed into type -> dropped
        kept, reasons = sanitize_actions(
            [{"act": "type", "x": 535, "y": 185, "text": "你没有成功啊你在干什么", "clear": True, "press_enter": True}],
            _page_uia(),
            "在这个输入框里面输入你没有成功啊你在干什么",
        )
        self.assertEqual(kept, [])
        self.assertTrue(reasons)

        # Missing / blank text -> dropped
        kept, _ = sanitize_actions(
            [{"act": "type", "x": 535, "y": 185}, {"act": "type", "x": 535, "y": 185, "text": "  "}],
            _page_uia(),
            "输入点东西",
        )
        self.assertEqual(kept, [])

        # clear / press_enter without numeric x,y -> dropped
        kept, _ = sanitize_actions(
            [{"act": "type", "text": "abc", "clear": True}],
            _page_uia(),
            "输入abc",
        )
        self.assertEqual(kept, [])

        # cmd+w without close intent -> dropped; with 关 -> kept
        kept, _ = sanitize_actions([{"act": "hotkey", "keys": ["cmd", "w"]}], _page_uia(), "退下吧不用你了")
        self.assertEqual(kept, [])
        kept, _ = sanitize_actions([{"act": "hotkey", "keys": ["cmd", "w"]}], _page_uia(), "帮我关掉这个标签")
        self.assertEqual(len(kept), 1)

        # hotkey keys missing or wrong type -> dropped
        kept, _ = sanitize_actions([{"act": "hotkey", "keys": "cmd+w"}, {"act": "hotkey"}], _page_uia(), "快捷键")
        self.assertEqual(kept, [])

        # Blind top-bar type (y<75) while page input exists & user wants web search -> dropped
        kept, reasons = sanitize_actions(
            [{"act": "type", "x": 520, "y": 70, "text": "小姐姐跳舞", "clear": True, "press_enter": True}],
            _page_uia(),
            "帮我搜一下小姐姐跳舞",
        )
        self.assertEqual(kept, [])
        self.assertTrue(reasons)

        # Valid page-input type survives and inputs are not mutated
        src = [{"act": "type", "x": 535, "y": 185, "text": "小姐姐跳舞", "clear": True, "press_enter": True}]
        kept, reasons = sanitize_actions(src, _page_uia(), "帮我搜一下小姐姐跳舞")
        self.assertEqual(len(kept), 1)
        self.assertEqual(reasons, [])
        self.assertEqual(src[0]["x"], 535)

    def test_l2_hint_and_voiceprint_and_last_addressed_rules(self):
        for h in ("输入", "你怎么", "为什么不", "不对"):
            self.assertNotIn(h, DIRECT_INTENT_HINTS)
        dec, _ = fast_addressee_screen(
            "在这个输入框里面输入你没有成功啊", rms_peak=0.08, in_followup=False,
            pending_approval=False, is_acting=False, listen_mode="smart", voiceprint_zone="owner",
        )
        self.assertNotEqual(dec, "pass")
        self.assertEqual(
            fast_addressee_screen("今天天气真不错", listen_mode="smart", voiceprint_zone="uncertain")[0],
            "ignore",
        )
        self.assertEqual(
            fast_addressee_screen("帮我打开浏览器", listen_mode="smart", voiceprint_zone="uncertain")[0],
            "pass",
        )

    def test_mac_prompt_has_no_fake_coords_or_old_rule(self):
        for p in (gateway.SKYDIVE_SYSTEM_CONTROL_MAC, gateway.SKYDIVE_SYSTEM_ANNOTATE_MAC):
            self.assertNotIn("520", p)
            self.assertNotIn('520,"y":90', p)
            self.assertNotIn("y\":90", p)
            self.assertNotIn("y:90", p)
            self.assertNotIn('x":500,"y":500', p)
            self.assertNotIn("500,500", p)
            self.assertNotIn("NEVER ignore user corrections or complaints", p)
            self.assertIn("禁止照搬任何示例数字", p)
            self.assertIn("严禁把抱怨句子当 text 输入框内容", p)
            self.assertIn("press_enter:true", p)
            self.assertIn("clear:true", p)
            self.assertIn("click_first:true", p)


class JevGatewayRoutingTests(unittest.IsolatedAsyncioTestCase):
    async def test_chat_zero_planner_zero_exec_sends_reply(self):
        sess, ws = _make_session({"intent": "chat", "intent_prob": 0.92, "space": "", "space_prob": 0.0})
        planner = AsyncMock()
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(io.StringIO()):
            t0 = time.perf_counter()
            await sess.dispatch_utterance("你没成功啊，你在干什么？")
            dt = time.perf_counter() - t0
        self.assertLess(dt, 1.0)
        planner.assert_not_awaited()
        self.assertFalse(any(m.get("type") == "exec_batch" for m in ws.sent))
        speaks = [m["text"] for m in ws.sent if m.get("type") == "speak_text"]
        self.assertTrue(speaks)
        self.assertIn("抱歉", speaks[0])
        self.assertTrue(any(m.get("type") == "state" and m.get("state") == "listening" for m in ws.sent))

    async def test_stop_zero_exec_no_cmd_w_and_cancels_active_task(self):
        sess, ws = _make_session({"intent": "stop", "intent_prob": 0.975, "space": "", "space_prob": 0.0})
        planner = AsyncMock()
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(io.StringIO()):
            await sess.dispatch_utterance("退下吧不用你了")
            self.assertFalse(any(m.get("type") == "exec_batch" for m in ws.sent))
            speaks = [m["text"] for m in ws.sent if m.get("type") == "speak_text"]
            self.assertTrue(speaks)
            self.assertIn("停止", speaks[0])

            # With a running active_task, stop cancels it and still sends zero exec_batch
            ws.sent.clear()
            slow = asyncio.create_task(asyncio.sleep(30.0))
            sess.active_task = slow
            await sess.dispatch_utterance("退下吧不用你了")
            await asyncio.sleep(0.02)
            self.assertTrue(slow.cancelled() or slow.done())
            self.assertFalse(any(m.get("type") == "exec_batch" for m in ws.sent))
            planner.assert_not_awaited()

    async def test_approval_pending_not_swallowed_by_jev(self):
        sess, ws = _make_session({"intent": "chat", "intent_prob": 0.99, "space": "", "space_prob": 0.0})
        ev = asyncio.Event()
        sess.pending_approval_ev = ev
        await sess.dispatch_utterance("可以")
        self.assertTrue(ev.is_set())
        self.assertTrue(sess.pending_approval_ok)
        self.assertEqual(sess.jev_router.calls, [])
        self.assertFalse(any(m.get("type") == "speak_text" for m in ws.sent))

    async def test_direct_url_open_app_no_planner_and_speaks_after_ok(self):
        sess, ws = _make_session({
            "intent": "command", "intent_prob": 0.995, "space": "direct_url", "space_prob": 0.79,
        })
        ws.on_send = _auto_reply_exec(sess, {"ok": True, "detail": "opened"})
        planner = AsyncMock()
        buf = io.StringIO()
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(buf):
            await sess.dispatch_utterance("帮我在哔哩哔哩搜一下有没有小姐姐跳舞的视频")
            task = sess.active_task
            self.assertIsNotNone(task)
            await asyncio.wait_for(task, timeout=2.0)
        planner.assert_not_awaited()
        batches = [m for m in ws.sent if m.get("type") == "exec_batch"]
        self.assertEqual(len(batches), 1)
        act = batches[0]["actions"][0]
        self.assertEqual(act["act"], "open_app")
        self.assertTrue(act["app"].startswith("https://search.bilibili.com/all?keyword="))
        kw = parse_qs(urlparse(act["app"]).query)["keyword"][0]
        self.assertNotIn("在", kw)
        self.assertNotIn("哔哩哔哩", kw)
        # exec_batch sent BEFORE success speak_text
        b_idx = next(i for i, m in enumerate(ws.sent) if m.get("type") == "exec_batch")
        s_idx = next(i for i, m in enumerate(ws.sent) if m.get("type") == "speak_text")
        self.assertLess(b_idx, s_idx)
        self.assertEqual(ws.sent[s_idx]["text"], "已为你打开搜索结果")
        self.assertTrue(sess.history)

    async def test_explicit_page_box_not_overridden_by_direct_url(self):
        # With a unique page input in UIA, explicit page-box search types directly via AX tree (never URL redirect, zero VLM).
        sess, ws = _make_session({
            "intent": "command", "intent_prob": 0.99, "space": "direct_url", "space_prob": 0.8,
        })
        ws.on_send = _auto_reply_exec(sess, {"ok": True, "detail": "type@535,185:原神"})
        planner = AsyncMock()
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(io.StringIO()):
            await sess.dispatch_utterance("用这个搜索框搜原神")
            await asyncio.wait_for(sess.active_task, timeout=2.0)
        planner.assert_not_awaited()
        batches = [m for m in ws.sent if m.get("type") == "exec_batch"]
        self.assertEqual(len(batches), 1)
        act = batches[0]["actions"][0]
        self.assertEqual((act["act"], act["x"], act["y"], act["text"]), ("type", 535, 185, "原神"))

        # When multiple page inputs exist (ambiguous), falls through to planner with default stream_json=False.
        sess2, _ws2 = _make_session({
            "intent": "command", "intent_prob": 0.99, "space": "direct_url", "space_prob": 0.8,
        })
        sess2.win_ctx["uia"] = _page_uia() + [{"id": 9, "t": "Input", "n": "另一个框", "x": 200, "y": 400}]
        seen = []

        async def _planner(**kw):
            seen.append(kw["stream_json"])
            return {"addressed": True, "done": True, "sensitive": False, "speak": "好的", "actions": []}, 10.0, "fast"

        with patch.object(gateway, "_plan_skydive_windows_batch", side_effect=_planner), contextlib.redirect_stdout(io.StringIO()):
            with patch.dict(os.environ, {}, clear=False):
                os.environ.pop("QWENDIVE_STREAM_PLAN", None)
                await sess2.dispatch_utterance("用这个搜索框搜原神")
                await asyncio.wait_for(sess2.active_task, timeout=2.0)
        self.assertEqual(seen, [False])  # default run_turn uses json_schema (stream_json=False)
        self.assertEqual(sess2.jev_router.calls[0][0], "用这个搜索框搜原神")

    async def test_exec_ok_false_focus_not_input_suppresses_speak_and_stops(self):
        sess, ws = _make_session({"intent": "fallback"})
        ws.on_send = _auto_reply_exec(sess, {"ok": False, "error": "focus_not_input: 前台窗口未聚焦输入框"})
        plan = {
            "addressed": True, "done": True, "sensitive": False, "speak": "已为你搜索成功",
            "actions": [{"act": "type", "x": 535, "y": 185, "text": "小姐姐跳舞", "clear": True, "press_enter": True}],
        }
        planner = AsyncMock(return_value=(dict(plan), 20.0, "fast"))
        buf = io.StringIO()
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(buf):
            await sess.dispatch_utterance("帮我搜一下小姐姐跳舞", force_direct=True)
            await asyncio.wait_for(sess.active_task, timeout=2.0)
        self.assertEqual(planner.await_count, 1)
        batches = [m for m in ws.sent if m.get("type") == "exec_batch"]
        self.assertEqual(len(batches), 1)
        speaks = [m["text"] for m in ws.sent if m.get("type") == "speak_text"]
        self.assertNotIn("已为你搜索成功", speaks)
        self.assertEqual(speaks, [])
        listening_caps = [m.get("caption", "") for m in ws.sent if m.get("type") == "state" and m.get("state") == "listening"]
        self.assertTrue(any("这步没做成" in c for c in listening_caps))
        self.assertTrue(any("ok=False" in h for h in sess.history))
        self.assertIn("[EXEC-FAILED]", buf.getvalue())

    async def test_exec_ok_false_other_error_allows_at_most_one_retry(self):
        sess, ws = _make_session({"intent": "fallback"})
        ws.on_send = _auto_reply_exec(sess, {"ok": False, "error": "元素暂不可用"})
        plan = {
            "addressed": True, "done": True, "sensitive": False, "speak": "已经完成",
            "actions": [{"act": "click", "x": 300, "y": 300}],
        }
        planner = AsyncMock(return_value=(dict(plan), 20.0, "fast"))
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(io.StringIO()):
            await sess.dispatch_utterance("点击按钮", force_direct=True)
            await asyncio.wait_for(sess.active_task, timeout=3.0)
        self.assertLessEqual(planner.await_count, 2)
        self.assertEqual(len([m for m in ws.sent if m.get("type") == "exec_batch"]), planner.await_count)
        self.assertFalse(any(m.get("text") == "已经完成" for m in ws.sent if m.get("type") == "speak_text"))

    async def test_run_turn_all_physical_sanitized_sends_honest_abort(self):
        sess, ws = _make_session({"intent": "fallback"})
        sess.turn_id = 1
        plan = {
            "addressed": True, "done": True, "sensitive": False, "speak": "好的已输入",
            "actions": [{"act": "type", "x": 535, "y": 185, "text": "你在干什么", "clear": True, "press_enter": True}],
        }
        planner = AsyncMock(return_value=(dict(plan), 10.0, "fast"))
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(io.StringIO()):
            await sess.run_turn(1, "你没成功啊你在干什么", force_addressed=True)
        self.assertEqual(planner.await_count, 1)
        self.assertFalse(any(m.get("type") == "exec_batch" for m in ws.sent))
        self.assertFalse(any(m.get("text") == "好的已输入" for m in ws.sent if m.get("type") == "speak_text"))
        speaks = [m["text"] for m in ws.sent if m.get("type") == "speak_text"]
        self.assertTrue(speaks and "已停止盲操作" in speaks[-1])
        self.assertTrue(sess.history)

    async def test_last_addressed_ts_only_refreshed_on_force_addr_and_stream_env(self):
        sess, _ws = _make_session({"intent": "fallback"})
        sess.turn_id = 5
        sess.last_addressed_ts = 0.0
        streams = []

        async def _planner(**kw):
            streams.append(kw["stream_json"])
            return {"addressed": True, "done": True, "sensitive": False, "speak": "", "actions": []}, 5.0, "fast"

        with patch.object(gateway, "_plan_skydive_windows_batch", side_effect=_planner), contextlib.redirect_stdout(io.StringIO()):
            with patch.dict(os.environ, {}, clear=False):
                os.environ.pop("QWENDIVE_STREAM_PLAN", None)
                await sess.run_turn(5, "随便聊聊", force_addressed=False)
            self.assertEqual(sess.last_addressed_ts, 0.0)
            with patch.dict(os.environ, {"QWENDIVE_STREAM_PLAN": "1"}):
                await sess.run_turn(5, "帮我点一下", force_addressed=True)
            self.assertGreater(sess.last_addressed_ts, 0.0)
        self.assertEqual(streams, [False, True])


class WinCtxMergeTests(unittest.IsolatedAsyncioTestCase):
    def test_direct_merge_preserves_uia_and_coord_warning(self):
        sess, _ = _make_session()
        original_uia = sess.win_ctx["uia"]
        sess.win_ctx["coord_warning"] = "scaled"
        # A snapshot that still carries coord_warning updates other fields and keeps warning.
        sess._merge_win_ctx({"foreground_title": "Google Chrome | 新标签页", "screen_w": 1920, "coord_warning": "scaled"})
        self.assertEqual(sess.win_ctx["uia"], original_uia)
        self.assertEqual(sess.win_ctx["coord_warning"], "scaled")
        self.assertEqual(sess.win_ctx["foreground_title"], "Google Chrome | 新标签页")
        new_uia = [{"id": 9, "t": "Input", "n": "新框", "x": 100, "y": 200}]
        # Healthy full snapshot has uia and omits coord_warning -> stale warning must clear.
        sess._merge_win_ctx({"uia": new_uia})
        self.assertEqual(sess.win_ctx["uia"], new_uia)
        self.assertIsNone(sess.win_ctx.get("coord_warning"))

    async def test_ws_heartbeat_win_ctx_without_uia_keeps_uia(self):
        uia = _page_uia()
        msgs = [
            {"text": json.dumps({"type": "config", "platform": "macos", "listen_mode": "smart"})},
            {"text": json.dumps({"type": "win_ctx", "win_ctx": {
                "platform": "macos", "foreground_title": "Google Chrome | 哔哩哔哩",
                "screen_w": 1920, "screen_h": 1080, "uia": uia,
            }})},
            {"text": json.dumps({"type": "win_ctx", "win_ctx": {
                "platform": "macos", "foreground_title": "Google Chrome | 哔哩哔哩",
                "screen_w": 1920, "screen_h": 1080,
            }})},
            {"text": json.dumps({"type": "local_transcript", "text": "你没成功啊，你在干什么？",
                                 "win_ctx": {"platform": "macos", "foreground_title": "Google Chrome | 哔哩哔哩"}})},
            {"type": "websocket.disconnect"},
        ]

        class WS(_FakeWS):
            async def receive(self):
                if msgs:
                    return msgs.pop(0)
                return {"type": "websocket.disconnect"}

        ws = WS()
        created = []
        orig_cls = gateway.NativeSkydiveSession

        def _factory(*a, **kw):
            s = orig_cls(*a, **kw)
            s.jev_router = _FakeJevRouter({"intent": "chat", "intent_prob": 0.9, "space": "", "space_prob": 0.0})
            created.append(s)
            return s

        with patch.object(gateway, "CPU_GATEWAY_ONLY", True), patch.object(
            gateway, "NativeSkydiveSession", side_effect=_factory
        ), contextlib.redirect_stdout(io.StringIO()):
            await gateway.ws_skydive_native(ws)
            for _ in range(5):
                await asyncio.sleep(0.01)

        self.assertEqual(len(created), 1)
        sess = created[0]
        self.assertEqual(sess.win_ctx.get("uia"), uia)
        self.assertIsNone(sess.win_ctx.get("coord_warning"))
        self.assertEqual(sess.client_platform, "macos")
        self.assertFalse(any(m.get("type") == "exec_batch" for m in ws.sent))


class LeadReviewGuardTests(unittest.IsolatedAsyncioTestCase):
    def test_build_search_url_rejects_unsupported_sites_and_non_keyword(self):
        self.assertIsNone(build_search_url("在 GitHub 搜一下 rust"))
        self.assertIsNone(build_search_url("帮我在知乎搜一下电脑推荐"))
        self.assertIsNone(build_search_url("在淘宝搜一下机械键盘"))
        self.assertIsNone(build_search_url("帮我打开哔哩哔哩"))
        self.assertIsNotNone(build_search_url("帮我搜一下搜狗输入法"))

    def test_sanitize_actions_drops_blind_or_out_of_range_clicks(self):
        kept, reasons = sanitize_actions(
            [
                {"act": "click", "label": "点击"},
                {"act": "double_click", "x": 1520, "y": 300},
                {"act": "right_click", "x": 100, "y": 300},
            ],
            _page_uia(),
            "点一下按钮",
        )
        self.assertEqual(len(kept), 1)
        self.assertEqual(kept[0]["act"], "right_click")
        self.assertEqual(len(reasons), 2)
        kept, _ = sanitize_actions(
            [{"act": "type", "x": 1500, "y": 100, "text": "abc"}],
            _page_uia(),
            "输入abc",
        )
        self.assertEqual(kept, [])

    async def test_direct_url_not_used_for_non_search_open_command(self):
        sess, ws = _make_session({
            "intent": "command", "intent_prob": 0.98, "space": "direct_url", "space_prob": 0.7,
        })
        planner = AsyncMock(return_value=({"addressed": True, "done": True, "sensitive": False, "speak": "好的", "actions": []}, 10.0, "fast"))
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(io.StringIO()):
            await sess.dispatch_utterance("帮我打开哔哩哔哩")
            if sess.active_task is not None:
                await asyncio.wait_for(sess.active_task, timeout=2.0)
        self.assertEqual([m for m in ws.sent if m.get("type") == "exec_batch"], [])
        self.assertEqual(planner.await_count, 1)

    async def test_explicit_box_never_redirected_to_url_fallback_when_no_page_input(self):
        sess, ws = _make_session({
            "intent": "command", "intent_prob": 0.99, "space": "page_input", "space_prob": 0.8,
        })
        sess.win_ctx["uia"] = [{"id": 1, "t": "Input", "n": "浏览器地址栏", "x": 500, "y": 42}]
        planner = AsyncMock(return_value=({"addressed": True, "done": True, "sensitive": False, "speak": "好的", "actions": []}, 10.0, "fast"))
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(io.StringIO()):
            await sess.dispatch_utterance("在这个搜索框里搜原神")
            if sess.active_task is not None:
                await asyncio.wait_for(sess.active_task, timeout=2.0)
        self.assertEqual([m for m in ws.sent if m.get("type") == "exec_batch"], [])
        self.assertEqual(planner.await_count, 1)

    async def test_run_turn_abort_error_never_retries(self):
        sess, ws = _make_session({"intent": "fallback"})
        ws.on_send = _auto_reply_exec(sess, {"ok": False, "error": "已急停"})
        plan = {
            "addressed": True, "done": True, "sensitive": False, "speak": "已完成",
            "actions": [{"act": "click", "x": 300, "y": 300}],
        }
        planner = AsyncMock(return_value=(dict(plan), 20.0, "fast"))
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(io.StringIO()):
            await sess.dispatch_utterance("点击按钮", force_direct=True)
            await asyncio.wait_for(sess.active_task, timeout=2.0)
        self.assertEqual(planner.await_count, 1)
        self.assertEqual(len([m for m in ws.sent if m.get("type") == "exec_batch"]), 1)
        self.assertFalse(any(m.get("text") == "已完成" for m in ws.sent if m.get("type") == "speak_text"))


    def test_nested_site_shell_keyword_extraction(self):
        kw = extract_search_keyword("帮我在哔哩哔哩在里面搜索那个小姐姐跳舞的视频。")
        self.assertEqual(kw, "小姐姐跳舞的视频")
        self.assertEqual(extract_search_keyword("在百度搜一下上海天气"), "上海天气")
        u = build_search_url("帮我在哔哩哔哩在里面搜索那个小姐姐跳舞的视频。")
        self.assertIsNotNone(u)
        self.assertEqual(parse_qs(urlparse(u).query)["keyword"][0], "小姐姐跳舞的视频")

    def test_match_direct_open_app_blacklist_and_negation(self):
        self.assertEqual(match_direct_open_app("我看不见哦打开我的谷歌浏览器哈。"), "谷歌浏览器")
        self.assertEqual(match_direct_open_app("打开备忘录"), "备忘录")
        self.assertEqual(match_direct_open_app("启动 Chrome"), "Chrome")
        self.assertEqual(match_direct_open_app("帮我打开一下网易云音乐"), "网易云音乐")
        self.assertEqual(match_direct_open_app("启动 Steam"), "Steam")
        self.assertEqual(match_direct_open_app("打开QQ。"), "QQ")
        self.assertIsNone(match_direct_open_app("帮我打开。"))
        self.assertIsNone(match_direct_open_app("打开那个什么"))
        self.assertIsNone(match_direct_open_app("打开网站"))
        self.assertIsNone(match_direct_open_app("帮我打开删除文件功能"))
        u_fg = build_search_url("帮我搜一下周杰伦的歌", fg="Google Chrome | 哔哩哔哩")
        self.assertTrue(u_fg.startswith("https://search.bilibili.com/all?keyword="), u_fg)
        self.assertIsNone(match_direct_open_app("不要打开谷歌浏览器"))
        self.assertIsNone(match_direct_open_app("帮我搜一下谷歌浏览器"))
        self.assertIsNone(match_direct_open_app("点击 knowledge 按钮"))

    async def test_app_hotkey_open_shortcut_skips_planner(self):
        sess, ws = _make_session({
            "intent": "command", "intent_prob": 0.827, "space": "app_hotkey", "space_prob": 0.884,
        })
        ws.on_send = _auto_reply_exec(sess, {"ok": True, "detail": "opened"})
        planner = AsyncMock()
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(io.StringIO()):
            await sess.dispatch_utterance("我看不见哦打开我的谷歌浏览器哈。")
            if sess.active_task is not None:
                await asyncio.wait_for(sess.active_task, timeout=2.0)
        planner.assert_not_awaited()
        batches = [m for m in ws.sent if m.get("type") == "exec_batch"]
        self.assertEqual(len(batches), 1)
        self.assertEqual(batches[0]["actions"][0]["act"], "open_app")
        self.assertEqual(batches[0]["actions"][0]["app"], "谷歌浏览器")
        speaks = [m["text"] for m in ws.sent if m.get("type") == "speak_text"]
        self.assertEqual(speaks, ["已为你打开谷歌浏览器"])

class FocusAndSteeringGuardTests(unittest.IsolatedAsyncioTestCase):
    async def test_focus_or_open_not_found_stops_immediately(self):
        for err in ("focus_not_found: 未找到窗口 QQ", "open_app_failed: open:NOT_FOUND:QQ"):
            sess, ws = _make_session({"intent": "fallback"})
            ws.on_send = _auto_reply_exec(sess, {"ok": False, "error": err})
            plan = {
                "addressed": True, "done": True, "sensitive": False, "speak": "好的已打开",
                "actions": [{"act": "open_app", "app": "QQ"}],
            }
            planner = AsyncMock(return_value=(dict(plan), 20.0, "fast"))
            with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(io.StringIO()):
                await sess.dispatch_utterance("打开QQ", force_direct=True)
                await asyncio.wait_for(sess.active_task, timeout=2.0)
            self.assertEqual(planner.await_count, 1)
            self.assertFalse(any(m.get("text") == "好的已打开" for m in ws.sent if m.get("type") == "speak_text"))
            caps = [m.get("caption", "") for m in ws.sent if m.get("type") == "state" and m.get("state") == "listening"]
            self.assertTrue(any("这步没做成" in c for c in caps), f"missing honest caption for {err}: {caps}")

    async def test_new_typed_command_while_acting_supersedes_not_swallowed(self):
        sess, ws = _make_session({"intent": "fallback"})
        planner = AsyncMock(return_value=({"addressed": True, "done": True, "sensitive": False, "speak": "好的", "actions": []}, 10.0, "fast"))
        dummy_old = asyncio.create_task(asyncio.sleep(5.0))
        sess.active_task = dummy_old
        try:
            with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(io.StringIO()):
                await sess.dispatch_utterance("打开谷歌浏览器", force_direct=True)
                new_task = sess.active_task
                self.assertIsNot(new_task, dummy_old)
                await asyncio.wait_for(new_task, timeout=2.0)
            self.assertEqual(planner.await_count, 1)
            self.assertNotIn("打开谷歌浏览器", sess.live_steering)
            self.assertFalse(any(m.get("type") == "steering_ack" for m in ws.sent))
        finally:
            dummy_old.cancel()
            try:
                await dummy_old
            except asyncio.CancelledError:
                pass


class TypeGroupAndLoopBreakTests(unittest.IsolatedAsyncioTestCase):
    def test_type_after_click_keeps_pair_and_dropped_type_cancels_clicks(self):
        kept, reasons = sanitize_actions(
            [
                {"act": "click", "x": 962, "y": 662},
                {"act": "type", "text": "你好呀", "clear": True, "press_enter": True},
            ],
            _page_uia(),
            "帮我回复一下他",
        )
        self.assertEqual([a["act"] for a in kept], ["click", "type"])
        self.assertEqual(reasons, [])
        kept2, reasons2 = sanitize_actions(
            [
                {"act": "click", "x": 962, "y": 662},
                {"act": "type", "text": "  ", "clear": True},
            ],
            _page_uia(),
            "帮我回复一下他",
        )
        self.assertEqual(kept2, [])
        self.assertTrue(any("配套" in r for r in reasons2))

    async def test_run_turn_loop_breaker_stops_third_repeated_click(self):
        sess, ws = _make_session({"intent": "fallback"})
        ws.on_send = _auto_reply_exec(sess, {"ok": True, "detail": "click(962,662)", "win_ctx": sess.win_ctx})
        plan = {
            "addressed": True, "done": False, "sensitive": False, "speak": "",
            "actions": [{"act": "click", "x": 500, "y": 600}],
        }
        planner = AsyncMock(return_value=(dict(plan), 10.0, "fast"))
        buf = io.StringIO()
        with patch.object(gateway, "_plan_skydive_windows_batch", planner), contextlib.redirect_stdout(buf):
            sess.turn_id = 1
            await sess.run_turn(1, "帮我回复一下他", force_addressed=True)
        self.assertEqual(planner.await_count, 2, "third repeated click-only batch must be blocked before execution")
        self.assertEqual(len([m for m in ws.sent if m.get("type") == "exec_batch"]), 2)
        speaks = [m.get("text") for m in ws.sent if m.get("type") == "speak_text"]
        self.assertTrue(any("连续点击同一位置没有进展" in s for s in speaks), f"missing loop-break speak: {speaks}")
        self.assertIn("[LOOP-BREAK]", buf.getvalue())

    def test_prompt_scopes_keyword_fidelity_to_search_and_allows_drafting(self):
        p = gateway.SKYDIVE_SYSTEM_CONTROL_MAC
        self.assertIn("仅限搜索关键词", p)
        self.assertIn("代写输入任务", p)
        self.assertIn("GOAL_UTTERANCE", p)
        self.assertIn("默认推荐词", p)


if __name__ == "__main__":
    unittest.main()
