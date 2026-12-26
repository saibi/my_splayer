#!/usr/bin/env python3
# Copyright (c) 2026 Youngmin Kim
# SPDX-License-Identifier: MIT
"""실시간 방송(HLS)을 받아 로컬에서 늦게 재생할 수 있게 내주고, 한국어 자막을 만든다 (LCP).

앱이 실행한다. 표준 입력으로 명령을, 표준 출력으로 결과를 한 줄에 JSON 하나씩 주고받는다.
표준 입력이 닫히면 모두 정리하고 끝난다. 시각은 세션(ffmpeg 실행 한 번) 시작 기준 초다.
"""

import collections
import functools
import http.server
import json
import math
import os
import queue
import re
import secrets
import shutil
import signal
import subprocess
import sys
import threading
import time
import traceback
import unicodedata
import urllib.parse
from pathlib import Path

import kbs
import ras_engine as ras

FFMPEG, FFPROBE = "ffmpeg", "ffprobe"
PROBE = 5.0                 # 첫 조각을 재는 시간의 한도(초). 보통 0.05초 걸린다
MUX_DELAY = 1.4             # ffmpeg가 mpegts 조각의 시각에 늘 더하는 값(초)
CACHE = ras.HOME / "Library/Caches/my_splayer"
LOG = ras.HOME / "Library/Logs/my_splayer.log"
MIN_BUFFER, MAX_BUFFER = 10, 90
START = 5.0                 # 자막이 꺼져 있으면 이만큼만 모으고 재생을 시작한다 (QSK)
SEGMENTS = 3                # 조각이 이보다 적으면 시작하지 않는다. 앱이 목록을 다시 읽기 전에 다 재생해 멈춘다
RETRY = (1.0, 2.0, 5.0)     # 이어서 실패할 때 다시 여는 간격(초). 다 쓰면 포기한다
STEADY = 60.0               # 이만큼 받았으면 연결이 안정된 것으로 보고 실패 횟수를 잊는다
STALL = 30.0                # 새 조각이 이만큼 없으면 끊긴 것으로 본다. 21초짜리 조각을 쓰는 방송이 있다
FIRST_SEGMENT = 45.0        # 화질이 여러 개인 방송은 첫 조각까지 20초 넘게 걸린다
PCM_KEEP = 300.0            # 메모리에 둘 음성 길이(초)
BYTES = ras.RATE * 2        # 음성 1초의 바이트 수

WINDOW, MAX_WINDOW = 12.0, 30.0   # 음성이 이만큼 모이면 자막을 만든다
URGENT, URGENT_WINDOW = 8.0, 3.0  # 자막이 재생보다 이만큼도 앞서지 못하면 조금만 모여도 만든다
CLIP, MAX_CLIP = 8, 25            # Whisper에 한 번에 넣을 최대 길이. 평소와 밀렸을 때 (AIR)
KEEP_CUES = 50

Window = collections.namedtuple("Window", "session start pcm last")


def header_args(referrer, agent):
    """목록에 적힌 추가 헤더. 제어 문자가 있으면 다른 헤더를 끼워 넣을 수 있어 버린다"""
    args = []
    for option, value in (("-referer", referrer), ("-user_agent", agent)):
        if value and len(value) <= 1000 and not any(unicodedata.category(c)[0] == "C" for c in value):
            args += [option, value]
    return args


def command(url, need, folder, headers=()):
    """영상은 그대로 복사해 로컬 HLS로, 음성은 16kHz PCM으로 표준 출력에 내보낸다"""
    # 방송사가 보관한 분량이 길면 앞에서부터 받아 버퍼를 빨리 채운다. 너무 앞이면 로컬 목록에서 밀려난다
    back = max(3, math.ceil(need / 8) + 1)
    resolver = []
    if url.startswith(kbs.API):
        if not shutil.which(FFMPEG):  # 아래의 Python은 실행되므로 여기서 알아야 설치 안내가 바로 나온다
            raise FileNotFoundError(FFMPEG)
        resolver = [sys.executable, "-I", "-B", kbs.__file__]
    return [*resolver, FFMPEG, "-v", "warning", "-nostdin", "-protocol_whitelist", "http,https,tcp,tls,crypto",
            "-rw_timeout", "15000000", *headers, "-live_start_index", str(-back), "-i", url,
            # -map이 없으면 ffmpeg가 가장 큰 화질을 고른다
            "-sn", "-dn", "-c", "copy", "-f", "hls", "-hls_time", "2", "-hls_list_size", "120",
            "-hls_flags", "delete_segments+independent_segments",
            "-hls_segment_filename", str(folder / "s%05d.ts"), str(folder / "live.m3u8"),
            "-vn", "-sn", "-dn", "-af", "aresample=async=1:first_pts=0:min_hard_comp=0.02",
            "-ac", "1", "-ar", str(ras.RATE), "-f", "s16le", "pipe:1"]


def playable(url):
    """ffmpeg에 넘길 수 있는 주소인지. 목록은 받은 파일이라 무엇이든 들어 있을 수 있다"""
    try:
        return "\0" not in url and urllib.parse.urlsplit(url).scheme.lower() in ("http", "https")
    except ValueError:  # "http://[" 같은 주소
        return False


class Session:
    """ffmpeg 실행 한 번. 받은 조각과 음성을 갖고 있는다"""

    def __init__(self, number, url, need, headers, root):
        self.number = number
        self.folder = root / secrets.token_hex(8)  # 다른 프로그램이 주소를 짐작하지 못하게
        self.folder.mkdir()
        self.playlist = self.folder / "live.m3u8"
        self.lock = threading.Lock()
        # 남아 있는 음성과, 그 첫 바이트의 재생 시각(바이트 단위). 앞이 무음으로 채워졌으면 음수에서 시작한다
        self.pcm, self.pcm_start = bytearray(), 0
        self.lead = None      # PCM 앞에 채워진 무음의 길이(초). 재기 전에는 None
        self.probe = None     # 그것을 재는 ffprobe
        self.pos = 0.0        # 앱이 알려준 재생 위치
        self.captioned = 0.0  # 자막을 만든 끝
        self.segments = 0     # 로컬 목록의 조각 수
        self.ready = self.ended = False
        self.quick = False    # 자막이 꺼져 있어 버퍼를 조금만 모으고 준비됐다
        self.changed, self.stamp = time.monotonic(), None
        self.started = self.changed
        self.errors = collections.deque(maxlen=20)  # ffmpeg가 남긴 마지막 줄들
        self.proc = subprocess.Popen(command(url, need, self.folder, headers), stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.readers = [threading.Thread(target=work, daemon=True) for work in (self.read, self.read_errors)]
        for reader in self.readers:
            reader.start()

    def read_errors(self):
        while line := self.proc.stderr.readline(4000):
            self.errors.append(line.decode("utf-8", "replace"))

    def read(self):
        while data := self.proc.stdout.read1(65536):
            with self.lock:
                self.pcm += data
                extra = len(self.pcm) - int(PCM_KEEP * 1.1) * BYTES
                if extra > 0:
                    extra = len(self.pcm) - int(PCM_KEEP) * BYTES
                    del self.pcm[:extra]
                    self.pcm_start += extra

    def heard(self):
        """남아 있는 음성의 (시작, 끝). 재생 시각을 알기 전에는 없는 것으로 친다"""
        with self.lock:
            if self.lead is None:
                return 0.0, 0.0
            return max(0, self.pcm_start) / BYTES, max(0, self.pcm_start + len(self.pcm)) / BYTES

    def audio(self, start, end):
        with self.lock:
            a, b = (int(t * ras.RATE) * 2 - self.pcm_start for t in (start, end))
            return bytes(self.pcm[max(0, a):b])

    def start_probe(self):
        """첫 조각의 시작 시각을 잰다. 막힐 수 있어 결과는 따로 기다린다 (SYN)"""
        try:
            self.probe = subprocess.Popen([FFPROBE, "-v", "error", "-show_entries", "format=start_time",
                                           "-of", "csv=p=0", str(self.folder / "s00000.ts")],
                                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                          stderr=subprocess.DEVNULL)
        except OSError:
            return self.align(b"")
        threading.Thread(target=self.wait_probe, daemon=True).start()

    def wait_probe(self):
        try:
            out = self.probe.communicate(timeout=PROBE)[0]
        except subprocess.TimeoutExpired:
            self.probe.kill()
            out = self.probe.communicate()[0]
        self.align(out if self.probe.returncode == 0 else b"")

    def align(self, start_time):
        """음성의 시각을 재생 시각에 맞춘다.

        방송을 중간부터 받으면 ffmpeg가 시작 시각을 실제 첫 영상보다 앞선 값으로 잡을 때가 있다. 조각은 첫 영상부터
        시작하지만 PCM은 그 차이만큼 앞이 무음으로 채워진다. 값은 연결할 때마다 다르다.
        """
        try:
            lead = float(start_time) - MUX_DELAY
        except ValueError:
            lead = math.nan
        if not -1 < lead <= 60:
            ras.log("세션", self.number, "자막 시각의 어긋남을 재지 못함")
            lead = 0.0
        elif lead >= 0.5:
            ras.log("세션", self.number, f"자막 시각을 {lead:.1f}초 당김")
        with self.lock:
            self.lead = max(0.0, lead)
            self.pcm_start -= int(self.lead * ras.RATE) * 2

    def length(self):
        """로컬 목록에 있는 영상 길이. 목록이 바뀐 시각도 적어 둔다"""
        try:
            stamp = self.playlist.stat().st_mtime_ns
            text = self.playlist.read_text("utf-8")
        except OSError:
            return 0.0
        if self.stamp is None:
            self.start_probe()
        if stamp != self.stamp:
            self.stamp, self.changed = stamp, time.monotonic()
        lengths = re.findall(r"^#EXTINF:([\d.]+)", text, re.M)
        self.segments = len(lengths)
        return sum(map(float, lengths))

    def ahead(self):
        """재생 위치 뒤로 받아 둔 길이. 앱이 아는 재생 가능 범위는 목록 끝보다 앞에서 끝나 이보다 짧다"""
        return max(0.0, self.heard()[1] - self.pos)

    def alive(self):
        limit = STALL if self.stamp else FIRST_SEGMENT
        return self.proc.poll() is None and time.monotonic() - self.changed < limit

    def stop(self):
        """받기를 끝낸다. 이미 받은 것은 끝까지 재생할 수 있게 목록을 닫는다"""
        if self.ended:
            return
        self.proc.kill()  # ffmpeg는 네트워크를 읽는 동안 SIGTERM에 3초 넘게 답하지 않는다
        self.proc.wait()
        for reader, stream in zip(self.readers, (self.proc.stdout, self.proc.stderr)):
            reader.join(3)
            stream.close()
        try:
            text = self.playlist.read_text("utf-8")
            if "#EXT-X-ENDLIST" not in text:  # 스스로 끝난 ffmpeg는 이미 썼다
                ras.write_atomic(self.playlist, text + "#EXT-X-ENDLIST\n")
        except OSError:
            pass
        self.ended = True

    def reason(self):
        """연결에 실패한 이유. 주소에는 인증 정보가 있을 수 있어 뺀다"""
        for line in self.errors:
            if re.search(r"HTTP error|Server returned|rror opening|timed out|^KBS 방송 주소", line):
                # 주소에 공백이 있을 수 있어 어디서 끝나는지 모른다. 뒤를 모두 버린다
                return re.sub(r"(?i)https?:.*", "", re.sub(r"^\[.*?\] ", "", ras.clean(line)))[:120].strip()
        return ""

    def drop(self):
        self.stop()
        if self.probe:
            self.probe.kill()
        shutil.rmtree(self.folder, ignore_errors=True)


class LiveServers(ras.Servers):
    """번역할 대사가 처음 나올 때 llama-server를 띄운다. 한국어 방송이면 메모리를 약 5GB 덜 쓴다"""

    FIRST = {"whisper": ras.Servers.COMMANDS["whisper"]}

    def __init__(self, work, lock_file, status):
        super().__init__(work, lock_file)
        self.status = status
        self.COMMANDS = self.FIRST

    def open(self):
        """stop(close=True)로 막아 둔 서버 시작을 다시 허용한다"""
        self.COMMANDS = self.FIRST
        self.closed = False

    def chat(self, body, moved):
        if "llama" not in self.COMMANDS:
            self.status("번역 모델 준비 중")
            self.COMMANDS = ras.Servers.COMMANDS
            self.ensure()
            self.status("")
        return super().chat(body, moved)

    def stop(self, close=False):
        super().stop(close)
        self.COMMANDS = self.FIRST


class LiveJob(ras.Job):
    """채널 하나의 자막 작업. ras.Job에서 음성 찾기, 인식, 번역만 쓴다 (파일과 캐시는 쓰지 않는다)"""

    def __init__(self):
        self.lock = threading.Lock()
        self.cues, self.languages = [], {}
        self.cancelled = False
        self.failures = collections.Counter()  # 하는 일(음성 찾기, 인식)마다 이어서 실패한 횟수
        self.last = None   # 마지막으로 처리한 세션 번호

    def must(self, start, end, servers, func, *args):
        """두 번 시도해도 안 되면 그 부분(start-end초)을 건너뛰고, 그런 일이 이어지면 오류로 끝낸다"""
        result = self.attempt(servers, func, *args)
        if result is not None:
            self.failures[func.__name__] = 0
            return result
        ras.log(f"자막 없이 실패 {start:.1f}-{end:.1f}")
        self.failures[func.__name__] += 1
        if self.failures[func.__name__] >= 2:
            raise ras.Fatal("자막 만들기가 이어서 실패")
        return []


class Handler(http.server.SimpleHTTPRequestHandler):
    extensions_map = {".m3u8": "application/vnd.apple.mpegurl", ".ts": "video/mp2t"}

    def list_directory(self, path):
        self.send_error(404)

    def log_message(self, *args):
        pass


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass  # 재생을 바꾸면 앱이 연결을 끊는다


class Engine:
    def __init__(self, work, servers, send):
        self.root = work / "hls"
        self.root.mkdir()
        self.servers, self.send = servers, send
        self.commands = queue.Queue()  # 표준 입력에서 읽은 명령. None이면 끝낸다
        self.channel = None            # 받고 있는 (번호, 주소, 버퍼 길이, 추가 헤더)
        self.sessions = []             # 오래된 것부터. 다시 연결하면 앞의 것을 다 재생할 때까지 함께 둔다
        self.count = self.failures = 0
        self.retry_at = None
        self.next_report = self.next_ahead = 0.0
        self.filling = None            # 자막을 켜서 버퍼를 더 모으는 (세션, 길이). 앱은 재생을 멈추고 기다린다
        self.captions = self.closed = False
        self.job = None
        self.wake = threading.Event()
        self.http = Server(("127.0.0.1", 0), functools.partial(Handler, directory=str(self.root)))
        threading.Thread(target=self.http.serve_forever, daemon=True).start()
        self.worker = threading.Thread(target=self.caption_loop, daemon=True)
        self.worker.start()

    # --- 주 스레드: 명령과 받기 ---
    def run(self):
        while True:
            try:
                message = self.commands.get(timeout=0.25)
                if message is None:
                    return
                self.handle(message)
            except queue.Empty:
                pass
            self.tick()
            self.fill()
            self.report()

    def handle(self, message):
        kind = message.get("cmd")
        if kind == "open":
            self.open(message["id"], str(message["url"]), float(message["buffer"]),
                      header_args(str(message.get("referrer", "")), str(message.get("agent", ""))))
        elif kind == "close":
            self.close_sessions()
            self.reset_job()
        elif kind == "captions":
            self.set_captions(bool(message["on"]))
        elif kind == "pos":
            self.moved(message["session"], float(message["t"]))
        elif kind == "play":  # 사용자가 기다리지 않고 재생한다
            self.filling = None
        elif kind == "log":
            ras.log("앱:", ras.clean(str(message["text"])))

    def open(self, number, url, need, headers=()):
        self.close_sessions()
        if not playable(url):
            return self.send("error", id=number, text="http나 https 주소만 열 수 있습니다")
        self.channel = (number, url, min(max(need, MIN_BUFFER), MAX_BUFFER), headers)
        self.failures = 0
        self.reset_job()
        self.start()

    def close_sessions(self):
        self.channel = self.retry_at = self.filling = None
        sessions, self.sessions = self.sessions, []
        for session in sessions:
            session.drop()

    def start(self):
        number, url, need, headers = self.channel
        self.count += 1
        try:
            self.sessions = [*self.sessions, Session(self.count, url, need, headers, self.root)]
        except OSError as exc:
            ras.log("ffmpeg를 실행하지 못함", exc)
            self.channel = None
            return self.send("error", id=number, text="ffmpeg를 실행할 수 없습니다 (brew install ffmpeg)")
        ras.log("세션", self.count, "시작", urllib.parse.urlsplit(url).hostname)  # 주소에 인증 정보가 있을 수 있다

    def tick(self):
        if not self.channel:
            return
        number, _, need, _ = self.channel
        if not self.captions:
            need = START
        now = time.monotonic()
        if self.retry_at is not None:
            if now >= self.retry_at:
                self.retry_at = None
                self.start()
            return
        session = self.sessions[-1]
        have = session.length()
        if now - session.started > STEADY:
            self.failures = 0
        if not session.ready:
            if have >= need and session.segments >= SEGMENTS:
                session.ready, session.quick = True, not self.captions
                # 재생 중인 것과 다음에 넘어갈 것만 둔다. 방송이 자꾸 끊기면 쓰지 않을 세션이 쌓인다
                for old in self.sessions[1:-1]:
                    old.drop()
                self.sessions = [*self.sessions[:-1][:1], session]
                url = f"http://127.0.0.1:{self.http.server_port}/{session.folder.name}/live.m3u8"
                self.send("ready", id=number, session=session.number, url=url)
                ras.log("세션", session.number, f"준비됨, {have:.1f}초")
            elif now >= self.next_report:
                self.next_report = now + 1
                self.send("buffering", id=number, have=int(have), need=int(need))
        if not session.alive():
            self.reconnect(session)

    def fill(self):
        """재생 중에 자막을 켰을 때, 설정한 버퍼가 모일 때까지 앱을 기다리게 한다"""
        if not self.filling:
            return
        session, need = self.filling
        have, now = session.ahead(), time.monotonic()
        # 끊긴 세션은 더 모이지 않고, 자막을 만들 수 없으면 기다릴 까닭이 없다
        if have >= need or session.ended or not self.job:
            self.filling = None
            self.send("filled", session=session.number)
        elif now >= self.next_report:
            self.next_report = now + 1
            self.send("fill", session=session.number, have=int(have), need=int(need))

    def start_filling(self, session):
        if self.channel and session.ready and not session.ended and session.ahead() < self.channel[2]:
            self.filling = session, self.channel[2]
            self.next_report = 0.0

    def report(self):
        """재생 중인 세션의 버퍼를 1초마다 알린다. 일시정지한 동안에도 버퍼는 는다"""
        now = time.monotonic()
        if self.sessions and self.sessions[0].ready and now >= self.next_ahead:
            self.next_ahead = now + 1
            self.send("ahead", session=self.sessions[0].number, have=int(self.sessions[0].ahead()))

    def reconnect(self, session):
        number = self.channel[0]
        code = session.proc.poll()
        session.stop()
        reason = session.reason()
        ras.log("세션", session.number, "끊김, 종료 코드", code, reason)
        if not session.ready:
            self.sessions = self.sessions[:-1]
            session.drop()
        if self.failures >= len(RETRY):
            self.channel = None
            return self.send("error", id=number, text="방송에 연결할 수 없습니다" + (f": {reason}" if reason else ""))
        self.retry_at = time.monotonic() + RETRY[self.failures]
        self.failures += 1

    def moved(self, number, pos):
        """재생 위치를 적고, 다 재생한 앞 세션을 지운다"""
        for session in self.sessions:
            if session.number == number:
                session.pos = pos
                old = [s for s in self.sessions if s.number < number]
                self.sessions = [s for s in self.sessions if s.number >= number]
                for s in old:
                    s.drop()
                if old and self.captions and session.quick:  # 앞 세션을 보는 동안 자막을 켰다
                    self.start_filling(session)
                return

    # --- 자막 켜고 끄기 (주 스레드) ---
    def set_captions(self, on):
        if on:
            try:
                ras.check_requirements()
            except ras.Fatal as exc:
                return self.send("status", text=f"{exc} (README의 설치 명령을 다시 실행하세요)")
            self.servers.open()
        self.captions = on
        self.reset_job()
        if on and self.sessions:
            self.start_filling(self.sessions[0])
        if not on:
            # close로 막아 두지 않으면, 막 취소한 작업이 서버를 다시 띄울 수 있다
            self.servers.stop(close=True)
            self.send("status", text="")

    def reset_job(self):
        if self.job:
            self.job.cancelled = True
        self.servers.restarts = 0
        if self.captions and not self.job:  # 앞 작업이 실패하며 남긴 문구를 지운다 (ICN)
            self.send("status", text="")
        self.job = LiveJob() if self.captions else None
        self.wake.set()

    # --- 자막 스레드 ---
    def caption_loop(self):
        while not self.closed:
            job = self.job
            window = self.next_window() if job else None
            if window is None:
                self.wake.wait(0.3)
                self.wake.clear()
                continue
            try:
                if not self.servers.procs:
                    self.send("status", text="자막 모델 준비 중")
                self.servers.ensure()
                self.send("status", text="")
                self.caption(job, window)
            except ras.Moved:
                pass
            except Exception as exc:
                if job.cancelled or self.closed:
                    continue
                # 자막이 실패해도 재생은 계속한다. 껐다 켜거나 채널을 바꾸면 다시 시도한다
                ras.log(str(exc) if isinstance(exc, ras.Fatal) else traceback.format_exc())
                self.send("status", text="자막을 만들 수 없습니다 (~/Library/Logs/my_splayer.log)")
                job.cancelled = True
                if self.job is job:
                    self.job = None
                    self.servers.stop()

    def next_window(self):
        """다음에 자막을 만들 음성. 아직 모으는 중이면 None"""
        for session in self.sessions:
            ended = session.ended  # 먼저 읽어야 마지막 음성을 놓치지 않는다
            first, end = session.heard()
            start = max(session.captioned, session.pos, first)  # 뒤처졌으면 재생 위치로 건너뛴다
            have = end - start
            if ended and have < 0.3:
                continue
            urgent = session.ready and start - session.pos < URGENT
            if not ended and have < (URGENT_WINDOW if urgent else WINDOW):
                return None
            stop = min(end, start + MAX_WINDOW)
            return Window(session, start, session.audio(start, stop), ended and stop == end)
        return None

    def caption(self, job, window):
        session, start, pcm, last = window
        length = len(pcm) / BYTES
        # 지나간 음성은 여기서만 알 수 있다. 처음 연 때와 자막을 켠 때는 앞부분을 원래 만들지 않으므로 적지 않는다
        if job.last == session.number and start > session.captioned:
            ras.log(f"자막 없이 건너뜀 {session.captioned:.1f}-{start:.1f}")
        job.last = session.number
        # Whisper는 짧은 음성도 30초만큼 걸린다. 밀려서 창이 커지면 길게 묶어 따라잡는다 (AIR).
        # 창보다 5초 짧아야 말이 이어질 때 묶음이 둘이 되어, 잘린 마지막 묶음을 다음 창으로 넘긴다
        limit = min(MAX_CLIP, max(CLIP, int(length) - 5))
        clips = job.must(start, start + length, self.servers, job.find_speech, self.servers, pcm, limit)
        clips, end = ras.hold_last(clips, length, at_gap_end=last)
        for a, b in clips:
            if session.pos > start + b:
                ras.log(f"자막 없이 지나감 {start + a:.1f}-{start + b:.1f}")
                continue
            cues = job.must(start + a, start + b, self.servers,
                            job.recognize, self.servers, pcm, start, a, b, lambda: job.cancelled)
            if job.cancelled:
                return
            job.cues = [*job.cues, *cues][-KEEP_CUES:]
            for cue in cues:
                self.send("cue", session=session.number, start=cue.start, end=cue.end, text=cue.ko)
            if cues:
                ras.log(f"자막 {cues[0].start:.1f} 재생보다 {cues[0].start - session.pos:.1f}초 앞섬")
        session.captioned = start + end

    def close(self):
        self.closed = True
        if self.job:
            self.job.cancelled = True
        self.wake.set()
        self.servers.stop(close=True)
        self.close_sessions()
        self.http.shutdown()
        self.http.server_close()
        self.worker.join(5)


def sender(out):
    lock = threading.Lock()

    def send(kind, **fields):
        with lock:
            try:
                out.write(json.dumps({"type": kind, **fields}, ensure_ascii=False) + "\n")
                out.flush()
            except (OSError, ValueError):  # 앱이 먼저 끝남. 표준 입력도 곧 닫힌다
                pass
    return send


def read_commands(stream, commands):
    for line in stream:
        try:
            message = json.loads(line)
        except ValueError:
            continue
        if isinstance(message, dict):
            commands.put(message)
    commands.put(None)


def main():
    os.environ["PATH"] = "/opt/homebrew/bin:/usr/bin:/bin"  # 앱은 셸의 PATH를 받지 못한다
    signal.signal(signal.SIGTERM, ras.stop_by_signal)
    for stream in (sys.stdin, sys.stdout):
        stream.reconfigure(encoding="utf-8", errors="replace")
    send = sender(sys.stdout)
    CACHE.mkdir(parents=True, exist_ok=True)
    ras.CACHE = CACHE  # take_lock이 쓴다
    engine = work = None
    try:
        lock_file = ras.take_lock()
        ras.LOG_FILE = open(LOG, "w", encoding="utf-8")
        work = CACHE / "work"  # 잠금이 있으므로 하나뿐이다. 강제 종료로 남은 것도 여기서 치운다
        shutil.rmtree(work, ignore_errors=True)
        work.mkdir(mode=0o700)
        ras.kill_leftovers(lock_file)
        engine = Engine(work, LiveServers(work, lock_file, lambda text: send("status", text=text)), send)
        threading.Thread(target=read_commands, args=(sys.stdin, engine.commands), daemon=True).start()
        engine.run()
    except ras.Fatal:
        send("error", text="my_splayer가 이미 실행 중입니다")
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if engine:
            engine.close()
        if work:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
