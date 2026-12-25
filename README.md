# my_splayer

실시간 방송(HLS)을 가볍고 끊김 없이 보는 macOS용 스트리밍 플레이어입니다. 원하면 한국어 자막을 함께 띄웁니다.

- **버퍼를 두고 늦게 재생합니다.** 방송을 30초쯤 모은 뒤 시작해서, 전송이 잠깐 느려지거나 끊겨도 멈추지 않습니다. 대신 실제 방송보다 그만큼 늦습니다.
- **자동 한국어 자막.** 한국어 방송은 받아 적고, 외국어 방송은 번역합니다. 인식과 번역은 모두 이 Mac 안에서 하고, 영상과 음성을 밖으로 보내지 않습니다.
- **한국 TV 채널이 기본으로 나옵니다.** 앱을 켤 때마다 [iptv-org](https://github.com/iptv-org/iptv)의 [한국 목록](https://iptv-org.github.io/iptv/countries/kr.m3u)을 새로 받습니다. 가지고 있는 m3u 파일을 대신 쓸 수도 있습니다. 이 저장소에는 채널 주소가 들어 있지 않습니다.

아직 프로토타입입니다.

## 필요한 것
- Apple Silicon Mac, macOS 14 이상, Xcode 명령줄 도구 (`xcode-select --install`)
- [Homebrew](https://brew.sh)의 python과 ffmpeg: `brew install python ffmpeg`
- 자막을 쓰려면 whisper.cpp, llama.cpp와 모델 (약 6GB). [my_vp](https://github.com/saibi/my_vp)를 설치하면 모두 준비됩니다.

자막은 메모리를 한국어 방송에서 약 2GB, 외국어 방송에서 약 7GB 씁니다 (메모리 32GB인 M1 Max에서 측정).

## 빌드와 실행
```
./build.sh && open build/my_splayer.app
```

## 사용
1. 앱을 켜면 한국 채널 목록이 나옵니다. 다른 목록을 쓰려면 "m3u 파일 열기"로 엽니다. 다음부터 그 파일이 자동으로 열리고, 파일 메뉴의 "기본 채널 목록"으로 돌아올 수 있습니다.
2. 왼쪽에서 채널을 고릅니다. 버퍼가 모이면 재생이 시작됩니다 (보통 10초 안팎).
3. 자막은 오른쪽 아래 "자막"으로 켭니다.

| 키 | 동작 |
| :--- | :--- |
| Space | 일시정지 / 재생 |
| C | 자막 켜기 / 끄기 |
| F | 전체 화면 |
| Command+R | 다시 연결 |
| Command+O | m3u 파일 열기 |
| Command+, | 설정 (버퍼 10~90초) |

버퍼가 길수록 끊김에 강하지만 시작이 늦습니다. 방송사는 보통 지난 30초 정도만 보관하므로, 90초로 하면 1분 넘게 기다릴 수 있습니다.

## 알려진 한계
- 기본 목록은 iptv-org가 모은 것이고 내용이 수시로 바뀝니다. 안 나오는 채널이 늘 섞여 있고 (2026-12-25 한국에서 72개 중 50개가 열림), 같은 채널도 그때그때 다를 수 있습니다. 한국 밖에서는 더 많이 막힐 수 있습니다. KBS, SBS, JTBC 등은 목록에 없습니다.
- 켜 둔 앱에서 최신 목록을 받으려면 "기본 채널 목록"을 다시 고릅니다. 목록을 받지 못하면 마지막에 받은 것을 씁니다.
- 음성이 있는 HLS(`.m3u8`) 방송만 됩니다.
- 연결이 끊겼다가 이어지면 앞의 몇십 초가 다시 나올 수 있습니다.
- 약 4분 넘게 일시정지하면, 다시 재생할 때 남아 있는 가장 앞부분으로 건너뜁니다.
- 화질이 여러 개인 방송은 시작까지 30초 넘게 걸리기도 합니다. 항상 가장 높은 화질로 받습니다.
- 자막을 만드는 동안 [my_vp](https://github.com/saibi/my_vp)의 자막도 켜면 모델 메모리를 두 배로 씁니다.
- 번역 품질은 작은 로컬 모델 수준입니다. 노래나 여러 명이 함께 말하는 부분은 자주 틀립니다.

문제가 있으면 `~/Library/Logs/my_splayer.log`를 봅니다. 방송사 서버 이름이 들어 있습니다.

## 개발
- 자체 검증: `python3 -m unittest`, `build/my_splayer.app/Contents/MacOS/my_splayer --self-check`
- 구조: `app/main.swift`(화면과 재생), `engine/live.py`(받기와 자막), `engine/ras_engine.py`(my_vp에서 복사한 인식/번역 코드. 여기서 고치지 않습니다)
- 계획과 진행 상태: [plan/README.md](plan/README.md)
- 에이전트 작업 규칙: [AGENTS.md](AGENTS.md)

## 라이선스
[MIT 라이선스](LICENSE)입니다. ffmpeg, whisper.cpp, llama.cpp와 모델은 이 저장소에 들어 있지 않으며 각자의 라이선스를 따릅니다.
