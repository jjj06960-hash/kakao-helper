#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""카톡도우미 서비스.

  serve                 관리자 화면(http://127.0.0.1:47321)과 예약 실행
  status                지금 상태
  list                  자동화 목록
  add FILE|-            자동화 추가·수정(JSON). 받는 사람은 관리자 화면에서 고른다
  run ID [--dry]        지금 실행. --dry는 받는 사람만 골라 보고 취소한다(보내지 않음)
  friends [--refresh]   친구 수(--refresh면 카톡에서 다시 불러옴)
  open                  관리자 화면 열기

serve 말고는 실행 중인 카톡도우미에게 요청만 한다. 카톡 조작은 늘 카톡도우미 앱의 권한으로 한다.
맥 기본 python3(3.9)와 표준 라이브러리만 쓴다.
"""
import datetime as dt
import http.server
import json
import os
import re
import secrets
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

VERSION = "0.1.0"
PORT = int(os.environ.get("KH_PORT") or 47321)
APP = os.path.dirname(os.path.abspath(__file__))
DATA = os.environ.get("KH_DATA") or os.path.expanduser("~/Library/Application Support/KakaoHelper")
NATIVE = os.environ.get("KH_NATIVE") or os.path.join(DATA, "bin", "kakao-native")
AGENT_DESKTOP = os.path.join(DATA, "agent-desktop", "agent-desktop")
APP_BUNDLE_ID = "local.kakaohelper.app"
KAKAO = "com.kakao.KakaoTalkMac"
KAKAO_STORE = "macappstore://apps.apple.com/app/id869223134"
DAYS = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
HM = re.compile(r"^([01]\d|2[0-3]):[0-5]\d$")
# 받는 사람별 결과 중 다시 시도하지 않는 것: 보냄, 보냈는지 모름(겹쳐 보내지 않으려고), 친구를 못 찾음, 같은 이름이 여럿
FINAL = {"sent", "unknown", "not_found", "ambiguous"}
MAX_ERRORS = 6

DEFAULT_AUTOMATION = {
    "id": "morning-news",
    "name": "혁신봇 아침 소식 전달",
    "kind": "forward",
    "enabled": False,
    "source": {"room": "GA채널 전체방", "sender": "혁신봇"},
    "window": {"from": "07:30", "to": "11:00"},
    "schedule": {"time": "08:20", "days": "daily"},
    "recipients": [],
    "builtin": True,
}

REASONS = {
    "accessibility_not_trusted": "카톡도우미 권한이 꺼져 있어요(관리자 화면의 '권한 켜기')",
    "kakaotalk_not_running": "카카오톡이 꺼져 있어요",
    "kakaotalk_ambiguous": "카카오톡이 두 개 켜져 있어요",
    "main_window_not_found": "카카오톡 창이 닫혀 있거나 로그인이 필요해요",
    "modal_dialog_present": "카카오톡에 열린 안내창이 있어요",
    "kakao_busy": "다른 카톡 작업이 끝나길 기다리다 멈췄어요",
    "room_not_found": "카톡방을 찾지 못했어요(방 이름 확인)",
    "room_name_ambiguous": "같은 이름의 카톡방이 여러 개예요",
    "message_not_found": "메시지를 다시 찾지 못했어요",
    "message_not_visible": "메시지를 화면에 띄우지 못했어요",
    "message_menu_not_found": "메시지 메뉴가 열리지 않았어요",
    "share_item_not_found": "메시지 메뉴에 '공유'가 없어요",
    "share_window_not_found": "공유 창이 열리지 않았어요",
    "selection_not_verified": "받는 사람 선택을 확인하지 못해 취소했어요",
    "one_to_one_unavailable": "'1:1 채팅방' 버튼을 누를 수 없어요",
    "share_not_closed": "보낸 뒤 공유 창이 닫히지 않았어요(보냈는지 카톡에서 확인)",
    "time_limit": "시간이 너무 오래 걸려 멈췄어요",
    "native_missing": "카톡도우미 설치가 덜 됐어요(설치를 다시 해 주세요)",
    "timeout": "카카오톡이 응답하지 않아요",
}
STATUS_WORDS = {
    "sent": "보냄", "checked": "선택 가능", "unknown": "보냈는지 모름", "not_found": "친구 목록에 없음",
    "ambiguous": "같은 이름이 여럿", "failed": "실패", "skipped": "못 함", "check_failed": "선택 확인 실패",
    "select_failed": "선택 안 됨",
}

state_lock = threading.RLock()  # 설정·기록 파일
run_lock = threading.Lock()  # 카톡 작업은 한 번에 하나
guide_lock = threading.Lock()
TOKEN = ""
guide_state = {"running": False, "via": ""}


# ---------- 파일 ----------

def path(*parts):
    return os.path.join(DATA, *parts)


def read_json(p, default):
    try:
        with open(p, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def write_json(p, obj):
    os.makedirs(os.path.dirname(p), mode=0o700, exist_ok=True)
    tmp = p + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=1)
    os.chmod(tmp, 0o600)
    os.replace(tmp, p)


def log(msg):
    # 이름·메시지 내용은 적지 않는다.
    try:
        os.makedirs(path("logs"), mode=0o700, exist_ok=True)
        p = path("logs", "service.log")
        if os.path.exists(p) and os.path.getsize(p) > 2_000_000:
            os.replace(p, p + ".1")
        with open(p, "a", encoding="utf-8") as f:
            f.write(time.strftime("%Y-%m-%d %H:%M:%S ") + msg + "\n")
    except OSError:
        pass


def now_text():
    return dt.datetime.now().strftime("%Y-%m-%d %H:%M")


def load_config():
    with state_lock:
        c = read_json(path("config.json"), None)
        if not isinstance(c, dict) or not isinstance(c.get("automations"), list):
            c = {"version": 1, "automations": [dict(DEFAULT_AUTOMATION)]}
            write_json(path("config.json"), c)
        return c


def save_config(c):
    with state_lock:
        write_json(path("config.json"), c)


def find_automation(aid):
    for a in load_config()["automations"]:
        if a.get("id") == aid:
            return a
    return None


def day_state(day):
    return read_json(path("state", day + ".json"), {})


def set_day_state(day, aid, value):
    with state_lock:
        s = day_state(day)
        s[aid] = value
        write_json(path("state", day + ".json"), s)


def add_history(entry):
    with state_lock:
        os.makedirs(DATA, mode=0o700, exist_ok=True)
        p = path("history.jsonl")
        lines = []
        if os.path.exists(p):
            with open(p, encoding="utf-8") as f:
                lines = f.readlines()[-499:]
        lines.append(json.dumps(entry, ensure_ascii=False) + "\n")
        tmp = p + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.writelines(lines)
        os.chmod(tmp, 0o600)
        os.replace(tmp, p)


def history(n=30):
    p = path("history.jsonl")
    out = []
    if os.path.exists(p):
        with open(p, encoding="utf-8") as f:
            for line in f.readlines()[-n:]:
                try:
                    out.append(json.loads(line))
                except ValueError:
                    pass
    return list(reversed(out))


# ---------- 자동화 형식 ----------

def clean(v, n):
    s = v if isinstance(v, str) else ""
    s = re.sub(r"[\x00-\x1f\x7f]", "", s).strip()
    return s[:n]


def validate(a):
    """AI나 화면이 준 자동화를 검사해 깨끗한 형태로 돌려준다. (자동화, 오류 문장)"""
    if not isinstance(a, dict):
        return None, "자동화 형식이 아니에요"
    if a.get("kind", "forward") != "forward":
        return None, "지금은 '메시지 전달' 자동화만 만들 수 있어요"
    src = a.get("source") if isinstance(a.get("source"), dict) else {}
    win = a.get("window") if isinstance(a.get("window"), dict) else {}
    sch = a.get("schedule") if isinstance(a.get("schedule"), dict) else {}
    room, sender = clean(src.get("room"), 100), clean(src.get("sender"), 50)
    if not room:
        return None, "카톡방 이름이 필요해요"
    if not sender:
        return None, "보낸 사람 이름이 필요해요"
    wf, wt = win.get("from", "00:00"), win.get("to", "23:59")
    t = sch.get("time", wf)
    if not all(isinstance(v, str) and HM.match(v) for v in (wf, wt, t)):
        return None, "시간은 08:20처럼 24시간 형식으로 적어 주세요"
    if not wf <= t <= wt:
        return None, "보내기 시작하는 시간은 메시지 시간대 안이어야 해요"
    days = sch.get("days", "daily")
    if isinstance(days, list):
        days = [d for d in DAYS if d in days]
        if not days:
            return None, "요일을 하나 이상 골라 주세요"
    elif days not in ("daily", "weekdays", "weekends"):
        return None, "요일은 daily, weekdays, weekends 또는 요일 목록이어야 해요"
    rec = a.get("recipients", [])
    if not isinstance(rec, list):
        return None, "받는 사람 형식이 맞지 않아요"
    names = []
    for r in rec:
        r = clean(r, 60)
        if r and r not in names:
            names.append(r)
    if len(names) > 300:
        return None, "받는 사람은 300명까지예요"
    aid = a.get("id")
    if not (isinstance(aid, str) and re.match(r"^[a-z0-9][a-z0-9-]{0,39}$", aid)):
        aid = "auto-" + secrets.token_hex(3)
    return {
        "id": aid,
        "name": clean(a.get("name"), 40) or "새 자동화",
        "kind": "forward",
        "enabled": a.get("enabled") is True,
        "source": {"room": room, "sender": sender},
        "window": {"from": wf, "to": wt},
        "schedule": {"time": t, "days": days},
        "recipients": names,
    }, None


def extract_json(text):
    """AI 답에서 첫 JSON 객체를 꺼낸다(앞뒤 설명이나 ``` 표시가 있어도 된다)."""
    if not isinstance(text, str):
        return None
    start = text.find("{")
    while start != -1:
        depth, in_str, esc = 0, False, False
        for i in range(start, len(text)):
            ch = text[i]
            if in_str:
                if esc:
                    esc = False
                elif ch == "\\":
                    esc = True
                elif ch == '"':
                    in_str = False
            elif ch == '"':
                in_str = True
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    try:
                        obj = json.loads(text[start:i + 1])
                        if isinstance(obj, dict):
                            return obj
                    except ValueError:
                        pass
                    break
        start = text.find("{", start + 1)
    return None


def runnable(a):
    return bool(a.get("enabled") and a.get("recipients"))


def save_automation(a):
    clean_a, err = validate(a)
    if err:
        return None, err
    with state_lock:
        c = load_config()
        for i, old in enumerate(c["automations"]):
            if old.get("id") == clean_a["id"]:
                clean_a["builtin"] = old.get("builtin", False)
                # 켜지거나 시간이 바뀐 때를 적어 둔다. 오늘 시간대가 지난 뒤에 켠 것은 '못 보냄'으로 남기지 않으려고.
                changed = (old.get("window"), old.get("schedule")) != (clean_a["window"], clean_a["schedule"])
                if runnable(clean_a) and (not runnable(old) or changed):
                    clean_a["armedAt"] = now_text()
                else:
                    clean_a["armedAt"] = old.get("armedAt", "")
                c["automations"][i] = clean_a
                break
        else:
            if len(c["automations"]) >= 30:
                return None, "자동화는 30개까지예요"
            clean_a["builtin"] = False
            clean_a["armedAt"] = now_text() if runnable(clean_a) else ""
            c["automations"].append(clean_a)
        save_config(c)
    return clean_a, None


def next_day(a, now):
    """다음 예정일 이름: 오늘 / 내일 / 월요일 …"""
    for k in range(8):
        d = now + dt.timedelta(days=k)
        if not day_ok(a["schedule"]["days"], d) or (k == 0 and now.strftime("%H:%M") > a["window"]["to"]):
            continue
        return "오늘" if k == 0 else "내일" if k == 1 else "월화수목금토일"[d.weekday()] + "요일"
    return ""


def day_ok(days, when):
    wd = DAYS[when.weekday()]
    if days == "daily":
        return True
    if days == "weekdays":
        return wd not in ("sat", "sun")
    if days == "weekends":
        return wd in ("sat", "sun")
    return isinstance(days, list) and wd in days


# ---------- 카톡 조작(네이티브 도구) ----------

def native(cmd, payload=None, timeout=120):
    if not os.access(NATIVE, os.X_OK):
        return {"status": "blocked", "reason": "native_missing"}
    try:
        p = subprocess.run([NATIVE, cmd], input=json.dumps(payload or {}, ensure_ascii=False).encode("utf-8"),
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=timeout)
    except subprocess.TimeoutExpired:
        return {"status": "failed", "reason": "timeout"}
    except OSError:
        return {"status": "failed", "reason": "native_missing"}
    lines = p.stdout.decode("utf-8", "replace").strip().splitlines()
    try:
        out = json.loads(lines[-1])
        return out if isinstance(out, dict) else {"status": "failed", "reason": "bad_output"}
    except (IndexError, ValueError):
        return {"status": "failed", "reason": "bad_output"}


def reason_text(r):
    return REASONS.get(r.get("reason", ""), "카톡 작업이 멈췄어요(" + str(r.get("reason", "알 수 없음")) + ")")


def open_kakao(background=False):
    args = ["open", "-g", "-b", KAKAO] if background else ["open", "-b", KAKAO]
    try:
        return subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def kakao_status():
    s = native("status", timeout=15)
    s.pop("steps", None)
    return s


def friends():
    return read_json(path("friends.json"), {"updated": "", "names": []})


def refresh_friends():
    r = native("friends", {"lockWait": 60}, timeout=90)
    if r.get("status") != "ok":
        return {"ok": False, "message": reason_text(r)}
    names = []
    for n in r.get("names", []):
        if isinstance(n, str) and n and n not in names:
            names.append(n)
    write_json(path("friends.json"), {"updated": now_text(), "names": names, "duplicates": r.get("duplicates", [])})
    log("friends refreshed count=%d" % len(names))
    return {"ok": True, "count": len(names), "duplicates": len(r.get("duplicates", []))}


def ledger(day):
    return read_json(path("sent", day + ".json"), {})


def run_automation(a, dry=False, manual=False):
    """자동화 한 번 실행. 부르는 쪽이 run_lock을 쥔다. 결과: status(done/partial/waiting/error), note, counts, problems"""
    today = dt.date.today().isoformat()
    names = list(a.get("recipients") or [])
    if not names:
        return {"status": "error", "note": "받는 사람을 골라 주세요"}
    st = kakao_status()
    if not st.get("trusted"):
        return {"status": "error", "note": REASONS["accessibility_not_trusted"]}
    if not st.get("kakaoReady"):
        open_kakao(background=True)
        time.sleep(8)
        st = kakao_status()
        if not st.get("kakaoReady"):
            return {"status": "error", "note": REASONS["main_window_not_found"] if st.get("kakaoRunning") else REASONS["kakaotalk_not_running"]}
    if st.get("screenLocked"):
        return {"status": "waiting", "note": "화면이 잠겨 있어요", "retry": 120}
    q = {"room": a["source"]["room"], "sender": a["source"]["sender"], "date": today,
         "from": a["window"]["from"], "to": a["window"]["to"]}
    found = native("messages", q, timeout=120)
    if found.get("status") != "ok":
        return {"status": "error", "note": reason_text(found), "retry": 120 if found.get("reason") == "kakao_busy" else 600}
    items = found.get("items") or []
    if not items:
        return {"status": "waiting", "note": "아직 보낼 메시지가 없어요", "found": 0}
    settle = (dt.datetime.now() - dt.timedelta(minutes=3)).strftime("%H:%M")
    if not manual and max(i.get("time", "") for i in items) > settle:
        return {"status": "waiting", "note": "메시지가 다 올라오길 기다리는 중이에요", "found": len(items), "retry": 120}

    book = {} if dry else ledger(today)
    groups = []  # [(받는 사람들, [메시지 키])]
    for it in items:
        done = book.get(it["key"], {})
        pending = [n for n in names if done.get(n) not in FINAL]
        if not pending:
            continue
        for g in groups:
            if g[0] == pending:
                g[1].append(it["key"])
                break
        else:
            groups.append((pending, [it["key"]]))
    if not groups:
        return {"status": "done", "note": "오늘 메시지는 이미 모두 보냈어요", "found": len(items)}

    statuses = {}  # 받는 사람 → 메시지별 결과 중 가장 나쁜 것
    error = ""
    for pending, keys in groups:
        timeout = min(900, 60 + len(keys) * (30 + len(pending) * 5))
        r = native("forward", dict(q, keys=keys, recipients=pending, dryRun=dry, lockWait=120), timeout=timeout + 30)
        if r.get("status") != "ok":
            error = reason_text(r)
            break
        for res in r.get("results", []):
            for n, s in (res.get("recipients") or {}).items():
                if not dry:
                    book.setdefault(res.get("key", ""), {})[n] = s
                prev = statuses.get(n)
                if prev is None or prev in ("sent", "checked"):
                    statuses[n] = s
            if res.get("error") and not error:
                error = REASONS.get(res["error"], res["error"])
        if not dry:
            with state_lock:
                write_json(path("sent", today + ".json"), book)
    good = "checked" if dry else "sent"
    ok = sorted(n for n, s in statuses.items() if s == good)
    problems = {n: STATUS_WORDS.get(s, s) for n, s in statuses.items() if s != good}
    counts = {"messages": len(items), "ok": len(ok), "problems": len(problems)}
    if dry:
        note = "메시지 %d개, 받는 사람 %d명 중 %d명 선택 가능(보내지 않고 취소함)" % (len(items), len(names), len(ok))
        return {"status": "error" if error else "done", "note": (error + " · " if error else "") + note,
                "counts": counts, "problems": problems, "found": len(items)}
    pending_left = any(book.get(i["key"], {}).get(n) not in FINAL for i in items for n in names)
    sent_now = len(ok)
    note = "메시지 %d개를 %d명에게 보냈어요" % (len(items), sent_now) if sent_now else "보낸 사람이 없어요"
    if problems:
        note += " · 확인 필요 %d명" % len(problems)
    if error:
        note = error + " · " + note
    status = "partial" if pending_left else "done"
    return {"status": status, "note": note, "counts": counts, "problems": problems, "found": len(items),
            "retry": 600}


def record(a, res, dry, manual):
    entry = {"at": now_text(), "id": a["id"], "name": a["name"], "dry": dry, "manual": manual,
             "status": res.get("status"), "note": res.get("note", "")}
    if res.get("problems"):
        entry["problems"] = res["problems"]
    add_history(entry)
    log("run id=%s dry=%s manual=%s status=%s counts=%s" % (a["id"], dry, manual, res.get("status"), res.get("counts")))


# ---------- 예약 실행 ----------

def tick():
    now = dt.datetime.now()
    today, hm = now.date().isoformat(), now.strftime("%H:%M")
    states = day_state(today)
    for a in load_config()["automations"]:
        if not a.get("enabled") or not a.get("recipients") or not day_ok(a["schedule"]["days"], now):
            continue
        s = states.get(a["id"], {})
        if s.get("status") in ("done", "stopped", "missed"):
            continue
        if hm > a["window"]["to"]:
            # 오늘 시간대가 지난 뒤에 켠(또는 시간을 바꾼) 자동화는 내일부터 보낸다. 못 보냄으로 남기지 않는다.
            late = not s and a.get("armedAt", "") > today + " " + a["window"]["to"]
            if not late and s.get("status") != "missed":
                note = s.get("note") or "맥이 꺼져 있었거나 잠자기 상태였어요"
                set_day_state(today, a["id"], dict(s, status="missed", note="오늘은 보내지 못했어요 · " + note))
                add_history({"at": now_text(), "id": a["id"], "name": a["name"], "dry": False, "manual": False,
                             "status": "missed", "note": "오늘은 보내지 못했어요 · " + note})
            continue
        if hm < a["schedule"]["time"] or time.time() < s.get("next", 0):
            continue
        if not run_lock.acquire(blocking=False):
            return
        try:
            res = run_automation(a)
        finally:
            run_lock.release()
        errors = s.get("errors", 0) + (1 if res["status"] == "error" else 0)
        status = res["status"]
        if status == "error" and errors >= MAX_ERRORS:
            status = "stopped"
        set_day_state(today, a["id"], {"status": status, "note": res.get("note", ""), "errors": errors,
                                       "last": now_text(), "next": time.time() + res.get("retry", 600)})
        # 메시지를 기다리는 중인 상태는 기록에 남기지 않는다(화면의 '오늘' 줄에만 보인다).
        if status != "waiting":
            record(a, res, False, False)
        states = day_state(today)


def scheduler():
    while True:
        try:
            tick()
        except Exception as e:  # 예약 실행이 멈추지 않게
            log("tick error %s" % type(e).__name__)
        time.sleep(30)


# ---------- 권한 안내 ----------

def guide_open():
    """우리 폴더의 권한 안내 창(agent-desktop)이 떠 있는지"""
    return subprocess.run(["pgrep", "-f", os.path.join(DATA, "agent-desktop") + "/"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def start_guide():
    with guide_lock:
        if guide_state["running"] and guide_state["via"] == "agent-desktop" and guide_open():
            return {"ok": True, "via": "agent-desktop"}
        via = "settings"
        # 안내 창은 자기를 띄운 앱을 '끌어다 놓을 앱'으로 보여 준다. 그래서 카톡도우미 앱(부모)에게 띄워 달라고 한다.
        if os.access(AGENT_DESKTOP, os.X_OK) and os.environ.get("KH_LAUNCHER_PID") == str(os.getppid()):
            try:
                os.kill(os.getppid(), signal.SIGUSR1)
                for _ in range(12):
                    time.sleep(0.5)
                    if guide_open():
                        via = "agent-desktop"
                        break
            except OSError:
                pass
        if via == "settings":
            # 안내 창을 못 띄우면 맥 기본 권한 요청 창과 설정 화면을 연다(둘 다 '카톡도우미'로 보인다).
            native("prompt", timeout=15)
            subprocess.run(["open", "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        guide_state["via"] = via
        if not guide_state["running"]:
            guide_state["running"] = True
            threading.Thread(target=watch_guide, daemon=True).start()
    log("permission guide via=%s" % via)
    return {"ok": True, "via": via}


def open_app():
    """카톡도우미 창 열기. 시험용 설정(다른 폴더·포트)으로 돌고 있으면 그 값을 넘긴다."""
    cmd = ["open"]
    for k in ("KH_DATA", "KH_PORT", "KH_LABEL"):
        if os.environ.get(k):
            cmd += ["--env", "%s=%s" % (k, os.environ[k])]
    return subprocess.run(cmd + ["-b", APP_BUNDLE_ID], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode


def watch_guide():
    # 권한이 켜지면 안내 창을 닫고(화면 기록 권한은 필요 없어서) 카톡도우미 창을 앞으로 가져온다.
    until = time.time() + 900
    try:
        while time.time() < until:
            if kakao_status().get("trusted"):
                subprocess.run(["pkill", "-f", os.path.join(DATA, "agent-desktop") + "/"],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                open_app()
                log("permission granted")
                return
            time.sleep(1.5)
    finally:
        guide_state.update(running=False)


# ---------- 관리자 화면 API ----------

def state_payload():
    today = dt.date.today().isoformat()
    states = day_state(today)
    autos = []
    for a in load_config()["automations"]:
        x = dict(a)
        x["today"] = {k: v for k, v in states.get(a["id"], {}).items() if k != "next"}
        nxt = states.get(a["id"], {}).get("next")
        if nxt and x["today"].get("status") in ("waiting", "error", "partial"):
            x["today"]["nextAt"] = time.strftime("%H:%M", time.localtime(nxt))
        x["dueToday"] = day_ok(a["schedule"]["days"], dt.datetime.now())
        x["nextDay"] = next_day(a, dt.datetime.now())
        autos.append(x)
    f = friends()
    return {"version": VERSION, "now": time.strftime("%H:%M"), "kakao": kakao_status(),
            "friends": {"count": len(f.get("names", [])), "updated": f.get("updated", "")},
            "automations": autos, "history": history(), "busy": run_lock.locked(),
            "guide": dict(guide_state)}


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "KakaoHelper"
    sys_version = ""

    def log_message(self, *args):
        pass

    def send(self, code, body, ctype="application/json; charset=utf-8"):
        data = body if isinstance(body, bytes) else json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        if ctype.startswith("text/html"):
            self.send_header("Content-Security-Policy",
                             "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
                             "img-src data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
            self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(data)

    def allowed(self, need_token=True):
        if self.headers.get("Host", "") not in ("127.0.0.1:%d" % PORT, "localhost:%d" % PORT):
            return False
        origin = self.headers.get("Origin")
        if origin is not None and origin not in ("http://127.0.0.1:%d" % PORT, "http://localhost:%d" % PORT):
            return False
        return not need_token or secrets.compare_digest(self.headers.get("X-KH-Token", ""), TOKEN)

    def do_GET(self):
        route = urllib.parse.urlparse(self.path).path
        if route == "/health":
            return self.send(200, {"ok": True, "version": VERSION}) if self.allowed(False) else self.send(403, {})
        if route in ("/", "/index.html"):
            if not self.allowed(False):
                return self.send(403, {})
            with open(os.path.join(APP, "web", "index.html"), encoding="utf-8") as f:
                html = f.read().replace("__KH_TOKEN__", TOKEN).replace("__KH_VERSION__", VERSION)
            return self.send(200, html.encode("utf-8"), "text/html; charset=utf-8")
        if not self.allowed():
            return self.send(403, {"error": "forbidden"})
        if route == "/api/state":
            return self.send(200, state_payload())
        if route == "/api/friends":
            return self.send(200, friends())
        return self.send(404, {"error": "not_found"})

    def do_POST(self):
        if not self.allowed():
            return self.send(403, {"error": "forbidden"})
        if not self.headers.get("Content-Type", "").startswith("application/json"):
            return self.send(415, {"error": "json_only"})
        try:
            n = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(n).decode("utf-8") or "{}") if 0 <= n <= 200_000 else None
        except (ValueError, UnicodeDecodeError):
            body = None
        if not isinstance(body, dict):
            return self.send(400, {"error": "bad_json"})
        route = urllib.parse.urlparse(self.path).path
        try:
            code, out = self.route(route, body)
        except Exception as e:
            log("api error %s %s" % (route, type(e).__name__))
            code, out = 500, {"ok": False, "message": "처리하다 문제가 생겼어요"}
        return self.send(code, out)

    def route(self, route, body):
        if route == "/api/kakao/open":
            return 200, {"ok": open_kakao()}
        if route == "/api/kakao/install":
            subprocess.run(["open", KAKAO_STORE], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return 200, {"ok": True}
        if route == "/api/permissions/guide":
            return 200, start_guide()
        if route == "/api/friends/refresh":
            if not run_lock.acquire(timeout=5):
                return 409, {"ok": False, "message": "다른 카톡 작업 중이에요. 잠시 뒤 다시 눌러 주세요"}
            try:
                return 200, refresh_friends()
            finally:
                run_lock.release()
        if route == "/api/automations/validate":
            obj = extract_json(body.get("text", ""))
            if obj is None:
                return 200, {"ok": False, "message": "AI 답에서 자동화 설정(JSON)을 찾지 못했어요. 답 전체를 그대로 붙여넣어 주세요"}
            obj.pop("id", None)
            a, err = validate(obj)
            return 200, ({"ok": False, "message": err} if err else {"ok": True, "automation": a})
        if route == "/api/automations/save":
            a, err = save_automation(body.get("automation"))
            return 200, ({"ok": False, "message": err} if err else {"ok": True, "automation": a})
        if route == "/api/automations/delete":
            with state_lock:
                c = load_config()
                c["automations"] = [a for a in c["automations"] if a.get("id") != body.get("id") or a.get("builtin")]
                save_config(c)
            return 200, {"ok": True}
        if route == "/api/automations/run":
            a = find_automation(body.get("id"))
            if not a:
                return 404, {"ok": False, "message": "자동화를 찾지 못했어요"}
            dry = body.get("dryRun") is not False
            if not run_lock.acquire(timeout=5):
                return 409, {"ok": False, "message": "다른 카톡 작업 중이에요. 잠시 뒤 다시 눌러 주세요"}
            try:
                res = run_automation(a, dry=dry, manual=True)
            finally:
                run_lock.release()
            record(a, res, dry, True)
            if not dry and res["status"] in ("done", "partial"):
                today = dt.date.today().isoformat()
                prev = day_state(today).get(a["id"], {})
                set_day_state(today, a["id"], dict(prev, status=res["status"], note=res.get("note", ""),
                                                   last=now_text(), next=time.time() + 600))
            return 200, dict(res, ok=res["status"] in ("done", "partial"))
        return 404, {"ok": False, "message": "없는 기능이에요"}


def load_token():
    p = path("token")
    try:
        with open(p, encoding="utf-8") as f:
            t = f.read().strip()
            if len(t) >= 20:
                return t
    except OSError:
        pass
    t = secrets.token_urlsafe(24)
    fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(t)
    return t


def serve():
    global TOKEN
    os.makedirs(DATA, mode=0o700, exist_ok=True)
    TOKEN = load_token()
    load_config()
    try:
        httpd = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    except OSError:
        log("port %d busy" % PORT)
        time.sleep(10)
        sys.exit(1)
    httpd.daemon_threads = True
    threading.Thread(target=scheduler, daemon=True).start()

    def stop(*_):
        threading.Thread(target=httpd.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    log("start version=%s" % VERSION)
    httpd.serve_forever()
    log("stop")


# ---------- 명령줄 ----------

def api(method, route, body=None, timeout=60):
    try:
        with open(path("token"), encoding="utf-8") as f:
            token = f.read().strip()
    except OSError:
        sys.exit("카톡도우미가 설치되지 않았어요.")
    data = json.dumps(body, ensure_ascii=False).encode("utf-8") if body is not None else None
    req = urllib.request.Request("http://127.0.0.1:%d%s" % (PORT, route), data=data, method=method,
                                 headers={"X-KH-Token": token, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        return json.loads(e.read().decode("utf-8") or "{}")
    except (urllib.error.URLError, OSError):
        sys.exit("카톡도우미가 꺼져 있어요. 카톡도우미 앱을 한 번 열어 주세요.")


def show(obj):
    print(json.dumps(obj, ensure_ascii=False, indent=1))


def cli(argv):
    cmd = argv[1] if len(argv) > 1 else "help"
    if cmd == "serve":
        return serve()
    if cmd == "status":
        s = api("GET", "/api/state")
        return show({"kakao": s.get("kakao"), "friends": s.get("friends"), "busy": s.get("busy"),
                     "automations": [{"id": a["id"], "name": a["name"], "enabled": a["enabled"],
                                      "recipients": len(a["recipients"]), "today": a.get("today")} for a in s.get("automations", [])]})
    if cmd == "list":
        s = api("GET", "/api/state")
        return show([dict(a, recipients=len(a["recipients"])) for a in s.get("automations", [])])
    if cmd == "add" and len(argv) > 2:
        text = sys.stdin.read() if argv[2] == "-" else open(argv[2], encoding="utf-8").read()
        obj = extract_json(text)
        if obj is None:
            sys.exit("JSON을 찾지 못했어요.")
        # 이미 있는 자동화를 고치면, 적지 않은 값(켜짐·받는 사람 등)은 그대로 둔다.
        if isinstance(obj.get("id"), str):
            for a in api("GET", "/api/state").get("automations", []):
                if a["id"] == obj["id"]:
                    merged = {k: a[k] for k in ("id", "name", "kind", "enabled", "source", "window", "schedule", "recipients")}
                    for k, v in obj.items():
                        merged[k] = dict(merged[k], **v) if k in ("source", "window", "schedule") and isinstance(v, dict) else v
                    obj = merged
                    break
        return show(api("POST", "/api/automations/save", {"automation": obj}))
    if cmd == "run" and len(argv) > 2:
        dry = "--dry" in argv
        return show(api("POST", "/api/automations/run", {"id": argv[2], "dryRun": dry}, timeout=1000))
    if cmd == "friends":
        if "--refresh" in argv:
            return show(api("POST", "/api/friends/refresh", {}, timeout=120))
        f = api("GET", "/api/friends")
        return show({"count": len(f.get("names", [])), "updated": f.get("updated")})
    if cmd == "open":
        return open_app()
    print(__doc__)
    return 0


if __name__ == "__main__":
    sys.exit(cli(sys.argv) or 0)
