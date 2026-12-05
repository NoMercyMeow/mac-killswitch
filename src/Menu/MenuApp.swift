// KillSwitch.app —— 菜单栏小圆点
// 以普通用户身份运行，只负责显示状态和发命令；真正干活的是后台看门人 killswitchd。
// 退出小圆点 = 关闭保护（用户的选择，退出时不做检查）。

import SwiftUI
import AppKit

@MainActor
final class Model: ObservableObject {
    static let shared = Model()

    @Published var status: Status?
    @Published var daemonReachable = true
    @Published var busy = false

    private var timer: Timer?
    private var notifiedTunnelDown = false
    private var lastRestoreSeen: Double?
    private var firstPoll = true
    private var lastGuardSeen: Double?

    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.poll() }
        }
        Task { await poll() }
    }

    // MARK: 和看门人通信（放到后台线程，不卡界面）

    nonisolated func send(_ cmd: String) async -> String? {
        await Task.detached { ksRequest(cmd) }.value
    }

    func fetchStatus() async -> Status? {
        guard let s = await send("status") else { return nil }
        return decodeStatus(s)
    }

    func poll() async {
        let s = await fetchStatus()
        daemonReachable = (s != nil)
        guard let s else { status = nil; return }

        // 刚打开小圆点时，如果保护是关着的（之前退出过），就重新打开保护。
        if firstPoll {
            firstPoll = false
            lastRestoreSeen = s.lastRulesRestore
            lastGuardSeen = s.guardEvent?.at
            if s.mode == .off {
                _ = await send("protect")
                status = await fetchStatus() ?? s
                return
            }
        }

        // 代理断线提醒
        let alertAfter = (try? Config.load().tunnelAlertSeconds) ?? 3
        if s.mode == .protected && !s.tunnelUp && s.tunnelDownSeconds >= alertAfter {
            if !notifiedTunnelDown {
                notify("代理已断开，已断网保护。你的真实 IP 不会泄露。")
                notifiedTunnelDown = true
            }
        } else if s.tunnelUp {
            if notifiedTunnelDown { notify("代理已恢复，可以正常上网了。") }
            notifiedTunnelDown = false
        }

        // 规则被系统清掉后自动补回的提醒
        if let r = s.lastRulesRestore, r != lastRestoreSeen {
            lastRestoreSeen = r
            notify("发现保护规则丢失（可能是系统更新），已自动补回。")
        }
        // 本地模式下误开受保护应用
        if let g = s.guardEvent, g.at != lastGuardSeen {
            lastGuardSeen = g.at
            let names = g.names.joined(separator: "、")
            if g.killed {
                notify("当前是本地模式，已自动关闭 \(names)。请先切回保护模式再打开。")
            } else {
                notify("当前是本地模式，\(names) 正在用你的真实 IP！")
                status = s
                let back = confirm("\(names) 正在用你的真实 IP",
                                   "当前是本地模式，没有保护。\n请退出它，或者现在切回保护模式。",
                                   okTitle: "切回保护模式")
                if back { switchToProtected() }
                return
            }
        }
        status = s
    }

    // MARK: 显示

    var iconState: IconState {
        guard daemonReachable, let s = status else { return .error }
        if s.configError != nil || !s.rulesOK { return .error }
        switch s.mode {
        case .protected: return s.tunnelUp ? .ok : .blocked
        case .local, .off: return .local
        }
    }

    var summary: String {
        guard daemonReachable, let s = status else { return "保护已停用（后台程序没有运行）" }
        if let e = s.configError { return "配置有问题：\(e)" }
        if !s.rulesOK { return "保护规则出错：\(s.lastError ?? "未知原因")" }
        switch s.mode {
        case .protected:
            return s.tunnelUp ? "保护中，代理正常" : "保护中，代理未连接，已断网拦截"
        case .local:
            if let c = s.captiveRemainingSeconds {
                return "Wi-Fi 登录放行中，\(c / 60) 分 \(c % 60) 秒后自动恢复保护"
            }
            return "本地模式（没有保护）"
        case .off:
            return "保护已关闭"
        }
    }

    // MARK: 动作

    func switchToLocal(captive: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            guard var running = (await fetchStatus())?.runningProtected else {
                alert("连不上后台程序", "请稍后再试，或使用紧急恢复。")
                return
            }
            if !running.isEmpty {
                let ok = confirm("这些受保护的应用还开着",
                                 "\(running.map { "• " + $0 }.joined(separator: "\n"))\n\n切换前必须先完全退出它们，否则它们会直接用你的真实 IP。",
                                 okTitle: "帮我退出并切换")
                if !ok { return }
                quitProtectedApps()
                for _ in 0..<15 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    running = (await fetchStatus())?.runningProtected ?? running
                    if running.isEmpty { break }
                }
                if !running.isEmpty {
                    let force = confirm("这些应用还没退出",
                                        "\(running.map { "• " + $0 }.joined(separator: "\n"))\n\n要强制退出吗？未保存的内容可能会丢失。",
                                        okTitle: "强制退出")
                    if !force { return }
                    _ = await send("kill_protected")
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    running = (await fetchStatus())?.runningProtected ?? running
                    if !running.isEmpty {
                        alert("没能退出这些应用", running.joined(separator: "、") + "\n保护模式保持不变。")
                        return
                    }
                }
            }
            let r = await send(captive ? "captive" : "local")
            if r != "ok" { alert("没有切换", (r ?? "连不上后台程序").replacingOccurrences(of: "error: ", with: "")) }
            await poll()
        }
    }

    func switchToProtected() {
        Task {
            let r = await send("protect")
            if r != "ok" { alert("切换失败", (r ?? "连不上后台程序").replacingOccurrences(of: "error: ", with: "")) }
            await poll()
        }
    }

    func emergencyRestore() {
        guard confirm("紧急恢复", "会立刻清除所有保护规则，恢复正常上网。受保护的应用会直接用你的真实 IP。\n\n再次打开保护：点“切换到保护模式”，或重新打开小圆点。",
                      okTitle: "清除规则") else { return }
        Task {
            // 先请后台程序清除；它没反应（卡死或已停止）就直接运行打包在程序里的恢复脚本
            if await send("off") != "ok" { hardRecover() }
            await poll()
        }
    }

    /// 保底恢复：用管理员密码运行 KillSwitch.app 里自带的恢复脚本，不依赖后台程序。
    func hardRecover() {
        let bundled = Bundle.main.path(forResource: "恢复上网", ofType: "command") ?? KS.recoveryScriptPath
        let safe = bundled.replacingOccurrences(of: "'", with: "")
        let script = "do shell script \"/bin/bash '\(safe)' --no-wait\" with administrator privileges"
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
        if err != nil {
            alert("没有恢复", "没有输入密码，或者恢复出错了。\n最后的办法：打开“终端”，运行 README 里的那一行恢复命令。")
        } else {
            alert("已恢复上网", "保护规则已全部清除，后台程序已停止。\n想重新开启保护：点菜单栏图标 →“重新开启保护”。")
        }
    }

    /// 手动打开 KillSwitch（聚焦搜索、启动台、访达）时弹出的快捷面板：看状态，必要时一键恢复上网。
    func showQuickPanel() {
        Task {
            let s = await fetchStatus()
            daemonReachable = (s != nil)
            if let s { status = s }
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "断网保护"
            if s == nil {
                a.informativeText = "后台程序没有运行，现在没有保护。"
                a.addButton(withTitle: "好")
                a.addButton(withTitle: "重新开启保护")
                if a.runModal() == .alertSecondButtonReturn { restartDaemon() }
                return
            }
            a.informativeText = summary + "\n\n上不了网的话，可以在这里一键恢复。"
            a.addButton(withTitle: "好")
            a.addButton(withTitle: "紧急恢复（清除所有规则）")
            if a.runModal() == .alertSecondButtonReturn { emergencyRestore() }
        }
    }

    /// 退出小圆点 = 关闭保护，不做检查。
    func quitAndDisable() {
        Task {
            _ = await send("off")
            NSApp.terminate(nil)
        }
    }

    /// 后台程序被紧急恢复脚本停掉后，用管理员密码重新开启。
    func restartDaemon() {
        let script = "do shell script \"launchctl enable system/\(KS.daemonLabel); launchctl bootstrap system \(KS.daemonPlist)\" with administrator privileges"
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            firstPoll = true
            await poll()
        }
    }

    func quitProtectedApps() {
        guard let c = try? Config.load() else { return }
        let paths = Set(c.protectedApps.flatMap { $0.bundlePaths })
        for app in NSWorkspace.shared.runningApplications {
            if let p = app.bundleURL?.path, paths.contains(p) {
                app.terminate()   // 等同于 Command + Q
            }
        }
    }

    func openConfigFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: KS.supportDir))
    }

    /// 卸载：两次确认后，用管理员密码运行 uninstall.sh，删除所有相关文件，然后退出。
    func uninstallAll() {
        guard confirm("卸载断网保护？",
                      "会清除所有保护规则，并删除断网保护装的全部文件：后台程序、菜单栏小圆点、配置、日志和“恢复上网”文件。\n\n卸载后受保护的应用会直接用你的真实 IP。",
                      okTitle: "继续") else { return }
        guard confirmDestructive("再确认一次：真的要卸载吗？",
                                 "这一步不能撤销。以后想用，需要重新运行安装程序。",
                                 okTitle: "确认卸载") else { return }
        let home = NSHomeDirectory().replacingOccurrences(of: "'", with: "")
        let cmd = "/bin/bash '\(KS.supportDir)/uninstall.sh' --from-app \(getuid()) '\(home)'"
        let script = "do shell script \"\(cmd)\" with administrator privileges"
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
        if err != nil {
            alert("没有卸载", "没有输入密码，或者卸载出错了。什么都没删。")
            return
        }
        alert("卸载完成", "断网保护已经全部删除，网络已恢复正常。")
        NSApp.terminate(nil)
    }

    func openLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: KS.logPath))
    }

    // MARK: 弹窗与通知

    func confirm(_ title: String, _ text: String, okTitle: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: okTitle)
        a.addButton(withTitle: "取消")
        return a.runModal() == .alertFirstButtonReturn
    }

    func confirmDestructive(_ title: String, _ text: String, okTitle: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: "取消")          // 默认按钮是“取消”，防止误按回车
        let ok = a.addButton(withTitle: okTitle)
        ok.hasDestructiveAction = true
        return a.runModal() == .alertSecondButtonReturn
    }

    func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }

    func notify(_ text: String) {
        let safe = text.replacingOccurrences(of: "\"", with: "'")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "display notification \"\(safe)\" with title \"断网保护\""]
        try? p.run()
    }
}

// MARK: - 图标（A 原生简约风格：盾牌轮廓 + 状态色点）

enum IconState: CaseIterable {
    case ok, blocked, local, error

    var dotColor: NSColor? {
        switch self {
        case .ok: return .systemGreen
        case .blocked: return .systemOrange
        case .local: return nil
        case .error: return .systemRed
        }
    }
}

enum Icons {
    /// 菜单栏图标。用 drawingHandler 绘制，深色/浅色菜单栏都会自动用对的线条颜色。
    static let menuBar: [IconState: NSImage] = {
        var d: [IconState: NSImage] = [:]
        for st in IconState.allCases { d[st] = makeMenuBar(st) }
        return d
    }()

    static let dots: [IconState: NSImage] = {
        var d: [IconState: NSImage] = [:]
        for st in IconState.allCases { d[st] = makeDot(st) }
        return d
    }()

    private static func makeMenuBar(_ st: IconState) -> NSImage {
        let img = NSImage(size: NSSize(width: 22, height: 18), flipped: true) { _ in
            // 与预览图相同的盾牌：24×24 坐标系里的路径，缩放到 18 点高
            let s: CGFloat = 0.75, ox: CGFloat = 1
            func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: ox + x * s, y: y * s) }
            let p = NSBezierPath()
            p.move(to: pt(12, 3)); p.line(to: pt(19, 5.5)); p.line(to: pt(19, 11))
            p.curve(to: pt(12, 20.5), controlPoint1: pt(19, 15.5), controlPoint2: pt(16, 18.8))
            p.curve(to: pt(5, 11), controlPoint1: pt(8, 18.8), controlPoint2: pt(5, 15.5))
            p.line(to: pt(5, 5.5)); p.close()
            p.lineWidth = 1.5
            p.lineJoinStyle = .round
            if st == .local {
                var dash: [CGFloat] = [2.4, 1.8]
                p.setLineDash(&dash, count: 2, phase: 0)
            }
            NSColor.labelColor.setStroke()
            p.stroke()
            if let c = st.dotColor {
                let dot = NSRect(x: 12.5, y: 9.5, width: 8, height: 8)
                // 先挖出一圈空隙，让色点和盾牌线条分开
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                c.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            return true
        }
        img.isTemplate = false
        return img
    }

    private static func makeDot(_ st: IconState) -> NSImage {
        let img = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { r in
            let dot = r.insetBy(dx: 1, dy: 1)
            if let c = st.dotColor {
                c.setFill()
                NSBezierPath(ovalIn: dot).fill()
            } else {
                NSColor.secondaryLabelColor.setStroke()
                let p = NSBezierPath(ovalIn: dot.insetBy(dx: 0.5, dy: 0.5))
                p.lineWidth = 1
                p.stroke()
            }
            return true
        }
        img.isTemplate = false
        return img
    }
}

struct MenuContent: View {
    @ObservedObject var model: Model

    var body: some View {
        // 第一组：状态
        Label {
            Text(model.summary)
        } icon: {
            Image(nsImage: Icons.dots[model.iconState]!)
        }
        Divider()

        if !model.daemonReachable {
            Button("重新开启保护（需要开机密码）") { model.restartDaemon() }
        } else if let s = model.status {
            switch s.mode {
            case .protected:
                Button("切换到本地模式") { model.switchToLocal(captive: false) }
                Button("Wi-Fi 登录放行 \((try? Config.load().captiveMinutes) ?? 3) 分钟") { model.switchToLocal(captive: true) }
            case .local, .off:
                Button("切换到保护模式") { model.switchToProtected() }
            }

            Menu("受保护应用") {
                if s.runningProtected.isEmpty {
                    Text("都没有在运行")
                } else {
                    ForEach(s.runningProtected, id: \.self) { Text("运行中：\($0)") }
                }
            }
        }

        Divider()
        // 第三组：应急
        Button("紧急恢复（清除所有规则）") { model.emergencyRestore() }
        Divider()
        // 第四组：其他
        Menu("更多") {
            Button("打开配置文件夹") { model.openConfigFolder() }
            Button("查看日志") { model.openLog() }
            Divider()
            Button("卸载断网保护…") { model.uninstallAll() }
        }
        Button("退出（同时关闭保护）") { model.quitAndDisable() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // 开机登录时自动启动会带 --login，不打扰；用户手动打开时弹出快捷面板
        if !CommandLine.arguments.contains("--login") {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 800_000_000)
                Model.shared.showQuickPanel()
            }
        }
    }

    /// 程序已在运行时，用户再次打开它（例如聚焦搜索 KillSwitch）
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Task { @MainActor in Model.shared.showQuickPanel() }
        return false
    }
}

@main
struct KillSwitchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = Model.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(nsImage: Icons.menuBar[model.iconState]!)
        }
    }
}
