#!/bin/bash
# 카톡도우미 설치·업데이트 (맥 전용)
#
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/jjj06960-hash/kakao-helper/main/install.sh)"
#
# - 다시 실행하면 최신 버전으로 바뀝니다. 설정·받는 사람·기록은 그대로 둡니다.
# - 관리자 비밀번호(sudo)가 필요 없습니다. 파일은 모두 내 계정 폴더 안에만 둡니다.
# - 지우기: "$HOME/Library/Application Support/KakaoHelper/uninstall.sh"
set -euo pipefail

REPO="${KH_REPO:-jjj06960-hash/kakao-helper}"
BRANCH="${KH_BRANCH:-main}"
DATA="${KH_DATA:-$HOME/Library/Application Support/KakaoHelper}"
APP="${KH_APP:-$HOME/Applications/카톡도우미.app}"
LABEL="${KH_LABEL:-local.kakaohelper.agent}"
PORT="${KH_PORT:-47321}"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
BUNDLE_ID="local.kakaohelper.app"

# 권한 안내 화면에 쓰는 agent-desktop(vercel-labs). 버전과 파일 지문을 고정해 둔다.
AD_VERSION="1.4.1"

say() { printf '%s\n' "$*"; }
fail() { printf '\n설치를 멈췄어요: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "맥에서만 설치할 수 있어요."
[ "$(id -u)" != "0" ] || fail "sudo 없이 실행해 주세요."
major="$(sw_vers -productVersion | cut -d. -f1)"
[ "${major:-0}" -ge 12 ] || fail "macOS 12 이상이 필요해요."
case "$DATA$APP$LABEL" in *"'"*|*'"'*) fail "설치 경로에 따옴표가 있으면 안 돼요." ;; esac
case "$PORT" in ''|*[!0-9]*) fail "포트 번호가 이상해요." ;; esac
case "$(uname -m)" in
  arm64) AD_TARGET="aarch64-apple-darwin"; AD_SHA="2954c39e95c9091092f3a7422be3c996cb272022dcc4e1bbe4ebb2263f61c038" ;;
  x86_64) AD_TARGET="x86_64-apple-darwin"; AD_SHA="d8d0b4705f353ac666c4ce775c72d2d196c16d63514aa75a36b6a903b9f77710" ;;
  *) fail "이 맥의 종류($(uname -m))는 아직 지원하지 않아요." ;;
esac

# 만드는 앱이 이 맥보다 새 macOS 전용이 되지 않게, 지원 버전을 macOS 12로 고정한다.
SWIFT_FLAGS="-swift-version 5 -O -target $(uname -m)-apple-macos12.0"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/kakao-helper.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# ---------- 1. 맥 개발 도구 ----------
# 맥 기본 python3와 swiftc는 Command Line Tools에 들어 있다. 없으면 애플 설치 창을 띄우고 끝날 때까지 기다린다.
clt_ready() { xcode-select -p >/dev/null 2>&1 && /usr/bin/xcrun --find swiftc >/dev/null 2>&1 && /usr/bin/python3 -c 'import ssl' >/dev/null 2>&1; }
say "1/5 맥 개발 도구를 확인하는 중이에요..."
if ! clt_ready; then
  xcode-select --install >/dev/null 2>&1 || true
  say "    맥 개발 도구(Command Line Tools)가 필요해요. 뜨는 창에서 '설치'를 눌러 주세요."
  say "    설치가 끝나면 자동으로 이어서 진행해요(보통 5~15분)."
  waited=0
  until xcode-select -p >/dev/null 2>&1 && /usr/bin/xcrun --find swiftc >/dev/null 2>&1; do
    sleep 10
    waited=$((waited + 10))
    [ "$waited" -lt 2700 ] || fail "개발 도구 설치가 끝나지 않았어요. 설치를 마친 뒤 같은 명령을 다시 실행해 주세요."
  done
  clt_ready || fail "개발 도구가 아직 준비되지 않았어요. 잠시 뒤 같은 명령을 다시 실행해 주세요."
fi

# ---------- 2. 파일 받기 ----------
SRC="${KH_SRC:-}"
if [ -z "$SRC" ] && [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [ -f "$here/app/kakao_helper.py" ] && SRC="$here"
fi
say "2/5 카톡도우미 파일을 준비하는 중이에요..."
if [ -z "$SRC" ]; then
  curl -fsSL --retry 3 "https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH" -o "$TMP/src.tgz" \
    || fail "파일을 받지 못했어요. 인터넷 연결을 확인해 주세요."
  mkdir "$TMP/src"
  tar -xzf "$TMP/src.tgz" -C "$TMP/src" --strip-components 1 || fail "받은 파일이 깨져 있어요. 다시 실행해 주세요."
  SRC="$TMP/src"
fi
for f in app/kakao_helper.py app/web/index.html app/native/KakaoHelper.swift app/launcher/KakaoHelperApp.swift app/launcher/Info.plist uninstall.sh; do
  [ -f "$SRC/$f" ] || fail "설치 파일이 온전하지 않아요($f)."
done

# ---------- 3. 만들기 ----------
say "3/5 카톡도우미를 만드는 중이에요(1분쯤 걸려요)..."
mkdir -p "$DATA/bin" "$DATA/logs"
chmod 700 "$DATA"
/usr/bin/xcrun swiftc $SWIFT_FLAGS "$SRC/app/native/KakaoHelper.swift" -o "$TMP/kakao-native" 2>"$TMP/build.log" \
  || { tail -5 "$TMP/build.log" >&2; fail "카톡 조작 도우미를 만들지 못했어요."; }
codesign -s - -f "$TMP/kakao-native" >/dev/null 2>&1 || true

# 앱은 소스가 바뀐 때만 다시 만든다. 다시 만들면 맥이 다른 앱으로 보고 권한을 다시 켜야 하기 때문이다.
LSUM="$( (printf '%s\n' "$SWIFT_FLAGS"; cat "$SRC/app/launcher/KakaoHelperApp.swift" "$SRC/app/launcher/Info.plist") | shasum -a 256 | cut -c1-64)"
REBUILD=0
if [ ! -x "$APP/Contents/MacOS/KakaoHelper" ] || [ "$(cat "$DATA/launcher.sum" 2>/dev/null || true)" != "$LSUM" ]; then
  REBUILD=1
  NEWAPP="$TMP/new.app"
  mkdir -p "$NEWAPP/Contents/MacOS"
  /usr/bin/xcrun swiftc $SWIFT_FLAGS "$SRC/app/launcher/KakaoHelperApp.swift" -o "$NEWAPP/Contents/MacOS/KakaoHelper" 2>"$TMP/build.log" \
    || { tail -5 "$TMP/build.log" >&2; fail "카톡도우미 앱을 만들지 못했어요."; }
  cp "$SRC/app/launcher/Info.plist" "$NEWAPP/Contents/Info.plist"
  codesign -s - -f "$NEWAPP" >/dev/null 2>&1 || fail "카톡도우미 앱에 서명하지 못했어요."
fi

# 돌고 있는 카톡도우미를 멈추고 파일을 바꾼다.
uid="$(id -u)"
if [ "${KH_NO_LAUNCHD:-}" != "1" ]; then
  launchctl bootout "gui/$uid/$LABEL" >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do launchctl print "gui/$uid/$LABEL" >/dev/null 2>&1 || break; sleep 0.5; done
fi
pkill -f "$APP/Contents/MacOS/KakaoHelper" >/dev/null 2>&1 || true

rm -rf "$DATA/app.new"
mkdir -p "$DATA/app.new/web"
cp "$SRC/app/kakao_helper.py" "$DATA/app.new/kakao_helper.py"
cp "$SRC/app/web/index.html" "$DATA/app.new/web/index.html"
rm -rf "$DATA/app"
mv "$DATA/app.new" "$DATA/app"
mv -f "$TMP/kakao-native" "$DATA/bin/kakao-native"
cp "$SRC/uninstall.sh" "$DATA/uninstall.sh"
chmod 755 "$DATA/uninstall.sh"

if [ "$REBUILD" = "1" ]; then
  had_app=0
  [ -d "$APP" ] && had_app=1
  mkdir -p "$(dirname "$APP")"
  rm -rf "$APP"
  mv "$NEWAPP" "$APP"
  # 예전 앱에 켜 둔 권한은 새 앱에 맞지 않는다. 헷갈리지 않게 지워 두고 다시 켜게 한다.
  [ "$had_app" = "1" ] && { tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true; }
  printf '%s\n' "$LSUM" > "$DATA/launcher.sum"
fi

# 명령줄(kh): AI나 터미널에서 자동화를 추가·확인할 때 쓴다.
cat > "$DATA/kh" <<EOF
#!/bin/sh
# 카톡도우미 명령줄: kh status | list | add 파일 | run 자동화ID --dry | friends
export KH_DATA='$DATA' KH_PORT='$PORT'
exec /usr/bin/python3 -B '$DATA/app/kakao_helper.py' "\$@"
EOF
chmod 755 "$DATA/kh"

# ---------- 4. 권한 안내 도우미 ----------
say "4/5 권한 안내 도우미를 준비하는 중이에요..."
AD_DIR="$DATA/agent-desktop"
if [ "${KH_NO_AGENT_DESKTOP:-}" = "1" ]; then
  :
elif [ -n "${KH_AD_LOCAL:-}" ]; then
  # 시험용: 이미 있는 agent-desktop 폴더를 복사한다.
  rm -rf "$AD_DIR"; mkdir -p "$AD_DIR"
  cp "$KH_AD_LOCAL/agent-desktop" "$KH_AD_LOCAL/agent-desktop-macos-helper" "$AD_DIR/"
  printf 'local\n' > "$AD_DIR/VERSION"
elif [ "$(cat "$AD_DIR/VERSION" 2>/dev/null || true)" = "$AD_VERSION" ] && [ -x "$AD_DIR/agent-desktop" ]; then
  :
else
  url="https://github.com/vercel-labs/agent-desktop/releases/download/v$AD_VERSION/agent-desktop-v$AD_VERSION-$AD_TARGET.tar.gz"
  if curl -fsSL --retry 3 "$url" -o "$TMP/ad.tgz" && [ "$(shasum -a 256 "$TMP/ad.tgz" | cut -c1-64)" = "$AD_SHA" ] \
     && mkdir "$TMP/ad" && tar -xzf "$TMP/ad.tgz" -C "$TMP/ad" agent-desktop agent-desktop-macos-helper; then
    rm -rf "$AD_DIR"; mkdir -p "$AD_DIR"
    mv "$TMP/ad/agent-desktop" "$TMP/ad/agent-desktop-macos-helper" "$AD_DIR/"
    chmod 755 "$AD_DIR/agent-desktop" "$AD_DIR/agent-desktop-macos-helper"
    printf '%s\n' "$AD_VERSION" > "$AD_DIR/VERSION"
  else
    say "    (권한 안내 도우미를 받지 못했어요. 대신 시스템 설정을 바로 열어 안내할게요.)"
  fi
fi

# ---------- 5. 로그인할 때 자동 실행 ----------
say "5/5 맥을 켜면 저절로 돌아가게 등록하는 중이에요..."
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
envs=""
[ -n "${KH_DATA:-}" ] && envs="$envs<key>KH_DATA</key><string>$(xml "$DATA")</string>"
[ -n "${KH_PORT:-}" ] && envs="$envs<key>KH_PORT</key><string>$PORT</string>"
[ -n "${KH_LABEL:-}" ] && envs="$envs<key>KH_LABEL</key><string>$(xml "$LABEL")</string>"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$(xml "$LABEL")</string>
  <key>ProgramArguments</key>
  <array><string>$(xml "$APP")/Contents/MacOS/KakaoHelper</string><string>--service</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>StandardOutPath</key><string>$(xml "$DATA")/logs/launchd.log</string>
  <key>StandardErrorPath</key><string>$(xml "$DATA")/logs/launchd.log</string>
  <key>EnvironmentVariables</key><dict>$envs</dict>
</dict>
</plist>
EOF
plutil -lint "$PLIST" >/dev/null || fail "자동 실행 설정 파일을 만들지 못했어요."

if [ "${KH_NO_LAUNCHD:-}" != "1" ]; then
  launchctl enable "gui/$uid/$LABEL" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/$uid" "$PLIST" >/dev/null 2>&1 || true
  up=0
  for _ in $(seq 1 40); do
    if curl -fsS "http://127.0.0.1:$PORT/health" 2>/dev/null | grep -q '"ok": true'; then up=1; break; fi
    sleep 0.5
  done
  [ "$up" = "1" ] || fail "카톡도우미가 켜지지 않았어요. 시스템 설정 > 일반 > 로그인 항목에서 '카톡도우미'가 켜져 있는지 확인한 뒤 다시 실행해 주세요."
fi

if [ "${KH_NO_OPEN:-}" != "1" ]; then
  if [ -n "${KH_DATA:-}${KH_PORT:-}${KH_LABEL:-}" ]; then
    open --env "KH_DATA=$DATA" --env "KH_PORT=$PORT" --env "KH_LABEL=$LABEL" "$APP" || true
  else
    open "$APP" || true
  fi
fi

say ""
say "카톡도우미 설치를 마쳤어요."
say "- 관리자 화면: Spotlight(⌘+스페이스)에서 '카톡도우미'를 찾아 여세요."
say "- 처음 한 번: 화면의 '시작하기' 순서대로 카카오톡 → 권한 → 친구 목록을 맞춰 주세요."
[ "$REBUILD" = "1" ] && say "- 앱을 새로 만들었어요. 관리자 화면의 '권한 켜기'로 권한을 한 번 켜 주세요."
say "- 예약 시간에 맥이 켜져 있고 잠기지 않아야 보낼 수 있어요."
