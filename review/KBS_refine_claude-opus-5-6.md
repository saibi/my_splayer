# [KBS] 리뷰 반영

## 2026-12-26 KBS_review_P_codex-gpt-6.3-astra.md (계획 리뷰, 대상 커밋 4e239d5)

| ID | 판단 | 처리 |
| :--- | :--- | :--- |
| KBS-P-R1 | 타당 (Swift로 확인: U+2028, U+2029는 `isNewline`이지만 `controlCharacters`가 아니다. 제어 문자만 없앤 이름을 m3u로 쓰면 두 줄이 아니라 세 줄로 나뉜다) | [확정] 3-1에서 이름의 줄바꿈도 없앤다. KBS-M2에 쓰고 읽기 확인 추가 |
| KBS-P-R2 | 타당 (시제품에 없는 ffmpeg 경로를 주니 9.2초 뒤 "방송에 연결할 수 없습니다"만 나왔다) | [확정] 3-2에서 실행 전에 ffmpeg가 있는지 확인한다. 이 방법으로는 기존 설치 안내가 바로 나왔다. KBS-M1에 추가 |
| KBS-P-R3 | 타당 (`test_setup.py:24`의 `SOURCES`와 302행의 리소스 목록에 파일 이름이 적혀 있다) | [확정] 5절에 `test_setup.py` 추가, KBS-M4에 완료 기준 추가 |
| KBS-P-R4 | 타당 (`fetchList`는 실패하면 저장한 목록을 주므로 `kr.m3u`가 있으면 빈 목록이 되지 않는다) | [확정] KBS-M2에 캐시가 없는 두 경우 추가 |
| KBS-P-R5 | 타당 (1절의 성공 기준은 부산1TV인데 마일스톤은 아무 지역국이나 된다) | [확정] KBS-M2에 이름과 주소의 연결, KBS-M3에 부산1TV와 호스트 확인 추가 |

### 결정
없음. 확정된 결정(KBS-Q1)과 목표, 범위는 바뀌지 않았다.

### 검증
- 문자 규칙 검사 통과. 고친 본문이 결정 사항, 마일스톤과 맞는지 다시 읽었다.
- 코드는 바꾸지 않았다 (구현 전).

## 2026-12-26 KBS_review_codex-gpt-6.3-astra.md (대상 커밋 fb4c1d4)

| ID | 판단 | 처리 |
| :--- | :--- | :--- |
| KBS-R1 | 타당 (Python 3.15의 `http_error_302`가 옮기기 전에 `fp.read()`를 부른다. 로컬 서버로 다른 서버까지 따라가는 것을 재현) | [확정] 옮기라는 응답은 본문을 읽지 않고 실패로 친다 (`NoRedirect`). 회귀 시험 `test_redirects_are_refused` |
| KBS-R2 | 타당 (`create_connection`이 `OSError`를 잡고 다음 IP를 시도한다. 가짜 소켓으로 재현: 두 번 연결함) | [확정] `OSError`가 아닌 `TimedOut`을 쓴다. 회귀 시험 `test_time_limit_covers_every_address` |
| KBS-R3 | 타당 (`null` 뒤에 정상 항목을 두어 재현) | [확정] 딕셔너리가 아닌 항목은 건너뛴다. 회귀 시험 `test_broken_items_are_skipped` |
| KBS-R4 | 타당 (`test_from_stdin`은 앱이 있는지만 본다) | [확정] 설치한 파일의 경로와 내용을 비교하는 `assert_resources`를 두 설치 시험에서 함께 쓴다 |

### 결정
없음. 네 건 모두 고치는 방법이 분명했다.

### 검증
- 고치기 전 코드에서 R1, R2, R3의 시험이 실패하고, 고친 뒤 통과했다.
- `python3 -m unittest` 82개, `./build.sh`, `--self-check`, 문자 규칙 검사 통과
- 고친 `kbs.py`로 실제 API의 28개 채널 모두 주소를 받았다 (옮기라는 응답을 쓰는 채널은 없다). 실제 앱에서 1TV, 부산1TV, 태조 왕건이 재생되고, ffmpeg를 강제로 끝내면 이어졌다.
