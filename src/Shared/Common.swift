// Common.swift
// 后台看门人（killswitchd）和菜单栏小程序（KillSwitch.app）共用的定义。
// 不含任何真实 IP、端口或应用名：这些都来自 config.json。

import Foundation

enum KS {
    static let supportDir = "/Library/Application Support/LocalKillSwitch"
    static let configPath = supportDir + "/config.json"
    static let statePath = supportDir + "/state.json"
    static let rulesPath = supportDir + "/pf.rules"
    /// 国内 IPv4 段列表，allow_cn_direct 打开时使用
    static let cnListPath = supportDir + "/cn_ipv4.txt"
    static let tokenPath = supportDir + "/pf_token"
    static let logDir = "/Library/Logs/LocalKillSwitch"
    static let logPath = logDir + "/killswitch.log"
    static let socketPath = "/var/run/com.local.killswitch.sock"
    static let daemonLabel = "com.local.killswitch"
    static let daemonPlist = "/Library/LaunchDaemons/com.local.killswitch.plist"
    /// pf 子锚点。系统自带 /etc/pf.conf 里已有 anchor "com.apple/*"，
    /// 所以规则放在这里不需要改 pf.conf。
    static let anchor = "com.apple/000.killswitch"
    /// 终端用的离线恢复脚本（同一份也打包在 KillSwitch.app 里）
    static let recoveryScriptPath = supportDir + "/恢复上网.command"
}

// MARK: - 配置

struct RelayServer: Codable, Equatable {
    var ip: String
    var port: Int
    var proto: String
    enum CodingKeys: String, CodingKey { case ip, port, proto = "protocol" }
}

struct ProtectedApp: Codable, Equatable {
    var name: String
    /// 例如 "/Applications/Google Chrome.app"。包内的 Helper/Renderer 进程自动算在内。
    /// 以 "~/" 开头的路径表示每个用户主目录下的同一位置（例如应用装在包外的后台程序）。
    var bundlePaths: [String]
    /// 额外的进程名关键词（不区分大小写），用于包外的后台进程。可为空。
    var processKeywords: [String]?
}

struct Config: Codable, Equatable {
    var relayServers: [RelayServer]
    var protectedApps: [ProtectedApp]
    var allowLan: Bool
    var bootProtection: Bool
    var captiveMinutes: Int
    var tunnelAlertSeconds: Int
    /// 本地模式下发现受保护应用被打开时：warn = 提醒，block_and_kill = 自动关掉，off = 不管。缺省为 warn。
    var localModeGuard: String?

    /// 保护模式下、代理隧道在线时，是否放行直连国内 IP。缺省为 false（只放行代理）。
    var allowCnDirect: Bool?

    var guardPolicy: String { localModeGuard ?? "warn" }

    static func load(path: String = KS.configPath) throws -> Config {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let dec = JSONDecoder()
        dec.keyDecodingStrategy = .convertFromSnakeCase
        return try dec.decode(Config.self, from: data)
    }

    /// 返回 nil 表示配置可用；否则返回给用户看的错误说明。
    func validationError() -> String? {
        if relayServers.isEmpty { return "配置里没有填代理服务器 IP" }
        for r in relayServers {
            if !Config.isValidIPv4(r.ip) { return "代理服务器 IP 格式不对：\(r.ip)" }
            if r.ip.hasPrefix("0.") || r.ip == "203.0.113.10" { return "代理服务器 IP 还是示例值，请重新运行安装程序填写" }
            if !(1...65535).contains(r.port) { return "端口不对：\(r.port)" }
            if r.proto != "tcp" && r.proto != "udp" { return "协议只能是 tcp 或 udp：\(r.proto)" }
        }
        for a in protectedApps {
            for p in a.bundlePaths where !(p.hasPrefix("/") || p.hasPrefix("~/")) || p.contains("\"") {
                return "受保护应用路径不对：\(p)"
            }
        }
        if !["off", "warn", "block_and_kill"].contains(guardPolicy) {
            return "local_mode_guard 只能是 off、warn 或 block_and_kill"
        }
        if captiveMinutes < 1 || captiveMinutes > 30 { return "captive_minutes 应在 1 到 30 之间" }
        return nil
    }

    static func isValidIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for p in parts {
            guard !p.isEmpty, p.count <= 3, p.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(p), n <= 255 else { return false }
        }
        return true
    }
}

// MARK: - 状态（看门人 → 小圆点）

enum Mode: String, Codable {
    case protected   // 保护模式
    case local       // 本地模式（含 Wi-Fi 登录放行）
    case off         // 已关闭（退出小圆点或紧急恢复）
}

struct Status: Codable {
    var mode: Mode
    var tunnelUp: Bool
    var tunnelDownSeconds: Int
    var rulesOK: Bool
    var configError: String?
    var lastError: String?
    var lastRulesRestore: Double?      // 上次自动补回规则的时间（Unix 秒）
    var captiveRemainingSeconds: Int?
    var runningProtected: [String]     // 正在运行的受保护应用名
    var guardEvent: GuardEvent?        // 本地模式下最近一次误启动拦截/提醒
}

struct GuardEvent: Codable, Equatable {
    var names: [String]
    var killed: Bool
    var at: Double
}

// MARK: - 本机通信（Unix socket，一行命令，一段回复）

func ksRequest(_ command: String, timeoutSeconds: Int = 10) -> String? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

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
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
    }
    guard rc == 0 else { return nil }

    var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    let out = Array((command + "\n").utf8)
    let written = out.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
    guard written == out.count else { return nil }

    var result = [UInt8]()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        result.append(contentsOf: buf[0..<n])
    }
    return String(decoding: result, as: UTF8.self)
}

func decodeStatus(_ s: String) -> Status? {
    guard let data = s.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(Status.self, from: data)
}
