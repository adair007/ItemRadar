import Foundation
import Darwin

/// 端口分配：启动前找一个确定可用的端口，避免与其它项目/残留进程抢端口。
enum PortAllocator {
    /// 从 `base` 开始向上探测空闲端口。
    /// - Parameter excluding: 本次启动会话已预定的端口，防止两个项目拿到同一个。
    static func allocate(from base: Int, excluding: Set<Int>, span: Int = 80) -> Int? {
        let lowest = max(1024, base)
        let highest = min(65535, lowest + span)
        if highest >= lowest {
            for port in lowest...highest where !excluding.contains(port) && isFree(port) {
                return port
            }
        }
        // 兜底：高位区间扫一遍，避免 base 附近全被占死时直接失败。
        for port in stride(from: 40000, through: 60000, by: 3) where !excluding.contains(port) && isFree(port) {
            return port
        }
        return nil
    }

    /// 端口是否真正可用：同时尝试绑定 IPv4 与 IPv6 回环。
    /// 只测 127.0.0.1 会漏掉「已被 ::1 的进程占用」的情况，反之亦然。
    static func isFree(_ port: Int) -> Bool {
        guard port > 0 && port < 65536 else { return false }
        return !isReachable(port) && canBindIPv4(port) && canBindIPv6(port)
    }

    /// 端口上是否真的有服务在响应（TCP 连接成功），IPv4 / IPv6 任一可达即算就绪。
    /// 比只看 lsof 是否存在监听更严格：能发现「已监听但绑定在错误地址族」的情况。
    static func isReachable(_ port: Int) -> Bool {
        guard port > 0 && port < 65536 else { return false }
        return canConnectIPv4(port) || canConnectIPv6(port)
    }

    private static func canConnectIPv4(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    private static func canConnectIPv6(_ port: Int) -> Bool {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = in_port_t(UInt16(port)).bigEndian
        addr.sin6_addr = in6addr_loopback

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        return result == 0
    }

    private static func canBindIPv4(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    private static func canBindIPv6(_ port: Int) -> Bool {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return true } // 系统不支持 IPv6 时不作为阻塞条件
        defer { close(fd) }

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = in_port_t(UInt16(port)).bigEndian
        addr.sin6_addr = in6addr_loopback

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        return result == 0
    }
}

/// Web 项目的启动规划：识别框架 → 分配端口 → 改写命令与环境变量。
/// 对支持命令行参数或环境变量指定端口的 Web 服务，启动前分配空闲端口并注入；
/// 多进程编排器（concurrently / turbo / docker compose）保持原命令，由 URLDetector 探测实际端口。
enum WebLauncher {
    struct Plan {
        var command: String
        var env: [String: String]
        var port: Int
        var urlPath: String?

        var url: URL {
            let pathSuffix = (urlPath?.isEmpty == false && urlPath != "/") ? urlPath! : ""
            return URL(string: "http://localhost:\(port)\(pathSuffix)") ?? URL(string: "http://localhost:\(port)")!
        }
    }

    /// 能指定端口的启动方式。
    private enum Style {
        case vite                                      // vite --port N --strictPort --host 127.0.0.1
        case next                                      // next dev -p N -H 127.0.0.1
        case cra                                       // react-scripts：只认 PORT 环境变量
        case cliFlag                                   // vue-cli / astro / nuxt / ng / svelte-kit / vitepress / docusaurus
        case portOnlyFlag                              // parcel / wrangler dev：--port N
        case shortPortFlag(noOpen: Bool)               // serve / http-server / storybook：-p N
        case django                                    // manage.py runserver 127.0.0.1:N
        case php                                       // php -S 127.0.0.1:N
        case flask                                     // flask run --port N --host 127.0.0.1
        case uvicorn                                   // uvicorn --port N --host 127.0.0.1
        case fastapi                                   // fastapi dev/run --port N --host 127.0.0.1
        case streamlit                                 // streamlit run --server.port N --server.address 127.0.0.1
        case httpServer                                // python -m http.server N --bind 127.0.0.1
        case rails                                     // rails server -p N -b 127.0.0.1
        case envScript(envVars: [String], defaultPort: Int?) // 本地脚本读取 PORT / *PORT 环境变量
    }

    /// 为项目生成启动计划；不是可注入端口的 Web 项目时返回 nil。
    static func plan(path: String, command: String, preferredURL: String? = nil, occupied: Set<Int>) -> Plan? {
        guard let script = resolvedScript(path: path, command: command) else { return nil }

        let parsedPreferred = preferredURL.flatMap { URLDetector.normalize($0) }
        let preferredPort = parsedPreferred?.port
        let urlPath = parsedPreferred?.path

        // Docker Compose 若使用 ${VAR:-PORT} 暴露 Web 端口，可通过环境变量自动避开端口冲突
        if matchesRegex(#"(?:^|\s)docker(?:\s+|-)compose\b"#, in: script.lowercased()),
           let composePlan = planDockerCompose(path: path, command: command, preferredPort: preferredPort, urlPath: urlPath, occupied: occupied) {
            return composePlan
        }

        guard let style = styleOf(script, projectPath: path) else { return nil }

        let base = basePort(path: path, command: command, preferredPort: preferredPort, style: style)
        guard let port = PortAllocator.allocate(from: base, excluding: occupied) else { return nil }

        var finalCommand = command
        var env: [String: String] = [
            "PORT": "\(port)",
            "HOST": "127.0.0.1",
            "BROWSER": "none",
            "NO_AUTO_OPEN": "1",
        ]

        switch style {
        case .vite:
            // --strictPort 禁止端口漂移；--host 127.0.0.1 防止只绑 ::1 导致 127.0.0.1 连不上。
            finalCommand = appendArgs(command, "--port \(port) --strictPort --host 127.0.0.1")
        case .next:
            finalCommand = appendArgs(command, "-p \(port) -H 127.0.0.1")
        case .cra:
            break
        case .cliFlag:
            finalCommand = appendArgs(command, "--port \(port) --host 127.0.0.1")
        case .portOnlyFlag:
            finalCommand = appendArgs(command, "--port \(port)")
        case .shortPortFlag(let noOpen):
            finalCommand = appendArgs(command, noOpen ? "-p \(port) --no-open" : "-p \(port)")
        case .django:
            finalCommand = rewriteDjango(command, port: port)
        case .php:
            finalCommand = rewritePHP(command, port: port)
        case .flask, .uvicorn, .fastapi:
            finalCommand = appendArgs(command, "--port \(port) --host 127.0.0.1")
        case .streamlit:
            finalCommand = appendArgs(command, "--server.port \(port) --server.address 127.0.0.1 --server.headless true")
        case .httpServer:
            finalCommand = rewritePythonHTTPServer(command, port: port)
        case .rails:
            finalCommand = appendArgs(command, "-p \(port) -b 127.0.0.1")
        case .envScript(let envVars, _):
            for key in envVars {
                env[key] = "\(port)"
            }
        }

        return Plan(command: finalCommand, env: env, port: port, urlPath: urlPath)
    }

    // MARK: - 命令解析

    /// 还原真正执行的脚本内容：`pnpm run dev` → package.json 里 scripts.dev 的值。
    private static func resolvedScript(path: String, command: String) -> String? {
        let parts = command.split(separator: " ").map(String.init)
        guard let first = parts.first else { return nil }

        guard ["npm", "pnpm", "yarn", "bun"].contains(first) else {
            // 直接执行的命令（vite / python3 manage.py runserver），本身即脚本。
            return command
        }
        let keyIndex = (parts.count > 1 && parts[1] == "run") ? 2 : 1
        guard parts.count > keyIndex else { return nil }
        let key = parts[keyIndex]

        let pkgPath = (path as NSString).appendingPathComponent("package.json")
        guard let data = FileManager.default.contents(atPath: pkgPath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scripts = obj["scripts"] as? [String: String],
              let script = scripts[key] else { return nil }
        return script
    }

    private static func styleOf(_ script: String, projectPath: String) -> Style? {
        let s = script.lowercased()
        // 桌面端 Electron、复合链或多进程编排器不能盲目追加端口参数
        if s.contains("electron-vite") { return nil }
        if isCompoundOrOrchestrator(s) { return nil }

        if hasToken("react-scripts", in: s) { return .cra }
        if hasToken("vite", in: s) { return .vite }
        if hasToken("next", in: s) { return .next }
        if hasToken("vue-cli-service", in: s) || hasToken("astro", in: s)
            || hasToken("nuxt", in: s) || hasToken("nuxi", in: s)
            || hasToken("svelte-kit", in: s) || hasToken("vitepress", in: s)
            || hasToken("docusaurus", in: s) || hasToken("webpack-dev-server", in: s)
            || matchesRegex(#"(?:^|\s)ng\s+serve\b"#, in: s)
            || matchesRegex(#"(?:^|\s)webpack\s+serve\b"#, in: s) {
            return .cliFlag
        }
        if hasToken("parcel", in: s) || matchesRegex(#"(?:^|\s)wrangler\s+dev\b"#, in: s) {
            return .portOnlyFlag
        }
        if hasToken("storybook", in: s) { return .shortPortFlag(noOpen: true) }
        if hasToken("http-server", in: s) || matchesRegex(#"(?:^|\s)(?:npx\s+)?serve(?:\s|$)"#, in: s) {
            return .shortPortFlag(noOpen: false)
        }
        if matchesRegex(#"manage\.py\s+runserver\b"#, in: s) { return .django }
        if matchesRegex(#"(?:^|\s)php\s+-s\b"#, in: s) { return .php }
        if matchesRegex(#"(?:^|\s)flask\s+run\b"#, in: s) { return .flask }
        if hasToken("uvicorn", in: s) { return .uvicorn }
        if matchesRegex(#"(?:^|\s)fastapi\s+(?:dev|run)\b"#, in: s) { return .fastapi }
        if matchesRegex(#"(?:^|\s|\S+/)streamlit\s+run\b"#, in: s) { return .streamlit }
        if matchesRegex(#"-m\s+http\.server\b"#, in: s) { return .httpServer }
        if matchesRegex(#"rails\s+(?:server|s)\b"#, in: s) { return .rails }

        // 检查直接脚本文件（如 tsx src/points-server.ts / python3 server.py）是否通过环境变量读取端口
        if let inspected = inspectLocalScript(script, projectPath: projectPath) {
            return inspected
        }
        return nil
    }

    private static func isCompoundOrOrchestrator(_ s: String) -> Bool {
        if s.contains("&&") || s.contains("||") || s.contains(";") || s.contains("|") {
            return true
        }
        return hasToken("concurrently", in: s)
            || hasToken("npm-run-all", in: s)
            || hasToken("run-p", in: s)
            || hasToken("run-s", in: s)
            || hasToken("turbo", in: s)
            || matchesRegex(#"(?:^|\s)docker(?:\s+|-)compose\b"#, in: s)
    }

    private static func hasToken(_ token: String, in text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: token)
        return matchesRegex(#"(?:^|[\s/\\"'])"# + escaped + #"(?:$|[\s\\"'])"#, in: text)
    }

    private static func matchesRegex(_ pattern: String, in text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private static func planDockerCompose(
        path: String,
        command: String,
        preferredPort: Int?,
        urlPath: String?,
        occupied: Set<Int>
    ) -> Plan? {
        let candidates = ["docker-compose.yml", "docker-compose.yaml", "compose.yml", "compose.yaml"]
        let dbPorts: Set<Int> = [5432, 3306, 6379, 27017]
        let pattern = #"["']?\$\{([A-Z0-9_]+):-(\d{2,5})\}:(\d{2,5})["']?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }

        var matches: [(envVar: String, hostPort: Int, containerPort: Int)] = []
        for name in candidates {
            let filePath = (path as NSString).appendingPathComponent(name)
            guard let text = try? String(contentsOfFile: filePath, encoding: .utf8) else { continue }
            let ns = text as NSString
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges > 3 {
                let envVar = ns.substring(with: m.range(at: 1))
                let hostPort = Int(ns.substring(with: m.range(at: 2))) ?? 0
                let containerPort = Int(ns.substring(with: m.range(at: 3))) ?? 0
                if hostPort >= 80 && hostPort <= 65535 && !dbPorts.contains(containerPort) {
                    matches.append((envVar, hostPort, containerPort))
                }
            }
            break
        }
        guard let target = matches.first(where: { [80, 443, 3000, 5173, 8000, 8080, 8088].contains($0.containerPort) })
                ?? matches.first else {
            return nil
        }
        let base = (preferredPort ?? 0) > 0 ? preferredPort! : target.hostPort
        guard let port = PortAllocator.allocate(from: base, excluding: occupied) else { return nil }
        return Plan(command: command, env: [target.envVar: "\(port)"], port: port, urlPath: urlPath)
    }

    /// 检查 `tsx xxx.ts` / `node xxx.js` / `python3 xxx.py` 指向的本地脚本是否读取 PORT / *PORT 环境变量。
    private static func inspectLocalScript(_ script: String, projectPath: String) -> Style? {
        let tokens = script.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let runners = ["tsx", "ts-node", "node", "bun", "python", "python3"]
        guard let runnerIdx = tokens.firstIndex(where: { token in
            let base = (token as NSString).lastPathComponent.lowercased()
            return runners.contains(base)
        }) else { return nil }

        var targetFile: String?
        for token in tokens.dropFirst(runnerIdx + 1) {
            if token.hasPrefix("-") { continue }
            targetFile = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            break
        }
        guard let rel = targetFile, !rel.isEmpty else { return nil }
        let fullPath = rel.hasPrefix("/") ? rel : (projectPath as NSString).appendingPathComponent(rel)
        guard let data = FileManager.default.contents(atPath: fullPath),
              let content = String(data: data.prefix(65536), encoding: .utf8) else { return nil }

        let envPatterns = [
            #"process\.env\.([A-Z0-9_]*PORT)\b"#,
            #"process\.env\[["']([A-Z0-9_]*PORT)["']\]"#,
            #"os\.(?:getenv|environ\.get)\(\s*["']([A-Z0-9_]*PORT)["']"#,
            #"os\.environ\[["']([A-Z0-9_]*PORT)["']\]"#,
        ]
        var envVars: [String] = []
        for pattern in envPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = content as NSString
            for match in regex.matches(in: content, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges > 1 {
                let name = ns.substring(with: match.range(at: 1))
                if !envVars.contains(name) { envVars.append(name) }
            }
        }
        guard !envVars.isEmpty else { return nil }

        // 尝试从脚本中提取默认端口号（如 `POINTS_PORT ?? 4888` 或 `port=8084`）
        var defaultPort: Int?
        let portPattern = #"(?:PORT|port)\s*(?:\?\?|\|\||=|:|,)\s*(\d{2,5})"#
        if let regex = try? NSRegularExpression(pattern: portPattern),
           let match = regex.firstMatch(in: content, range: NSRange(location: 0, length: (content as NSString).length)),
           match.numberOfRanges > 1 {
            let candidate = Int((content as NSString).substring(with: match.range(at: 1)))
            if let p = candidate, p >= 1024 && p <= 65535 {
                defaultPort = p
            }
        }
        return .envScript(envVars: envVars, defaultPort: defaultPort)
    }

    /// 框架默认端口；手动 url / 命令 / .env / 配置文件里显式指定过则优先用指定值。
    private static func basePort(path: String, command: String, preferredPort: Int?, style: Style) -> Int {
        if let preferredPort, preferredPort > 0 {
            return preferredPort
        }
        if let raw = URLDetector.suggestURL(path: path, command: command),
           let port = URLDetector.normalize(raw)?.port, port > 0 {
            return port
        }
        switch style {
        case .vite: return 5173
        case .next, .cra, .shortPortFlag, .rails: return 3000
        case .cliFlag: return 4200
        case .portOnlyFlag: return 1234
        case .django, .php, .uvicorn, .fastapi, .httpServer: return 8000
        case .flask: return 5000
        case .streamlit: return 8501
        case .envScript(_, let defaultPort): return defaultPort ?? 3000
        }
    }

    /// 追加参数：`npm/pnpm/bun run ...` 这类间接调用需要 `--` 透传，否则参数会被包管理器吞掉。
    private static func appendArgs(_ command: String, _ args: String) -> String {
        let parts = command.split(separator: " ").map(String.init)
        guard let first = parts.first, ["npm", "pnpm", "bun"].contains(first) else {
            return "\(command) \(args)"
        }
        return "\(command) -- \(args)"
    }

    /// django runserver 端口是位置参数，已有 addr:port 时替换，否则追加。
    private static func rewriteDjango(_ command: String, port: Int) -> String {
        let pattern = #"(manage\.py\s+runserver\s+)(?:[^\s:]+:)?\d{2,5}\b"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: command, range: NSRange(location: 0, length: (command as NSString).length)),
           match.numberOfRanges > 1 {
            let ns = command as NSString
            let prefix = ns.substring(with: match.range(at: 1))
            return ns.replacingCharacters(in: match.range, with: "\(prefix)127.0.0.1:\(port)")
        }
        return appendArgs(command, "127.0.0.1:\(port)")
    }

    /// python -m http.server 端口是位置参数，替换或追加（保留 -d <dir> 等参数）。
    private static func rewritePythonHTTPServer(_ command: String, port: Int) -> String {
        let cleaned = command.replacingOccurrences(
            of: #"\s+--bind\s+\S+"#,
            with: "",
            options: .regularExpression
        )
        let pattern = #"(-m\s+http\.server)(?:\s+\d{2,5})?"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: cleaned, range: NSRange(location: 0, length: (cleaned as NSString).length)),
           match.numberOfRanges > 1 {
            let ns = cleaned as NSString
            let prefix = ns.substring(with: match.range(at: 1))
            return ns.replacingCharacters(in: match.range, with: "\(prefix) \(port) --bind 127.0.0.1")
        }
        return "\(cleaned) \(port) --bind 127.0.0.1"
    }

    /// php -S 的端口写在监听地址里，只能替换不能追加。
    private static func rewritePHP(_ command: String, port: Int) -> String {
        let pattern = #"(php\s+-S\s+)([^\s:]+):\d+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return command
        }
        let ns = command as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: command, range: range), match.numberOfRanges > 1 else {
            return command
        }
        let prefix = ns.substring(with: match.range(at: 1))
        return ns.replacingCharacters(in: match.range, with: "\(prefix)127.0.0.1:\(port)")
    }
}
