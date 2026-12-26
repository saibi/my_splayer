# Copyright (c) 2026 Youngmin Kim
# SPDX-License-Identifier: MIT
"""엔진 자체 검증. 네트워크와 모델 없이 가짜 ffmpeg와 가짜 모델로 확인한다. 실행: python3 -m unittest"""

import array
import functools
import http.server
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).parent
sys.path.insert(0, str(ROOT / "engine"))
sys.dont_write_bytecode = True
import kbs  # noqa: E402
import live  # noqa: E402
import ras_engine as ras  # noqa: E402

# 주소에 적힌 대로 행동한다. 조각 하나는 10초이고 음성도 같은 길이를 내보낸다. slow는 2초짜리를 0.1초마다 만든다
FAKE = r'''#!%s
import os, sys, time
from pathlib import Path
args = sys.argv[1:]
url = args[args.index("-i") + 1]
playlist = Path(next(a for a in args if a.endswith(".m3u8") and "://" not in a))
count = playlist.parent.parent.parent / "count"
n = int(count.read_text()) + 1 if count.exists() else 1
count.write_text(str(n))
(count.parent / "ffmpeg.pid").write_text(str(os.getpid()))
if "fail" in url:
    sys.exit(f"[https @ 0x1] HTTP error 502 Bad Gateway {url}")
text = "#EXTM3U\n#EXT-X-TARGETDURATION:10\n"
(count.parent / "args").write_text("\n".join(args))
seconds, total = (2, 30) if "slow" in url else (1, int(url[-1])) if "tiny" in url else (10, 2 if "two" in url else 4)
for i in range(total):
    if "slow" in url:
        time.sleep(0.1)
    (playlist.parent / f"s{i:05d}.ts").write_bytes(b"x")
    text += f"#EXTINF:{seconds}.0,\ns{i:05d}.ts\n"
    playlist.write_text(text)
    sound = bytes(32000 * seconds)
    if "tone" in url and i == 1:  # 14.08초부터 2초 동안만 소리가 난다
        sound = bytes(int(4.08 * 16000) * 2) + b"\1" * 64000 + bytes(int(3.92 * 16000) * 2)
    sys.stdout.buffer.write(sound); sys.stdout.flush()
if "once" in url and n == 1:
    sys.exit(1)
if "short" in url:
    sys.exit(1)
time.sleep(60)
'''


# whisper-server 대신 뜨는 것. 준비됐다고만 답한다
FAKE_SERVER = r'''#!%s
import http.server, os, sys
from pathlib import Path
Path(__file__).with_name("server.pid").write_text(str(os.getpid()))
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers()
http.server.HTTPServer(("127.0.0.1", int(sys.argv[sys.argv.index("--port") + 1])), Handler).serve_forever()
'''


def script(path, text):
    path.write_text(text % sys.executable)
    path.chmod(0o755)
    return str(path)


def running(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


class FakeKBS:
    """KBS API인 척하는 서버. 적어 둔 응답을 차례로 주고, 마지막 것은 되풀이한다"""

    def __init__(self, test, *answers):
        self.answers, self.asked = [a if isinstance(a, bytes) else self.items(*a) for a in answers], []
        self.moved = ""  # 있으면 이 주소로 옮기라고 답한다

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(handler):
                self.asked.append(handler.path)
                handler.send_response(302 if self.moved else 200)
                if self.moved:
                    handler.send_header("Location", self.moved)
                handler.end_headers()
                try:
                    handler.wfile.write(self.answers.pop(0) if len(self.answers) > 1 else self.answers[0])
                except OSError:  # 다 읽지 않고 끊었다
                    pass

            def log_message(handler, *args):
                pass
        server = live.Server(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True).start()
        test.addCleanup(server.server_close)
        test.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_port}/channel_code/"

    @staticmethod
    def items(*items):
        return json.dumps({"channel_item": [{"media_type": kind, "service_url": url} for kind, url in items]}).encode()


class FakeServers:
    def __init__(self):
        self.closed, self.restarts, self.procs, self.log = False, 0, {}, []

    def open(self):
        self.closed = False

    def ensure(self):
        self.log.append("ensure")

    def stop(self, close=False):
        self.log.append("stop")
        self.closed = self.closed or close


def wait(check, seconds=5.0):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if found := check():
            return found
        time.sleep(0.02)
    raise AssertionError("시간 안에 일어나지 않음")


class EngineTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.probe("echo 1.4")
        for name, value in (("FFMPEG", script(self.work / "ffmpeg", FAKE)), ("RETRY", (0.05, 0.05, 0.05))):
            self.patch(live, name, value)
        self.patch(ras, "LOG_FILE", open(self.work / "log", "w"))
        self.addCleanup(ras.LOG_FILE.close)
        self.patch(ras, "check_requirements", lambda: None)
        self.sent = []
        self.servers = FakeServers()
        self.engine = live.Engine(self.work, self.servers, lambda kind, **f: self.sent.append({"type": kind, **f}))
        self.thread = threading.Thread(target=self.engine.run)
        self.thread.start()
        self.addCleanup(self.finish)

    def patch(self, target, name, value):
        old = getattr(target, name)
        setattr(target, name, value)
        self.addCleanup(setattr, target, name, old)

    def probe(self, line):
        """첫 조각의 시작 시각을 재는 ffprobe 대신 실행할 것. 1.4이면 어긋남이 없다"""
        path = self.work / "ffprobe"
        path.write_text(f"#!/bin/sh\necho $$ >> {self.work}/probes\n{line}\n")
        path.chmod(0o755)
        self.patch(live, "FFPROBE", str(path))

    def finish(self):
        self.engine.commands.put(None)
        self.thread.join(5)
        self.engine.close()

    def do(self, cmd, **fields):
        self.engine.commands.put({"cmd": cmd, **fields})

    def got(self, kind, n=1):
        """n번째로 받은 kind 메시지를 기다린다"""
        return wait(lambda: [m for m in list(self.sent) if m["type"] == kind][n - 1:n])[0]

    def assert_404(self, url):
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(url)
        caught.exception.close()
        self.assertEqual(caught.exception.code, 404)

    def test_open_serves_playlist_without_listing(self):
        self.do("open", id=1, url="http://example.com/ok", buffer=30)
        ready = self.got("ready")
        self.assertEqual((ready["id"], ready["session"]), (1, 1))
        with urllib.request.urlopen(ready["url"]) as res:
            self.assertEqual(res.headers["Content-Type"], "application/vnd.apple.mpegurl")
            self.assertIn(b"s00003.ts", res.read())
        for path in ("/", "/" + ready["url"].split("/")[3] + "/", "/../count"):
            self.assert_404("/".join(ready["url"].split("/")[:3]) + path)

    def test_waits_for_requested_buffer(self):
        self.fake_models()
        self.do("captions", on=True)
        self.do("open", id=1, url="http://example.com/ok", buffer=500)  # 90으로 제한된다
        self.assertEqual(wait(lambda: [m for m in list(self.sent) if m.get("have") == 40])[0]["need"], 90)
        self.assertFalse([m for m in self.sent if m["type"] == "ready"])

    def test_starts_early_without_captions(self):
        self.do("open", id=1, url="http://example.com/slow", buffer=30)
        self.got("ready")
        have = float(re.search(r"준비됨, ([\d.]+)초", (self.work / "log").read_text())[1])
        self.assertTrue(6 <= have < 30, have)
        self.assertEqual({m["need"] for m in self.sent if m["type"] == "buffering"}, {5})
        args = (self.work / "args").read_text().split("\n")
        self.assertEqual(args[args.index("-live_start_index") + 1], "-5")  # 받기는 설정한 버퍼만큼 앞에서 시작

    def test_needs_three_segments(self):
        self.do("open", id=1, url="http://example.com/two", buffer=10)
        wait(lambda: [m for m in list(self.sent) if m.get("have") == 20])
        self.assertFalse([m for m in self.sent if m["type"] == "ready"])

    def test_needs_five_seconds(self):
        self.do("open", id=1, url="http://example.com/tiny4", buffer=10)
        wait(lambda: [m for m in list(self.sent) if m.get("have") == 4])
        self.assertFalse([m for m in self.sent if m["type"] == "ready"])
        self.do("open", id=2, url="http://example.com/tiny5", buffer=10)
        self.assertEqual(self.got("ready")["id"], 2)

    def play_slow(self, need):
        self.fake_models()
        self.do("open", id=1, url="http://example.com/slow", buffer=need)
        self.got("ready")
        self.do("pos", session=1, t=1.0)
        self.do("captions", on=True)
        fill = self.got("fill")
        self.assertEqual((fill["session"], fill["need"]), (1, need))
        self.assertLess(fill["have"], need)

    def test_turning_captions_on_fills_buffer(self):
        self.play_slow(30)
        self.assertEqual(self.got("filled")["session"], 1)
        self.assertGreaterEqual(self.engine.sessions[0].ahead(), 30)

    def test_filling_ends_early(self):
        for end in (lambda: self.do("captions", on=False),
                    lambda: self.engine.sessions[0].proc.kill()):
            self.sent.clear()
            self.engine.count = 0
            self.play_slow(90)  # 60초까지만 온다
            end()
            self.got("filled")
            self.do("captions", on=False)
            self.do("close")
            wait(lambda: not self.engine.sessions)

    def test_play_skips_filling(self):
        self.play_slow(90)
        self.do("play")
        wait(lambda: not self.engine.filling)
        count = len([m for m in self.sent if m["type"] == "fill"])
        time.sleep(1.3)
        self.assertEqual(len([m for m in self.sent if m["type"] in ("fill", "filled")]), count)

    def test_enough_buffer_does_not_wait(self):
        self.fake_models()
        self.do("open", id=1, url="http://example.com/ok", buffer=30)
        self.got("ready")
        wait(lambda: self.engine.sessions[0].heard()[1] == 40)
        self.do("pos", session=1, t=3.0)
        wait(lambda: {"type": "ahead", "session": 1, "have": 37} in self.sent)
        self.do("captions", on=True)
        self.got("cue")
        self.assertFalse([m for m in self.sent if m["type"] in ("fill", "filled")])

    def test_buffer_is_reported_while_paused(self):
        self.do("open", id=1, url="http://example.com/slow", buffer=30)
        self.got("ready")
        self.do("pos", session=1, t=1.0)  # 그 뒤로 위치를 보내지 않는다
        wait(lambda: {"type": "ahead", "session": 1, "have": 59} in self.sent)

    def test_captions_on_before_next_session_fills_it(self):
        self.fake_models()
        self.do("open", id=1, url="http://example.com/once", buffer=90)
        self.got("ready", 2)
        self.do("pos", session=1, t=30.0)
        self.do("captions", on=True)
        time.sleep(0.6)
        self.assertFalse([m for m in self.sent if m["type"] == "fill"])  # 앞 세션은 끝까지 재생한다
        self.do("pos", session=2, t=0.0)
        self.assertEqual(self.got("fill")["session"], 2)

    def test_header_values(self):
        self.assertEqual(live.header_args("", "Mozilla/5.0 (X)"), ["-user_agent", "Mozilla/5.0 (X)"])
        self.assertEqual(live.header_args("a" * 1000, "a" * 1001), ["-referer", "a" * 1000])
        for bad in ("a\nb", "a\x00", "a\x7f", "a\x81b"):
            self.assertEqual(live.header_args(bad, ""), [])

    def test_extra_headers_reach_ffmpeg(self):
        self.do("open", id=1, url="http://example.com/ok", buffer=10, referrer="https://example.com/", agent="A\r\nX: 1")
        self.got("ready")
        args = (self.work / "args").read_text().split("\n")
        self.assertEqual(args[args.index("-referer") + 1], "https://example.com/")
        self.assertLess(args.index("-referer"), args.index("-i"))
        self.assertNotIn("-user_agent", args)

    def test_reconnects_and_keeps_old_session_until_played(self):
        self.do("open", id=1, url="http://example.com/once", buffer=30)
        first, second = self.got("ready"), self.got("ready", 2)
        with urllib.request.urlopen(first["url"]) as res:  # 받은 만큼은 끝까지 재생할 수 있다
            self.assertIn(b"#EXT-X-ENDLIST", res.read())
        self.do("pos", session=second["session"], t=0.5)
        wait(lambda: len(self.engine.sessions) == 1)
        self.assert_404(first["url"])

    def test_gives_up_after_retries(self):
        self.do("open", id=7, url="http://example.com/fail", buffer=30)
        error = self.got("error")
        self.assertEqual(error["id"], 7)
        self.assertIn("502", error["text"])
        self.assertEqual((self.work / "count").read_text(), "4")

    def test_repeatedly_ending_stream_keeps_two_sessions_and_gives_up(self):
        self.do("open", id=1, url="http://example.com/short", buffer=30)
        most = 0
        while not [m for m in list(self.sent) if m["type"] == "error"]:
            most = max(most, len(self.engine.sessions))
            time.sleep(0.01)
        self.assertEqual((self.work / "count").read_text(), "4")
        self.assertLessEqual(most, 3)  # 재생 중, 대기, 받는 중
        numbers = [s.number for s in self.engine.sessions]
        self.assertEqual(numbers, [1, 4])  # 재생 중인 것과 마지막으로 알린 것
        self.assertEqual(len(list((self.work / "hls").iterdir())), 2)

    def test_session_app_moved_to_is_kept(self):
        self.do("open", id=1, url="http://example.com/short", buffer=30)
        self.got("ready", 2)
        self.do("pos", session=2, t=0)  # 앱은 넘어가자마자 알린다
        self.got("error")
        self.assertEqual([s.number for s in self.engine.sessions], [2, 4])

    def test_credentials_stay_out_of_log_and_messages(self):
        for n, url in enumerate(("http://user:FAKEPASS@example.com/fail?token=FAKETOKEN",
                                 "HTTPS://example.com/fail?token=FAKETOKEN",
                                 "https://example.com/my channel/fail?token=FAKETOKEN"), 1):
            with self.subTest(url=url):
                self.sent.clear()
                self.do("open", id=n, url=url, buffer=30)
                self.got("error")
                text = (self.work / "log").read_text() + json.dumps(self.sent)
                self.assertIn("example.com", text)
                self.assertNotIn("FAKE", text)

    def fake_kbs(self, *answers):
        api = FakeKBS(self, *answers)
        self.patch(kbs, "API", api.url)
        return api

    def test_kbs_asks_for_new_address_on_every_connection(self):
        api = self.fake_kbs(*([("cc", "https://cc.kbs.co.kr/x"), ("preview", "https://pre.kbs.co.kr/x"),
                               ("tv", f"https://1tv.gscdn.kbs.co.kr/once{n}.m3u8?Signature=FAKETOKEN")] for n in (1, 2)))
        self.do("open", id=1, url=api.url + "11", buffer=30)
        self.assertEqual(self.got("ready", 2)["session"], 2)
        args = (self.work / "args").read_text().split("\n")
        self.assertEqual(args[args.index("-i") + 1], "https://1tv.gscdn.kbs.co.kr/once2.m3u8?Signature=FAKETOKEN")
        self.assertEqual(api.asked, ["/channel_code/11"] * 2)
        # ffmpeg가 된 것이지 ffmpeg를 자식으로 둔 것이 아니다. 그래야 멈추기와 끊김 감지가 그대로다
        self.assertEqual(int((self.work / "ffmpeg.pid").read_text()), self.engine.sessions[-1].proc.pid)
        self.assertNotIn("FAKE", (self.work / "log").read_text() + json.dumps(self.sent))

    def test_kbs_failure_is_explained(self):
        api = self.fake_kbs([])
        self.do("open", id=1, url=api.url + "none", buffer=30)
        self.assertEqual(self.got("error")["text"], "방송에 연결할 수 없습니다: KBS 방송 주소를 받지 못했습니다")
        self.assertEqual(len(api.asked), 4)
        self.assertFalse((self.work / "count").exists())

    def test_kbs_without_ffmpeg_shows_install_hint_at_once(self):
        api = self.fake_kbs([("tv", "https://1tv.kbs.co.kr/ok")])
        self.patch(live, "FFMPEG", str(self.work / "none"))
        self.do("open", id=1, url=api.url + "11", buffer=30)
        self.assertIn("brew install ffmpeg", self.got("error")["text"])
        self.assertEqual((api.asked, self.engine.count), ([], 1))

    def test_stalled_download_is_restarted(self):
        self.patch(live, "STALL", 0.5)
        self.do("open", id=1, url="http://example.com/ok", buffer=30)
        self.assertEqual(self.got("ready", 2)["session"], 2)

    def test_switching_channel_leaves_one_ffmpeg(self):
        for n in range(1, 4):
            self.do("open", id=n, url="http://example.com/ok", buffer=10)
            self.got("ready", n)
        self.assertEqual(len(self.engine.sessions), 1)
        self.assertEqual(len(list((self.work / "hls").iterdir())), 1)

    def test_rejects_other_schemes(self):
        self.do("open", id=1, url="file:///etc/passwd", buffer=30)
        self.assertIn("http", self.got("error")["text"])
        self.assertFalse((self.work / "count").exists())

    def test_broken_address_does_not_stop_engine(self):
        for url in ("https://example.com/a\0b", "http://[bad/x"):
            self.sent.clear()
            self.do("open", id=1, url=url, buffer=10)
            self.assertIn("http", self.got("error")["text"])
        self.do("open", id=2, url="https://example.com/ok", buffer=10)
        self.got("ready")

    def fake_models(self, speech=((1.0, 5.0),)):
        self.windows = []

        def find_speech(servers, pcm, limit):
            self.windows.append(len(pcm) / live.BYTES)
            return list(speech)

        def recognize(job, servers, pcm, offset, a, b, moved):
            return [ras.Cue(offset + a, offset + b, "hello", "안녕")]
        self.patch(live.LiveJob, "find_speech", staticmethod(find_speech))
        self.patch(live.LiveJob, "recognize", recognize)

    def test_captions_follow_audio_and_stop(self):
        self.fake_models()
        self.do("captions", on=True)
        self.do("open", id=1, url="http://example.com/ok", buffer=30)
        self.assertEqual(self.got("cue"), {"type": "cue", "session": 1, "start": 1.0, "end": 5.0, "text": "안녕"})
        wait(lambda: self.engine.sessions[0].captioned >= 28)  # 남은 12초 미만은 더 모일 때까지 기다린다
        self.servers.log.clear()
        self.do("captions", on=False)
        wait(lambda: "stop" in self.servers.log)
        self.assertIsNone(self.engine.job)

    def test_captions_move_to_player_clock(self):
        self.fake_models()

        def find_speech(servers, pcm, limit):
            self.windows.append(len(pcm) / live.BYTES)
            return [(pcm.index(1) / live.BYTES, (pcm.rindex(1) + 1) / live.BYTES)]
        self.patch(live.LiveJob, "find_speech", staticmethod(find_speech))
        self.probe(f"while [ ! -e {self.work}/go ]; do sleep 0.05; done; echo 7.48")  # 6.08초 어긋남
        self.do("captions", on=True)
        self.do("open", id=1, url="http://example.com/tone", buffer=30)
        self.got("ready")
        time.sleep(0.7)
        self.assertFalse(self.windows)  # 재기 전에는 만들지 않는다
        (self.work / "go").touch()
        cue = self.got("cue")
        self.assertAlmostEqual(cue["start"], 8.0, 2)  # PCM에서는 14.08초
        self.assertAlmostEqual(cue["end"], 10.0, 2)
        self.assertAlmostEqual(self.windows[0], 30.0, 2)
        session = self.engine.sessions[0]
        wait(lambda: abs(session.heard()[1] - 33.92) < 0.01)
        self.assertEqual(session.heard()[0], 0.0)
        self.assertEqual(len(session.audio(0, 40)), len(session.pcm) - int(6.08 * ras.RATE) * 2)
        self.assertIn("6.1초 당김", (self.work / "log").read_text())

    def test_buffer_leaves_out_the_shift(self):
        self.fake_models()
        self.probe("echo 7.48")
        self.do("open", id=1, url="http://example.com/ok", buffer=30)
        self.got("ready")
        self.do("pos", session=1, t=4.0)
        wait(lambda: {"type": "ahead", "session": 1, "have": 29} in self.sent)
        self.do("captions", on=True)
        fill = self.got("fill")
        self.assertEqual((fill["have"], fill["need"]), (29, 30))

    def test_captions_come_when_probe_fails(self):
        self.fake_models()
        self.patch(live, "PROBE", 0.3)
        self.do("captions", on=True)
        for i, line in enumerate(("exit 1", "echo 7.48; exit 1", "echo 7.48; exec sleep 60", r"printf '\377'", "echo N/A", "echo nan", "echo 90", "echo 0.2", "exec sleep 60"), 1):
            with self.subTest(line):
                self.probe(line)
                self.do("open", id=i, url="http://example.com/ok", buffer=30)
                cue = wait(lambda: [m for m in list(self.sent) if m["type"] == "cue" and m["session"] == i])[0]
                self.assertEqual(cue["start"], 1.0)
                self.assertEqual((self.work / "log").read_text().count("재지 못함"), i)

    def test_stuck_probe_does_not_block(self):
        self.probe("exec sleep 60")
        self.do("open", id=1, url="http://example.com/ok", buffer=30)
        self.got("ready")
        pid = int(wait(lambda: (self.work / "probes").exists() and (self.work / "probes").read_text()))
        began = time.monotonic()
        self.do("open", id=2, url="http://example.com/ok", buffer=30)
        self.assertEqual(self.got("ready", 2)["id"], 2)
        self.assertLess(time.monotonic() - began, 2)
        wait(lambda: not running(pid), 1)

    def test_captions_skip_to_playhead_when_behind(self):
        self.fake_models()
        self.do("open", id=1, url="http://example.com/ok", buffer=30)
        self.got("ready")
        self.do("pos", session=1, t=20.0)
        self.do("captions", on=True)
        self.assertGreaterEqual(self.got("cue")["start"], 20.0)

    def test_repeated_recognition_failure_is_reported(self):
        self.fake_models()

        def broken(servers, pcm, limit):
            raise OSError("VAD 없음")
        self.patch(live.LiveJob, "find_speech", staticmethod(broken))
        self.patch(live, "WINDOW", 5.0)
        self.patch(live, "MAX_WINDOW", 5.0)
        self.do("captions", on=True)
        self.do("open", id=1, url="http://example.com/ok", buffer=30)
        self.got("ready")
        self.do("pos", session=1, t=1.0)
        wait(lambda: [m for m in list(self.sent) if "만들 수 없습니다" in m.get("text", "")])
        self.assertIsNone(self.engine.job)

    def test_caption_failure_does_not_stop_playback(self):
        self.patch(self.servers, "ensure", lambda: (_ for _ in ()).throw(ras.Fatal("모델 없음")))
        self.do("captions", on=True)
        self.do("open", id=1, url="http://example.com/ok", buffer=30)
        self.got("ready")
        wait(lambda: [m for m in list(self.sent) if "만들 수 없습니다" in m.get("text", "")])
        self.assertTrue(self.engine.sessions[0].alive())
        self.do("open", id=2, url="http://example.com/fail", buffer=30)  # 열리지 않는 채널에 앞 채널의 오류가 남지 않는다
        wait(lambda: [m for m in list(self.sent) if m["type"] == "status"][-1]["text"] == "")


class WindowTest(unittest.TestCase):
    """next_window가 언제, 어디부터 처리하는지"""

    def window(self, have, pos=0.0, captioned=0.0, ready=True, ended=False):
        session = type("S", (), {"pos": pos, "captioned": captioned, "ready": ready, "ended": ended,
                                 "heard": lambda self: (0.0, have), "audio": lambda self, a, b: (a, b)})()
        found = live.Engine.next_window(type("E", (), {"sessions": [session]})())
        return found and (*found.pcm, found.last)

    def test_rules(self):
        self.assertIsNone(self.window(11, ready=False))
        self.assertEqual(self.window(12, ready=False), (0.0, 12, False))
        self.assertEqual(self.window(4), (0.0, 4, False))                      # 급하면 짧아도 처리
        self.assertIsNone(self.window(24, captioned=20.0))                     # 여유가 있으면 더 모은다
        self.assertEqual(self.window(100, pos=50.0, captioned=20.0), (50.0, 80.0, False))
        self.assertEqual(self.window(24, captioned=20.0, ended=True), (20.0, 24, True))
        self.assertIsNone(self.window(24, captioned=24.0, ended=True))


class CaptionTest(unittest.TestCase):
    """창 하나를 처리하는 방법: 한 번에 인식할 길이, 다음으로 넘기는 말, 로그 (AIR)"""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.log = Path(temp.name, "log")
        old, ras.LOG_FILE = ras.LOG_FILE, open(self.log, "w", encoding="utf-8")
        self.addCleanup(setattr, ras, "LOG_FILE", old)
        self.addCleanup(ras.LOG_FILE.close)
        self.limits, self.clips = [], []
        test = self

        class Job(live.LiveJob):
            @staticmethod
            def find_speech(servers, pcm, limit):  # 말이 쉬지 않고 이어진다
                test.limits.append(limit)
                return ras.group_clips([(0.0, len(pcm) / live.BYTES)], limit)

            def recognize(self, servers, pcm, offset, a, b, moved):
                test.clips.append((offset + a, offset + b))
                return [ras.Cue(offset + a, offset + b, "hello", "안녕")]
        self.job = Job()
        self.engine = type("E", (), {"servers": FakeServers(), "send": lambda self, kind, **fields: None})()
        self.session = type("S", (), {"number": 1, "pos": 0.0, "captioned": 0.0})()

    def caption(self, start, length):
        window = live.Window(self.session, start, bytes(int(length) * live.BYTES), False)
        live.Engine.caption(self.engine, self.job, window)

    def missed(self):
        return re.findall(r"자막 없이 (건너뜀|지나감|실패) (\S+)", self.log.read_text("utf-8"))

    def test_longer_clips_only_when_behind(self):
        for length in (3, 12, 13, 20, 30):
            self.caption(0.0, length)
        self.assertEqual(self.limits, [8, 8, 8, 15, 25])

    def test_cut_speech_goes_to_next_window(self):
        for length, end in ((12, 8.0), (20, 15.0), (30, 25.0)):
            self.clips.clear()
            self.caption(0.0, length)
            self.assertEqual((self.clips, self.session.captioned), ([(0.0, end)], end))

    def test_missed_speech_is_logged(self):
        self.session.pos = 50.0
        self.caption(50.0, 12)  # 재생 중에 자막을 켰다. 앞부분은 원래 만들지 않는다
        self.assertEqual(self.missed(), [])
        self.assertIn("자막 50.0 재생보다 0.0초 앞섬", self.log.read_text("utf-8"))
        self.caption(58.0, 12)  # 이어서 처리함
        self.assertEqual(self.missed(), [])
        self.session.pos = 100.0
        self.caption(75.0, 30)  # 66초까지 만들었는데 75초부터 처리하고, 고른 뒤에 100초까지 재생됐다
        self.assertEqual(self.missed(), [("건너뜀", "66.0-75.0")])
        self.session.pos = 101.0
        self.caption(100.0, 20)
        self.session.pos = 140.0
        self.caption(115.0, 20)
        self.assertEqual(self.missed(), [("건너뜀", "66.0-75.0"), ("지나감", "115.0-130.0")])

    def test_failed_recognition_is_logged_and_stops(self):
        def broken(*args):
            raise OSError("인식 서버 오류")
        self.job.recognize = broken
        self.caption(0.0, 12)
        self.assertEqual(self.missed(), [("실패", "0.0-8.0")])
        with self.assertRaises(ras.Fatal):  # 음성 찾기는 되고 인식만 이어서 실패한다
            self.caption(8.0, 12)

    def test_turning_captions_on_again_is_not_missed(self):
        self.caption(0.0, 12)
        self.job = type(self.job)()
        self.session.pos = 90.0
        self.caption(90.0, 12)
        self.assertEqual(self.missed(), [])


class ServersTest(unittest.TestCase):
    def test_llama_starts_only_for_translation(self):
        started = []

        class Servers(live.LiveServers):
            def ensure(self):
                started.append(sorted(self.COMMANDS))
        servers = Servers(Path("/tmp"), None, lambda text: None)
        self.assertEqual(list(servers.COMMANDS), ["whisper"])
        real, ras.Servers.chat = ras.Servers.chat, lambda self, body, moved: "{}"
        self.addCleanup(setattr, ras.Servers, "chat", real)
        servers.chat({}, lambda: False)
        servers.chat({}, lambda: False)
        self.assertEqual(started, [["llama", "whisper"]])


    def test_cancelled_job_cannot_restart_servers(self):
        """자막 스레드가 서버를 띄우기 직전에 자막을 끈 경우"""
        with tempfile.TemporaryDirectory() as folder, open(Path(folder) / "lock", "a+") as lock:
            servers = live.LiveServers(Path(folder), lock, lambda text: None)
            servers.COMMANDS = servers.FIRST = {
                "whisper": ([script(Path(folder) / "server", FAKE_SERVER)], "/")}
            servers.stop(close=True)
            with self.assertRaises(ras.Fatal):
                servers.ensure()
            self.assertEqual(servers.procs, {})
            servers.open()
            servers.ensure()
            self.assertIsNone(servers.procs["whisper"].poll())
            servers.stop(close=True)
            self.assertEqual(servers.procs, {})


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "ffmpeg가 없음")
class ClockTest(unittest.TestCase):
    def test_caption_clock_matches_player_clock(self):
        """방송을 중간부터 받으면 ffmpeg가 PCM 앞에만 무음을 채운다. 실제 ffmpeg로 재현한다"""
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        source, work = Path(temp.name, "source"), Path(temp.name, "work")
        source.mkdir()
        work.mkdir()
        subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc=s=160x90:r=25:d=20",
                        "-f", "lavfi", "-i", "aevalsrc='0.5*sin(3000*t)*between(t,13,14)':s=48000:d=20",
                        "-c:v", "mpeg2video", "-g", "50", "-c:a", "aac", "-f", "hls", "-hls_time", "2",
                        "-hls_list_size", "0", str(source / "a.m3u8")], check=True)
        text = (source / "a.m3u8").read_text()
        (source / "a.m3u8").write_text(text.replace("#EXT-X-ENDLIST\n", ""))  # 아직 끝나지 않은 방송

        class Quiet(http.server.SimpleHTTPRequestHandler):
            def log_message(self, *args):
                pass
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=str(source)))
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        session = live.Session(1, f"http://127.0.0.1:{server.server_port}/a.m3u8", 30, (), work)
        self.addCleanup(session.drop)
        # 조각 5개 가운데 마지막은 ffmpeg가 다음 것을 기다리느라 닫지 않는다
        wait(lambda: session.length() >= 6 and session.heard()[1] >= 6, 20)

        def first_sound(pcm):
            samples = array.array("h", pcm[:len(pcm) // 2 * 2])
            return next(i for i, v in enumerate(samples) if abs(v) > 1000) / ras.RATE
        names = "|".join(str(session.folder / f"s{i:05d}.ts") for i in range(3))
        played = subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-i", "concat:" + names, "-vn", "-af",
                                 "aresample=async=1:first_pts=0", "-ac", "1", "-ar", str(ras.RATE), "-f", "s16le", "-"],
                                check=True, capture_output=True).stdout
        self.assertAlmostEqual(first_sound(session.audio(0, 30)), first_sound(played), delta=0.2)


class KBSTest(unittest.TestCase):
    def run_kbs(self, *answer, command=("/bin/echo",)):
        api = FakeKBS(self, *answer)
        return subprocess.run([sys.executable, "-I", "-B", kbs.__file__, *command, "-i", api.url + "11"], capture_output=True)

    def test_picks_video_address(self):
        for kind, url in (("tv", "https://1tv.gscdn.kbs.co.kr/1tv_3.m3u8?Policy=a_&Signature=b~"),
                          ("local", "https://local-busan.gscdn.kbs.co.kr/a.m3u8"), ("TV", "https://nvod1.kbs.co.kr/a.m3u8")):
            result = self.run_kbs([("cc", "https://cc.kbs.co.kr/x"), (None, None), (kind, url), ("tv", "https://b.kbs.co.kr/")])
            self.assertEqual((result.returncode, result.stdout.decode()), (0, f"-i {url}\n"))

    def test_header_that_looks_like_the_option(self):
        result = self.run_kbs([("tv", "https://a.kbs.co.kr/x")], command=("/bin/echo", "-referer", "-i"))
        self.assertEqual(result.stdout, b"-referer -i -i https://a.kbs.co.kr/x\n")

    def test_untrusted_answers_do_not_run_the_command(self):
        bad = ["http://1tv.kbs.co.kr/x", "https://example.com/x", "https://kbs.co.kr.example.com/x", "https://evilkbs.co.kr/x",
               "https://example.com/.kbs.co.kr/x", "https://example.com\\@a.kbs.co.kr/x", "https://a:b@a.kbs.co.kr/x",
               "https://a.kbs.co.kr/x\n", "https://a.kbs.co.kr/x\r\nX: 1", "https://a.kbs.co.kr/\0", "https://a.kbs.co.kr/\u2028",
               "file:///etc/passwd", "-y", "-", "", None, 1, ["https://a.kbs.co.kr/x"]]
        answers = [[("tv", url)] for url in bad]
        answers += [[], [("cc", "https://a.kbs.co.kr/x")], b"", b"<html>", b"[]", b"{}", b"null", b'{"channel_item": [1]}', b"\xff",
                    b"[" * 200_000, FakeKBS.items(("tv", "https://a.kbs.co.kr/x")) + b" " * kbs.LIMIT]
        for answer in answers:
            with self.subTest(str(answer)[:80]):
                result = self.run_kbs(answer)
                self.assertEqual((result.returncode, result.stdout, result.stderr.decode()),
                                 (1, b"", "KBS 방송 주소를 받지 못했습니다\n"))

    def test_broken_items_are_skipped(self):
        good = {"media_type": "tv", "service_url": "https://a.kbs.co.kr/x"}
        for broken in (None, 1, "tv", [], {}):
            result = self.run_kbs(json.dumps({"channel_item": [broken, good]}).encode())
            self.assertEqual(result.stdout, b"-i https://a.kbs.co.kr/x\n", broken)

    def test_redirects_are_refused(self):
        """urllib는 옮기기 전에 그 응답을 끝까지 읽어 크기 제한이 듣지 않는다"""
        good = FakeKBS(self, [("tv", "https://a.kbs.co.kr/x")])
        api = FakeKBS(self, b" ")
        api.moved = good.url
        with self.assertRaises(urllib.error.HTTPError) as caught:
            kbs.resolve(api.url)
        caught.exception.close()
        self.assertEqual((len(api.asked), good.asked), (1, []))

    def test_time_limit_covers_every_address(self):
        """연결이 막힌 채 시간이 다 되면 서버의 다음 IP 주소를 시도하지 않는다"""
        tried = []

        class Stuck(socket.socket):
            def connect(self, address):
                tried.append(address)
                try:
                    time.sleep(3)
                finally:
                    self.close()
        found = [(socket.AF_INET, socket.SOCK_STREAM, 0, "", ("127.0.0.1", port)) for port in (1, 2)]
        self.addCleanup(signal.signal, signal.SIGALRM, signal.getsignal(signal.SIGALRM))
        with mock.patch.object(socket, "getaddrinfo", lambda *args: found), mock.patch.object(socket, "socket", Stuck), \
                mock.patch.object(kbs, "TIMEOUT", 1):
            with self.assertRaises(kbs.TimedOut):
                kbs.resolve("http://a.example.com/")
        self.assertEqual(len(tried), 1)

    def test_command_dies_when_engine_is_gone(self):
        """엔진이 강제로 끝나면 ffmpeg는 음성을 쓰다가 SIGPIPE로 끝난다"""
        result = self.run_kbs([("tv", "https://a.kbs.co.kr/x")], command=("/bin/sh", "-c", "kill -PIPE $$; echo alive"))
        self.assertEqual((result.returncode, result.stdout), (-signal.SIGPIPE, b""))

    def test_slow_answer_is_given_up(self):
        """조금씩 계속 오는 응답도 전체 시간으로 끊는다"""
        def drip():
            with server.accept()[0] as client:
                try:
                    client.sendall(b"HTTP/1.0 200 OK\r\n\r\n")
                    while True:
                        client.sendall(b" ")
                        time.sleep(0.1)
                except OSError:  # 상대가 끊었다
                    pass
        with socket.create_server(("127.0.0.1", 0)) as server, mock.patch.object(kbs, "TIMEOUT", 1):
            thread = threading.Thread(target=drip, daemon=True)
            thread.start()
            self.addCleanup(signal.signal, signal.SIGALRM, signal.getsignal(signal.SIGALRM))
            began = time.monotonic()
            with self.assertRaises(kbs.TimedOut):
                kbs.resolve(f"http://127.0.0.1:{server.getsockname()[1]}/")
            self.assertLess(time.monotonic() - began, 3)
            self.assertEqual(signal.alarm(0), 0)
            thread.join(3)

    def test_only_kbs_addresses_are_resolved(self):
        folder = Path("/tmp/x")
        with mock.patch.object(live, "FFMPEG", "/bin/echo"):
            plain = live.command("https://example.com/x", 30, folder, ["-referer", "r"])
            self.assertEqual(plain[0], "/bin/echo")
            for url in (kbs.API.replace(".kr/", ".kr.example.com/") + "11", "https://1tv.gscdn.kbs.co.kr/x", " " + kbs.API):
                self.assertEqual(live.command(url, 30, folder)[0], "/bin/echo")
            command = live.command(kbs.API + "11", 30, folder, ["-referer", "r"])
        self.assertEqual(command[:4], [sys.executable, "-I", "-B", str(ROOT / "engine/kbs.py")])
        self.assertEqual(command[4:], [kbs.API + "11" if a == "https://example.com/x" else a for a in plain])


class ProcessTest(unittest.TestCase):
    def test_stdin_close_ends_children_within_five_seconds(self):
        """자막 서버가 떠 있고, 바꾼 채널의 측정이 막혀 있을 때도"""
        with tempfile.TemporaryDirectory() as home:
            home = Path(home)
            (home / "Library/Logs").mkdir(parents=True)
            work = home / "Library/Caches/my_splayer/work"
            (home / "ffprobe").write_text(f"#!/bin/sh\n[ -e '{home}/server.pid' ] || exec echo 1.4\n"
                                          f"echo $$ > '{home}/probe.pid'\nexec sleep 60\n")
            (home / "ffprobe").chmod(0o755)
            code = f"""
import sys
sys.path.insert(0, {str(ROOT / "engine")!r})
import live, ras_engine as ras
live.FFMPEG = {script(home / "ffmpeg", FAKE)!r}
live.FFPROBE = {str(home / "ffprobe")!r}
live.LiveServers.FIRST = {{"whisper": ([{script(home / "server", FAKE_SERVER)!r}], "/")}}
ras.check_requirements = lambda: None
live.LiveJob.find_speech = staticmethod(lambda *args: [])
live.main()
"""
            proc = subprocess.Popen([sys.executable, "-B", "-c", code], stdin=subprocess.PIPE,
                                    stdout=subprocess.PIPE, env={"HOME": str(home)})
            proc.stdin.write(b'{"cmd":"captions","on":true}\n')
            pids = []
            for number, name in ((1, "server"), (2, "probe")):
                proc.stdin.write(b'{"cmd":"open","id":%d,"url":"http://example.com/ok","buffer":10}\n' % number)
                proc.stdin.flush()
                path = home / f"{name}.pid"
                pids.append(int(wait(lambda: path.exists() and path.read_text(), 10)))
            pids.append(int((work / "ffmpeg.pid").read_text()))
            self.assertTrue(all(map(running, pids)))
            proc.stdin.close()
            self.assertEqual(proc.wait(5), 0)
            proc.stdout.close()
            self.assertFalse(any(map(running, pids)))
            self.assertFalse(work.exists())

    def test_exits_when_stdin_closes(self):
        with tempfile.TemporaryDirectory() as home:
            (Path(home) / "Library/Logs").mkdir(parents=True)
            proc = subprocess.Popen([sys.executable, "-B", str(ROOT / "engine/live.py")], stdin=subprocess.PIPE,
                                    stdout=subprocess.PIPE, env={"HOME": home})
            proc.stdin.write(b'broken\n{"cmd":"open","id":1,"url":"ftp://example.com/","buffer":30}\n')
            proc.stdin.flush()
            self.assertEqual(json.loads(proc.stdout.readline())["type"], "error")
            proc.stdin.close()
            self.assertEqual(proc.wait(10), 0)
            proc.stdout.close()
            self.assertFalse((Path(home) / "Library/Caches/my_splayer/work").exists())


if __name__ == "__main__":
    unittest.main()
