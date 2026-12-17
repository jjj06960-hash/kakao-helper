# 카톡도우미: AI를 위한 설치·운영 안내

이 저장소는 맥에서 카카오톡 메시지를 예약해서 전달하는 '카톡도우미'입니다.
사용자는 보험 지점장이고 개발자가 아닙니다. 쉬운 말로 짧게 안내하세요.

## 설치

1. 맥인지 확인합니다. 카카오톡 맥 앱이 깔려 있고 로그인돼 있는지도 확인합니다. 없으면 사용자에게 App Store에서 설치하고 로그인해 달라고 합니다.
2. 아래 명령을 실행합니다.
   ```bash
   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/jjj06960-hash/kakao-helper/main/install.sh)"
   ```
   - sudo는 쓰지 않습니다. 파일은 모두 사용자 계정 폴더에만 생깁니다.
   - 처음이면 오래 걸릴 수 있으니 시간 제한을 넉넉히 둡니다(최대 50분). 백그라운드로 돌려도 됩니다.
   - 'Command Line Tools' 설치 창이 뜨면 사용자에게 '설치'를 눌러 달라고 합니다. 스크립트는 설치가 끝날 때까지 기다립니다.
   - 이 저장소를 받아 둔 폴더에서는 `bash install.sh`로 실행해도 됩니다. 그 폴더의 파일로 설치합니다.
3. 설치가 끝나면 카톡도우미 창이 열립니다. 사용자가 창의 '시작하기' 세 단계를 직접 하도록 안내합니다.
   1. 카카오톡 켜기
   2. 권한 켜기: 설정 화면과 안내 창이 함께 열립니다. 안내 창의 '카톡도우미' 아이콘을 설정 화면 목록으로 끌어다 놓고, 지문이나 암호로 확인합니다. '화면 기록' 권한은 필요 없습니다.
   3. 친구 목록 불러오기
4. `kh status`로 확인합니다. `kakao.trusted`가 true이고 `friends.count`가 0보다 크면 준비가 끝난 것입니다.

권한은 사용자가 직접 켭니다. AI가 시스템 설정을 조작하거나, 권한 창의 '허용'을 대신 누르지 않습니다.

## 명령줄(kh)

경로에 공백이 있으니 따옴표로 감쌉니다.

```bash
KH="$HOME/Library/Application Support/KakaoHelper/kh"
"$KH" status            # 상태
"$KH" list              # 자동화 목록
"$KH" add 파일.json      # 자동화 추가·수정(파일 대신 - 를 주면 표준입력)
"$KH" run 자동화ID --dry  # 미리 점검: 받는 사람을 골라 보기만 하고 취소한다(보내지 않음)
"$KH" friends           # 친구 수
"$KH" open              # 관리자 화면 열기
```

## 자동화 추가하기

사용자가 원하는 것을 아래 형식의 JSON으로 만들어 `"$KH" add`로 넣습니다.

```json
{"name":"짧은 이름","kind":"forward","source":{"room":"카톡방 이름","sender":"보낸 사람 이름"},"window":{"from":"HH:MM","to":"HH:MM"},"schedule":{"time":"HH:MM","days":"daily"},"recipients":[]}
```

- `source.room`: 카톡에 보이는 방 이름 그대로 적습니다.
- `source.sender`: 메시지를 올리는 사람입니다. 이름 일부만 적어도 됩니다.
- `window`: 그날 이 시간대에 올라온 메시지만 전달합니다.
- `schedule.time`: 보내기 시작할 시간입니다. `window` 안이어야 합니다. 그때 메시지가 없으면 `window`가 끝날 때까지 10분마다 다시 확인합니다.
- `schedule.days`: `"daily"`, `"weekdays"`, `"weekends"`, 또는 `["mon","wed","fri"]` 같은 요일 목록입니다.
- `recipients`는 비워 둡니다. 새 자동화는 꺼진 채로 저장됩니다. 받는 사람 고르기와 켜기는 사용자가 관리자 화면에서 합니다.
- 이미 있는 자동화를 고칠 때는 같은 `id`를 넣고 바꿀 값만 적습니다. 적지 않은 값(켜짐, 받는 사람)은 그대로 남습니다.

추가한 뒤에는 `"$KH" open`으로 화면을 열어 주고, 받는 사람을 고르고 스위치를 켜 달라고 안내합니다.

## 지켜야 할 것

- 사용자가 분명히 "지금 보내"라고 하기 전에는 `run`을 `--dry` 없이 실행하지 않습니다. 실제로 카톡이 나갑니다.
- 친구 목록(`friends.json`), 기록(`history.jsonl`), 받는 사람 이름은 읽지도 옮겨 적지도 않습니다. 자동화 추가에는 필요 없습니다.
- 데이터 폴더의 `token` 파일 내용은 출력하지 않습니다.
- 카카오톡 화면을 직접 조작하지 않습니다. 카톡 조작은 늘 카톡도우미가 합니다.

## 문제 해결

- 기록 파일은 `~/Library/Application Support/KakaoHelper/logs/`에 있습니다.
- 창이 안 열리면 `launchctl kickstart -k gui/$(id -u)/local.kakaohelper.agent`를 실행한 뒤 `"$KH" open`을 실행합니다.
- 권한을 켰는데도 꺼져 있다고 나오면 앱이 새로 만들어진 경우입니다. 설정 목록에서 카톡도우미를 지우고(−) 다시 끌어다 놓게 합니다.
- 업데이트는 설치 명령을 다시 실행하면 됩니다. 설정은 남습니다.
- 지우기는 `bash "$HOME/Library/Application Support/KakaoHelper/uninstall.sh"`입니다. 설정과 기록까지 지우려면 `--all`을 붙입니다.

## 구조(고칠 때)

- `app/kakao_helper.py`: 예약 실행, 관리자 화면 서버(127.0.0.1:47321), 명령줄입니다. 맥 기본 python3(3.9)과 표준 라이브러리만 씁니다.
- `app/native/KakaoHelper.swift`: 카카오톡을 다루는 도구입니다. 손쉬운 사용 API만 쓰고, 화면을 찍거나 마우스를 움직이지 않습니다.
- `app/launcher/`: 카톡도우미 앱입니다. 권한은 이 앱 이름으로 받습니다. 이 폴더가 바뀌면 설치할 때 앱을 다시 만들고, 사용자가 권한을 다시 켜야 합니다. 꼭 필요할 때만 고칩니다.
- `app/web/index.html`: 관리자 화면입니다.
- 데이터: `~/Library/Application Support/KakaoHelper/`(설정, 친구 목록, 기록)
