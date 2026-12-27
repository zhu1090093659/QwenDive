"""Speed and search-accuracy regression tests for macOS gateway and voice gating.

Pure stdlib unittest; never posts real keystrokes or calls live Strata.
"""
from __future__ import annotations

import contextlib
import io
import json
import os
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, MagicMock, patch

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

os.environ.setdefault("QWENDIVE_CPU_GATEWAY", "1")

from server import gateway  # noqa: E402
from server.voice_pipeline import fast_addressee_screen  # noqa: E402


class _FakeStreamResp:
    def __init__(self, payload: dict) -> None:
        self._payload = payload

    def raise_for_status(self) -> None:
        return None

    async def aiter_lines(self):
        chunk = {"choices": [{"delta": {"content": json.dumps(self._payload, ensure_ascii=False)}}]}
        yield "data: " + json.dumps(chunk, ensure_ascii=False)
        yield "data: [DONE]"


class _FakeHttp:
    def __init__(self, payload: dict) -> None:
        self._payload = payload
        self.payloads: list[dict] = []

    def stream(self, method: str, url: str, json: dict | None = None, **kwargs):
        self.payloads.append(json or {})

        @contextlib.asynccontextmanager
        async def _cm():
            yield _FakeStreamResp(self._payload)

        return _cm()


class SpeedSchemaAndPromptTests(unittest.TestCase):
    def test_step_schema_keeps_13_actions_and_minimal_required(self):
        self.assertEqual(len(gateway.ACTION_TYPES), 13)
        self.assertEqual(
            gateway.QWENDIVE_STEP_SCHEMA["required"],
            ["addressed", "done", "sensitive", "speak", "actions"],
        )
        items = gateway.QWENDIVE_STEP_SCHEMA["properties"]["actions"]["items"]
        self.assertEqual(items["properties"]["act"]["enum"], gateway.ACTION_TYPES)
        # Optional ledger fields remain allowed by schema for genuine long-horizon runs.
        for opt in ("plan", "completed", "next_step", "progress", "explanation"):
            self.assertIn(opt, gateway.QWENDIVE_STEP_SCHEMA["properties"])

    def test_mac_prompt_keyword_fidelity_atomic_type_and_minimal_rules(self):
        for prompt in (gateway.SKYDIVE_SYSTEM_CONTROL_MAC, gateway.SKYDIVE_SYSTEM_ANNOTATE_MAC):
            self.assertIn("GOAL_UTTERANCE", prompt)
            self.assertIn("默认推荐词", prompt)
            self.assertIn("占位提示", prompt)
            self.assertIn("笔吧评测室·14小时前更新", prompt)
            self.assertIn("UIA_CONTROLS", prompt)
            self.assertIn("press_enter:true", prompt)
            self.assertIn("clear:true", prompt)
            self.assertIn("click_first:true", prompt)
            self.assertIn("严禁拆成 click 一轮", prompt)
            self.assertIn("DO NOT output plan, completed, next_step, progress", prompt)
            self.assertNotIn("NEVER set `done:true` until EVERY milestone", prompt)
            for act in gateway.ACTION_TYPES:
                self.assertIn(f'"act":"{act}"', prompt)


class MaxTokensTests(unittest.IsolatedAsyncioTestCase):
    async def test_max_tokens_fast_220_and_plan_480(self):
        reply = {
            "addressed": True, "done": True, "sensitive": False, "speak": "已为你搜索",
            "actions": [{"act": "type", "x": 520, "y": 90, "text": "小姐姐跳舞", "clear": True, "press_enter": True, "click_first": True}],
        }
        win_ctx = {"screen_w": 1920, "screen_h": 1080, "foreground_title": "Google Chrome | 哔哩哔哩", "uia": []}

        fake_fast = _FakeHttp(reply)
        with patch.object(gateway, "_http", fake_fast):
            plan, _ms, track = await gateway._plan_skydive_windows_batch(
                frame_b64="aGVsbG8=", user_text="帮我搜一下小姐姐跳舞的视频",
                history=[], win_ctx=win_ctx, platform="macos",
            )
        self.assertEqual(track, "fast")
        self.assertIsNotNone(plan)
        self.assertEqual(fake_fast.payloads[0]["max_tokens"], 220)

        fake_plan = _FakeHttp(reply)
        with patch.object(gateway, "_http", fake_plan):
            _plan, _ms2, track2 = await gateway._plan_skydive_windows_batch(
                frame_b64="aGVsbG8=", user_text="帮我整理文件然后总结结果",
                history=[], win_ctx=win_ctx, platform="macos",
            )
        self.assertEqual(track2, "plan")
        self.assertEqual(fake_plan.payloads[0]["max_tokens"], 480)


class CompoundGoalTests(unittest.TestCase):
    def test_single_search_goals_not_compound(self):
        for text in (
            "帮我搜一下小姐姐跳舞的视频",
            "用哔哩哔哩这个搜索框搜 小姐姐跳舞的视频",
            "帮我搜一下再见爱人的视频",
            "搜一下并蒂莲",
            "在B站搜索原神攻略",
            "帮我搜索这个单词",
        ):
            with self.subTest(text=text):
                self.assertFalse(gateway._is_compound_goal(text))
                self.assertTrue(gateway._is_single_search_goal(text))

    def test_true_multi_step_chains_stay_compound(self):
        for text in (
            "打开浏览器然后搜索跳舞",
            "帮我搜一下周杰伦的歌然后播放第一首",
            "搜一下笔记本评测并播放第一个视频",
            "帮我搜一下天气并且截图",
        ):
            with self.subTest(text=text):
                self.assertTrue(gateway._is_compound_goal(text))
                self.assertFalse(gateway._is_single_search_goal(text))


def _make_session(plans: list[dict]):
    with patch.object(gateway, "CPU_GATEWAY_ONLY", True):
        sess = gateway.NativeSkydiveSession(MagicMock(), None, None)
    sess.client_platform = "macos"
    sess.turn_id = 1
    ctx = {"screen_w": 1920, "screen_h": 1080, "foreground_title": "Google Chrome | 哔哩哔哩", "open_windows": [], "uia": []}
    sess.win_ctx = ctx
    sess.request_fresh_frame = AsyncMock(return_value=("aGVsbG8=", ctx))
    sess.execute_batch_on_client = AsyncMock(return_value={"ok": True, "win_ctx": ctx, "detail": "ok"})
    sess.speak = AsyncMock(return_value=None)
    sess.send_json = AsyncMock(return_value=None)
    planner = AsyncMock(side_effect=[(item, 12.0, "fast") for item in plans])
    return sess, planner


class DoneLedgerGuardTests(unittest.IsolatedAsyncioTestCase):
    async def test_omitted_plan_done_true_not_blocked_by_stale_goal_plan(self):
        type_action = {"act": "type", "x": 520, "y": 90, "text": "小姐姐跳舞", "clear": True, "press_enter": True, "click_first": True}
        plans = [
            {
                "addressed": True, "done": False, "sensitive": False, "speak": "",
                "plan": ["打开B站", "输入关键词", "确认搜索结果"],
                "completed": [], "next_step": "输入关键词并搜索",
                "actions": [{"act": "open_app", "app": "https://www.bilibili.com"}],
            },
            {
                "addressed": True, "done": True, "sensitive": False, "speak": "已为你搜索",
                "actions": [type_action],
            },
        ]
        sess, planner = _make_session(plans)
        buf = io.StringIO()
        with patch.object(gateway, "_plan_skydive_windows_batch", new=planner), contextlib.redirect_stdout(buf):
            await sess.run_turn(1, "帮我搜一下小姐姐跳舞的视频", force_addressed=True)
        self.assertEqual(planner.await_count, 2)
        self.assertEqual(sess.execute_batch_on_client.await_count, 2)
        second_batch = sess.execute_batch_on_client.await_args_list[1].args[0]
        self.assertEqual(second_batch[0]["act"], "type")
        self.assertEqual(second_batch[0]["text"], "小姐姐跳舞")
        log = buf.getvalue()
        self.assertIn("[TURN 1.2 FAST]", log)
        self.assertNotIn("[TURN 1.3", log)
        line_12 = next(line for line in log.splitlines() if "[TURN 1.2 " in line)
        self.assertIn("done=True", line_12)

    async def test_single_search_open_url_with_re_char_finishes_one_step(self):
        # Previously _is_compound_goal matched "再" inside "再见" and forced open_app-only step to done=False.
        plan1 = {
            "addressed": True, "done": True, "sensitive": False, "speak": "已为你搜索",
            "actions": [{"act": "open_app", "app": "https://search.bilibili.com/all?keyword=再见爱人", "label": "直达搜索"}],
        }
        sess, planner = _make_session([plan1])
        with patch.object(gateway, "_plan_skydive_windows_batch", new=planner), contextlib.redirect_stdout(io.StringIO()):
            await sess.run_turn(1, "帮我搜一下再见爱人的视频", force_addressed=True)
        self.assertEqual(planner.await_count, 1)
        self.assertEqual(sess.execute_batch_on_client.await_count, 1)

    async def test_single_search_page_type_omitting_plan_finishes_one_step(self):
        plan1 = {
            "addressed": True, "done": True, "sensitive": False, "speak": "已为你搜索",
            "actions": [{"act": "type", "x": 520, "y": 90, "text": "小姐姐跳舞", "clear": True, "press_enter": True, "click_first": True}],
        }
        sess, planner = _make_session([plan1])
        with patch.object(gateway, "_plan_skydive_windows_batch", new=planner), contextlib.redirect_stdout(io.StringIO()):
            await sess.run_turn(1, "帮我搜一下小姐姐跳舞的视频", force_addressed=True)
        self.assertEqual(planner.await_count, 1)
        self.assertEqual(sess.execute_batch_on_client.await_count, 1)

    async def test_explicit_next_step_still_holds_done_false(self):
        plans = [
            {
                "addressed": True, "done": True, "sensitive": False, "speak": "先打开",
                "next_step": "继续输入关键词搜索",
                "actions": [{"act": "open_app", "app": "https://www.bilibili.com"}],
            },
            {
                "addressed": True, "done": True, "sensitive": False, "speak": "已为你搜索",
                "actions": [{"act": "type", "x": 520, "y": 90, "text": "小姐姐跳舞", "clear": True, "press_enter": True, "click_first": True}],
            },
        ]
        sess, planner = _make_session(plans)
        buf = io.StringIO()
        with patch.object(gateway, "_plan_skydive_windows_batch", new=planner), contextlib.redirect_stdout(buf):
            await sess.run_turn(1, "帮我搜一下小姐姐跳舞的视频然后看看结果标题", force_addressed=True)
        self.assertEqual(planner.await_count, 2)
        line_11 = next(line for line in buf.getvalue().splitlines() if "[TURN 1.1 " in line)
        self.assertIn("done=False", line_11)


class FastAddresseeFragmentTests(unittest.TestCase):
    def _screen(self, text: str, **kw):
        args = dict(
            rms_peak=0.08, in_followup=False, pending_approval=False, is_acting=False,
            listen_mode="smart", voiceprint_zone="owner", in_call=False,
        )
        args.update(kw)
        return fast_addressee_screen(text, **args)

    def test_short_noun_fragments_ignored_in_non_followup_smart(self):
        for text in ("我的谷歌浏览器。", "我的谷歌浏览器", "这个浏览器", "那个窗口。", "谷歌浏览器", "桌面上的文件夹"):
            with self.subTest(text=text):
                dec, reason = self._screen(text)
                self.assertEqual(dec, "ignore")
                self.assertEqual(reason, "非追问短名词碎片")

    def test_fragment_rule_never_swallows_real_short_commands(self):
        self.assertEqual(self._screen("停止")[0], "llm_judge")
        self.assertEqual(self._screen("停止", is_acting=True)[0], "pass")
        self.assertEqual(self._screen("确认")[0], "llm_judge")
        self.assertEqual(self._screen("确认", pending_approval=True)[0], "pass")
        self.assertEqual(self._screen("取消")[0], "llm_judge")
        self.assertEqual(self._screen("取消", pending_approval=True)[0], "pass")
        # "可以" keeps its pre-existing PURE_FILLER_EXACT non-executing behavior (never triggers an action turn).
        self.assertEqual(self._screen("可以"), ("ignore", "语气词/附和"))
        self.assertEqual(self._screen("可以", pending_approval=True)[0], "pass")
        self.assertEqual(self._screen("打开浏览器")[0], "pass")
        self.assertEqual(self._screen("回到首页")[0], "pass")
        self.assertEqual(self._screen("暂停", is_acting=True)[0], "pass")
        self.assertEqual(self._screen("暂停", is_acting=False)[0], "llm_judge")
        self.assertEqual(self._screen("播放")[0], "llm_judge")

    def test_fragment_rule_respects_followup_in_call_and_modes(self):
        self.assertEqual(self._screen("我的谷歌浏览器", in_followup=True, voiceprint_zone="owner")[0], "pass")
        self.assertEqual(self._screen("我的谷歌浏览器", in_followup=True, voiceprint_zone="other")[0], "llm_judge")
        self.assertEqual(self._screen("我的谷歌浏览器", in_call=True)[0], "llm_judge")
        self.assertEqual(self._screen("我的谷歌浏览器", listen_mode="always")[0], "pass")
        dec_wake, reason_wake = self._screen("我的谷歌浏览器", listen_mode="wake")
        self.assertEqual((dec_wake, reason_wake), ("ignore", "未含唤醒词"))


if __name__ == "__main__":
    unittest.main()
