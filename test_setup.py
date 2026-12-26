# Copyright (c) 2026 Youngmin Kim
# SPDX-License-Identifier: MIT
"""설치/제거 스크립트 자체 검증 (AIR). 임시 HOME과 가짜 명령으로 돌아 실제 앱, 설정, 도구, 모델을 건드리지 않는다"""

import io
import json
import os
import plistlib
import pty
import re
import select
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent
SETUP = ROOT / "setup.sh"
SOURCES = ("setup.sh", "build.sh", "VERSION", "LICENSE", "THIRD_PARTY_NOTICES.txt", "app/main.swift", "app/icon.icns",
           "engine/kbs.py", "engine/live.py", "engine/ras_engine.py")
sys.path.insert(0, str(ROOT / "engine"))
sys.dont_write_bytecode = True
import ras_engine as ras  # noqa: E402

TABLE = {n: (int(size), sha) for n, size, sha in
         re.findall(r"^(\S+\.(?:bin|gguf)) (\d+) ([0-9a-f]{64}) \S+", SETUP.read_text("utf-8"), re.M)}
SMALL = "ggml-silero-v6.2.0.bin"
WHISPER = "ggml-large-v3-turbo.bin"
BIG = "gemma-4-E4B-it-Q4_0.gguf"
FULL = {SMALL, WHISPER, BIG}
LIGHT = set(TABLE) - {WHISPER, BIG}
ID = "io.github.saibi.my-splayer"

# 가짜 명령 하나가 이름에 따라 다르게 군다. 모르는 인수를 받으면 97로 실패한다
FAKE = r"""#!%s
import os, sys
from pathlib import Path
base, name, args = Path(os.environ["FAKE"]), Path(sys.argv[0]).name, sys.argv[1:]
with open(base / "calls", "a") as f:
    f.write(" ".join([name, *args]) + "\n")
def setting(key, default):
    path = base / key
    return path.read_text() if path.exists() else default
def tool(path, text="#!/bin/sh\necho ' -rea, --reasoning -nlp, --no-language-probabilities'\n"):
    path.write_text(text); path.chmod(0o755)
if name == "uname" and args == ["-m"]:
    print(setting("arch", "arm64"))
elif name == "sysctl" and args == ["-n", "hw.memsize"]:
    print(setting("memory", "17179869184"))
elif name == "sw_vers" and args == ["-productVersion"]:
    print(setting("macos", "15.0"))
elif name == "xcrun" and args == ["--find", "swiftc"]:
    sys.exit(int(setting("xcrun", "0")))
elif name == "swiftc":
    if sys.stdin.read():
        sys.exit(97)
    if (base / "swiftc-fails").exists():
        sys.exit("app/main.swift:1:1: error: FAKE")
    tool(Path(args[args.index("-o") + 1]), "#!/bin/sh\n[ \"$1\" = --self-check ] || exit 97\nexit " + setting("self-check", "0") + "\n")
elif name == "codesign" and args[:3] == ["--force", "--sign", "-"]:
    pass
elif name == "df" and args[0] == "-Pk":
    print("Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x 1 1", setting("free", "99999999"), "1%% /")
elif name == "pgrep" and args == ["-x", "my_splayer"]:
    sys.exit(int(setting("pgrep", "1")))
elif name == "defaults" and args[1:] == ["io.github.saibi.my-splayer"]:
    saved = base / "saved"
    if args[0] == "read":
        sys.exit(0 if saved.exists() else 1)
    if args[0] != "delete" or (base / "defaults-fails").exists():
        sys.exit(1)
    saved.unlink()
elif name == "openssl" and args[:2] == ["dgst", "-sha256"]:
    path = Path(args[2])
    with open(path, "rb") as f:
        bad = f.read(3) == b"BAD"
    print("SHA256(%%s)= %%s" %% (path, "0" * 64 if bad else setting("sha-" + path.name.replace(".my_vp.part", ""), "")))
elif name == "brew" and args[0] == "install":
    if sys.stdin.read():
        sys.exit(97)
    if (base / "late-model").exists():  # 설치하는 동안 다른 프로그램이 만든 모델
        late = Path(setting("late-model", ""))
        late.parent.mkdir(parents=True, exist_ok=True)
        late.write_bytes(b"BAD")
    bins = {"ffmpeg": ["ffmpeg", "ffprobe"], "whisper.cpp": ["whisper-server", "whisper-vad-speech-segments"], "llama.cpp": ["llama-server"], "python": ["python3"]}
    for formula in args[1:]:
        for b in bins.get(formula, [formula]):
            if b != setting("brew-skips", ""):
                tool(Path(sys.argv[0]).parent / b)
elif name == "curl" and args[-1].endswith("main.tar.gz"):
    if not (base / "tar").exists():
        sys.exit(22)
    sys.stdout.buffer.write((base / "tar").read_bytes())
elif name == "curl" and args[-1].startswith("https://huggingface.co/"):
    if "-C" in args and (base / "no-resume").exists():
        sys.exit(33)
    out, model = Path(args[args.index("-o") + 1]), args[-1].rsplit("/", 1)[1]
    size = int(setting("size-" + model, ""))
    if "-C" in args and args[args.index("-C") + 1] != "-":
        sys.exit(97)
    with open(out, "ab" if "-C" in args else "wb"):
        pass
    if (base / "slow").exists():
        import time
        time.sleep(4)
    if (base / "offline").exists():
        os.truncate(out, 1000); sys.exit(56)
    if (base / "corrupt").exists():
        out.write_bytes(b"BAD")
    if (base / "opens").exists():  # 받는 동안 사용자가 앱을 연다
        (base / "pgrep").write_text("0")
    os.truncate(out, size)  # 앞부분은 그대로 두고 크기만 맞춘다 (빈 곳은 디스크를 쓰지 않는다)
elif name == "perl":  # 엔진 잠금(8번)만 바로 실패시켜 10초를 기다리지 않는다
    if args[2] == "8":
        if not (base / "reopens").exists():
            sys.exit(1)
        (base / "pgrep").write_text("0")  # 기다리는 동안 사용자가 앱을 다시 연다
    os.execv("/usr/bin/perl", ["perl", *args])
elif name == "mv":
    if args[-2].endswith("/new"):
        sys.exit(1)
    os.execv("/bin/mv", ["mv", *args])
else:
    sys.exit(97)
""" % sys.executable


class Case(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        base = Path(temp.name).resolve()
        self.home, self.fake, self.root = base / "home dir", base / "fake", base / "root"
        self.bin = self.root / "opt/homebrew/bin"
        self.apps, self.src = self.root / "Applications", base / "src dir"
        for path in (self.home, self.fake / "bin", self.bin, self.apps, self.src / "app", self.src / "engine"):
            path.mkdir(parents=True)
        for name in SOURCES:  # 빌드가 저장소의 build를 바꾸지 않게 복사해서 쓴다
            shutil.copy(ROOT / name, self.src / name)
        self.stub("uname", "sysctl", "sw_vers", "xcrun", "swiftc", "codesign", "df", "pgrep", "defaults", "openssl", "curl")
        self.stub("brew", folder=self.bin)
        for name, (size, sha) in TABLE.items():
            self.set("sha-" + name, sha)
            self.set("size-" + name, str(size))
        self.dest = self.apps / "my_splayer.app"
        self.models = self.home / ".cache/whisper-cpp/models"
        self.env = {"HOME": str(self.home), "PATH": f"{self.fake}/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "en_US.UTF-8",
                    "FAKE": str(self.fake), "MY_SPLAYER_TEST_ROOT": str(self.root), "TMPDIR": str(base)}

    def stub(self, *names, folder=None):
        for name in names:
            path = (folder or self.fake / "bin") / name
            path.write_text(FAKE)
            path.chmod(0o755)

    def set(self, key, text=""):
        (self.fake / key).write_text(text)

    def put(self, path, text="x"):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def model(self, name, size=None, suffix="", text=""):
        path = self.put(self.models / (name + suffix), text)
        os.truncate(path, TABLE[name][0] if size is None else size)
        return path

    def calls(self, start=""):
        path = self.fake / "calls"
        return [c for c in (path.read_text().splitlines() if path.exists() else []) if c.startswith(start)]

    def run_setup(self, *args, ok=True, stdin=None):
        """터미널 없이 실행한다. stdin을 주면 curl | bash처럼 스크립트를 stdin으로 넣는다"""
        command = ["/bin/bash", "-s", *args] if stdin else ["/bin/bash", str(self.src / "setup.sh"), *args]
        result = subprocess.run(command, env=self.env, cwd=self.home, input=stdin or "", text=True, encoding="utf-8",
                                capture_output=True, timeout=60, start_new_session=True)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode == 0, ok, output)
        self.assertNotIn("unbound variable", output)
        return output

    def tree(self):
        return sorted(str(p) for folder in (self.home, self.apps) for p in folder.rglob("*"))

    def app(self, bundle=ID, text="old"):
        """이미 설치된 앱"""
        self.put(self.dest / "Contents/Info.plist", plistlib.dumps({"CFBundleIdentifier": bundle}).decode())
        return self.put(self.dest / "Contents/MacOS/my_splayer", text)

    def assert_old_app(self, path):
        self.assertEqual(path.read_text(), "old")
        self.assertEqual([p.name for p in self.apps.iterdir()], [self.dest.name])  # 임시 폴더도 남지 않는다


class Install(Case):
    def test_models_match_engine(self):
        for memory, names in ((8589934592, LIGHT), (17179869183, LIGHT), (17179869184, FULL)):
            with self.subTest(memory):
                self.set("memory", str(memory))
                self.assertEqual("가벼운 모델" in self.run_setup("install"), names == LIGHT)
                self.assertEqual({p.name for p in self.models.iterdir()}, names)
                self.assertEqual({m.name for m in (ras.VAD_MODEL, *ras.pick_models(memory))}, names)
                for name in names:
                    (self.models / name).unlink()

    def test_notices_cover_all_models(self):
        repos = set(re.findall(r"^\S+ \d+ [0-9a-f]{64} ([^\s\"]+)", SETUP.read_text("utf-8"), re.M))
        self.assertEqual(len(repos), 4)
        lines = (ROOT / "THIRD_PARTY_NOTICES.txt").read_text("utf-8").splitlines()
        self.assertEqual({r for r in repos if f"- https://huggingface.co/{r}" not in lines}, set())

    def test_light_disk_space(self):
        self.set("memory", "8589934592")
        self.set("free", "5289460")  # 가벼운 모델 합계 + 2GB보다 1KB 모자람
        self.assertIn("디스크 공간", self.run_setup("install", ok=False))
        self.assertEqual(self.tree(), [])
        self.set("free", "5289461")
        self.run_setup("install")

    def test_usage(self):
        for args in ((), ("remove",), ("uninstall", "--help")):
            self.assertIn("사용법", self.run_setup(*args, ok=False))
        self.assertEqual(self.calls(), [])

    def test_only_one_at_a_time(self):
        self.set("slow")
        first = subprocess.Popen(["/bin/bash", str(self.src / "setup.sh"), "install"], env=self.env, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        try:
            deadline = time.monotonic() + 20
            while not self.calls("curl") and time.monotonic() < deadline:
                time.sleep(0.05)
            for command in ("install", "uninstall"):
                self.assertIn("진행 중", self.run_setup(command, ok=False))
            (self.fake / "slow").unlink()
            self.assertEqual(first.wait(timeout=30), 0)
        finally:
            first.kill()
            first.wait()
        self.assertTrue((self.fake.parent / "my_vp-setup.lock").exists())
        self.run_setup("install")  # 파일은 남아도 잠금은 풀렸다

    def test_refuses_without_changes(self):
        cases = {"arch": ("x86_64", "Apple Silicon"), "macos": ("13.7", "macOS 14"), "xcrun": ("72", "xcode-select --install"),
                 "free": ("8023679", "디스크 공간"),  # 모델 합계 + 2GB보다 1KB 모자람
                 "pgrep": ("0", "종료")}
        for key, (value, message) in cases.items():
            with self.subTest(key):
                self.set(key, value)
                self.assertIn(message, self.run_setup("install", ok=False))
                self.assertEqual(self.tree(), [])
                self.assertEqual(self.calls("swiftc") + self.calls("brew") + self.calls("curl"), [])
                (self.fake / key).unlink()
        self.set("free", "8023680")
        self.run_setup("install")

    def test_refuses_without_brew(self):
        (self.bin / "brew").unlink()
        self.assertIn("Homebrew가 필요", self.run_setup("install", ok=False))
        self.assertEqual(self.tree(), [])

    def test_refuses_other_app(self):
        old = self.app(bundle="com.example.my_splayer")
        before = self.tree()
        self.assertIn("다른 앱", self.run_setup("install", ok=False))
        self.assertEqual(self.tree(), before)
        self.assertIn("지우지 않았습니다", self.run_setup("uninstall"))
        self.assert_old_app(old)

    def test_old_macos_is_warned(self):
        self.set("macos", "14.7")
        self.assertIn("오래 걸리거나", self.run_setup("install"))

    def test_keeps_unknown_model(self):
        path = self.model(SMALL, text="BAD")
        self.assertIn(str(path), self.run_setup("install", ok=False))
        self.assertEqual(path.read_bytes()[:3], b"BAD")
        self.assertEqual(self.calls("brew") + self.calls("curl"), [])

    def test_model_appearing_later_is_verified(self):
        path = self.models / BIG
        self.set("late-model", str(path))
        self.assertIn(str(path), self.run_setup("install", ok=False))
        self.assertEqual(path.read_bytes(), b"BAD")
        self.assertFalse(self.dest.exists())

    def test_install_then_update(self):
        output = self.run_setup("install")
        self.assertIn((ROOT / "VERSION").read_text().strip() + "을(를) 설치했습니다", output)
        self.assertEqual(self.calls("brew"), ["brew install ffmpeg whisper.cpp llama.cpp python"])
        self.assertEqual({p.name: p.stat().st_size for p in self.models.iterdir()}, {n: TABLE[n][0] for n in FULL})
        info = plistlib.loads((self.dest / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["CFBundleIdentifier"], ID)
        icon = self.dest / "Contents/Resources" / (info["CFBundleIconFile"] + ".icns")
        self.assertEqual(icon.read_bytes(), (ROOT / "app/icon.icns").read_bytes())
        for name in ("LICENSE", "THIRD_PARTY_NOTICES.txt"):
            self.assertEqual((self.dest / "Contents/Resources" / name).read_bytes(), (ROOT / name).read_bytes())

        (self.fake / "calls").unlink()
        self.put(self.dest / "Contents/Resources/gone.py")
        self.put(self.home / "Library/Caches/my_splayer/engine.lock", "")
        self.run_setup("install")
        self.assertEqual(self.calls("brew") + self.calls("curl"), [])
        self.assertEqual([p.name for p in self.apps.iterdir()], [self.dest.name])
        self.assert_resources()

    def assert_resources(self):
        """설치한 앱에 엔진 파일과 고지문이 빠짐없이, 원본 그대로 있고 다른 것은 없다"""
        folder = self.dest / "Contents/Resources"
        found = {str(p.relative_to(folder)): p.read_bytes() for p in folder.rglob("*") if p.is_file()}
        wanted = {name: (ROOT / name).read_bytes() for name in SOURCES
                  if name.startswith("engine/") or name in ("LICENSE", "THIRD_PARTY_NOTICES.txt")}
        self.assertEqual(found, {**wanted, "icon.icns": (ROOT / "app/icon.icns").read_bytes()})

    def test_old_tools_are_upgraded(self):
        self.run_setup("install")
        (self.bin / "ffprobe").unlink()
        self.run_setup("install")
        self.assertEqual(self.calls("brew")[-1], "brew install ffmpeg")
        for tool, formula in (("llama-server", "llama.cpp"), ("whisper-server", "whisper.cpp")):
            (self.bin / tool).write_text("#!/bin/sh\nyes old | head -n 100000\n")
            self.run_setup("install")
            self.assertEqual(self.calls("brew")[-1], "brew install " + formula)

    def test_tool_still_missing(self):
        self.set("brew-skips", "whisper-vad-speech-segments")
        self.assertIn("whisper.cpp", self.run_setup("install", ok=False))
        self.assertFalse(self.dest.exists())

    def test_resume(self):
        part = self.model(BIG, size=10, suffix=".my_vp.part", text="first")
        self.run_setup("install")
        self.assertFalse(part.exists())
        with open(self.models / BIG, "rb") as f:
            self.assertEqual(f.read(5), b"first")  # 받은 부분을 버리지 않았다
        self.assertTrue(all(" -C - " in c for c in self.calls("curl")))

    def test_part_states(self):
        outside = self.put(self.home / "outside", "keep")
        self.models.mkdir(parents=True)
        (self.models / (SMALL + ".my_vp.part")).symlink_to(outside)
        self.model(BIG, size=TABLE[BIG][0] + 1, suffix=".my_vp.part", text="BAD")  # 너무 큼: 버리고 새로
        self.model(WHISPER, suffix=".my_vp.part")                                  # 다 받음: 받지 않고 확인만
        self.run_setup("install")
        self.assertEqual(outside.read_text(), "keep")
        self.assertFalse((self.models / SMALL).is_symlink())
        self.assertEqual(len(self.calls("curl")), 2)

    def test_resume_refused(self):
        self.model(SMALL, size=10, suffix=".my_vp.part", text="BAD")
        self.set("no-resume")
        self.run_setup("install")
        self.assertEqual(FULL, {p.name for p in self.models.iterdir()})
        self.assertEqual([" -C - " in c for c in self.calls("curl")], [True, False] * 3)

    def test_download_failures(self):
        self.set("offline")
        self.assertIn("이어서", self.run_setup("install", ok=False))
        self.assertEqual([p.name for p in self.models.iterdir()], [SMALL + ".my_vp.part"])
        (self.fake / "offline").unlink()
        self.set("corrupt")
        self.assertIn("예상과 달라", self.run_setup("install", ok=False))
        self.assertEqual(list(self.models.iterdir()), [])
        self.assertFalse(self.dest.exists())

    def test_failed_build_stops_early(self):
        old = self.app()
        for key, value in (("swiftc-fails", ""), ("self-check", "1")):
            self.set(key, value)
            self.assertIn("만들지 못했습니다", self.run_setup("install", ok=False))
            (self.fake / key).unlink()
        self.assertEqual(self.calls("brew") + self.calls("curl"), [])
        self.assert_old_app(old)

    def test_failed_swap_keeps_old_app(self):
        old = self.app()
        self.stub("mv")
        self.run_setup("install", ok=False)
        self.assert_old_app(old)

    def test_app_opened_while_downloading(self):
        old = self.app()
        self.set("opens")
        self.assertIn("종료", self.run_setup("install", ok=False))
        self.assert_old_app(old)
        self.assertEqual({p.name for p in self.models.iterdir()}, FULL)  # 받은 것은 남는다

    def test_engine_still_cleaning_up(self):
        old = self.app()
        self.put(self.home / "Library/Caches/my_splayer/engine.lock", "")
        self.stub("perl")
        self.assertIn("정리 중", self.run_setup("install", ok=False))
        self.assert_old_app(old)

    def test_from_stdin(self):
        script = SETUP.read_text("utf-8")
        self.put(self.home / "build.sh", "exit 97")  # 현재 폴더의 같은 이름은 쓰지 않는다
        self.put(self.home / "app/main.swift")
        self.assertIn("받지 못했습니다", self.run_setup("install", ok=False, stdin=script))
        for files, ok in ((["LICENSE"], False), (SOURCES, True)):
            data = io.BytesIO()
            with tarfile.open(fileobj=data, mode="w:gz") as tar:
                for name in files:
                    tar.add(ROOT / name, "my_splayer-main/" + name)
            (self.fake / "tar").write_bytes(data.getvalue())
            self.run_setup("install", ok=ok, stdin=script)
            self.assertEqual(self.dest.exists(), ok)
            self.assertEqual(bool(self.calls("brew")), ok)
        self.assert_resources()
        self.assertEqual([p.name for p in self.fake.parent.iterdir() if p.name.startswith("tmp")], [])  # 임시 폴더를 치웠다

    def test_cut_script_does_nothing(self):
        script = SETUP.read_text("utf-8")
        lines = script.splitlines(keepends=True)
        self.assertEqual(lines[-1], 'main "$@"\n')
        body = "".join(lines[:-1])
        for text in [body, *("".join(lines[:n]) for n in range(1, len(lines), 9)), *(body + lines[-1][:n] for n in range(1, 9))]:
            subprocess.run(["/bin/bash", "-s", "install"], env=self.env, cwd=self.home, input=text, text=True,
                           encoding="utf-8", capture_output=True, timeout=60, start_new_session=True)
        self.assertEqual((self.tree(), self.calls()), ([], []))


class Uninstall(Case):
    def setUp(self):
        super().setUp()
        for name in TABLE:
            self.model(name)
        lib = self.home / "Library"
        self.app()
        self.lock = self.put(lib / "Caches/my_splayer/engine.lock", "")
        self.gone = [self.dest, lib / "Caches/my_splayer", *(self.put(p) for p in (
            lib / "Logs/my_splayer.log", lib / f"Preferences/{ID}.plist", lib / f"Caches/{ID}/Cache.db", lib / f"HTTPStorages/{ID}/x",
            lib / f"Saved Application State/{ID}.savedState/x"))]
        self.part = self.put(self.models / (BIG + ".my_vp.part"))  # my_vp가 받다 만 것일 수 있다
        self.kept = [self.put(p) for p in (
            lib / f"Preferences/{ID}.test.plist", lib / f"Caches/{ID}.test/x", lib / f"HTTPStorages/{ID}.test/x", lib / "Caches/my_vp/ras/engine.lock",
            lib / "Logs/my_vp-ras.log", self.part, self.home / "Movies/tv.m3u", self.models / "ggml-base.bin")]

    def left_models(self):
        return {p.name for p in self.models.iterdir()} & set(TABLE)

    def answer(self, keys):
        """제어 터미널을 만들고 질문에 keys로 답한다"""
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(self.home)
            os.execve("/bin/bash", ["bash", str(self.src / "setup.sh"), "uninstall"], self.env)
        output, sent, deadline = b"", False, time.monotonic() + 30
        while time.monotonic() < deadline:
            if not select.select([fd], [], [], 0.2)[0]:
                continue
            try:
                data = os.read(fd, 4096)
            except OSError:
                break
            if not data:
                break
            output += data
            if not sent and b"[y/N]" in output:
                os.write(fd, keys)
                sent = True
        else:
            os.kill(pid, signal.SIGKILL)
        os.close(fd)
        self.assertEqual(os.waitpid(pid, 0)[1], 0, output.decode("utf-8", "replace"))
        self.assertTrue(sent)

    def test_removes_only_ours(self):
        self.set("saved")
        for _ in range(2):  # 두 번 실행해도 된다
            self.assertIn("남겨 두었습니다", self.run_setup("uninstall"))
            self.assertEqual([p for p in self.gone if p.exists()], [])
            self.assertEqual([p for p in self.kept if not p.exists()], [])
            self.assertEqual(self.left_models(), set(TABLE))  # 터미널이 없으면 묻지 않고 남긴다
        self.assertEqual(self.calls("defaults delete"), [f"defaults delete {ID}"])
        self.assertEqual(self.calls("brew"), [])

    def test_kills_only_recorded_servers(self):
        # 설치본의 코드는 실행하지 않는다. python이 없어도 정리한다
        self.put(self.dest / "Contents/Resources/engine/ras_engine.py", f"open({str(self.fake / 'ran')!r}, 'w')")
        left, other = (subprocess.Popen(["/usr/bin/tail", "-f", str(self.put(self.home / name))], stdout=subprocess.DEVNULL)
                       for name in ('한글 "a b"', "other"))
        try:
            self.lock.write_text(json.dumps([[other.pid, "다른 명령"], [0, ""], [left.pid, ras.describe(left.pid)]]))
            self.run_setup("uninstall")
            self.assertEqual(left.wait(timeout=5), -signal.SIGKILL)
            self.assertIsNone(other.poll())
        finally:
            for proc in (left, other):
                proc.kill()
                proc.wait()
        self.assertFalse(self.lock.exists() or self.dest.exists() or (self.fake / "ran").exists())

    def test_app_reopened_while_waiting_for_engine(self):
        self.stub("perl")
        self.set("reopens")
        before = self.tree()
        self.assertIn("my_splayer를 종료", self.run_setup("uninstall", ok=False))
        self.assertEqual(self.tree(), before)

    def test_reports_failed_setting(self):
        self.set("saved")
        self.set("defaults-fails")
        self.assertIn("앱 설정을 지우지 못했습니다", self.run_setup("uninstall", ok=False))

    def test_answers(self):
        for keys, left in ((b"n\n", True), (b"\n", True), (b"\x04", True), (b"y\n", False)):
            with self.subTest(keys):
                self.answer(keys)
                self.assertEqual(self.left_models(), set(TABLE) if left else set())
                self.assertEqual(self.part.exists(), left)
        self.assertTrue((self.models / "ggml-base.bin").exists())
        self.model(SMALL)
        self.answer(b"Y\n")
        self.assertEqual(self.left_models(), set())
        self.put(self.part)  # 받다 만 것만 있어도 묻는다
        self.answer(b"y\n")
        self.assertFalse(self.part.exists())

    def test_refuses_while_running(self):
        before = self.tree()
        for code in ("0", "3"):  # 실행 중, 확인 실패
            self.set("pgrep", code)
            self.assertIn("my_splayer를 종료", self.run_setup("uninstall", ok=False))
        self.set("pgrep", "1")
        self.stub("perl")
        self.assertIn("정리 중", self.run_setup("uninstall", ok=False))
        self.assertEqual(self.tree(), before)


if __name__ == "__main__":
    unittest.main()
