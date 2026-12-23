import Foundation
import Darwin

/// 探测一个已启动服务对外提供的网页地址。
/// 优先级：手动配置的 url → 日志/进程树/Docker 探测到的可访问 Web 地址。
/// 当有多个端口时，优先通过 HTTP 探测区分 Web 页面（text/html / 重定向）与纯 API/调试端口。
enum URLDetector {
    /// 常见开发端口，按优先级从高到低排列。
    static let preferredPorts: [Int] = [3000, 5173, 8080, 8000, 4200, 5000, 4000, 8501, 3001, 3002, 9000, 6006]
    /// 已知非 Web UI 的调试/数据库端口（除非 HTTP 探测明确返回网页，否则不自动打开）。
    private static let nonWebPorts: Set<Int> = [5432, 3306, 6379, 27017, 9229, 9222, 11434]

    enum HTTPProbeResult: Equatable {
        case notHTTP
        case unavailable         // 502 / 503：代理或后端仍在启动中，稍后再试
        case http
        case html(path: String)  // 探测到的网页路径（如 "/" 或 FastAPI 的 "/docs"）
    }

    /// 异步探测 URL，通过 completion 回调返回结果，避免阻塞线程。
    /// completion 始终在主线程回调，调用方可直接更新 UI。
    static func detect(
        manualURL: String?,
        logFile: String,
        pid: Int32,
        projectPath: String? = nil,
        command: String? = nil,
        timeout: TimeInterval = Timing.urlDetectTimeout,
        isAlive: (() -> Bool)? = nil,
        completion: @escaping (URL?) -> Void
    ) {
        let finish: (URL?) -> Void = { url in
            DispatchQueue.main.async { completion(url) }
        }
        // 1) 手动配置
        if let raw = manualURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let url = normalize(raw) {
            finish(fixLocalhost(url))
            return
        }

        // 2) 统一异步轮询：增量日志 + 整棵进程树监听端口 + Docker 映射端口 + HTTP 探测
        var logURLs: [URL] = []
        var fileOffset: UInt64 = 0
        var tick = 0
        let composePorts = (projectPath != nil && isDockerComposeCommand(command))
            ? dockerComposePublishedPorts(in: projectPath!)
            : []
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let deadline = DispatchTime.now() + timeout

        timer.setEventHandler { [timer] in
            tick += 1
            let (found, newOffset) = newURLsInFile(logFile, fromOffset: fileOffset)
            fileOffset = newOffset
            for url in found where !logURLs.contains(url) {
                logURLs.append(url)
            }

            // 收集当前候选端口（日志里出现的 + 进程树监听的 + docker compose 映射的）
            let treePorts = (tick % 2 == 1 || !logURLs.isEmpty) ? listeningPorts(inTreeOf: pid) : []
            let elapsed = Double(tick) * 0.5

            if let readyURL = pickReadyWebURL(
                logURLs: logURLs,
                treePorts: treePorts,
                composePorts: composePorts,
                allowNonHTMLAfterDelay: elapsed >= 2.0
            ) {
                timer.cancel()
                finish(fixLocalhost(readyURL))
                return
            }

            let treeAlive = isAlive?() ?? ProcessRunner.isTreeAlive(rootPID: pid)
            let timedOut = DispatchTime.now() >= deadline
            if !treeAlive || timedOut {
                timer.cancel()
                let finalTreePorts = listeningPorts(inTreeOf: pid)
                let fallback = pickReadyWebURL(
                    logURLs: logURLs,
                    treePorts: finalTreePorts,
                    composePorts: composePorts,
                    allowNonHTMLAfterDelay: true
                ) ?? bestURL(from: logURLs) ?? bestPort(from: finalTreePorts).flatMap { URL(string: "http://localhost:\($0)") }
                finish(fallback.map(fixLocalhost))
            }
        }

        timer.schedule(deadline: .now() + .milliseconds(300), repeating: .milliseconds(500))
        timer.resume()
    }

    /// 从日志 URL 与监听端口中挑选一个「已就绪且像 Web 端」的地址；尚未就绪则返回 nil。
    private static func pickReadyWebURL(
        logURLs: [URL],
        treePorts: [Int],
        composePorts: [Int],
        allowNonHTMLAfterDelay: Bool
    ) -> URL? {
        // 日志里匹配到的 URL，若其端口已可达，按 HTML > HTTP > 常用端口排序
        var urlByPort: [Int: URL] = [:]
        for url in logURLs {
            if let port = url.port, urlByPort[port] == nil {
                urlByPort[port] = url
            }
        }

        var candidatePorts: [Int] = []
        for p in logURLs.compactMap({ $0.port }) + treePorts + composePorts {
            if !candidatePorts.contains(p) {
                candidatePorts.append(p)
            }
        }

        var htmlPorts: [Int] = []
        var htmlPathByPort: [Int: String] = [:]
        var httpPorts: [Int] = []
        for port in candidatePorts where PortAllocator.isReachable(port) {
            switch httpProbe(port: port) {
            case .html(let detectedPath):
                htmlPorts.append(port)
                htmlPathByPort[port] = detectedPath
            case .http:
                if !nonWebPorts.contains(port) {
                    httpPorts.append(port)
                }
            case .unavailable, .notHTTP:
                break
            }
        }

        if let port = bestPort(from: htmlPorts) {
            let detectedPath = htmlPathByPort[port] ?? "/"
            if let logged = urlByPort[port], !logged.path.isEmpty, logged.path != "/" {
                return logged
            }
            let suffix = (detectedPath.isEmpty || detectedPath == "/") ? "" : detectedPath
            return URL(string: "http://localhost:\(port)\(suffix)") ?? urlByPort[port]
        }

        // 若还没有 HTML 响应，但日志明确打印了可访问的 HTTP 地址或常用开发端口已就绪
        if allowNonHTMLAfterDelay {
            if let port = bestPort(from: httpPorts) {
                return urlByPort[port] ?? URL(string: "http://localhost:\(port)")
            }
        } else {
            let logHTTPPorts = httpPorts.filter { urlByPort[$0] != nil && preferredPorts.contains($0) }
            if let port = bestPort(from: logHTTPPorts) {
                return urlByPort[port]
            }
        }

        // 兜底：日志给出了明确 URL 且端口已可达（如自签 HTTPS 或仅支持特定路径的服务）
        if allowNonHTMLAfterDelay {
            for url in logURLs {
                if let port = url.port, PortAllocator.isReachable(port), !nonWebPorts.contains(port) {
                    return url
                }
            }
        }
        return nil
    }

    // MARK: 归一化

    /// 把 "localhost:3000" 之类的字符串归一化成 URL；无协议则补 http://。
    /// 同时智能纠错：如误将冒号输成点号（127.0.0.1.4888 -> 127.0.0.1:4888）。
    static func normalize(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        // 智能纠错：用户把 localhost:端口 或 127.0.0.1:端口 的冒号误打成了点号（例如 127.0.0.1.4888 -> 127.0.0.1:4888）
        let typoPattern = #"^(https?:\/\/)?(127\.0\.0\.1|localhost|0\.0\.0\.0)\.(\d{2,5})(\/.*)?$"#
        if let regex = try? NSRegularExpression(pattern: typoPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
            let ns = s as NSString
            let scheme = match.range(at: 1).location != NSNotFound ? ns.substring(with: match.range(at: 1)) : ""
            let host = ns.substring(with: match.range(at: 2))
            let port = ns.substring(with: match.range(at: 3))
            let path = match.range(at: 4).location != NSNotFound ? ns.substring(with: match.range(at: 4)) : ""
            s = "\(scheme)\(host):\(port)\(path)"
        }

        if s.lowercased().hasPrefix("http://") || s.lowercased().hasPrefix("https://") {
            return URL(string: s)
        }
        return URL(string: "http://\(s)")
    }

    /// 0.0.0.0 / :: 是绑定所有网卡的写法，浏览器打不开，替换成 localhost。
    static func fixLocalhost(_ url: URL) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        if comps.host == "0.0.0.0" || comps.host == "::" || comps.host == "[::]" {
            comps.host = "localhost"
            return comps.url ?? url
        }
        return url
    }

    // MARK: 日志解析

    /// 全量读取日志并解析 URL（供自测等一次性场景使用）。
    static func allURLsInFile(_ logFile: String) -> [URL] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: logFile)),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return allURLs(in: text)
    }

    /// 增量读取日志：只读取 `fromOffset` 之后新增的内容，返回解析出的 URL 与新 offset。
    /// 相比全量重读，日志持续增长时能避免重复 I/O 与重复正则扫描。
    static func newURLsInFile(_ logFile: String, fromOffset: UInt64) -> ([URL], UInt64) {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: logFile)) else {
            return ([], fromOffset)
        }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? fromOffset
        var start = fromOffset
        // 日志被截断（offset 越过文件末尾）时，从头读取。
        if end < start {
            start = 0
        }
        guard end > start else { return ([], fromOffset) }
        try? handle.seek(toOffset: start)
        let data = handle.readData(ofLength: Int(end - start))
        guard let text = String(data: data, encoding: .utf8) else {
            return ([], end)
        }
        return (allURLs(in: text), end)
    }

    static func allURLs(in text: String) -> [URL] {
        let clean = stripANSI(text)
        var urls: [URL] = []
        let ns = clean as NSString

        // 完整 URL：http(s)://localhost[:port][/path]（兼容 [::1]）
        let fullPattern = #"https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\])(?::\d{1,5})?(?:/[^\s"'<>()]*)?(?::\d{1,5})?"#
        for match in matches(for: fullPattern, in: clean) {
            let raw = ns.substring(with: match.range).trimmingCharacters(in: CharacterSet(charactersIn: ".,;"))
            if let url = normalize(raw) { urls.append(url) }
        }

        // host:port 无协议，如 "localhost:3000" 或 "[::1]:5173"
        let hostPortPattern = #"(?:\b(?:localhost|127\.0\.0\.1|0\.0\.0\.0)|\[::1?\]):\d{1,5}\b"#
        for match in matches(for: hostPortPattern, in: clean) {
            let raw = ns.substring(with: match.range)
            if let url = normalize(raw) { urls.append(url) }
        }

        // python http.server 风格："Serving HTTP on 0.0.0.0 port 8123"
        let portWordPattern = #"(?:localhost|127\.0\.0\.1|0\.0\.0\.0)\s+port\s+\d{1,5}"#
        for match in matches(for: portWordPattern, in: clean) {
            let raw = ns.substring(with: match.range)
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "port", with: ":")
            if let url = normalize(raw) { urls.append(url) }
        }

        // 常见服务日志："listening on port 3000" / "started on :8080"
        let listenPattern = #"(?:listening|started|running|serving)\s+(?:on|at)\s+(?:port\s+|:)(\d{2,5})\b"#
        for match in matches(for: listenPattern, in: clean) where match.numberOfRanges > 1 {
            let portStr = ns.substring(with: match.range(at: 1))
            if let port = Int(portStr), port >= 1024 && port <= 65535,
               let url = URL(string: "http://localhost:\(port)") {
                urls.append(url)
            }
        }

        return urls
    }

    /// 去除终端 ANSI 颜色/光标转义序列，避免高亮颜色打断 URL 正则匹配。
    static func stripANSI(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\x1B\[[0-9;?]*[ -/]*[@-~]"#) else {
            return text
        }
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: (text as NSString).length),
            withTemplate: ""
        )
    }

    private static func matches(for pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }

    /// 从多个 URL 中选最优：按端口优先常用端口，其次低端口。
    static func bestURL(from urls: [URL]) -> URL? {
        // 按端口去重，同端口取第一个。
        var byPort: [Int: URL] = [:]
        for url in urls {
            if let port = url.port, byPort[port] == nil {
                byPort[port] = url
            }
        }
        if byPort.isEmpty { return urls.first }
        // 常用端口优先
        for port in preferredPorts {
            if let url = byPort[port] { return url }
        }
        // 否则取最低端口
        if let lowest = byPort.keys.sorted().first {
            return byPort[lowest]
        }
        return nil
    }

    // MARK: 进程树端口探测 & HTTP 探测

    static func detectFromPorts(pid: Int32) -> URL? {
        let ports = listeningPorts(inTreeOf: pid)
        guard let port = bestPort(from: ports) else { return nil }
        return URL(string: "http://localhost:\(port)")
    }

    /// 获取 pid 整棵进程树（跨进程组）当前监听的所有 TCP 端口。
    static func listeningPorts(inTreeOf pid: Int32) -> [Int] {
        let treePIDs = Set([pid] + ProcessRunner.descendantPIDs(of: pid))
        var ports = Set<Int>()
        for entry in allListeningPortEntries() where treePIDs.contains(entry.pid) {
            ports.insert(entry.port)
        }
        return Array(ports).sorted()
    }

    /// 尝试发送轻量 HTTP 请求，区分 HTML 网页端 / 普通 HTTP / 502-503 启动中 / 非 HTTP（如数据库、调试端口）。
    static func httpProbe(port: Int) -> HTTPProbeResult {
        guard let response = httpGet(host: "127.0.0.1", port: port, path: "/")
                ?? httpGetIPv6(port: port, path: "/") else {
            return .notHTTP
        }
        let result = classifyHTTPResponse(response, path: "/")
        // 若根路径返回 404（如 FastAPI 接口服务），顺手探一次 /docs 确认是否有文档 Web 端，并保留 /docs 路径
        if result == .http, httpStatusCode(response) == 404,
           let docsResp = httpGet(host: "127.0.0.1", port: port, path: "/docs")
            ?? httpGetIPv6(port: port, path: "/docs"),
           case .html = classifyHTTPResponse(docsResp, path: "/docs") {
            return .html(path: "/docs")
        }
        return result
    }

    private static func classifyHTTPResponse(_ response: String, path: String) -> HTTPProbeResult {
        let lower = response.lowercased()
        guard lower.hasPrefix("http/") else { return .notHTTP }
        let status = httpStatusCode(response)
        if status == 502 || status == 503 {
            return .unavailable
        }
        let headerSection = lower.components(separatedBy: "\r\n\r\n").first ?? lower
        if headerSection.contains("text/html") || headerSection.contains("application/xhtml") {
            return .html(path: path)
        }
        if let status, [301, 302, 303, 307, 308].contains(status) {
            return .html(path: path)
        }
        return .http
    }

    private static func httpStatusCode(_ response: String) -> Int? {
        guard let firstLine = response.split(separator: "\r\n").first ?? response.split(separator: "\n").first else {
            return nil
        }
        let parts = firstLine.split(separator: " ")
        return parts.count >= 2 ? Int(parts[1]) : nil
    }

    private static func httpGet(host: String, port: Int, path: String) -> String? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        addr.sin_addr.s_addr = inet_addr(host)

        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connectWithTimeout(fd: fd, addr: $0, len: socklen_t(MemoryLayout<sockaddr_in>.size), timeoutMs: 350)
            }
        }
        guard ok else { return nil }
        return sendHTTPAndRead(fd: fd, port: port, path: path)
    }

    private static func httpGetIPv6(port: Int, path: String) -> String? {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = in_port_t(UInt16(port)).bigEndian
        addr.sin6_addr = in6addr_loopback

        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connectWithTimeout(fd: fd, addr: $0, len: socklen_t(MemoryLayout<sockaddr_in6>.size), timeoutMs: 350)
            }
        }
        guard ok else { return nil }
        return sendHTTPAndRead(fd: fd, port: port, path: path)
    }

    private static func connectWithTimeout(fd: Int32, addr: UnsafePointer<sockaddr>, len: socklen_t, timeoutMs: Int32) -> Bool {
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let res = connect(fd, addr, len)
        if res == 0 {
            _ = fcntl(fd, F_SETFL, flags)
            return true
        }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, timeoutMs) > 0 else { return false }
        var soError: Int32 = 0
        var optLen = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &optLen)
        _ = fcntl(fd, F_SETFL, flags)
        return soError == 0
    }

    private static func sendHTTPAndRead(fd: Int32, port: Int, path: String) -> String? {
        var tv = timeval(tv_sec: 0, tv_usec: 400_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let req = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
        let sent = req.withCString { ptr in
            send(fd, ptr, strlen(ptr), 0)
        }
        guard sent > 0 else { return nil }

        var buf = [UInt8](repeating: 0, count: 2048)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 0 else { return nil }
        return String(bytes: buf.prefix(n), encoding: .utf8)
            ?? String(bytes: buf.prefix(n), encoding: .isoLatin1)
    }

    static func isDockerComposeCommand(_ command: String?) -> Bool {
        guard let cmd = command?.lowercased() else { return false }
        return cmd.contains("docker compose") || cmd.contains("docker-compose")
    }

    private static func dockerComposePublishedPorts(in projectPath: String) -> [Int] {
        let candidates = ["docker-compose.yml", "docker-compose.yaml", "compose.yml", "compose.yaml"]
        var ports: [Int] = []
        let pattern = #"["']?(?:\$\{[A-Z0-9_]+:-(\d{2,5})\}|(\d{2,5})):\d{2,5}["']?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        for name in candidates {
            let filePath = (projectPath as NSString).appendingPathComponent(name)
            guard let text = try? String(contentsOfFile: filePath, encoding: .utf8) else { continue }
            let ns = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let r1 = match.range(at: 1)
                let r2 = match.range(at: 2)
                let portStr: String?
                if r1.location != NSNotFound { portStr = ns.substring(with: r1) }
                else if r2.location != NSNotFound { portStr = ns.substring(with: r2) }
                else { portStr = nil }
                if let pStr = portStr, let p = Int(pStr), p >= 80 && p <= 65535, !ports.contains(p) {
                    ports.append(p)
                }
            }
            break
        }
        return ports
    }

    static func allPorts(inLsof text: String) -> [Int] {
        let regex = try? NSRegularExpression(pattern: #":(\d{1,5})\s*\(LISTEN\)"#)
        var ports = Set<Int>()
        let ns = text as NSString
        let matches = regex?.matches(in: text, range: NSRange(location: 0, length: ns.length)) ?? []
        for match in matches where match.numberOfRanges > 1 {
            let portStr = ns.substring(with: match.range(at: 1))
            if let port = Int(portStr) { ports.insert(port) }
        }
        return Array(ports).sorted()
    }

    static func bestPort(from ports: [Int]) -> Int? {
        for port in preferredPorts {
            if ports.contains(port) { return port }
        }
        return ports.first
    }

    /// 判断某端口当前是否已有进程在监听（用于「已在运行」检测）。
    static func isPortListening(_ port: Int) -> Bool {
        pidListening(on: port) != nil
    }

    /// 返回监听某端口的所有进程 PID（用于「已在运行」检测与外部停止）。
    static func pidsListening(on port: Int) -> [Int32] {
        guard port > 0,
              let str = ProcessRunner.run("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]) else {
            return []
        }
        return str.split(whereSeparator: { $0.isWhitespace }).compactMap { Int32($0) }
    }

    static func pidListening(on port: Int) -> Int32? {
        pidsListening(on: port).first
    }

    /// 通用解释器/包管理器/框架 CLI：不能单独作为「进程属于该项目」的匹配依据，避免误认或错杀其他项目。
    private static let genericCommandTokens: Set<String> = [
        "npm", "pnpm", "yarn", "bun", "npx", "node", "tsx", "ts-node",
        "python", "python3", "uv", "poetry", "pip", "pip3",
        "bash", "sh", "zsh", "fish", "env", "open",
        "docker", "docker-compose", "cargo", "go", "dotnet", "bundle", "ruby", "php", "java",
        "vite", "next", "nuxt", "astro", "uvicorn", "flask", "gunicorn", "streamlit",
    ]

    /// 判断监听某端口的进程是否属于该项目：
    /// 1) 优先用 `lsof -d cwd` 比对进程真实工作目录是否落在项目目录内（彻底避免同名目录/同解释器误匹配）；
    /// 2) 进程工作目录是 `/` 或 `$HOME`（如守护进程）或取不到时，再退回 `ps args` 检查完整路径或项目专属命令。
    static func pidMatchesProject(_ pid: Int32, command: String, path: String) -> Bool {
        let cwd = processWorkingDirectory(pid: pid)
        let args = ProcessRunner.run("/bin/ps", ["-p", "\(pid)", "-o", "args="]) ?? ""
        return commandArgsMatchProject(args: args, cwd: cwd, command: command, path: path)
    }

    static func commandArgsMatchProject(args: String, cwd: String?, command: String, path: String) -> Bool {
        let normProject = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if let cwd, !cwd.isEmpty {
            let normCwd = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
            if normCwd == normProject || normCwd.hasPrefix(normProject + "/") {
                return true
            }
            let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
            if normCwd != "/" && normCwd != home {
                return false
            }
        }
        if !normProject.isEmpty && (args.contains(normProject) || args.contains(path)) {
            return true
        }
        let name = (normProject as NSString).lastPathComponent
        if name.count >= 3, matchesWordOrPathSegment(name, in: args) {
            return true
        }
        let parts = command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if let first = parts.first {
            let base = (first as NSString).lastPathComponent.lowercased()
            if base == "open", let appIdx = parts.firstIndex(of: "-a"), appIdx + 1 < parts.count {
                let appName = parts[appIdx + 1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if !appName.isEmpty && args.contains(appName) {
                    return true
                }
            } else if !base.isEmpty, !genericCommandTokens.contains(base), matchesWordOrPathSegment(base, in: args) {
                return true
            }
        }
        return false
    }

    private static func matchesWordOrPathSegment(_ token: String, in text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: token)
        let pattern = #"(?:^|[\s/\\"'])"# + escaped + #"(?:$|[\s/\\"'.:])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private static func processWorkingDirectory(pid: Int32) -> String? {
        guard let text = ProcessRunner.run("/usr/sbin/lsof", ["-a", "-d", "cwd", "-p", "\(pid)", "-Fn"]) else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("n") {
            let p = String(line.dropFirst())
            if !p.isEmpty { return p }
        }
        return nil
    }

    /// 异步等待某端口开始监听并就绪（用于等待服务就绪再开浏览器）。
    /// 会等待 HTTP 不再返回 502/503 或连接重置；若连续 2.5s TCP 可达但非明文 HTTP（如自签 HTTPS），也放行。
    /// 当 `isAlive` 返回 false 时立即结束，避免进程已崩溃还干等。
    /// completion 始终在主线程回调，返回是否就绪以及探测到的网页路径（如 FastAPI 的 "/docs"）。
    static func waitForPort(
        _ port: Int,
        timeout: TimeInterval,
        isAlive: (() -> Bool)? = nil,
        completion: @escaping (Bool, String?) -> Void
    ) {
        let finish: (Bool, String?) -> Void = { ok, path in
            DispatchQueue.main.async { completion(ok, path) }
        }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let deadline = DispatchTime.now() + timeout
        var firstTCPReachableAt: Date?

        timer.setEventHandler { [timer] in
            if PortAllocator.isReachable(port) {
                switch httpProbe(port: port) {
                case .html(let path):
                    timer.cancel()
                    finish(true, path)
                    return
                case .http:
                    timer.cancel()
                    finish(true, nil)
                    return
                case .unavailable:
                    // 502/503：后端仍在启动，继续等待
                    break
                case .notHTTP:
                    // 可能是刚监听尚未完成 HTTP 初始化，也可能是自签 HTTPS；连续 TCP 可达 2.5s 后放行
                    let now = Date()
                    if let since = firstTCPReachableAt {
                        if now.timeIntervalSince(since) >= 2.5 {
                            timer.cancel()
                            finish(true, nil)
                            return
                        }
                    } else {
                        firstTCPReachableAt = now
                    }
                }
            } else {
                firstTCPReachableAt = nil
            }
            if let isAlive, !isAlive() {
                timer.cancel()
                finish(false, nil)
                return
            }
            if DispatchTime.now() >= deadline {
                timer.cancel()
                finish(firstTCPReachableAt != nil, nil)
            }
        }

        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(500))
        timer.resume()
    }

    // MARK: 批量端口探测（减少系统调用）

    /// 一次性获取所有监听 (port, pid) 记录，支持同端口多进程监听。
    static func allListeningPortEntries() -> [(port: Int, pid: Int32)] {
        guard let text = ProcessRunner.run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn"]) else { return [] }
        var result: [(port: Int, pid: Int32)] = []
        var seen = Set<String>()
        var currentPID: Int32?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("p") {
                currentPID = Int32(line.dropFirst())
            } else if line.hasPrefix("n"), let pid = currentPID {
                let addr = String(line.dropFirst())
                if let portStr = addr.split(separator: ":").last,
                   let port = Int(portStr) {
                    let key = "\(port):\(pid)"
                    if seen.insert(key).inserted {
                        result.append((port: port, pid: pid))
                    }
                }
            }
        }
        return result
    }

    /// 一次性获取所有监听端口及其 PID，避免对每个端口单独执行 lsof。
    static func allListeningPorts() -> [Int: Int32] {
        var result: [Int: Int32] = [:]
        for entry in allListeningPortEntries() where result[entry.port] == nil {
            result[entry.port] = entry.pid
        }
        return result
    }

    // MARK: 从项目文件里猜网页地址

    /// 根据项目目录和启动命令，猜一个网页地址（拿不准就返回 nil）。
    static func suggestURL(path: String, command: String?) -> String? {
        let fm = FileManager.default
        func file(_ name: String) -> Bool {
            fm.fileExists(atPath: (path as NSString).appendingPathComponent(name))
        }
        func read(_ name: String) -> String? {
            try? String(contentsOfFile: (path as NSString).appendingPathComponent(name), encoding: .utf8)
        }

        // 1) 从启动命令里解析端口，如 vite --port=3000 / next -p 3000
        if let cmd = command, let port = portInCommand(cmd) {
            return "http://localhost:\(port)"
        }
        // 2) .env 里的 PORT / *PORT
        if let env = read(".env"), let port = portInText(env, pattern: #"(?:^|\n)\s*[A-Z0-9_]*PORT\s*=\s*(\d{2,5})"#) {
            return "http://localhost:\(port)"
        }
        // 3) server.config.* / nuxt.config.* / astro.config.* 中的显式 port
        for name in ["server.config.js", "server.config.ts", "server.config.mjs", "nuxt.config.ts", "nuxt.config.js", "astro.config.mjs", "astro.config.ts"] {
            if let cfg = read(name), let port = portInText(cfg, pattern: #"port\s*:\s*(\d{2,5})"#) {
                return "http://localhost:\(port)"
            }
        }
        // 4) vite.config 里的 server.port，否则仅当项目确用 vite 时默认 5173
        for name in ["vite.config.js", "vite.config.ts", "vite.config.mjs"] {
            if let cfg = read(name) {
                if let port = portInText(cfg, pattern: #"port\s*:\s*(\d{2,5})"#) {
                    return "http://localhost:\(port)"
                }
                if let pkg = read("package.json"), pkg.contains("\"vite\"") {
                    return "http://localhost:5173"
                }
            }
        }
        // 4) ComfyUI（main.py 里带 ComfyUI / 8188）
        if file("main.py"), let main = read("main.py"),
           main.contains("ComfyUI") || main.contains("8188") {
            return "http://127.0.0.1:8188"
        }
        // 5) Django
        if file("manage.py") { return "http://localhost:8000" }
        // 6) Next.js
        if file("next.config.js") || file("next.config.mjs") || file("next.config.ts") {
            return "http://localhost:3000"
        }
        // 7) package.json 依赖里有 next / react-scripts
        if let pkg = read("package.json"),
           pkg.contains("\"next\"") || pkg.contains("\"react-scripts\"") {
            return "http://localhost:3000"
        }
        return nil
    }

    private static func portInCommand(_ command: String) -> Int? {
        if let m = firstMatch(pattern: #"(?:--port[=\s]|-p\s+)(\d{2,5})"#, in: command) {
            return Int(m)
        }
        return nil
    }

    private static func portInText(_ text: String, pattern: String) -> Int? {
        if let m = firstMatch(pattern: pattern, in: text) {
            return Int(m)
        }
        return nil
    }

    private static func firstMatch(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }
}
