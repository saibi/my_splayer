# [AKS] 구현 노트

- 계획: plan/AKS_plan_claude-opus-5-6.md
- 구현 커밋: 7a366fc (브랜치 기준. 병합 뒤에는 `git log --grep '(AKS)' main`으로 찾는다. 리뷰 반영은 review/AKS_refine_*.md)
- 버전: 0.8.0 -> 0.9.0 (계획대로)

## 아키텍처
화면과 엔진은 바뀌지 않는다. `app/main.swift`의 `loadCountry()`가 KBS를 함께 받을지 정하는 조건만 넓혔다.

| 이름 | 역할 |
| :--- | :--- |
| `hasKBS` | iptv-org 목록 앞에 KBS를 붙일 국가인지. `ALL`과 `KR`만 참 |

```
loadCountry -> hasKBS(국가)? -> fetchList(KBS, kbs.json) + fetchList(iptv-org, <코드>.m3u) -> numbered -> show
```

## 핵심 설계 결정
- 조건을 `loadCountry()` 안에 쓰지 않고 함수로 둔다 - 네트워크 없이 `--self-check`로 확인할 수 있다.
- `kbs.json`을 한국 목록과 함께 쓴다 - 같은 응답이고, 어느 쪽에서 받았든 받지 못할 때 쓸 수 있다.

## 진행 기록
- AKS-M1: `hasKBS`와 `loadCountry()`. `--self-check`와 실제 앱에서 확인
- AKS-M2: `VERSION`, README, 고지문. 전체 검증 통과

## 계획 대비 변경
없음.

## 검증 결과
- `python3 -m unittest`(83개), `./build.sh`, `--self-check`, 문자 규칙 검사 통과
- 실제 앱: 번들 ID와 홈 폴더를 분리한 복사본을 접근성 기능으로 조작하고 엔진 로그, `ps`, 화면 캡처로 확인 (macOS 27.3, 2026-12-26)
  - 전체: 11,510개이고 맨 앞 28개가 KBS. "KBS"로 32개(앞의 28개가 KBS), "부산"으로 KBS 부산1TV, KNN, 부산MBC가 나옴
  - 검색한 KBS 부산1TV를 고르니 화면이 나오고, ffmpeg가 `local-busan.gscdn.kbs.co.kr`에서 받음 (앱은 음소거함)
  - 즐겨찾기에 넣으면 API 주소만 저장되고, 다시 켠 한국 목록의 같은 채널에도 별이 보임
  - 한국은 100개 중 맨 앞 28개가 KBS로 전과 같고, 일본에는 KBS가 없음
  - KBS만 막으면 저장한 KBS가 보임. `kbs.json`까지 없으면 iptv-org 11,482개만, `all.m3u` 없이 iptv-org만 막으면 KBS 28개만, 둘 다 없이 막으면 실패 안내가 나옴
- 국가를 바꾸는 확인은 국가 버튼 대신 실행 옵션 `-country`로 했다. 국가 버튼도 같은 `loadCountry()`를 부른다

## 남은 한계
- iptv-org를 받지 못하고 저장한 목록도 없으면 전체에 KBS 28개만 보이고 안내는 없다 (계획에서 정한 것, 한국 목록과 같음).
- KBS 요청이 느리면 전체 목록도 최대 10초 늦게 나온다 (한국 목록과 같음).
