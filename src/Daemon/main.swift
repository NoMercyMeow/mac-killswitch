// killswitchd —— 后台看门人
// 以 root 身份由 launchd 在开机时启动（/Library/LaunchDaemons/com.local.killswitch.plist）。
// 职责：
//   1. 保护模式下，把 pf 规则加载到独立子锚点，规则丢失时自动补回；
//   2. 每 2 秒检查代理隧道（utun）是否在线，供小圆点显示颜色；
//   3. 切到本地模式前复检受保护应用是否都已退出（门禁）；
//   4. 通过 /var/run/com.local.killswitch.sock 接收小圆点的命令。
// 安全不依赖检测：检测只决定颜色，防泄露靠 pf 规则本身。

import Foundation
import Darwin

// MARK: - 小工具

@discardableResult
func run(_ path: String, _ args: [String]) -> (code: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

func logEvent(_ msg: String) {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: KS.logDir, withIntermediateDirectories: true)
    // 只记事件，不记域名、URL 或流量。超过 5 MB 滚动一次。
    if let attrs = try? fm.attributesOfItem(atPath: KS.logPath),
       let size = attrs[.size] as? Int, size > 5_000_000 {
        try? fm.removeItem(atPath: KS.logPath + ".1")
        try? fm.moveItem(atPath: KS.logPath, toPath: KS.logPath + ".1")
    }
    let f = ISO8601DateFormatter()
    f.timeZone = .current
    let line = "\(f.string(from: Date())) \(msg)\n"
    if let h = FileHandle(forWritingAtPath: KS.logPath) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        h.closeFile()
    } else {
        fm.createFile(atPath: KS.logPath, contents: line.data(using: .utf8))
    }
}

func currentBootTime() -> Int {
    var tv = timeval()
    var size = MemoryLayout<timeval>.size
    sysctlbyname("kern.boottime", &tv, &size, nil, 0)
    return Int(tv.tv_sec)
}

// MARK: - 持久状态（跨重启判断用）

struct PersistState: Codable {
    var mode: Mode
    var bootTime: Int
    var pfToken: String?
    var captiveUntil: Double?
}

// MARK: - 看门人

final class Daemon {
    let q = DispatchQueue(label: "com.local.killswitch.core")

    var config: Config?
    var configError: String?
    var state: PersistState
    var tunnelUp = false
    var tunnelDownSince: Date? = Date()
    var lastError: String?
    var lastRulesRestore: Date?
    var loadedRules: String?          // 当前已加载的规则文本
    var cnListBroken = false          // 国内 IP 列表加载失败过，本次运行内不再使用
    var runningProtected: [(name: String, pid: Int32)] = []
    var guardEvent: GuardEvent?
    var guardSeenPids: Set<Int32> = []      // 本地模式下已经处理过的进程
    var guardTermedPids: Set<Int32> = []    // 已发过正常退出信号、下次还在就强制结束

    init() {
        if let data = FileManager.default.contents(atPath: KS.statePath),
           let s = try? JSONDecoder().decode(PersistState.self, from: data) {
            state = s
        } else {
            state = PersistState(mode: .protected, bootTime: 0, pfToken: nil, captiveUntil: nil)
        }
    }

    func saveState() {
        if let data = try? JSONEncoder().encode(state) {
            FileManager.default.createFile(atPath: KS.statePath, contents: data,
                                           attributes: [.posixPermissions: 0o600])
        }
        if let t = state.pfToken {
            FileManager.default.createFile(atPath: KS.tokenPath, contents: t.data(using: .utf8),
                                           attributes: [.posixPermissions: 0o600])
        } else {
            try? FileManager.default.removeItem(atPath: KS.tokenPath)
        }
    }

    // MARK: 配置

    func reloadConfig() {
        do {
            let c = try Config.load()
            if let err = c.validationError() {
                if configError != err { logEvent("配置有误：\(err)") }
                configError = err
                config = nil
            } else {
                if configError != nil || config == nil { logEvent("配置已加载") }
                configError = nil
                config = c
            }
        } catch {
            let err = "读不了配置文件：\(error.localizedDescription)"
            if configError != err { logEvent(err) }
            configError = err
            config = nil
        }
    }

    // MARK: pf 规则

    /// 当前存在的 utun 接口（编号会变，所以每次现查）。
    func utunInterfaces() -> [String] {
        let r = run("/sbin/ifconfig", ["-l"])
        return r.out.split(whereSeparator: { $0 == " " || $0 == "\n" })
            .map(String.init)
            .filter { $0.hasPrefix("utun") && $0.dropFirst(4).allSatisfy({ $0.isNumber }) }
            .sorted()
    }

    func buildRules(_ c: Config) -> String {
        // 只在代理隧道在线时放行国内 IP：隧道在线时由 Shadowrocket 的规则决定谁能直连，
        // 隧道一断就收回，免得其他程序趁机直连。
        let cnDirect = (c.allowCnDirect ?? false) && tunnelUp && !cnListBroken
            && FileManager.default.fileExists(atPath: KS.cnListPath)
        var lines: [String] = []
        lines.append("# 由 killswitchd 自动生成，请勿手动修改")
        if cnDirect { lines.append("table <ks_cn> persist file \"\(KS.cnListPath)\"") }
        lines.append("pass quick on lo0 all")
        lines.append("block drop out quick inet6 all")
        let tuns = utunInterfaces()
        if !tuns.isEmpty {
            lines.append("pass out quick on { \(tuns.joined(separator: " ")) } inet all")
        }
        for r in c.relayServers {
            lines.append("pass out quick inet proto \(r.proto) to \(r.ip) port \(r.port)")
        }
        lines.append("pass out quick inet proto udp from any port 68 to any port 67")
        if c.allowLan {
            let lan = "{ 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 }"
            lines.append("block drop out quick proto { tcp udp } to \(lan) port { 53 853 }")
            lines.append("pass out quick inet to \(lan)")
        }
        lines.append("block drop out quick proto { tcp udp } to any port { 53 853 }")
        // 放在 DNS 拦截之后、全部拦截之前：国外 IP 仍然只能走代理
        if cnDirect { lines.append("pass out quick inet proto { tcp udp } to <ks_cn>") }
        lines.append("block drop out quick all")
        return lines.joined(separator: "\n") + "\n"
    }

    func pfEnabled() -> Bool {
        run("/sbin/pfctl", ["-s", "info"]).out.contains("Status: Enabled")
    }

    func anchorHasRules() -> Bool {
        run("/sbin/pfctl", ["-a", KS.anchor, "-s", "rules"]).out.contains("block drop out")
    }

    func loadRules(_ rules: String) -> (code: Int32, out: String) {
        FileManager.default.createFile(atPath: KS.rulesPath, contents: rules.data(using: .utf8),
                                       attributes: [.posixPermissions: 0o644])
        return run("/sbin/pfctl", ["-a", KS.anchor, "-f", KS.rulesPath])
    }

    /// 打开保护。flushStates=true 时清空连接状态表，切断本地模式下建立的旧连接。
    @discardableResult
    func enableProtection(flushStates: Bool, reason: String) -> String? {
        guard let c = config else {
            lastError = configError ?? "配置不可用"
            return lastError
        }
        if !pfEnabled() || state.pfToken == nil {
            let r = run("/sbin/pfctl", ["-E"])
            if let m = r.out.range(of: #"Token : (\d+)"#, options: .regularExpression) {
                state.pfToken = String(r.out[m]).components(separatedBy: ": ").last
            }
            if !pfEnabled() {
                return fail("无法启用系统防火墙 pf：\(r.out.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        var rules = buildRules(c)
        var r = loadRules(rules)
        if r.code != 0, rules.contains("<ks_cn>") {
            // 国内 IP 列表有问题时，退回到只放行代理，不能因此失去保护
            logEvent("国内 IP 列表加载失败，已停用国内直连：\(r.out.trimmingCharacters(in: .whitespacesAndNewlines))")
            cnListBroken = true
            rules = buildRules(c)
            r = loadRules(rules)
        }
        if r.code != 0 || !anchorHasRules() {
            return fail("加载规则失败：\(r.out.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        loadedRules = rules
        if flushStates { run("/sbin/pfctl", ["-F", "states"]) }
        lastError = nil
        saveState()
        logEvent("保护规则已加载（\(reason)）")
        return nil
    }

    /// 记录错误；同样的错误只写一次日志，避免每 2 秒刷屏。
    func fail(_ msg: String) -> String {
        if lastError != msg { logEvent(msg) }
        lastError = msg
        return msg
    }

    func disableProtection(reason: String) {
        run("/sbin/pfctl", ["-a", KS.anchor, "-F", "all"])
        if let t = state.pfToken { run("/sbin/pfctl", ["-X", t]) }
        state.pfToken = nil
        loadedRules = nil
        lastError = nil
        saveState()
        logEvent("保护规则已清除（\(reason)）")
    }

    // MARK: 隧道检测

    func checkTunnel() -> Bool {
        let r = run("/sbin/route", ["-n", "get", "default"])
        guard let line = r.out.split(separator: "\n").first(where: { $0.contains("interface:") }) else { return false }
        let iface = line.replacingOccurrences(of: "interface:", with: "").trimmingCharacters(in: .whitespaces)
        guard iface.hasPrefix("utun") else { return false }
        return run("/sbin/ifconfig", [iface]).out.contains("inet ")
    }

    // MARK: 受保护应用

    func scanProtected() -> [(name: String, pid: Int32)] {
        guard let c = config ?? (try? Config.load()) else { return [] }
        let r = run("/bin/ps", ["-axww", "-o", "pid=,comm="])
        var found: [(String, Int32)] = []
        for raw in r.out.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let sp = line.firstIndex(of: " "), let pid = Int32(line[..<sp]) else { continue }
            let path = line[sp...].trimmingCharacters(in: .whitespaces)
            let base = (path as NSString).lastPathComponent.lowercased()
            for app in c.protectedApps {
                let byPath = app.bundlePaths.contains { bp in
                    if bp.hasPrefix("~/") {
                        // 任何用户主目录下的同一位置：/Users/<名字>/<余下部分>
                        let rest = String(bp.dropFirst(1))   // "/Library/..."
                        guard path.hasPrefix("/Users/") else { return false }
                        let afterUsers = path.dropFirst("/Users/".count)
                        guard let slash = afterUsers.firstIndex(of: "/") else { return false }
                        let tail = String(afterUsers[slash...])
                        return tail.hasPrefix(rest.hasSuffix("/") ? rest : rest + "/") || tail == rest
                    }
                    return path.hasPrefix(bp + "/")
                }
                let byKeyword = (app.processKeywords ?? []).contains { !$0.isEmpty && base.contains($0.lowercased()) }
                if byPath || byKeyword { found.append((app.name, pid)); break }
            }
        }
        return found
    }

    func runningNames() -> [String] {
        var seen: [String] = []
        for (n, _) in runningProtected where !seen.contains(n) { seen.append(n) }
        return seen
    }

    // MARK: 定时检查（每 2 秒）

    func tick() {
        reloadConfig()

        // 先查隧道再对规则：国内直连的放行跟着隧道走，断开后要在同一轮里收回
        let up = checkTunnel()
        if up != tunnelUp { logEvent(up ? "代理隧道已连接" : "代理隧道已断开") }
        tunnelUp = up
        if up { tunnelDownSince = nil } else if tunnelDownSince == nil { tunnelDownSince = Date() }

        // Wi-Fi 登录放行到时自动关门
        if state.mode == .local, let until = state.captiveUntil, Date().timeIntervalSince1970 >= until {
            state.mode = .protected
            state.captiveUntil = nil
            saveState()
            logEvent("Wi-Fi 登录放行时间到，自动切回保护模式")
            enableProtection(flushStates: true, reason: "放行到时")
        }

        if state.mode == .protected {
            if let c = config, loadedRules != nil, pfEnabled(), anchorHasRules() {
                // 规则在。utun 接口变了（代理重连换了编号）就重载一次。
                if buildRules(c) != loadedRules {
                    // 收回国内直连时（关掉开关，或隧道断开）要清空连接状态表，否则已建立的直连会继续通
                    let cnTurnedOff = loadedRules?.contains("<ks_cn>") == true && !buildRules(c).contains("<ks_cn>")
                    enableProtection(flushStates: cnTurnedOff, reason: "隧道状态或配置变化")
                }
            } else if config != nil {
                let wasLoaded = loadedRules != nil
                if enableProtection(flushStates: false, reason: wasLoaded ? "发现规则丢失，自动补回" : "启动") == nil, wasLoaded {
                    lastRulesRestore = Date()
                }
            } else {
                lastError = configError
            }
        }

        runningProtected = scanProtected()
        localModeGuardCheck()
    }

    /// 本地模式下的误启动防护：发现受保护应用被打开，按配置提醒或关掉。
    func localModeGuardCheck() {
        guard state.mode == .local, let c = config, c.guardPolicy != "off" else {
            guardSeenPids = []
            guardTermedPids = []
            return
        }
        let current = Set(runningProtected.map { $0.pid })
        guardSeenPids = guardSeenPids.intersection(current)
        guardTermedPids = guardTermedPids.intersection(current)

        if c.guardPolicy == "block_and_kill" {
            var names: [String] = []
            for (name, pid) in runningProtected {
                if guardTermedPids.contains(pid) {
                    kill(pid, SIGKILL)               // 上次请它退出没退，强制结束
                } else {
                    kill(pid, SIGTERM)               // 先正常退出
                    guardTermedPids.insert(pid)
                    if !names.contains(name) { names.append(name) }
                }
            }
            if !names.isEmpty {
                logEvent("本地模式防误开：已关闭 \(names.joined(separator: "、"))")
                guardEvent = GuardEvent(names: names, killed: true, at: Date().timeIntervalSince1970)
            }
        } else {
            let fresh = runningProtected.filter { !guardSeenPids.contains($0.pid) }
            var names: [String] = []
            for (n, _) in fresh where !names.contains(n) { names.append(n) }
            if !names.isEmpty {
                logEvent("本地模式防误开：发现 \(names.joined(separator: "、")) 被打开，已提醒")
                guardEvent = GuardEvent(names: names, killed: false, at: Date().timeIntervalSince1970)
            }
        }
        guardSeenPids.formUnion(current)
    }

    func status() -> Status {
        let rulesOK = state.mode != .protected ? true : (loadedRules != nil && lastError == nil)
        var captive: Int? = nil
        if state.mode == .local, let u = state.captiveUntil {
            captive = max(0, Int(u - Date().timeIntervalSince1970))
        }
        return Status(mode: state.mode,
                      tunnelUp: tunnelUp,
                      tunnelDownSeconds: tunnelDownSince.map { Int(Date().timeIntervalSince($0)) } ?? 0,
                      rulesOK: rulesOK,
                      configError: configError,
                      lastError: lastError,
                      lastRulesRestore: lastRulesRestore?.timeIntervalSince1970,
                      captiveRemainingSeconds: captive,
                      runningProtected: runningNames(),
                      guardEvent: guardEvent)
    }

    // MARK: 命令

    func handle(_ cmd: String) -> String {
        switch cmd {
        case "status":
            let data = (try? JSONEncoder().encode(status())) ?? Data()
            return String(decoding: data, as: UTF8.self)

        case "protect":
            state.mode = .protected
            state.captiveUntil = nil
            saveState()
            return enableProtection(flushStates: true, reason: "切回保护模式").map { "error: \($0)" } ?? "ok"

        case "local", "captive":
            // 门禁：看门人自己再查一遍，不只信小圆点。
            runningProtected = scanProtected()
            let names = runningNames()
            if !names.isEmpty {
                logEvent("门禁拦截：\(names.joined(separator: "、")) 仍在运行")
                return "error: 这些受保护应用还在运行：\(names.joined(separator: "、"))"
            }
            disableProtection(reason: cmd == "captive" ? "Wi-Fi 登录放行" : "切到本地模式")
            state.mode = .local
            if cmd == "captive" {
                let mins = config?.captiveMinutes ?? 3
                state.captiveUntil = Date().timeIntervalSince1970 + Double(mins * 60)
            } else {
                state.captiveUntil = nil
            }
            saveState()
            return "ok"

        case "off":
            disableProtection(reason: "退出小圆点或紧急恢复")
            state.mode = .off
            state.captiveUntil = nil
            saveState()
            return "ok"

        case "kill_protected":
            runningProtected = scanProtected()
            for (name, pid) in runningProtected {
                kill(pid, SIGKILL)
                logEvent("强制退出：\(name)（pid \(pid)）")
            }
            return "ok"

        default:
            return "error: 未知命令"
        }
    }

    // MARK: 启动

    func start() {
        signal(SIGPIPE, SIG_IGN)
        try? FileManager.default.createDirectory(atPath: KS.supportDir, withIntermediateDirectories: true)
        q.sync {
            reloadConfig()
            let boot = currentBootTime()
            if state.bootTime != boot {
                // 新的一次开机：按配置决定是否直接进入保护模式。
                let wantProtect = config?.bootProtection ?? true
                state.mode = wantProtect ? .protected : .local
                state.bootTime = boot
                state.pfToken = nil          // 旧 token 随重启失效
                state.captiveUntil = nil
                logEvent("开机启动，模式：\(state.mode.rawValue)")
            } else {
                logEvent("看门人重新启动，沿用模式：\(state.mode.rawValue)")
            }
            saveState()
            if state.mode == .protected {
                enableProtection(flushStates: false, reason: "启动")
            }
        }
        startServer()
        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now(), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        dispatchMain()
    }

    func startServer() {
        unlink(KS.socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { logEvent("无法创建通信 socket"); exit(1) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(KS.socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            let n = min(pathBytes.count, buf.count - 1)
            for i in 0..<n { buf[i] = pathBytes[i] }
            buf[n] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard rc == 0, listen(fd, 8) == 0 else { logEvent("无法监听通信 socket"); exit(1) }
        // 只有 root 和管理员组（gid 80）能发命令。
        chown(KS.socketPath, 0, 80)
        chmod(KS.socketPath, 0o660)

        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { continue }
                var tv = timeval(tv_sec: 5, tv_usec: 0)
                setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var buf = [UInt8](repeating: 0, count: 256)
                var input = [UInt8]()
                while input.count < 256 && !input.contains(10) {
                    let n = read(c, &buf, buf.count)
                    if n <= 0 { break }
                    input.append(contentsOf: buf[0..<n])
                }
                let cmd = String(decoding: input, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let reply = self?.q.sync { self?.handle(cmd) ?? "error" } ?? "error"
                let out = Array(reply.utf8)
                _ = out.withUnsafeBufferPointer { write(c, $0.baseAddress, $0.count) }
                close(c)
            }
        }
    }
}

Daemon().start()
