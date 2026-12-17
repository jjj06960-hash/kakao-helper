import AppKit
import WebKit

// 카톡도우미 앱.
//   --service : 로그인할 때 launchd가 실행한다. 파이썬 서비스(예약 실행·관리자 화면)를 자식으로 띄우고 지켜본다.
//               카톡 조작 권한(손쉬운 사용, macOS 27부터는 '기기 제어 및 데이터 접근')은 이 앱 이름으로 받고, 자식 프로세스들이 그 권한을 그대로 쓴다.
//   (인자 없음) : 관리자 화면 창을 연다.
// 이 파일이 바뀌면 앱을 다시 만들어야 하고, 그러면 권한을 다시 켜야 한다. 꼭 필요할 때만 고친다.

let env = ProcessInfo.processInfo.environment
let port = Int(env["KH_PORT"] ?? "") ?? 47321
let label = env["KH_LABEL"] ?? "local.kakaohelper.agent"
let support = env["KH_DATA"] ?? (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/KakaoHelper")
var signalSources: [DispatchSourceSignal] = []
var childEnv = env

// 자식 프로세스 띄우기. 시그널 설정은 기본값으로 돌려서 넘긴다(그래야 pkill 등으로 끌 수 있다).
func spawnProcess(_ args: [String], quiet: Bool) -> pid_t? {
    let cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
    let cEnv: [UnsafeMutablePointer<CChar>?] = childEnv.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { cArgs.forEach { free($0) }; cEnv.forEach { free($0) } }
    var attr: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    var all: sigset_t = ~0
    var none: sigset_t = 0
    posix_spawnattr_setsigdefault(&attr, &all)
    posix_spawnattr_setsigmask(&attr, &none)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
    var actions: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    if quiet {
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    }
    var pid: pid_t = 0
    return posix_spawn(&pid, args[0], &actions, &attr, cArgs, cEnv) == 0 ? pid : nil
}

// 권한 안내 창(agent-desktop)은 '끌어다 놓을 앱'으로 자기를 띄운 앱을 보여 준다.
// 파이썬이 띄우면 'Python'이 보이므로, 파이썬이 신호(SIGUSR1)를 보내면 이 앱이 직접 띄운다.
func startGuide() {
    let tool = support + "/agent-desktop/agent-desktop"
    guard FileManager.default.isExecutableFile(atPath: tool), let pid = spawnProcess([tool, "permissions", "--guide"], quiet: true) else { return }
    DispatchQueue.global().async {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    }
}

func runService() -> Never {
    let script = support + "/app/kakao_helper.py"
    childEnv["PYTHONUTF8"] = "1"
    childEnv["PYTHONDONTWRITEBYTECODE"] = "1"
    childEnv["LANG"] = childEnv["LANG"] ?? "ko_KR.UTF-8"
    childEnv["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    childEnv["KH_LAUNCHER_PID"] = String(getpid())
    var python: pid_t = 0
    for sig in [SIGTERM, SIGINT, SIGHUP, SIGUSR1] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            if sig == SIGUSR1 { startGuide() } else if python > 0 { kill(python, SIGTERM) }
        }
        source.resume()
        signalSources.append(source)
    }
    guard let pid = spawnProcess(["/usr/bin/python3", "-B", script, "serve"], quiet: false) else {
        sleep(10)
        exit(1)
    }
    python = pid
    DispatchQueue.global().async {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        exit((status & 0x7f) == 0 ? (status >> 8) & 0xff : 1)
    }
    dispatchMain()
}

final class Delegate: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate {
    var window: NSWindow!
    var web: WKWebView!
    var tries = 0
    let home = URL(string: "http://127.0.0.1:\(port)/")!

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 880, height: 780), configuration: config)
        web.navigationDelegate = self
        web.uiDelegate = self
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 780),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "카톡도우미"
        window.minSize = NSSize(width: 520, height: 520)
        window.contentView = web
        window.center()
        window.setFrameAutosaveName("KakaoHelperMain")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        connect()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return true
    }

    func connect() {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
        request.timeoutInterval = 2
        URLSession.shared.dataTask(with: request) { _, response, _ in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
            DispatchQueue.main.async {
                if ok {
                    self.web.load(URLRequest(url: self.home))
                    return
                }
                self.tries += 1
                if self.tries == 1 { self.startService() }
                if self.tries <= 20 {
                    self.show("카톡도우미를 켜는 중이에요…", retry: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.connect() }
                } else {
                    self.show("카톡도우미가 켜지지 않았어요. 설치 명령을 다시 실행하거나, 잠시 뒤 다시 시도해 주세요.", retry: true)
                }
            }
        }.resume()
    }

    func startService() {
        let target = "gui/\(getuid())/\(label)"
        if launchctl(["kickstart", target]) != 0 {
            let plist = NSHomeDirectory() + "/Library/LaunchAgents/\(label).plist"
            _ = launchctl(["bootstrap", "gui/\(getuid())", plist])
        }
    }

    func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    func show(_ message: String, retry: Bool) {
        let button = retry ? "<p><a href=\"kh-retry:now\">다시 시도</a></p>" : ""
        web.loadHTMLString("""
            <html><body style="font:15px -apple-system;color:#191f28;background:#f2f4f6;display:flex;align-items:center;justify-content:center;height:90vh">
            <div style="background:#fff;border-radius:16px;padding:28px 32px;max-width:420px;text-align:center"><p>\(message)</p>\(button)</div></body></html>
            """, baseURL: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if url.scheme == "kh-retry" {
            tries = 0
            connect()
            return decisionHandler(.cancel)
        }
        if url.scheme == "about" || (url.host == "127.0.0.1" && url.port == port) {
            return decisionHandler(.allow)
        }
        if url.scheme == "https" || url.scheme == "http" { NSWorkspace.shared.open(url) }
        decisionHandler(.cancel)
    }

    // window.open(...)은 기본 브라우저로 연다(Claude·ChatGPT로 이동).
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, url.scheme == "https" { NSWorkspace.shared.open(url) }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
        completionHandler()
    }

    func buildMenu() {
        let main = NSMenu()
        func add(_ title: String, _ items: [(String, Selector?, String)]) {
            let top = NSMenuItem()
            let menu = NSMenu(title: title)
            for (name, action, key) in items {
                if action == nil { menu.addItem(.separator()); continue }
                menu.addItem(withTitle: name, action: action, keyEquivalent: key)
            }
            top.submenu = menu
            main.addItem(top)
        }
        add("카톡도우미", [("카톡도우미 숨기기", #selector(NSApplication.hide(_:)), "h"), ("", nil, ""),
                         ("카톡도우미 종료", #selector(NSApplication.terminate(_:)), "q")])
        add("편집", [("실행 취소", Selector(("undo:")), "z"), ("", nil, ""), ("오려두기", #selector(NSText.cut(_:)), "x"),
                   ("복사하기", #selector(NSText.copy(_:)), "c"), ("붙여넣기", #selector(NSText.paste(_:)), "v"),
                   ("전체 선택", #selector(NSText.selectAll(_:)), "a")])
        add("보기", [("새로 고침", #selector(reload), "r")])
        add("윈도우", [("최소화", #selector(NSWindow.miniaturize(_:)), "m"), ("닫기", #selector(NSWindow.performClose(_:)), "w")])
        NSApp.mainMenu = main
    }

    @objc func reload() {
        tries = 0
        connect()
    }
}

if CommandLine.arguments.contains("--service") { runService() }
let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
