#!/usr/bin/env bash
# 홈서버에서 한 번 실행해 .env.homeserver 를 만든다.
# 이미 있으면 그대로 둔다. 값은 화면에 출력하지 않는다.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
mkdir -p var
f=.env.homeserver
if [ -f "$f" ]; then
  echo "$f 이(가) 이미 있어 그대로 둡니다."
  exit 0
fi
umask 077
{
  echo "# 홈서버 전용 설정. 저장소에 올리지 않는다."
  echo "# 관리자 화면에 들어갈 때 쓰는 값"
  echo "ADMIN_TOKEN=$(openssl rand -hex 24)"
} > "$f"
echo "$f 을(를) 만들었습니다. 항목: $(grep -oE '^[A-Z_0-9]+' "$f" | tr '\n' ' ')"
