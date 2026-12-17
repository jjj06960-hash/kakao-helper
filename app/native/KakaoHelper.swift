import AppKit
import ApplicationServices
import CryptoKit
import Foundation

// 카톡도우미의 카카오톡 조작 도구. macOS 손쉬운 사용(Accessibility) API만 쓴다. 화면을 찍거나 마우스를 움직이지 않는다.
//
//   status    권한·카카오톡 상태. 화면은 건드리지 않는다.
//   friends   친구 이름 목록. 메인 창을 잠깐 '친구'로 바꿨다가 원래대로 돌린다.
//   messages  방에서 보낸 사람·날짜·시간으로 메시지를 찾는다(표준입력 JSON). 방 창이 없으면 열고, 연 창은 닫는다.
//   forward   찾은 메시지를 메뉴 '공유' → '친구' 탭 → 받는 사람 선택 → '1:1 채팅방'으로 보낸다(표준입력 JSON).
//             dryRun이면 받는 사람을 고른 뒤 '취소'를 누른다. '그룹채팅방'은 절대 누르지 않는다.
//
// 카톡 화면을 바꾸는 명령(friends·messages·forward)은 공용 잠금(~/.config/kakaotalk-reader/ax-ui/.lock)을 쥐고 한다.
// 같은 맥에서 도는 다른 카톡 자동화(kakaotalk-ax 등)와 겹치지 않게 하려는 것이다.

enum Failure: Error { case blocked(String) }

var deadline = ProcessInfo.processInfo.systemUptime + 30
var steps: [String] = []
let kakaoBundle = "com.kakao.KakaoTalkMac"

func uptime() -> Double { ProcessInfo.processInfo.systemUptime }
func check() throws { if uptime() > deadline { throw Failure.blocked("time_limit") } }
func note(_ s: String) { if steps.count < 400 { steps.append(s) } }

// MARK: - 손쉬운 사용 기본 도구

func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}
func str(_ el: AXUIElement, _ name: String) -> String {
    guard let v = attr(el, name) else { return "" }
    if let s = v as? String { return s }
    if let s = v as? NSAttributedString { return s.string }
    if let n = v as? NSNumber { return n.stringValue }
    return ""
}
func kids(_ el: AXUIElement, _ name: String = "AXChildren") -> [AXUIElement] { attr(el, name) as? [AXUIElement] ?? [] }
func role(_ el: AXUIElement) -> String { str(el, "AXRole") }
func isOn(_ el: AXUIElement, _ name: String) -> Bool { (attr(el, name) as? Bool) == true }
func enabled(_ el: AXUIElement) -> Bool { (attr(el, "AXEnabled") as? Bool) ?? true }
func actions(_ el: AXUIElement) -> [String] {
    var a: CFArray?
    return AXUIElementCopyActionNames(el, &a) == .success ? (a as? [String] ?? []) : []
}
func settable(_ el: AXUIElement, _ name: String) -> Bool {
    var b: DarwinBoolean = false
    return AXUIElementIsAttributeSettable(el, name as CFString, &b) == .success && b.boolValue
}
func perform(_ el: AXUIElement, _ action: String, _ label: String) throws {
    try check()
    let r = AXUIElementPerformAction(el, action as CFString)
    note("\(label):\(r.rawValue)")
    guard r == .success else { throw Failure.blocked("action_failed_\(label)") }
}
@discardableResult
func waitFor(_ secs: Double, _ cond: () -> Bool) -> Bool {
    let until = min(deadline, uptime() + secs)
    repeat {
        if cond() { return true }
        Thread.sleep(forTimeInterval: 0.05)
    } while uptime() < until
    return cond()
}
func find(_ el: AXUIElement, _ r: String, depth: Int = 0, maxDepth: Int = 8) -> [AXUIElement] {
    guard depth < maxDepth else { return [] }
    var out: [AXUIElement] = []
    for k in kids(el) {
        if role(k) == r { out.append(k) }
        out += find(k, r, depth: depth + 1, maxDepth: maxDepth)
    }
    return out
}
func frame(_ el: AXUIElement) -> CGRect {
    var p = CGPoint.zero, s = CGSize.zero
    if let v = attr(el, "AXPosition"), CFGetTypeID(v) == AXValueGetTypeID() { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
    if let v = attr(el, "AXSize"), CFGetTypeID(v) == AXValueGetTypeID() { AXValueGetValue(v as! AXValue, .cgSize, &s) }
    return CGRect(origin: p, size: s)
}
// 카톡은 손쉬운 사용 요청 하나에 몇 ms가 걸린다. 한 요소의 여러 속성을 한 번에 읽는다.
struct Info { var role = "", desc = "", value = "", ident = "", title = ""; var x: CGFloat = 0 }
let infoNames = ["AXRole", "AXDescription", "AXValue", "AXIdentifier", "AXTitle", "AXPosition"] as CFArray
func info(_ el: AXUIElement) -> Info {
    var out = Info()
    var values: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(el, infoNames, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
          let arr = values as? [AnyObject], arr.count == 6 else { return out }
    func text(_ v: AnyObject) -> String {
        if let t = v as? String { return t }
        if let t = v as? NSAttributedString { return t.string }
        return ""
    }
    out.role = text(arr[0]); out.desc = text(arr[1]); out.value = text(arr[2]); out.ident = text(arr[3]); out.title = text(arr[4])
    if CFGetTypeID(arr[5]) == AXValueGetTypeID() {
        var pt = CGPoint.zero
        if AXValueGetValue(arr[5] as! AXValue, .cgPoint, &pt) { out.x = pt.x }
    }
    return out
}
func parts(_ el: AXUIElement) -> [(el: AXUIElement, i: Info)] { kids(el).map { ($0, info($0)) } }
func matches(_ s: String, _ pattern: String) -> [String]? {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
    let ns = s as NSString
    guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
    return (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
}

// 검색칸 글 바꾸기: AXValue는 화면 글만 바뀌고 카톡이 알아채지 못해서, 전체 선택 후 AXSelectedText로 바꾼다.
func setSearch(_ field: AXUIElement, _ value: String) throws {
    guard ["AXTextField", "AXSearchField"].contains(role(field)) else { throw Failure.blocked("not_a_search_field") }
    if settable(field, "AXFocused") { _ = AXUIElementSetAttributeValue(field, "AXFocused" as CFString, kCFBooleanTrue) }
    guard settable(field, "AXSelectedText"), settable(field, "AXSelectedTextRange") else { throw Failure.blocked("search_not_editable") }
    var range = CFRange(location: 0, length: str(field, "AXValue").utf16.count)
    guard let rv = AXValueCreate(.cfRange, &range) else { throw Failure.blocked("search_range") }
    guard AXUIElementSetAttributeValue(field, "AXSelectedTextRange" as CFString, rv) == .success,
          AXUIElementSetAttributeValue(field, "AXSelectedText" as CFString, value as CFString) == .success,
          str(field, "AXValue") == value else { throw Failure.blocked("search_edit_failed") }
    note("search:\(value.count)")
}

// 메뉴가 손쉬운 사용 트리에 안 잡힐 때만 쓴다. 카톡이 맨 앞일 때만 Esc를 보낸다(다른 앱에 키가 가지 않게).
func escapeIfKakaoFront() {
    guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == kakaoBundle else { note("esc_skipped"); return }
    let src = CGEventSource(stateID: .hidSystemState)
    if let d = CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: true),
       let u = CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: false) {
        d.flags = []; u.flags = []
        d.post(tap: .cghidEventTap); usleep(30_000); u.post(tap: .cghidEventTap)
        note("esc")
    }
}

// MARK: - 잠금

func lockUI(wait: Double) throws -> Int32 {
    let dir = NSString(string: "~/.config/kakaotalk-reader/ax-ui").expandingTildeInPath
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fd = open(dir + "/.lock", O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw Failure.blocked("lock_open_failed") }
    let until = uptime() + wait
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        if uptime() > until { close(fd); throw Failure.blocked("kakao_busy") }
        Thread.sleep(forTimeInterval: 0.2)
    }
    return fd
}

// MARK: - 카카오톡 창

func kakao() throws -> AXUIElement {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: kakaoBundle)
    guard apps.count == 1 else { throw Failure.blocked(apps.isEmpty ? "kakaotalk_not_running" : "kakaotalk_ambiguous") }
    let ax = AXUIElementCreateApplication(apps[0].processIdentifier)
    AXUIElementSetMessagingTimeout(ax, 3.0)
    return ax
}
func windows(_ ax: AXUIElement) -> [AXUIElement] { kids(ax, "AXWindows") }
func mainWindow(_ ax: AXUIElement) throws -> AXUIElement {
    let mains = windows(ax).filter { str($0, "AXIdentifier") == "Main Window" }
    guard mains.count == 1 else { throw Failure.blocked("main_window_not_found") }
    return mains[0]
}
func roomWindow(_ ax: AXUIElement, _ title: String) -> AXUIElement? {
    windows(ax).first { str($0, "AXTitle") == title && str($0, "AXIdentifier") != "Main Window" }
}
func isPane(_ main: AXUIElement, _ labels: [String]) -> Bool {
    kids(main).contains { role($0) == "AXStaticText" && labels.contains(str($0, "AXValue")) }
}
// 메인 창의 '친구'·'채팅' 화면 전환은 메뉴 막대 창 > 친구/채팅 항목을 누른다(메뉴를 펼치지 않는다).
func showPane(_ ax: AXUIElement, _ main: AXUIElement, _ labels: [String], _ reason: String) throws {
    if isPane(main, labels) { return }
    guard let bar = attr(ax, "AXMenuBar") else { throw Failure.blocked(reason + "_menu_unavailable") }
    let top = kids(bar as! AXUIElement).filter { ["창", "Window"].contains(str($0, "AXTitle")) }
    let items = top.flatMap { kids($0) }.flatMap { kids($0) }.filter {
        role($0) == "AXMenuItem" && labels.contains(str($0, "AXTitle"))
    }
    guard items.count == 1 else { throw Failure.blocked(reason + "_menu_not_unique") }
    try perform(items[0], "AXPress", reason + "_pane")
    guard waitFor(1.5, { isPane(main, labels) }) else { throw Failure.blocked(reason + "_pane_not_observed") }
}

// MARK: - 친구 목록

func friendNames(_ main: AXUIElement) throws -> [String] {
    let outlines = kids(main).filter { role($0) == "AXScrollArea" }.flatMap { kids($0) }.filter { role($0) == "AXOutline" }
    guard outlines.count == 1 else { throw Failure.blocked("friend_list_not_unique") }
    let rows = kids(outlines[0], "AXRows")
    guard rows.count <= 5000 else { throw Failure.blocked("friend_list_limit") }
    // '친구' 머리글 아래 줄만 센다(즐겨찾기·업데이트·생일 칸과 내 프로필은 그 위에 있다).
    var inFriends = false
    var names: [String] = []
    for row in rows {
        try check()
        let cells = kids(row).filter { role($0) == "AXCell" }
        guard cells.count == 1 else { continue }
        let parts = kids(cells[0])
        let display = parts.filter { role($0) == "AXStaticText" && str($0, "AXIdentifier") == "Display Name" }
        if display.isEmpty {
            if let first = parts.filter({ role($0) == "AXStaticText" }).map({ str($0, "AXValue") }).first {
                inFriends = first == "친구" || first == "Friends" || first.hasPrefix("친구 ") || first.hasPrefix("Friends ")
            }
            continue
        }
        if inFriends { names += display.map { str($0, "AXValue") }.filter { !$0.isEmpty } }
    }
    return names
}

func friendsCommand() throws -> [String: Any] {
    let ax = try kakao()
    let main = try mainWindow(ax)
    guard kids(main, "AXSheets").isEmpty else { throw Failure.blocked("modal_dialog_present") }
    let wasChats = isPane(main, ["채팅", "Chats"])
    let wasFriends = isPane(main, ["친구", "Friends"])
    var names: [String] = []
    var failure = ""
    do {
        try showPane(ax, main, ["친구", "Friends"], "friends")
        names = try friendNames(main)
    } catch Failure.blocked(let reason) { failure = reason }
    var restored = true
    if wasChats && !wasFriends { restored = (try? showPane(ax, main, ["채팅", "Chats"], "chats")) != nil }
    if !failure.isEmpty { return ["status": "blocked", "reason": failure, "chatsRestored": restored] }
    var seen: [String: Int] = [:]
    for n in names { seen[n, default: 0] += 1 }
    return ["status": "ok", "names": names, "count": names.count, "duplicates": seen.filter { $0.value > 1 }.map { $0.key }.sorted(),
            "chatsRestored": restored]
}

// MARK: - 방 열기·닫기

func mainSearchField(_ main: AXUIElement) throws -> (AXUIElement, Bool) {
    func fields() -> [AXUIElement] { find(main, "AXTextField", maxDepth: 6) + find(main, "AXSearchField", maxDepth: 6) }
    var found = fields()
    if found.count == 1 { return (found[0], true) }
    guard found.isEmpty else { throw Failure.blocked("search_field_not_unique") }
    let buttons = find(main, "AXButton", maxDepth: 6).filter { ["검색", "Search"].contains(str($0, "AXDescription")) }
    guard buttons.count == 1 else { throw Failure.blocked("search_button_not_unique") }
    try perform(buttons[0], "AXPress", "search_open")
    waitFor(1.0) { found = fields(); return found.count == 1 }
    guard found.count == 1 else { throw Failure.blocked("search_field_not_shown") }
    return (found[0], false)
}

func openRoom(_ ax: AXUIElement, _ title: String) throws -> (AXUIElement, Bool) {
    if let w = roomWindow(ax, title) { return (w, false) }
    let main = try mainWindow(ax)
    guard kids(main, "AXSheets").isEmpty else { throw Failure.blocked("modal_dialog_present") }
    let wasFriends = isPane(main, ["친구", "Friends"])
    try showPane(ax, main, ["채팅", "Chats"], "chats")
    let (field, wasShown) = try mainSearchField(main)
    let before = str(field, "AXValue")
    defer {
        try? setSearch(field, before)
        if actions(field).contains("AXConfirm") { _ = AXUIElementPerformAction(field, "AXConfirm" as CFString) }
        if !wasShown, let b = find(main, "AXButton", maxDepth: 6).first(where: { ["검색", "Search"].contains(str($0, "AXDescription")) }) {
            _ = AXUIElementPerformAction(b, "AXPress" as CFString)
        }
        if wasFriends { try? showPane(ax, main, ["친구", "Friends"], "friends") }
    }
    try setSearch(field, title)
    if actions(field).contains("AXConfirm") { try perform(field, "AXConfirm", "search_confirm") }
    Thread.sleep(forTimeInterval: 0.7)  // 카톡은 검색어를 조금 늦게 반영한다
    let tables = find(main, "AXTable", maxDepth: 6)
    guard tables.count == 1 else { throw Failure.blocked("room_list_not_unique") }
    var cells: [AXUIElement] = []
    waitFor(1.5) {
        cells = kids(tables[0], "AXVisibleRows").compactMap { row in kids(row).first { role($0) == "AXCell" } }.filter { cell in
            kids(cell).first(where: { role($0) == "AXStaticText" }).map { str($0, "AXValue") } == title
        }
        return !cells.isEmpty
    }
    guard cells.count == 1 else { throw Failure.blocked(cells.isEmpty ? "room_not_found" : "room_name_ambiguous") }
    try perform(cells[0], "AXShowMenu", "room_menu")
    var item: AXUIElement?
    var menu: AXUIElement?
    waitFor(1.5) {
        let menus = kids(cells[0]).filter { role($0) == "AXMenu" } + kids(ax).filter { role($0) == "AXMenu" }
        menu = menus.first
        item = menus.flatMap { kids($0) }.first { str($0, "AXIdentifier") == "openChatRoom:" && enabled($0) }
        return item != nil
    }
    guard let open = item else {
        if let m = menu { _ = AXUIElementPerformAction(m, "AXCancel" as CFString) } else { escapeIfKakaoFront() }
        throw Failure.blocked("open_room_item_not_found")
    }
    try perform(open, "AXPress", "room_open")
    var win: AXUIElement?
    waitFor(3.0) { win = roomWindow(ax, title); return win != nil }
    guard let w = win else { throw Failure.blocked("room_window_not_observed") }
    return (w, true)
}

func closeRoom(_ ax: AXUIElement, _ win: AXUIElement, _ title: String) -> Bool {
    let composers = find(win, "AXTextArea", maxDepth: 6).filter { ["메시지 입력", "Message"].contains(str($0, "AXDescription")) }
    if composers.count == 1, !str(composers[0], "AXValue").isEmpty { note("close_skipped_draft"); return false }
    guard let close = attr(win, "AXCloseButton"), (try? perform(close as! AXUIElement, "AXPress", "room_close")) != nil else { return false }
    return waitFor(1.5) { roomWindow(ax, title) == nil }
}

// MARK: - 메시지 읽기

struct Msg {
    var row: Int          // AXRows 안의 위치(0부터)
    var date = ""
    var sender = ""
    var mine = false
    var time = ""
    var kind = "other"
    var sig = ""
    var summary = ""
    var key = ""
    var hasProfile = false
}

func hhmm(_ s: String) -> String? {
    if let m = matches(s, "^(오전|오후) (\\d{1,2}):(\\d{2})") {
        var h = Int(m[2]) ?? 0
        if m[1] == "오전" && h == 12 { h = 0 }
        if m[1] == "오후" && h < 12 { h += 12 }
        return String(format: "%02d:%@", h, m[3])
    }
    if let m = matches(s, "^(AM|PM) (\\d{1,2}):(\\d{2})") {
        var h = Int(m[2]) ?? 0
        if m[1] == "AM" && h == 12 { h = 0 }
        if m[1] == "PM" && h < 12 { h += 12 }
        return String(format: "%02d:%@", h, m[3])
    }
    if let m = matches(s, "^(\\d{1,2}):(\\d{2})(,|$)") { return String(format: "%02d:%@", Int(m[1]) ?? 0, m[2]) }
    return nil
}
func dayOf(_ s: String) -> String? {
    guard let m = matches(s, "^(\\d{4})년 (\\d{1,2})월 (\\d{1,2})일") else { return nil }
    return String(format: "%@-%02d-%02d", m[1], Int(m[2]) ?? 0, Int(m[3]) ?? 0)
}

func transcript(_ win: AXUIElement) throws -> AXUIElement {
    let tables = find(win, "AXTable", maxDepth: 3)
    guard tables.count == 1 else { throw Failure.blocked("transcript_not_unique") }
    return tables[0]
}
func rowCount(_ table: AXUIElement) -> Int {
    var count: CFIndex = 0
    return AXUIElementGetAttributeValueCount(table, "AXRows" as CFString, &count) == .success ? count : -1
}
func transcriptRows(_ table: AXUIElement) throws -> [AXUIElement] {
    var value: CFArray?
    let count = rowCount(table)
    guard count >= 0 else { throw Failure.blocked("transcript_rows_unavailable") }
    guard count > 0 else { return [] }
    guard AXUIElementCopyAttributeValues(table, "AXRows" as CFString, 0, count, &value) == .success,
          let rows = value as? [AXUIElement] else { throw Failure.blocked("transcript_rows_unavailable") }
    return rows
}
func rowParts(_ row: AXUIElement) -> [(el: AXUIElement, i: Info)]? {
    guard let cell = kids(row).first(where: { role($0) == "AXCell" }) else { return nil }
    return parts(cell)
}
func isContent(_ p: (el: AXUIElement, i: Info)) -> Bool { ["AXTextArea", "AXImage", "AXGroup"].contains(p.i.role) }

// 말풍선 한 줄의 내용만으로 정해지는 것: 종류·내용 표시·요약·왼쪽 끝 위치
func content(_ ps: [(el: AXUIElement, i: Info)]) -> (kind: String, sig: String, summary: String, left: CGFloat) {
    let c = ps.filter(isContent)
    let texts = c.filter { $0.i.role == "AXTextArea" }.map { $0.i.value }
    let photos = c.filter { $0.i.role == "AXImage" && ($0.i.desc.hasPrefix("사진") || $0.i.desc.hasPrefix("Photo")) }
    let videos = c.filter { $0.i.role == "AXImage" && $0.i.desc.hasPrefix("동영상") }
    let files = c.filter { $0.i.role == "AXGroup" && ["파일", "File"].contains($0.i.desc) }
    let left = c.map { $0.i.x }.min() ?? 0
    if let file = files.first {
        var labels: [String] = []
        if let gi = ps.firstIndex(where: { CFEqual($0.el, file.el) }) {
            labels = ps[(gi + 1)...].prefix(2).filter { $0.i.role == "AXStaticText" }.map { $0.i.value }
        }
        if labels.isEmpty { labels = parts(file.el).filter { $0.i.role == "AXStaticText" }.prefix(2).map { $0.i.value } }
        return ("file", labels.joined(separator: "|"), "파일", left)
    }
    if !photos.isEmpty {
        return ("photo", photos.map { $0.i.desc }.joined(separator: "|") + "|" + texts.joined(separator: "|"), "사진 \(photos.count)장", left)
    }
    if !videos.isEmpty { return ("video", videos.map { $0.i.desc }.joined(separator: "|"), "동영상", left) }
    if let t = texts.first { return ("text", texts.joined(separator: "|"), "글 \(t.count)자", left) }
    return ("image", c.map { $0.i.desc }.joined(separator: "|"), "이미지", left)
}

// 맨 아래 줄부터 거꾸로 읽다가 date 이하의 날짜 구분선을 만나면 멈춘다(카톡은 줄 하나 읽는 데 수십 ms가 걸린다).
// based: 그 날짜 구분선을 찾았는지. 못 찾았으면 불러온 줄의 맨 위까지 읽은 것이다.
func readMessages(_ win: AXUIElement, _ date: String) throws -> (msgs: [Msg], based: Bool, rows: [AXUIElement]) {
    let table = try transcript(win)
    let rows = try transcriptRows(table)
    let wx = frame(win).minX
    var raw: [(row: Int, ps: [(el: AXUIElement, i: Info)])] = []
    var based = false
    var day = ""
    for i in stride(from: rows.count - 1, through: max(0, rows.count - 600), by: -1) {
        try check()
        guard let ps = rowParts(rows[i]) else { continue }
        if !ps.contains(where: isContent), let d = ps.lazy.compactMap({ dayOf($0.i.desc) ?? dayOf($0.i.value) }).first {
            raw.append((i, ps))
            if d <= date { based = true; day = d; break }
            continue
        }
        raw.append((i, ps))
    }
    var msgs: [Msg] = []
    for (i, ps) in raw.reversed() {
        if !ps.contains(where: isContent) {
            if let d = ps.lazy.compactMap({ dayOf($0.i.desc) ?? dayOf($0.i.value) }).first { day = d }
            continue
        }
        var m = Msg(row: i)
        m.date = day
        if let pi = ps.firstIndex(where: { $0.i.role == "AXButton" && ["프로필", "Profile"].contains($0.i.desc) }) {
            m.hasProfile = true
            m.sender = ps[(pi + 1)...].first(where: { $0.i.role == "AXStaticText" })?.i.value ?? ""
        }
        for p in ps where p.i.role == "AXStaticText" {
            if let t = hhmm(p.i.value) { m.time = t; break }
        }
        let c = content(ps)
        m.kind = c.kind; m.sig = c.sig; m.summary = c.summary
        // 다른 사람 말풍선은 프로필 칸 오른쪽(약 54~65)에서 시작하고, 내 말풍선은 오른쪽 정렬이라 더 오른쪽에서 시작한다.
        m.mine = !m.hasProfile && c.left - wx >= 72
        msgs.append(m)
    }
    // 보낸 사람: 같은 사람이 이어서 보낸 줄에는 이름이 없다. 바로 앞 줄의 보낸 사람을 잇는다.
    var current = "", currentDay = "\u{0}"
    for i in msgs.indices {
        if msgs[i].date != currentDay { current = ""; currentDay = msgs[i].date }
        if msgs[i].mine { msgs[i].sender = ""; current = ""; continue }
        if msgs[i].hasProfile { current = msgs[i].sender } else { msgs[i].sender = current }
    }
    // 시간: 같은 분에 이어 보낸 줄은 마지막 줄에만 시간이 있다. 뒤 줄의 시간을 앞으로 채운다.
    var carry = "", carrySender = "", carryDay = "", carryMine = false
    for i in msgs.indices.reversed() {
        let m = msgs[i]
        if !m.time.isEmpty { carry = m.time; carrySender = m.sender; carryDay = m.date; carryMine = m.mine; continue }
        if !carry.isEmpty && m.sender == carrySender && m.date == carryDay && m.mine == carryMine { msgs[i].time = carry }
        else { carry = "" }
    }
    var seen: [String: Int] = [:]
    for i in msgs.indices {
        let m = msgs[i]
        let base = "\(m.date)|\(m.mine ? "<me>" : m.sender)|\(m.time)|\(m.kind)|\(m.sig)"
        let n = seen[base, default: 0]; seen[base] = n + 1
        let digest = SHA256.hash(data: Data((base + "|\(n)").utf8))
        msgs[i].key = digest.map { String(format: "%02x", $0) }.joined().prefix(16).description
    }
    return (msgs, based, rows)
}

// 방 창은 최근 줄만 불러온다. 오늘 날짜 구분선이 안 불러와졌으면 위로 더 불러온다.
func ensureDay(_ win: AXUIElement, _ date: String) throws -> (msgs: [Msg], based: Bool, rows: [AXUIElement]) {
    var read = try readMessages(win, date)
    for _ in 0..<4 where !read.based {
        let table = try transcript(win)
        guard let (_, bar) = transcriptScroll(table), settable(bar, "AXValue") else { break }
        let before = rowCount(table)
        _ = AXUIElementSetAttributeValue(bar, "AXValue" as CFString, NSNumber(value: 0.0))
        note("load_earlier")
        if !waitFor(2.5, { rowCount(table) > before }) { break }
        read = try readMessages(win, date)
    }
    return read
}

struct Query {
    var room = "", sender = "", date = "", from = "00:00", to = "23:59"
    init(_ r: [String: Any]) throws {
        room = r["room"] as? String ?? ""
        sender = r["sender"] as? String ?? ""
        date = r["date"] as? String ?? ""
        from = r["from"] as? String ?? "00:00"
        to = r["to"] as? String ?? "23:59"
        guard !room.isEmpty, room.utf8.count < 400, !sender.isEmpty, matches(date, "^\\d{4}-\\d{2}-\\d{2}$") != nil,
              matches(from, "^\\d{2}:\\d{2}$") != nil, matches(to, "^\\d{2}:\\d{2}$") != nil else { throw Failure.blocked("bad_request") }
    }
    func pick(_ msgs: [Msg]) -> [Msg] {
        msgs.filter { !$0.mine && $0.date == date && !$0.sender.isEmpty && $0.sender.contains(sender) && !$0.time.isEmpty && $0.time >= from && $0.time <= to }
    }
}
func describe(_ m: Msg) -> [String: Any] { ["key": m.key, "time": m.time, "kind": m.kind, "summary": m.summary, "sender": m.sender] }

func messagesCommand(_ req: [String: Any]) throws -> [String: Any] {
    let q = try Query(req)
    let ax = try kakao()
    let (win, opened) = try openRoom(ax, q.room)
    let bar = (try? transcript(win)).flatMap { transcriptScroll($0)?.bar }
    let scrollBefore = bar.flatMap { attr($0, "AXValue") as? NSNumber }
    defer {
        if opened && (req["keepOpen"] as? Bool) != true { _ = closeRoom(ax, win, q.room) }
        else if let b = bar, let v = scrollBefore { _ = AXUIElementSetAttributeValue(b, "AXValue" as CFString, v) }
    }
    let (msgs, based, rows) = try ensureDay(win, q.date)
    let picked = q.pick(msgs)
    var out: [String: Any] = ["status": "ok", "items": picked.map(describe), "rowsLoaded": rows.count, "rowsRead": msgs.count, "dayFound": based, "openedRoom": opened,
                              "dateSeen": msgs.contains { $0.date == q.date }, "messagesToday": msgs.filter { $0.date == q.date }.count]
    if (req["debug"] as? Bool) == true {
        // 문제 확인용: 이름은 첫 글자와 글자 수만 남긴다.
        out["debug"] = msgs.suffix(60).map { m -> String in
            let who = m.mine ? "나" : (m.sender.isEmpty ? "?" : String(m.sender.prefix(1)) + "·\(m.sender.count)")
            return "\(m.row) \(m.date) \(m.time) \(who) \(m.kind)\(m.hasProfile ? " P" : "")"
        }
    }
    return out
}

// MARK: - 공유(전달)

// 공유 창(AXPopover)은 메뉴를 연 메시지 칸 아래에 붙는다. 창 전체를 뒤지면 느려서, 그 칸과 포커스 위치만 본다.
var shareCell: AXUIElement?
var kakaoAX: AXUIElement?
func popoverIn(_ cell: AXUIElement) -> AXUIElement? { kids(cell).first { role($0) == "AXPopover" } }
func focusedPopover() -> AXUIElement? {
    guard let ax = kakaoAX, let f = attr(ax, "AXFocusedUIElement") else { return nil }
    var el = f as! AXUIElement
    for _ in 0..<8 {
        if role(el) == "AXPopover" { return el }
        guard let p = attr(el, "AXParent") else { return nil }
        el = p as! AXUIElement
    }
    return nil
}
func popover(_ win: AXUIElement, thorough: Bool = false) -> AXUIElement? {
    if let c = shareCell, let p = popoverIn(c) { return p }
    if let p = focusedPopover() { return p }
    guard thorough, let table = try? transcript(win) else { return nil }
    for row in kids(table, "AXVisibleRows") {
        for c in kids(row) where role(c) == "AXCell" { if let p = popoverIn(c) { return p } }
    }
    return nil
}
func button(_ pop: AXUIElement, _ title: String) -> AXUIElement? {
    let b = parts(pop).filter { $0.i.role == "AXButton" && $0.i.title == title }
    return b.count == 1 ? b[0].el : nil
}
func headerCount(_ pop: AXUIElement) -> Int? {
    guard let h = parts(pop).first(where: { $0.i.role == "AXStaticText" })?.i.value,
          let m = matches(h, "^공유 대상 선택(?: (\\d+))?$") else { return nil }
    return Int(m[1]) ?? 0
}
func shareSearch(_ pop: AXUIElement) -> AXUIElement? {
    kids(pop).first { ["AXTextField", "AXSearchField"].contains(role($0)) }
}
func shareList(_ pop: AXUIElement) -> AXUIElement? { find(pop, "AXTable", maxDepth: 3).first }
// 친구 줄: 이름과 체크 표시 그림(common btn check / checkoff)
func friendRow(_ row: AXUIElement) -> (name: String, checked: Bool)? {
    guard let cell = kids(row).first(where: { role($0) == "AXCell" }) else { return nil }
    let ps = parts(cell)
    guard let img = ps.first(where: { $0.i.role == "AXImage" && $0.i.desc.contains("check") }) else { return nil }
    return (ps.first(where: { $0.i.role == "AXStaticText" })?.i.value ?? "", !img.i.desc.contains("checkoff"))
}
func rowName(_ row: AXUIElement) -> String? { friendRow(row)?.name }
func isChecked(_ row: AXUIElement) -> Bool { friendRow(row)?.checked ?? false }
func chipNames(_ pop: AXUIElement) -> [String] {
    kids(pop).filter { role($0) == "AXScrollArea" && find($0, "AXTable", maxDepth: 2).isEmpty }
        .flatMap { parts($0) }.filter { $0.i.role == "AXStaticText" }.map { $0.i.value }
}

func cancelShare(_ win: AXUIElement) {
    guard let pop = popover(win, thorough: true) else { return }
    if let c = button(pop, "취소") { _ = try? perform(c, "AXPress", "share_cancel") }
    else { note("cancel_buttons:" + kids(pop).filter { role($0) == "AXButton" }.map { str($0, "AXTitle") + "/" + str($0, "AXDescription") }.joined(separator: ",")) }
    if !waitFor(2.0, { popover(win) == nil }) {
        _ = AXUIElementPerformAction(pop, "AXCancel" as CFString)
        note("share_cancel_ax")
        waitFor(1.5) { popover(win) == nil }
    }
}

// 메시지 줄을 화면 안으로 옮긴다. 반쯤 가린 줄에 메뉴를 열면 메뉴가 엉뚱한 곳에 떠서 손쉬운 사용으로 잡히지 않는다.
// 카톡 메시지 줄에는 AXScrollToVisible이 없어서, 세로 스크롤 막대 값(0~1)을 맞춘다.
func transcriptScroll(_ table: AXUIElement) -> (scroll: AXUIElement, bar: AXUIElement)? {
    guard let s = attr(table, "AXParent"), let b = attr(s as! AXUIElement, "AXVerticalScrollBar") else { return nil }
    return (s as! AXUIElement, b as! AXUIElement)
}
func reveal(_ table: AXUIElement, _ row: AXUIElement, _ cell: AXUIElement) throws {
    guard let (scroll, bar) = transcriptScroll(table) else { throw Failure.blocked("transcript_scroll_missing") }
    func box() -> CGRect { let c = frame(cell); return c.height > 0 ? c : frame(row) }
    func shown() -> Bool {
        let c = box(), s = frame(scroll)
        guard c.height > 0, s.height > 0 else { return false }
        if c.height <= s.height - 8 { return c.minY >= s.minY + 2 && c.maxY <= s.maxY - 2 }
        return c.minY <= s.minY + 1 && c.maxY >= s.maxY - 1
    }
    if shown() { return }
    for el in [row, cell] where actions(el).contains("AXScrollToVisible") {
        try perform(el, "AXScrollToVisible", "reveal")
        if waitFor(0.8, shown) { return }
        break
    }
    guard settable(bar, "AXValue") else { throw Failure.blocked("transcript_scroll_not_settable") }
    for _ in 0..<5 {
        let tf = frame(table), sf = frame(scroll), cf = box()
        let range = tf.height - sf.height
        guard range > 1, cf.height > 0 else { break }
        let top = cf.minY - tf.minY
        let target = min(max(top - max(0, (sf.height - cf.height) / 2), 0), range)
        _ = AXUIElementSetAttributeValue(bar, "AXValue" as CFString, NSNumber(value: Double(target / range)))
        note("scroll")
        if waitFor(0.7, shown) { return }
    }
    guard shown() else { throw Failure.blocked("message_not_visible") }
}

func openShare(_ ax: AXUIElement, _ win: AXUIElement, _ key: String, _ date: String) throws -> AXUIElement {
    cancelShare(win)
    let (msgs, _, rows) = try readMessages(win, date)
    guard let m = msgs.first(where: { $0.key == key }) else { throw Failure.blocked("message_not_found") }
    let row = rows[m.row]
    guard let cell = kids(row).first(where: { role($0) == "AXCell" }) else { throw Failure.blocked("message_cell_missing") }
    shareCell = cell
    try reveal(try transcript(win), row, cell)
    try perform(cell, "AXShowMenu", "message_menu")
    var item: AXUIElement?
    var menu: AXUIElement?
    waitFor(2.0) {
        let menus = kids(cell).filter { role($0) == "AXMenu" } + kids(ax).filter { role($0) == "AXMenu" }
        menu = menus.first
        item = menus.flatMap { kids($0) }.first { str($0, "AXIdentifier") == "shareMessage:" && enabled($0) }
        return item != nil
    }
    guard let share = item else {
        if let mm = menu { _ = AXUIElementPerformAction(mm, "AXCancel" as CFString) } else { escapeIfKakaoFront() }
        throw Failure.blocked(menu == nil ? "message_menu_not_found" : "share_item_not_found")
    }
    try perform(share, "AXPress", "share_item")
    var pop: AXUIElement?
    waitFor(3.0) { pop = popover(win); return pop != nil }
    guard let p = pop else { throw Failure.blocked("share_window_not_found") }
    guard let tab = kids(p).first(where: { role($0) == "AXButton" && ["친구", "Friends"].contains(str($0, "AXTitle")) }) else {
        cancelShare(win); throw Failure.blocked("share_friend_tab_missing")
    }
    if !isOn(tab, "AXSelected") { try perform(tab, "AXPress", "friend_tab") }
    guard waitFor(1.5, { isOn(tab, "AXSelected") && button(p, "1:1 채팅방") != nil && shareSearch(p) != nil }) else {
        cancelShare(win); throw Failure.blocked("share_friend_tab_not_shown")
    }
    return p
}

// 받는 사람 한 명 고르기. 이름이 정확히 같은 줄이 하나일 때만 고른다.
func pick(_ pop: AXUIElement, _ name: String, _ selectedSoFar: Int) throws -> String {
    guard let field = shareSearch(pop) else { throw Failure.blocked("share_search_missing") }
    try setSearch(field, name)
    Thread.sleep(forTimeInterval: 0.45)
    var found: [AXUIElement] = []
    waitFor(1.5) {
        found = (shareList(pop).map { kids($0, "AXRows") } ?? []).filter { rowName($0) == name }
        return !found.isEmpty
    }
    Thread.sleep(forTimeInterval: 0.2)
    found = (shareList(pop).map { kids($0, "AXRows") } ?? []).filter { rowName($0) == name }
    if found.isEmpty { return "not_found" }
    if found.allSatisfy(isChecked) { return "selected" }
    let row = found.first { !isChecked($0) }!
    guard settable(row, "AXSelected"),
          AXUIElementSetAttributeValue(row, "AXSelected" as CFString, kCFBooleanTrue) == .success else { return "select_failed" }
    note("select")
    guard waitFor(1.5, { isChecked(row) && headerCount(pop) == selectedSoFar + 1 }) else { return "select_failed" }
    // 같은 이름이 둘이면: 다른 줄도 함께 체크됐으면 같은 사람(즐겨찾기 등), 아니면 다른 사람이라 고르지 않는다.
    if found.count > 1 && !found.allSatisfy(isChecked) {
        _ = AXUIElementSetAttributeValue(row, "AXSelected" as CFString, kCFBooleanFalse)
        waitFor(1.0) { !isChecked(row) }
        return "ambiguous"
    }
    return "selected"
}

func forwardCommand(_ req: [String: Any]) throws -> [String: Any] {
    let q = try Query(req)
    let keys = req["keys"] as? [String] ?? []
    let names = (req["recipients"] as? [String] ?? []).filter { !$0.isEmpty }
    let dry = req["dryRun"] as? Bool ?? true
    let batch = max(1, min(req["batch"] as? Int ?? 10, 30))
    guard !keys.isEmpty, !names.isEmpty, names.count <= 300 else { throw Failure.blocked("bad_request") }
    deadline = uptime() + Double(min(900, 40 + keys.count * (20 + names.count * 4)))
    let ax = try kakao()
    kakaoAX = ax
    let (win, opened) = try openRoom(ax, q.room)
    let bar = (try? transcript(win)).flatMap { transcriptScroll($0)?.bar }
    let scrollBefore = bar.flatMap { attr($0, "AXValue") as? NSNumber }
    defer {
        cancelShare(win)
        if opened && (req["keepOpen"] as? Bool) != true { _ = closeRoom(ax, win, q.room) }
        else if let b = bar, let v = scrollBefore { _ = AXUIElementSetAttributeValue(b, "AXValue" as CFString, v) }
    }
    _ = try ensureDay(win, q.date)
    var results: [[String: Any]] = []
    for key in keys {
        var status: [String: String] = [:]
        var error = ""
        var pending = names
        while !pending.isEmpty && error.isEmpty {
            let group = Array(pending.prefix(batch))
            pending.removeFirst(group.count)
            do {
                let pop = try openShare(ax, win, key, q.date)
                var chosen: [String] = []
                for name in group {
                    let s = try pick(pop, name, chosen.count)
                    status[name] = s
                    if s == "selected" { chosen.append(name) }
                }
                if let field = shareSearch(pop) { try? setSearch(field, "") }
                if chosen.isEmpty { cancelShare(win); continue }
                let chips = chipNames(pop)
                guard headerCount(pop) == chosen.count, Set(chosen).isSubset(of: Set(chips)) || chips.isEmpty else {
                    cancelShare(win)
                    for n in chosen { status[n] = "check_failed" }
                    error = "selection_not_verified"
                    break
                }
                if dry {
                    cancelShare(win)
                    for n in chosen { status[n] = "checked" }
                    continue
                }
                guard let one = button(pop, "1:1 채팅방"), enabled(one) else {
                    cancelShare(win)
                    for n in chosen { status[n] = "failed" }
                    error = "one_to_one_unavailable"
                    break
                }
                let before = windows(ax)
                try perform(one, "AXPress", "send_1to1")
                if waitFor(8.0, { popover(win) == nil }) {
                    for n in chosen { status[n] = "sent" }
                    Thread.sleep(forTimeInterval: 0.8)
                    let extra = windows(ax).filter { w in !before.contains { CFEqual($0, w) } }
                    if !extra.isEmpty { note("after_send_windows=\(extra.count)") }
                    for w in extra where chosen.contains(str(w, "AXTitle")) { _ = closeRoom(ax, w, str(w, "AXTitle")) }
                } else {
                    for n in chosen { status[n] = "unknown" }
                    let extra = windows(ax).filter { w in !before.contains { CFEqual($0, w) } }
                    note("after_send_popover_open extra_windows=\(extra.count)")
                    error = "share_not_closed"
                    break
                }
            } catch Failure.blocked(let reason) {
                error = reason
                cancelShare(win)
                for n in group where status[n] == nil || status[n] == "selected" { status[n] = "failed" }
            }
        }
        for n in pending where status[n] == nil { status[n] = "skipped" }
        var r: [String: Any] = ["key": key, "recipients": status]
        if !error.isEmpty { r["error"] = error }
        results.append(r)
    }
    return ["status": "ok", "dryRun": dry, "results": results, "openedRoom": opened]
}

// MARK: - 상태

func statusCommand() -> [String: Any] {
    let trusted = AXIsProcessTrusted()
    let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: kakaoBundle) != nil
    let running = !NSRunningApplication.runningApplications(withBundleIdentifier: kakaoBundle).isEmpty
    var main = false
    if trusted, running, let ax = try? kakao() { main = (try? mainWindow(ax)) != nil }
    var locked = false
    if let d = CGSessionCopyCurrentDictionary() as? [String: Any] { locked = (d["CGSSessionScreenIsLocked"] as? Bool) ?? false }
    return ["status": "ok", "trusted": trusted, "kakaoInstalled": installed, "kakaoRunning": running, "kakaoReady": main, "screenLocked": locked]
}

// MARK: - 실행

func emit(_ v: [String: Any]) {
    var out = v
    out["steps"] = steps
    let data = (try? JSONSerialization.data(withJSONObject: out)) ?? Data("{\"status\":\"failed\",\"reason\":\"encode\"}".utf8)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}
func readRequest() -> [String: Any] {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard data.count < 200_000, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return obj
}

let command = CommandLine.arguments.dropFirst().first ?? ""
if command == "status" { emit(statusCommand()); exit(0) }
if command == "prompt" {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    emit(["status": "ok", "trusted": AXIsProcessTrustedWithOptions(opts)])
    exit(0)
}
guard ["friends", "messages", "forward"].contains(command) else { emit(["status": "blocked", "reason": "unknown_command"]); exit(0) }
guard AXIsProcessTrusted() else { emit(["status": "blocked", "reason": "accessibility_not_trusted"]); exit(0) }
let request = command == "friends" ? [:] : readRequest()
let lockWait = request["lockWait"] as? Double ?? 60
do {
    let fd = try lockUI(wait: lockWait)
    defer { close(fd) }
    deadline = uptime() + 30
    switch command {
    case "friends": emit(try friendsCommand())
    case "messages": emit(try messagesCommand(request))
    default: emit(try forwardCommand(request))
    }
} catch Failure.blocked(let reason) {
    emit(["status": "blocked", "reason": reason])
} catch {
    emit(["status": "failed", "reason": "error"])
}
