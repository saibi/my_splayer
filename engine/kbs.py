#!/usr/bin/env python3
# Copyright (c) 2026 Youngmin Kim
# SPDX-License-Identifier: MIT
"""KBS 온에어의 방송 주소를 받아 ffmpeg를 실행한다 (KBS).

방송 주소의 토큰은 48시간이면 만료되어, 목록에는 바뀌지 않는 API 주소가 있다. live.py가 연결할 때마다
ffmpeg 대신 이것을 실행한다. 인수로 받은 명령에서 API 주소를 방송 주소로 바꾸고, 자신이 그 명령이 된다(exec).
프로세스 번호가 그대로라서 live.py는 ffmpeg를 직접 실행한 것처럼 다룬다.
"""

import json
import os
import re
import signal
import sys
import urllib.request

API = "https://cfpwwwapi.kbs.co.kr/api/v1/landing/live/channel_code/"  # 뒤에 채널 코드를 붙인다
TIMEOUT = 10        # 받기 전체의 시간 제한(초)
LIMIT = 1_000_000   # 응답의 크기 제한(바이트)


class TimedOut(Exception):
    """OSError(TimeoutError)이면 socket이 잡고 서버의 다음 IP 주소를 시간 제한 없이 시도한다"""


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """옮기라는 응답은 실패로 친다. urllib는 옮기기 전에 그 본문을 크기 제한 없이 읽는다"""

    def redirect_request(self, *args):
        return None


def timed_out(*_):
    raise TimedOut


def resolve(address):
    """API에서 지금의 방송 주소를 받는다. 응답은 믿지 않는다"""
    signal.signal(signal.SIGALRM, timed_out)
    signal.alarm(TIMEOUT)
    try:
        with urllib.request.build_opener(NoRedirect).open(address) as res:
            data = res.read(LIMIT + 1)
    finally:
        signal.alarm(0)  # 남겨 두면 exec한 ffmpeg가 이 신호로 끝난다
    if len(data) > LIMIT:
        raise ValueError("응답이 너무 큼")
    # cc는 자막 방송, preview는 미리 보기다. 정주행 채널은 대문자 TV로 온다
    url = next(item["service_url"] for item in json.loads(data)["channel_item"]
               if isinstance(item, dict) and str(item.get("media_type")).lower() in ("tv", "local"))
    if not re.fullmatch(r"https://[A-Za-z0-9.-]+\.kbs\.co\.kr/[!-~]*", url):
        raise ValueError("KBS의 주소가 아님")
    return url


def main(command):
    at = len(command) - command[::-1].index("-i")  # 마지막 "-i"의 다음. 앞에 있는 헤더 값도 "-i"일 수 있다
    try:
        command[at] = resolve(command[at])
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)  # Python이 무시하게 해 둔 것을 ffmpeg가 물려받는다
        os.execvp(command[0], command)
    except Exception:  # 자세한 내용에는 주소가 있을 수 있다
        sys.stderr.buffer.write("KBS 방송 주소를 받지 못했습니다\n".encode())
        sys.exit(1)


if __name__ == "__main__":
    main(sys.argv[1:])
