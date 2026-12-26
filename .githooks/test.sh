#!/bin/sh
# 사용: sh .githooks/test.sh
set -eu
H=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d); trap 'command rm -rf "$T"' EXIT
fail() { echo "FAIL: $1"; exit 1; }
git init -q --bare "$T/remote"; git init -q -b main "$T/r"; cd "$T/r"
git config user.email t@example.com; git config user.name t; git config core.hooksPath "$H"
git remote add origin "$T/remote"
echo 'let token = readToken()' > ok; git add ok; git commit -qm ok || fail "정상 커밋을 막음"
git push -q origin main || fail "정상 push를 막음"
blocked() { echo "$2" > "$1"; git add -f "$1"; git commit -qm x 2>/dev/null && fail "통과: $1 $3"; git rm -qf "$1"; }
blocked a "ghp_$(printf 'a%.0s' $(seq 36))" github
blocked b "-----BEGIN OPENSSH PRIVATE ""KEY-----" private-key
blocked c "api_key = \"abcd""efgh12345678\"" assign
blocked .env X=1 env
git tag clean
K="ghp_$(printf 'a%.0s' $(seq 36))"
# 바이너리 파일이 앞뒤에 섞여도 찾는다
printf '\000\001\n' > a.png; cp a.png z.png; echo "$K" > m; git add .
git commit -qm x 2>/dev/null && fail "바이너리와 함께 커밋함"
git commit -qm x --no-verify; git push -q origin HEAD:bin 2>/dev/null && fail "바이너리와 함께 push함"
git reset -q --hard clean
printf '\000%s\n' "$K" > a.png; git add .; git commit -qm x 2>/dev/null && fail "바이너리 안의 비밀을 커밋함"
git reset -q --hard clean
printf '\000\001\n' > a.png; git add .; git commit -qm png || fail "정상 바이너리를 막음"
git reset -q --hard clean
# 위치는 알려 주고 값은 보여주지 않는다
printf 'x\ny\npw_token="abcd''efgh1234"\n' > leak; git add leak
out=$(git commit -qm x 2>&1) && fail "통과: leak"
case $out in *efgh1234*) fail "비밀 값을 출력함" ;; *leak:3*) ;; *) fail "위치를 알리지 않음: $out" ;; esac
git reset -q --hard clean
# 특수 문자가 든 경로
for d in "$(printf 'a\tb')" "$(printf 'a\nb')" 'a"b' '한글'; do
  mkdir "$d"; echo X=1 > "$d/.env"; git add -f .; git commit -qm x 2>/dev/null && fail "통과: $d/.env"
  git reset -q --hard clean; command rm -rf "$d"
done
# git이 실패하면 막는다
Z=$(printf '0%.0s' $(seq 40)); X=$(printf '1%.0s' $(seq 40))
for r in "$Z" "$(git rev-parse clean)"; do
  echo "refs/heads/x $X refs/heads/x $r" | sh "$H/pre-push" origin url 2>/dev/null && fail "없는 커밋을 통과시킴"
done
( . "$H/check-secrets"; git() { case " $* " in *" -p "*) return 1 ;; esac; command git "$@"; }
  scan diff --cached 2>/dev/null ) && fail "내용을 읽지 못했는데 통과시킴"
# 다른 원격에만 있는 비밀
git init -q --bare "$T/private"; git remote add private "$T/private"
git checkout -q -b p; echo "$K" > p; git add p; git commit -qm p --no-verify; git push -q --no-verify private p
git push -q origin p 2>/dev/null && fail "다른 원격의 비밀을 push함"
git checkout -q main
# 훅을 건너뛴 커밋(commit-tree, --no-verify)도 push에서 막고, 나중에 지워도 이력이 남으면 막는다
echo "AKIA$(printf 'A%.0s' $(seq 16))" > d; git add d; git commit -qm d --no-verify
git rm -q d; git commit -qm rm
git push -q origin main 2>/dev/null && fail "비밀이 든 이력을 push함"
git push -q origin main:new 2>/dev/null && fail "새 브랜치로 push함"
echo "secrets test: OK"
