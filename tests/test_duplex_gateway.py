"""Full-duplex gateway tests: incremental JSON, local_partial preemption, stream compact JSON.

Pure stdlib unittest; every HTTP / Strata / WebSocket boundary is mocked (no real inference).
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

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

os.environ.setdefault('QWENDIVE_CPU_GATEWAY', '1')

from server import gateway  # noqa: E402
from server.duplex_runtime import (  # noqa: E402
    IncrementalJSONObjectExtractor,
    StrataSlotGate,
    classify_partial,
    is_noise_utterance,
)
from server.voice_pipeline import has_early_preempt  # noqa: E402


class IncrementalExtractorTests(unittest.TestCase):
    def test_simple_single_chunk(self):
        ext = IncrementalJSONObjectExtractor()
        self.assertEqual(ext.feed('{"a": 1, "b": [2, 3]}'), '{"a": 1, "b": [2, 3]}')
        self.assertTrue(ext.done)
        self.assertFalse(ext.failed)
        self.assertEqual(ext.feed('{"c": 2}'), None)

    def test_markdown_fence_and_surrounding_prose(self):
        raw = 'Sure, here you go:\n```json\n{"addressed":true,"actions":[]}\n```\nDone! {"second":1}'
        ext = IncrementalJSONObjectExtractor()
        out = None
        for i in range(0, len(raw), 5):
            r = ext.feed(raw[i : i + 5])
            if r is not None:
                out = r
        self.assertEqual(out, '{"addressed":true,"actions":[]}')
        self.assertEqual(json.loads(out), {'addressed': True, 'actions': []})

    def test_strings_with_braces_escaped_quotes_and_backslashes(self):
        obj = {'speak': '含 {括号} 和 } 还有 "引号" 与反斜杠 \\', 'actions': [{'act': 'type', 'text': '{"}'}]}
        raw = json.dumps(obj, ensure_ascii=False)
        ext = IncrementalJSONObjectExtractor()
        got = None
        for ch in raw:
            r = ext.feed(ch)
            if r is not None:
                self.assertIsNone(got)
                got = r
        self.assertEqual(got, raw)
        self.assertEqual(json.loads(got), obj)

    def test_split_at_every_prefix_boundary(self):
        obj = {'a': [1, {'b': 'x}'}], 'actions': [{'act': 'click', 'x': 500, 'y': 600}]}
        raw = json.dumps(obj, ensure_ascii=False)
        for cut in range(1, len(raw)):
            with self.subTest(cut=cut):
                ext = IncrementalJSONObjectExtractor()
                self.assertIsNone(ext.feed(raw[:cut]))
                self.assertFalse(ext.done)
                tail = ext.feed(raw[cut:])
                self.assertEqual(tail, raw)
                self.assertTrue(ext.done)

    def test_prefix_quoted_braces_ignored(self):
        ext = IncrementalJSONObjectExtractor()
        out = ext.feed('Use "{not_json}" example: {"ok": true} trailing } more')
        self.assertEqual(out, '{"ok": true}')

    def test_nested_objects_and_actions_array(self):
        obj = {
            'addressed': True,
            'plan': ['open', 'type'],
            'meta': {'nested': {'deeper': {'k': '}'}}},
            'actions': [{'act': 'type', 'text': 'a{b}c', 'clear': True}],
        }
        raw = json.dumps(obj)
        ext = IncrementalJSONObjectExtractor()
        pieces = [raw[i : i + 3] for i in range(0, len(raw), 3)]
        results = [r for r in (ext.feed(p) for p in pieces) if r is not None]
        self.assertEqual(results, [raw])

    def test_only_first_object_returned(self):
        ext = IncrementalJSONObjectExtractor()
        self.assertEqual(ext.feed('{"a":1}{"b":2}'), '{"a":1}')
        self.assertTrue(ext.done)

    def test_no_open_brace_stays_open(self):
        ext = IncrementalJSONObjectExtractor()
        self.assertIsNone(ext.feed('Here is the plan: '))
        self.assertFalse(ext.done)
        self.assertFalse(ext.failed)

    def test_unclosed_finish_fails_safely(self):
        ext = IncrementalJSONObjectExtractor()
        self.assertIsNone(ext.feed('{"a": "unterminated )))))}'))
        self.assertIsNone(ext.finish())
        self.assertTrue(ext.failed)
        self.assertFalse(ext.done)

    def test_empty_and_whitespace_chunks(self):
        ext = IncrementalJSONObjectExtractor()
        for chunk in ('', '   ', '\n', '```json', '\n'):
            self.assertIsNone(ext.feed(chunk))
        self.assertEqual(ext.feed('{"x":"}"}'), '{"x":"}"}')

    def test_max_chars_guard_fails_closed(self):
        ext = IncrementalJSONObjectExtractor(max_chars=32)
        self.assertIsNone(ext.feed('{"text":"' + 'a' * 60))
        self.assertTrue(ext.failed)
        self.assertFalse(ext.done)
        self.assertIsNone(ext.feed('}'))


class PartialClassifierTests(unittest.TestCase):
    def test_short_or_punctuation_ignored(self):
        for txt in ('', '，。', ' ', '嗯', '.'):
            self.assertEqual(
                classify_partial(txt, is_active=True, planning_in_flight=True, early_preempt_fn=has_early_preempt),
                'ignore',
            )
        self.assertTrue(is_noise_utterance('，。'))

    def test_stop_words_trigger_stop_when_active(self):
        for txt in ('停一下', '暂停', '立刻停', '别动', '别点', '停止', '停下', '取消', '算了', '别动，停下'):
            with self.subTest(txt=txt):
                self.assertEqual(
                    classify_partial(txt, is_active=True, planning_in_flight=False, early_preempt_fn=has_early_preempt),
                    'stop',
                )

    def test_early_preempt_short_phrase_and_speaking(self):
        self.assertEqual(
            classify_partial('等一下', is_active=True, planning_in_flight=True, early_preempt_fn=has_early_preempt),
            'stop',
        )
        self.assertEqual(
            classify_partial('暂停一下', is_active=False, planning_in_flight=False, is_speaking=True, early_preempt_fn=has_early_preempt),
            'stop',
        )

    def test_stop_ignored_when_idle_and_not_speaking(self):
        self.assertEqual(
            classify_partial('别动，停下', is_active=False, planning_in_flight=False, is_speaking=False, early_preempt_fn=has_early_preempt),
            'ignore',
        )

    def test_goal_prefix_and_containment_never_preempt_or_self_stop(self):
        goal = '帮我搜一下小姐姐跳舞的视频'
        for partial in ('帮我搜一下', '帮我搜一下小姐姐跳舞', '帮我搜一下小姐姐跳舞的视频'):
            with self.subTest(partial=partial):
                self.assertEqual(
                    classify_partial(partial, is_active=True, planning_in_flight=True, goal_text=goal, early_preempt_fn=has_early_preempt),
                    'ignore',
                )
        self.assertEqual(
            classify_partial('取消明天', is_active=True, planning_in_flight=True, goal_text='取消明天的闹钟并重新设置', early_preempt_fn=has_early_preempt),
            'ignore',
        )

    def test_planning_correction_triggers_preempt(self):
        for partial in ('不是，改成搜林俊杰的歌', '不要搜周杰伦了', '换关键词搜索', '打开浏览器重新来', '等等，不是这个'):
            with self.subTest(partial=partial):
                self.assertEqual(
                    classify_partial(partial, is_active=True, planning_in_flight=True, goal_text='帮我搜一下周杰伦的歌', early_preempt_fn=has_early_preempt),
                    'preempt',
                )

    def test_preempt_requires_planning_and_min_length(self):
        self.assertEqual(
            classify_partial('不是，改成搜林俊杰', is_active=True, planning_in_flight=False, goal_text='帮我搜周杰伦', early_preempt_fn=has_early_preempt),
            'ignore',
        )
        self.assertEqual(
            classify_partial('换歌', is_active=True, planning_in_flight=True, goal_text='帮我搜周杰伦', early_preempt_fn=has_early_preempt),
            'ignore',
        )
        self.assertEqual(
            classify_partial('今天天气怎么样', is_active=True, planning_in_flight=True, goal_text='帮我搜周杰伦', early_preempt_fn=has_early_preempt),
            'ignore',
        )


class SlotGateTests(unittest.IsolatedAsyncioTestCase):
    async def test_initial_wait_is_instant(self):
        gate = StrataSlotGate(cooldown_s=0.55)
        t0 = time.perf_counter()
        await gate.wait_turn()
        self.assertLess(time.perf_counter() - t0, 0.02)

    async def test_concurrent_waiters_share_cooldown_without_stacking(self):
        gate = StrataSlotGate(cooldown_s=0.2)
        gate.note_cancel()
        t0 = time.perf_counter()
        res = await asyncio.wait_for(asyncio.gather(gate.wait_turn(), gate.wait_turn(), gate.wait_turn()), timeout=1.0)
        dt = time.perf_counter() - t0
        self.assertGreaterEqual(dt, 0.18)
        self.assertLess(dt, 0.45)
        self.assertGreater(res[0], 0.0)
        self.assertEqual(res[2], 0.0)


def _sse_lines(deltas, done=True):
    out = []
    for d in deltas:
        if d is None:
            out.append(': keepalive')
            continue
        out.append('data: ' + json.dumps({'choices': [{'delta': {'content': d}}]}, ensure_ascii=False))
    if done:
        out.append('data: [DONE]')
    return out


class _FakeStreamResp:
    def __init__(self, lines, tracker):
        self._lines = lines
        self._tracker = tracker

    def raise_for_status(self):
        return None

    async def aiter_lines(self):
        for line in self._lines:
            self._tracker['yielded'] += 1
            yield line


class _FakeStreamHttp:
    def __init__(self, batches):
        self._batches = list(batches)
        self.payloads = []
        self.trackers = []

    def stream(self, method, url, json=None, **kwargs):
        self.payloads.append(json or {})
        idx = len(self.payloads) - 1
        lines = self._batches[idx] if idx < len(self._batches) else []
        tracker = {'yielded': 0, 'closed': False}
        self.trackers.append(tracker)
        resp = _FakeStreamResp(lines, tracker)

        @contextlib.asynccontextmanager
        async def _cm():
            try:
                yield resp
            finally:
                tracker['closed'] = True

        return _cm()


class StreamCompactPlanTests(unittest.IsolatedAsyncioTestCase):
    async def test_stream_json_payload_and_early_close(self):
        plan = {
            'addressed': True, 'done': True, 'sensitive': False, 'speak': '已为你搜索',
            'actions': [{'act': 'type', 'x': 520, 'y': 90, 'text': '周杰伦', 'clear': True, 'press_enter': True}],
        }
        compact = json.dumps(plan, ensure_ascii=False, separators=(',', ':'))
        deltas = [compact[:18], compact[18:47], compact[47:], 'EXTRA_TRAILING_TEXT', '{"second":1}']
        fake = _FakeStreamHttp([_sse_lines(deltas)])
        win_ctx = {'screen_w': 1920, 'screen_h': 1080, 'foreground_title': 'Safari', 'uia': []}
        with patch.object(gateway, '_http', fake), patch.object(gateway, '_STRATA_SLOT_GATE', StrataSlotGate(0.0)):
            parsed, llm_ms, track = await gateway._plan_skydive_windows_batch(
                frame_b64='aGVsbG8=', user_text='帮我搜一下周杰伦', history=[], win_ctx=win_ctx,
                platform='macos', stream_json=True,
            )
        self.assertIsNotNone(parsed)
        self.assertEqual(parsed['actions'], plan['actions'])
        self.assertEqual(parsed['speak'], '已为你搜索')
        self.assertGreaterEqual(llm_ms, 0.0)
        self.assertEqual(track, 'fast')
        self.assertEqual(fake.trackers[0]['yielded'], 3)
        self.assertTrue(fake.trackers[0]['closed'])
        p = fake.payloads[0]
        self.assertNotIn('response_format', p)
        self.assertTrue(p['stream'])
        self.assertEqual(p['temperature'], 0.1)
        self.assertEqual(p['max_tokens'], 220)
        self.assertEqual(p['stop'], ['\n\n\n'])
        self.assertEqual(p['messages'][0]['content'], gateway.SKYDIVE_SYSTEM_CONTROL_MAC)
        user_txt = p['messages'][1]['content'][1]['text']
        self.assertIn('只输出一个紧凑单行 JSON 对象', user_txt)
        self.assertTrue(user_txt.startswith('STEP:'))

    async def test_stream_json_plan_track_max_tokens_480_and_fences(self):
        plan = {'addressed': True, 'done': True, 'sensitive': False, 'speak': '好的', 'actions': []}
        full = json.dumps(plan)
        deltas = ['```json\n', full[:12], full[12:], '\n```\n']
        fake = _FakeStreamHttp([_sse_lines(deltas)])
        win_ctx = {'screen_w': 1920, 'screen_h': 1080, 'foreground_title': 'Finder', 'uia': []}
        with patch.object(gateway, '_http', fake), patch.object(gateway, '_STRATA_SLOT_GATE', StrataSlotGate(0.0)):
            parsed, _ms, track = await gateway._plan_skydive_windows_batch(
                frame_b64='aGVsbG8=', user_text='帮我整理文件然后总结结果', history=[], win_ctx=win_ctx,
                platform='macos', stream_json=True,
            )
        self.assertEqual(track, 'plan')
        self.assertEqual(fake.payloads[0]['max_tokens'], 480)
        self.assertEqual(parsed, dict(plan))
        self.assertEqual(fake.trackers[0]['yielded'], 3)

    async def test_stream_fallback_to_json_schema_on_unclosed(self):
        good = {'addressed': True, 'done': True, 'sensitive': False, 'speak': '好', 'actions': []}
        batches = [
            _sse_lines(['{"addressed": true, "actions": [']),
            _sse_lines([json.dumps(good)]),
        ]
        fake = _FakeStreamHttp(batches)
        win_ctx = {'screen_w': 1920, 'screen_h': 1080, 'foreground_title': 'Safari', 'uia': []}
        with patch.object(gateway, '_http', fake), patch.object(gateway, '_STRATA_SLOT_GATE', StrataSlotGate(0.0)):
            parsed, _ms, _track = await gateway._plan_skydive_windows_batch(
                frame_b64='aGVsbG8=', user_text='点击确定', history=[], win_ctx=win_ctx,
                platform='macos', stream_json=True,
            )
        self.assertEqual(parsed['actions'], [])
        self.assertEqual(len(fake.payloads), 2)
        self.assertNotIn('response_format', fake.payloads[0])
        self.assertIn('response_format', fake.payloads[1])
        self.assertEqual(fake.payloads[1]['response_format']['json_schema']['schema'], gateway.QWENDIVE_STEP_SCHEMA)
        self.assertNotIn('只输出一个紧凑单行 JSON 对象', fake.payloads[1]['messages'][1]['content'][1]['text'])

    async def test_stream_fallback_on_balanced_but_invalid_json(self):
        good = {'addressed': True, 'done': True, 'sensitive': False, 'speak': '好', 'actions': []}
        fake = _FakeStreamHttp([_sse_lines(['{"addressed": bad_token}']), _sse_lines([json.dumps(good)])])
        with patch.object(gateway, '_http', fake), patch.object(gateway, '_STRATA_SLOT_GATE', StrataSlotGate(0.0)):
            parsed, _ms, _ = await gateway._plan_skydive_windows_batch(
                frame_b64='aGVsbG8=', user_text='点击确定', history=[], win_ctx={}, platform='macos', stream_json=True,
            )
        self.assertIsNotNone(parsed)
        self.assertEqual(len(fake.payloads), 2)
        self.assertIn('response_format', fake.payloads[1])

    async def test_default_none_keeps_schema_contract(self):
        good = {'addressed': True, 'done': True, 'sensitive': False, 'speak': '好', 'actions': []}
        fake = _FakeStreamHttp([_sse_lines([json.dumps(good)])])
        with patch.object(gateway, '_http', fake):
            parsed, _ms, _ = await gateway._plan_skydive_windows_batch(
                frame_b64='aGVsbG8=', user_text='点击确定', history=[], win_ctx={}, platform='macos',
            )
        self.assertIsNotNone(parsed)
        self.assertEqual(len(fake.payloads), 1)
        self.assertIn('response_format', fake.payloads[0])
        self.assertNotIn('stop', fake.payloads[0])

    def test_stream_plan_env_and_platform_switch(self):
        with patch.dict(os.environ, {'QWENDIVE_STREAM_PLAN': '1'}):
            self.assertTrue(gateway._stream_plan_enabled('macos'))
            self.assertFalse(gateway._stream_plan_enabled('windows'))
        with patch.dict(os.environ, {'QWENDIVE_STREAM_PLAN': '0'}):
            self.assertFalse(gateway._stream_plan_enabled('macos'))
        env = dict(os.environ)
        env.pop('QWENDIVE_STREAM_PLAN', None)
        with patch.dict(os.environ, env, clear=True):
            self.assertTrue(gateway._stream_plan_enabled('macos'))


class _FakeWS:
    def __init__(self):
        self.sent = []
        self.query_params = {'token': gateway.LAPTOP_AGENT_TOKEN}

    async def send_json(self, payload):
        self.sent.append(payload)

    async def accept(self):
        return None

    async def close(self, code=1000):
        return None


def _make_session(cooldown_s=0.0):
    with patch.object(gateway, 'CPU_GATEWAY_ONLY', True):
        ws = _FakeWS()
        sess = gateway.NativeSkydiveSession(ws, None, None)
    sess.slot_gate = StrataSlotGate(cooldown_s=cooldown_s)
    sess.client_platform = 'macos'
    sess.jev_router = False
    return sess, ws


class DuplexPreemptionTests(unittest.IsolatedAsyncioTestCase):
    async def test_partial_stop_cancels_active_task_and_exec_futures(self):
        sess, ws = _make_session()
        sess.turn_id = 4

        async def _slow():
            await asyncio.sleep(30.0)

        t = asyncio.create_task(_slow())
        sess.active_task = t
        sess.planning_in_flight = True
        sess.goal_text = '打开浏览器搜索新闻'
        await asyncio.sleep(0)
        fut = asyncio.get_running_loop().create_future()
        sess.pending_exec['r1'] = fut

        action = await sess.handle_partial_utterance('别动，停下')
        await asyncio.sleep(0.01)
        self.assertEqual(action, 'stop')
        self.assertTrue(t.cancelled())
        self.assertIsNone(sess.active_task)
        self.assertEqual(sess.turn_id, 5)
        self.assertFalse(sess.planning_in_flight)
        self.assertEqual(sess.goal_text, '')
        self.assertTrue(fut.done() and fut.result().get('error') == 'aborted')
        self.assertEqual(sess.pending_exec, {})
        self.assertGreater(sess.last_preempt_ts, 0.0)
        barge = [m for m in ws.sent if m.get('type') == 'barge_in']
        self.assertEqual(len(barge), 1)
        self.assertEqual(barge[0]['reason'], 'partial_stop')

    async def test_prefix_partial_does_not_disturb_running_task(self):
        sess, ws = _make_session()
        t = asyncio.create_task(asyncio.sleep(30.0))
        sess.active_task = t
        sess.planning_in_flight = True
        sess.goal_text = '帮我搜一下小姐姐跳舞的视频'
        try:
            action = await sess.handle_partial_utterance('帮我搜一下小姐姐跳舞')
            self.assertEqual(action, 'ignore')
            self.assertFalse(t.cancelled())
            self.assertFalse(t.done())
            self.assertFalse(any(m.get('type') == 'barge_in' for m in ws.sent))
            self.assertEqual(sess.last_partial_text, '帮我搜一下小姐姐跳舞')
            self.assertGreater(sess.last_partial_ts, 0.0)
        finally:
            t.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await t

    async def test_preempt_then_final_100ms_later_starts_new_turn_only(self):
        sess, ws = _make_session()
        sess.win_ctx = {'screen_w': 1920, 'screen_h': 1080, 'foreground_title': 'Safari', 'uia': []}
        sess.request_fresh_frame = AsyncMock(return_value=('aGVsbG8=', sess.win_ctx))
        old_goal = '帮我搜一下周杰伦的歌'
        final_txt = '不是，改成搜林俊杰的歌'
        new_plan = {
            'addressed': True, 'done': True, 'sensitive': False, 'speak': '已为你搜索林俊杰',
            'actions': [{'act': 'open_app', 'app': 'https://search.bilibili.com/all?keyword=%E6%9E%97%E4%BF%8A%E6%9D%B0'}],
        }
        first_started = asyncio.Event()
        first_cancelled = asyncio.Event()
        seen_texts = []
        stream_flags = []
        exec_calls = []

        async def _planner(*args, **kwargs):
            seen_texts.append(kwargs['user_text'])
            stream_flags.append(kwargs.get('stream_json'))
            if kwargs['user_text'] == old_goal:
                first_started.set()
                try:
                    await asyncio.sleep(30.0)
                except asyncio.CancelledError:
                    first_cancelled.set()
                    raise
                return None, 1.0, 'fast'
            return dict(new_plan), 25.0, 'fast'

        async def _exec(actions, mode='fast', **kw):
            exec_calls.append((actions, mode))
            return {'ok': True, 'win_ctx': sess.win_ctx, 'detail': 'ok'}

        sess.execute_batch_on_client = _exec
        with patch.object(gateway, '_plan_skydive_windows_batch', side_effect=_planner), patch.dict(
            os.environ, {'QWENDIVE_STREAM_PLAN': '1'}
        ), contextlib.redirect_stdout(io.StringIO()):
            await sess.dispatch_utterance(old_goal, rms_peak=0.08, force_direct=False)
            await asyncio.wait_for(first_started.wait(), timeout=1.0)
            self.assertTrue(sess.planning_in_flight)
            old_turn_id = sess.turn_id

            t0 = time.perf_counter()
            act = await sess.handle_partial_utterance(final_txt)
            local_preempt_ms = (time.perf_counter() - t0) * 1000.0
            self.assertEqual(act, 'preempt')
            self.assertLess(local_preempt_ms, 100.0)
            self.assertEqual(sess.turn_id, old_turn_id + 1)
            self.assertIsNone(sess.active_task)

            await asyncio.sleep(0.1)
            self.assertTrue(first_cancelled.is_set())
            self.assertEqual(exec_calls, [])

            await sess.dispatch_utterance(final_txt, rms_peak=0.08, force_direct=False)
            new_task = sess.active_task
            self.assertIsNotNone(new_task)
            await asyncio.wait_for(new_task, timeout=2.0)

        self.assertEqual(seen_texts, [old_goal, final_txt])
        self.assertEqual(stream_flags, [True, True])
        self.assertEqual(len(exec_calls), 1)
        self.assertEqual(exec_calls[0][0], new_plan['actions'])
        self.assertFalse(any('异常' in str(m.get('caption', '')) for m in ws.sent))
        barge_reasons = [m.get('reason') for m in ws.sent if m.get('type') == 'barge_in']
        self.assertIn('preempt_partial', barge_reasons)
        speaks = [m['text'] for m in ws.sent if m.get('type') == 'speak_text']
        self.assertEqual(speaks, ['已为你搜索林俊杰'])

    async def test_stop_partial_then_late_final_stop_echo_does_not_start_turn(self):
        sess, ws = _make_session()
        t = asyncio.create_task(asyncio.sleep(30.0))
        sess.active_task = t
        sess.goal_text = '打开浏览器'
        try:
            self.assertEqual(await sess.handle_partial_utterance('停一下'), 'stop')
            await asyncio.sleep(0.05)
            planner = AsyncMock()
            with patch.object(gateway, '_plan_skydive_windows_batch', planner):
                for echo in ('停一下', '停一下。', '嗯'):
                    await sess.dispatch_utterance(echo, rms_peak=0.08, force_direct=False)
                self.assertIsNone(sess.active_task)
                planner.assert_not_awaited()
            self.assertEqual(len([m for m in ws.sent if m.get('type') == 'barge_in']), 1)
        finally:
            t.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await t

    async def test_stale_late_planner_result_never_executes_after_barge_in(self):
        sess, ws = _make_session()
        sess.turn_id = 1
        sess.win_ctx = {'screen_w': 1920, 'screen_h': 1080, 'foreground_title': 'Safari'}
        sess.request_fresh_frame = AsyncMock(return_value=('aGVsbG8=', sess.win_ctx))
        sess.execute_batch_on_client = AsyncMock(return_value={'ok': True})
        late_plan = {
            'addressed': True, 'done': True, 'sensitive': False, 'speak': '旧动作',
            'actions': [{'act': 'click', 'x': 100, 'y': 100}],
        }

        async def _stubborn_planner(**kw):
            try:
                await asyncio.sleep(0.05)
            except asyncio.CancelledError:
                await asyncio.sleep(0.05)
            return dict(late_plan), 100.0, 'fast'

        with patch.object(gateway, '_plan_skydive_windows_batch', side_effect=_stubborn_planner), contextlib.redirect_stdout(io.StringIO()):
            t = asyncio.create_task(sess.run_turn(1, '点击某个按钮', force_addressed=True))
            await asyncio.sleep(0.02)
            await sess.trigger_barge_in('preempt_partial')
            with contextlib.suppress(asyncio.CancelledError):
                await asyncio.wait_for(t, timeout=1.0)
        sess.execute_batch_on_client.assert_not_awaited()
        self.assertFalse(any(m.get('type') == 'speak_text' for m in ws.sent))

    async def test_run_turn_waits_slot_gate_after_recent_cancel(self):
        sess, _ws = _make_session(cooldown_s=0.2)
        sess.turn_id = 1
        sess.win_ctx = {'screen_w': 1920, 'screen_h': 1080, 'foreground_title': 'Safari'}
        sess.request_fresh_frame = AsyncMock(return_value=('aGVsbG8=', sess.win_ctx))
        called_at = []
        plan = {'addressed': True, 'done': True, 'sensitive': False, 'speak': '完成', 'actions': []}

        async def _planner(**kw):
            called_at.append(time.perf_counter())
            return dict(plan), 5.0, 'fast'

        t0 = time.perf_counter()
        sess.slot_gate.note_cancel()
        with patch.object(gateway, '_plan_skydive_windows_batch', side_effect=_planner), contextlib.redirect_stdout(io.StringIO()):
            await sess.run_turn(1, '讲解当前屏幕', force_addressed=True)
        self.assertEqual(len(called_at), 1)
        self.assertGreaterEqual(called_at[0] - t0, 0.18)
        self.assertFalse(sess.planning_in_flight)

    async def test_ws_local_partial_and_tts_state_routing_without_llm(self):
        ws = _FakeWS()
        msgs = [
            {'text': json.dumps({'type': 'config', 'platform': 'macos'})},
            {'text': json.dumps({'type': 'local_partial', 'text': '帮我搜一下'})},
            {'text': json.dumps({'type': 'tts_state', 'playing': True})},
            {'text': json.dumps({'type': 'local_partial', 'text': '暂停'})},
            {'type': 'websocket.disconnect'},
        ]

        async def _recv():
            return msgs.pop(0)

        ws.receive = _recv
        created = []
        orig_cls = gateway.NativeSkydiveSession

        def _factory(*a, **kw):
            s = orig_cls(*a, **kw)
            created.append(s)
            return s

        planner = AsyncMock()
        with patch.object(gateway, 'NativeSkydiveSession', side_effect=_factory), patch.object(
            gateway, '_plan_skydive_windows_batch', planner
        ), contextlib.redirect_stdout(io.StringIO()):
            await gateway.ws_skydive_native(ws)

        self.assertEqual(len(created), 1)
        sess = created[0]
        self.assertEqual(sess.last_partial_text, '暂停')
        self.assertFalse(sess.tts_playing)
        barge = [m for m in ws.sent if m.get('type') == 'barge_in']
        self.assertEqual(len(barge), 1)
        self.assertEqual(barge[0]['reason'], 'partial_stop')
        planner.assert_not_awaited()


if __name__ == '__main__':
    unittest.main()
