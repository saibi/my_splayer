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
# 훅을 건너뛴 커밋(commit-tree, --no-verify)도 push에서 막고, 나중에 지워도 이력이 남으면 막는다
echo "AKIA$(printf 'A%.0s' $(seq 16))" > d; git add d; git commit -qm d --no-verify
git rm -q d; git commit -qm rm
git push -q origin main 2>/dev/null && fail "비밀이 든 이력을 push함"
git push -q origin main:new 2>/dev/null && fail "새 브랜치로 push함"
echo "secrets test: OK"
