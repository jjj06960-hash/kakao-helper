#!/bin/bash
# 카톡도우미 지우기
#   uninstall.sh        앱과 자동 실행을 지웁니다. 설정·받는 사람·기록은 남겨 둡니다(다시 설치하면 이어서 씀).
#   uninstall.sh --all  설정·받는 사람·기록까지 모두 지웁니다.
set -uo pipefail

DATA="${KH_DATA:-$HOME/Library/Application Support/KakaoHelper}"
APP="${KH_APP:-$HOME/Applications/카톡도우미.app}"
LABEL="${KH_LABEL:-local.kakaohelper.agent}"
BUNDLE_ID="local.kakaohelper.app"

launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
pkill -f "$APP/Contents/MacOS/KakaoHelper" >/dev/null 2>&1 || true
pkill -f "$DATA/agent-desktop/" >/dev/null 2>&1 || true
rm -rf "$APP"
tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true

if [ "${1:-}" = "--all" ]; then
  rm -rf "$DATA"
  echo "카톡도우미와 설정·기록을 모두 지웠어요."
else
  rm -rf "$DATA/app" "$DATA/bin" "$DATA/agent-desktop" "$DATA/kh" "$DATA/launcher.sum"
  echo "카톡도우미를 지웠어요. 설정·받는 사람·기록은 남겨 두었어요(모두 지우려면 --all)."
fi
