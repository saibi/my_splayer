#!/bin/bash
# Copyright (c) 2026 Youngmin Kim
# SPDX-License-Identifier: MIT
#
# my_splayer와 도구, 자막 모델을 설치하거나 제거한다 (AIR). macOS 기본 bash 3.2에서 돈다.
# curl | bash로도 실행하므로 받다가 끊겨도 일부만 실행되지 않게 마지막 줄에서만 main을 부른다.
# 모델, 도구, 잠금 부분은 https://github.com/saibi/my_vp 의 setup.sh(커밋 8b18e74)에서 가져왔다.
set -euo pipefail

ID=io.github.saibi.my-splayer
TARBALL=https://github.com/saibi/my_splayer/archive/refs/heads/main.tar.gz
ROOT="${MY_SPLAYER_TEST_ROOT:-}"  # test_setup.py 전용
BIN="$ROOT/opt/homebrew/bin"  # 앱과 엔진이 이 경로만 쓴다
APPS="$ROOT/Applications"
DEST="$APPS/my_splayer.app"
CACHE="$HOME/Library/Caches/my_splayer"
LOG="$HOME/Library/Logs/my_splayer.log"
MODELS="$HOME/.cache/whisper-cpp/models"  # my_vp와 공유
# 이름, 바이트, SHA-256, Hugging Face 저장소. 어느 것을 쓸지는 엔진의 pick_models와 같아야 한다
COMMON_MODELS="\
ggml-silero-v6.2.0.bin 885098 2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987 ggml-org/whisper-vad"
FULL_MODELS="\
ggml-large-v3-turbo.bin 1624555275 1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69 ggerganov/whisper.cpp
gemma-4-E4B-it-Q4_0.gguf 4590807392 a555b900214b477d8880e7832e0b8925e139b0159640036b09fe472b6f2097f2 ggml-org/gemma-4-E4B-it-GGUF"
LIGHT_MODELS="\
ggml-large-v3-turbo-q5_0.bin 574041195 394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2 ggerganov/whisper.cpp
gemma-4-E2B-it-Q4_0.gguf 2841481184 8e30dff3ac4c8434c49a7036fa15564bdbb6044e42bf04550bf1a096ad7e6a52 ggml-org/gemma-4-E2B-it-GGUF"
MODEL_TABLE="$COMMON_MODELS"$'\n'"$FULL_MODELS"$'\n'"$LIGHT_MODELS"  # 설치할 때는 use_models가 이 Mac의 것만 남긴다
FULL_MEMORY=17179869184  # 16GB. 이보다 작으면 가벼운 모델을 쓴다 (LMM)
MARGIN=2000000000       # 도구와 임시 파일 몫으로 남길 디스크 공간 (어림값)
SCRIPT="${BASH_SOURCE[0]:-}"  # curl | bash면 비어 있다
# my_vp의 setup.sh와 동시에 같은 모델을 받으면 파일이 망가진다. 그래서 잠금 파일과 받는 중인 파일(.my_vp.part)의
# 이름을 my_vp와 같게 쓴다. 바꾸지 않는다
LOCK="${TMPDIR:-/tmp}/my_vp-setup.lock"
SOURCE="" WORK="" STAGE=""

usage() {
  cat <<'END'
사용법: setup.sh install     앱, 도구, 자막 모델(메모리에 따라 약 3.4GB 또는 6.2GB)을 설치합니다.
                             다시 실행하면 업데이트합니다
        setup.sh uninstall   앱, 설정, 캐시, 로그를 지웁니다. 모델은 지울지 물어봅니다
END
}

say() { printf '%s\n' "$@"; }

fail() {
  printf '오류: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  # 앱을 바꾸다 멈췄으면 옛 것을 되돌린다. 되돌리지 못하면 지우지 않고 남긴다
  if [ -n "$STAGE" ] && { [ -e "$STAGE/old" ] || [ -L "$STAGE/old" ]; } && [ ! -e "$DEST" ] && ! mv "$STAGE/old" "$DEST"; then
    printf '이전 앱이 여기에 있습니다: %s\n' "$STAGE/old" >&2
    STAGE=""
  fi
  [ -z "$STAGE" ] || rm -rf "$STAGE"
  [ -z "$WORK" ] || rm -rf "$WORK"
}

# 열린 파일 번호 $1에 flock을 건다. $2초까지 기다린다. 이 셸이 끝나면 (강제 종료여도) 저절로 풀린다
lock_fd() {
  perl -e 'open(my $f, ">>&=", $ARGV[0]) or exit 1;
    for (0 .. $ARGV[1] * 5) { exit 0 if flock($f, 6); select(undef, undef, undef, 0.2) } exit 1' "$1" "$2"
}

# 두 실행이 같은 .part에 쓰면 검증이 끝난 모델까지 망가진다
take_lock() {
  exec 9>>"$LOCK"
  lock_fd 9 0 || fail "다른 터미널에서 설치나 제거가 진행 중입니다. 끝난 뒤 다시 실행하세요."
}

file_size() { stat -L -f %z "$1"; }

sha256() {
  local output
  output=$(openssl dgst -sha256 "$1") && printf '%s' "${output##* }"
}

gigabytes() { printf '%d.%dGB' $(($1 / 1000000000)) $(($1 / 100000000 % 10)); }

check_closed() {
  local status=0
  pgrep -x my_splayer >/dev/null || status=$?
  [ "$status" = 1 ] || fail "my_splayer를 종료(Command+Q)하고 다시 실행하세요. 설치된 앱은 그대로입니다."
}

# 앱이 꺼져 있고 엔진도 정리를 마쳤는지. 엔진 잠금은 8번으로 쥔 채 돌아간다
check_stopped() {
  check_closed
  [ -e "$CACHE/engine.lock" ] || return 0
  # 앱을 끈 직후에는 엔진이 몇 초 동안 정리한다
  exec 8>>"$CACHE/engine.lock"
  lock_fd 8 10 || fail "자막 엔진이 아직 정리 중입니다. 잠시 뒤 다시 실행하세요. 설치된 앱은 그대로입니다."
  check_closed  # 기다리는 동안 앱을 다시 열었을 수 있다
}

# /Applications에 있는 것이 이 앱인지. 이름만 같은 다른 앱은 건드리지 않는다
is_ours() { [ "$(plutil -extract CFBundleIdentifier raw -o - "$DEST/Contents/Info.plist" 2>/dev/null)" = "$ID" ]; }

check_dest() {
  if { [ -e "$DEST" ] || [ -L "$DEST" ]; } && ! is_ours; then fail "이름이 같은 다른 앱이 있어 설치하지 않았습니다: $DEST"; fi
}

# ---------- 설치 ----------

check_mac() {
  local version
  [ "$(uname -m)" = arm64 ] ||
    fail "Apple Silicon Mac에서만 쓸 수 있습니다. Apple Silicon Mac이라면 Rosetta를 끈 터미널에서 다시 실행하세요."
  version=$(sw_vers -productVersion)
  [ "${version%%.*}" -ge 14 ] || fail "macOS 14 이상이 필요합니다 (지금: $version)."
  [ -x "$BIN/brew" ] || fail "Homebrew가 필요합니다. https://brew.sh 에서 설치한 뒤 다시 실행하세요."
  xcrun --find swiftc >/dev/null 2>&1 ||
    fail "Xcode 명령줄 도구가 필요합니다. xcode-select --install 로 설치한 뒤 다시 실행하세요."
  [ -w "$APPS" ] || fail "$APPS 폴더에 쓸 수 없습니다. 관리자 계정에서 실행하세요."
  check_dest
  check_stopped
  exec 8>&-  # 받는 동안은 지금 앱을 써도 된다. 바꾸기 직전에 다시 확인한다
  [ "${version%%.*}" -ge 15 ] ||
    say "주의: macOS $version 에는 Homebrew의 빌드된 패키지가 없어 도구 설치가 오래 걸리거나 실패할 수 있습니다."
}

use_models() {
  local memory
  memory=$(sysctl -n hw.memsize)
  if [ "$memory" -ge "$FULL_MEMORY" ]; then
    MODEL_TABLE="$COMMON_MODELS"$'\n'"$FULL_MODELS"
  else
    MODEL_TABLE="$COMMON_MODELS"$'\n'"$LIGHT_MODELS"
    say "메모리가 16GB보다 작아 가벼운 모델을 씁니다. 번역이 조금 덜 자연스러울 수 있습니다."
  fi
}

# 이미 있는 모델 $1의 SHA-256이 $2인지. 다른 프로그램도 쓰는 파일이라 다르면 덮어쓰지 않고 멈춘다
verify_model() {
  say "모델 확인 중: $1"
  { [ -f "$MODELS/$1" ] && [ "$(sha256 "$MODELS/$1")" = "$2" ]; } ||
    fail "모델 파일이 예상과 다릅니다. 지워도 되는 파일이면 지우고 다시 실행하세요: $MODELS/$1"
}

check_models() {
  local name size sha repo part got need=0 free missing=""
  while read -r name size sha repo <&3; do
    if [ -e "$MODELS/$name" ]; then
      verify_model "$name" "$sha"
      continue
    fi
    missing="$missing$name $size $sha $repo"$'\n'
    part="$MODELS/$name.my_vp.part" got=0
    if [ -f "$part" ] && [ ! -L "$part" ]; then got=$(file_size "$part"); fi
    [ "$got" -le "$size" ] || got=$size  # 크기가 넘는 파일은 지우고 다시 받으므로 그만큼 비워진다
    need=$((need + size - got))
  done 3<<<"$MODEL_TABLE"
  need=$((need + MARGIN))
  free=$(($(df -Pk "$HOME" | awk 'NR == 2 { print $4 }') * 1024))
  [ "$free" -ge "$need" ] || fail "디스크 공간이 부족합니다. $(gigabytes "$need")가 필요한데 $(gigabytes "$free")가 남았습니다."
  MODEL_TABLE="$missing"  # download_models가 받을 것
}

# 큰 모델을 받기 전에 빌드해서, 빌드할 수 없는 Mac이면 일찍 멈춘다
build_app() {
  local output
  SOURCE=$(dirname "$SCRIPT")
  if [ -z "$SCRIPT" ] || [ ! -f "$SOURCE/build.sh" ] || [ ! -f "$SOURCE/app/main.swift" ]; then
    say "소스를 받는 중"
    WORK=$(mktemp -d)
    SOURCE=$WORK
    curl -fsSL "$TARBALL" | tar -xzf - -C "$WORK" --strip-components 1 || fail "소스를 받지 못했습니다: $TARBALL"
  fi
  say "앱을 만드는 중 (30초쯤 걸립니다)"
  # stdin은 curl | bash일 때 이 스크립트 자신이다
  output=$(bash "$SOURCE/build.sh" </dev/null 2>&1 9>&- &&
    "$SOURCE/build/my_splayer.app/Contents/MacOS/my_splayer" --self-check </dev/null 2>&1 9>&-) ||
    fail "앱을 만들지 못했습니다."$'\n'"$output"
}

# 도구 $1에 엔진이 쓰는 옵션 $2가 있는지. 옛 버전에는 없다
has_option() {
  local help
  [ -x "$BIN/$1" ] || return 1
  help=$("$BIN/$1" --help </dev/null 2>&1) || true
  [[ "$help" == *"$2,"* ]]
}

missing_formulas() {
  if [ ! -x "$BIN/ffmpeg" ] || [ ! -x "$BIN/ffprobe" ]; then echo ffmpeg; fi
  if [ ! -x "$BIN/whisper-vad-speech-segments" ] || ! has_option whisper-server -nlp; then echo whisper.cpp; fi
  has_option llama-server -rea || echo llama.cpp  # -np와 -cram은 -rea보다 먼저 생겼다
  [ -x "$BIN/python3" ] || echo python
}

install_tools() {
  local missing
  missing=$(missing_formulas)
  [ -n "$missing" ] || return 0
  say "도구 설치 중: $(echo $missing)"
  # stdin은 curl | bash일 때 이 스크립트 자신이다
  "$BIN/brew" install $missing </dev/null 9>&- || fail "도구를 설치하지 못했습니다. 위의 Homebrew 메시지를 확인하세요."
  missing=$(missing_formulas)
  [ -z "$missing" ] || fail "설치한 뒤에도 필요한 도구가 없거나 버전이 낮습니다:" $missing
}

download_models() {
  local name size sha repo part url status
  while read -r name size sha repo <&3; do
    [ -n "$name" ] || continue  # 받을 것이 없으면 빈 줄 하나가 온다
    if [ -e "$MODELS/$name" ]; then  # 도구를 설치하는 동안 다른 프로그램이 만들었다
      verify_model "$name" "$sha"
      continue
    fi
    say "모델 받는 중: $name ($(gigabytes "$size"))"
    mkdir -p "$MODELS"
    part="$MODELS/$name.my_vp.part"
    url="https://huggingface.co/$repo/resolve/main/$name"
    if [ -L "$part" ] || [ ! -f "$part" ] || [ "$(file_size "$part")" -gt "$size" ]; then rm -f "$part"; fi
    if [ ! -e "$part" ] || [ "$(file_size "$part")" -lt "$size" ]; then
      status=0
      curl -fL --progress-bar --retry 3 -C - -o "$part" "$url" || status=$?
      if [ "$status" = 33 ]; then  # 서버가 이어받기를 거부함
        rm -f "$part"
        status=0
        curl -fL --progress-bar --retry 3 -o "$part" "$url" || status=$?
      fi
      [ "$status" = 0 ] || fail "모델을 받지 못했습니다 ($name). 다시 실행하면 이어서 받습니다."
    fi
    if [ "$(sha256 "$part")" != "$sha" ]; then
      rm -f "$part"
      fail "받은 모델이 예상과 달라 지웠습니다 ($name). 다시 실행해 보세요."
    fi
    mv -f "$part" "$MODELS/$name"
  done 3<<<"$MODEL_TABLE"
}

install_app() {
  STAGE=$(mktemp -d "$APPS/.my_splayer.XXXXXX")
  cp -R "$SOURCE/build/my_splayer.app" "$STAGE/new"
  # 받는 몇 분 사이에 사용자가 앱을 다시 열었을 수 있다
  check_dest
  check_stopped
  # 여기부터 실패하면 cleanup이 옛 것을 되돌린다
  if [ -e "$DEST" ]; then mv "$DEST" "$STAGE/old"; fi
  mv "$STAGE/new" "$DEST" || fail "앱을 $APPS 에 넣지 못했습니다."
}

install() {
  check_mac
  use_models
  check_models
  build_app
  install_tools
  download_models
  install_app
  say "" "my_splayer $(cat "$SOURCE/VERSION")을(를) 설치했습니다. 여는 방법: open -a my_splayer"
}

# ---------- 제거 ----------

# 엔진이 강제 종료되면 모델 서버가 남는다. 그 기록([[PID, 시작 시각과 명령줄], ...])이 지울 캐시 안에만 있다.
# ras_engine.py의 kill_leftovers와 같은 일을 한다. python이 없어도 되고, 엔진 잠금을 쥔 채 할 수 있다
stop_leftovers() {
  local i=0 pid text
  while pid=$(plutil -extract "$i.0" raw -o - "$CACHE/engine.lock" 2>/dev/null); do
    text=$(plutil -extract "$i.1" raw -o - "$CACHE/engine.lock" 2>/dev/null) || text=""
    i=$((i + 1))
    [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 1 && -n "$text" ]] || continue
    # PID가 재사용됐으면 시작 시각이나 명령줄이 다르다
    if [ "$(env -i LC_ALL=C /bin/ps -ww -p "$pid" -o lstart=,command=)" = "$text" ]; then
      kill -9 "$pid" 2>/dev/null || true
    fi
  done
}

remove_models() {
  local name size sha repo total=0 found="" answer=""
  while read -r name size sha repo <&3; do
    for name in "$name" "$name.my_vp.part"; do  # 받다 만 것도 my_vp가 이어받을 수 있다
      [ -f "$MODELS/$name" ] || continue
      found="$found $name"
      total=$((total + $(file_size "$MODELS/$name")))
    done
  done 3<<<"$MODEL_TABLE"
  [ -n "$found" ] || return 0

  say "" "남아 있는 모델 ($(gigabytes "$total"), $MODELS):"
  printf '  %s\n' $found
  if { : </dev/tty; } 2>/dev/null; then
    printf 'my_vp 자막도 이 모델을 씁니다. 모델도 지울까요? [y/N] ' >/dev/tty
    read -r answer </dev/tty || answer=""
  fi
  case "$answer" in
    y | Y)
      for name in $found; do rm -f "$MODELS/$name"; done
      rmdir "$MODELS" 2>/dev/null || true
      say "모델을 지웠습니다."
      ;;
    *) say "모델은 남겨 두었습니다." ;;
  esac
}

uninstall() {
  local library="$HOME/Library"
  check_stopped
  stop_leftovers
  if is_ours; then
    rm -rf "$DEST"
  elif [ -e "$DEST" ] || [ -L "$DEST" ]; then
    say "이름이 같은 다른 앱이라 지우지 않았습니다: $DEST"
  fi
  rm -rf "$CACHE" "$library/Caches/$ID" "$library/HTTPStorages/$ID" "$library/Saved Application State/$ID.savedState"
  rm -f "$LOG"
  if defaults read "$ID" >/dev/null 2>&1; then
    defaults delete "$ID" || fail "앱 설정을 지우지 못했습니다. 다시 실행해 보세요."
  fi
  rm -f "$library/Preferences/$ID.plist"  # 지운 뒤에도 빈 파일이 남는다
  say "앱, 설정, 캐시, 로그를 지웠습니다."
  remove_models
  say "" "도구는 다른 프로그램도 쓸 수 있어 남겨 두었습니다. 필요 없으면 직접 지우세요:" \
    "  brew uninstall ffmpeg whisper.cpp llama.cpp python"
}

main() {
  if [ $# != 1 ] || { [ "$1" != install ] && [ "$1" != uninstall ]; }; then
    usage >&2
    exit 2
  fi
  trap cleanup EXIT
  take_lock
  "$1"
}

main "$@"
