import Foundation
import Darwin.sys.mount

/// 展示用的项目模型。
struct Project: Identifiable, Hashable, Codable {
    let id: String        // 绝对路径，作为唯一标识
    let name: String      // 展示名
    let path: String      // 绝对路径
    let command: String?  // 解析出的启动命令；nil 表示无法自动推断
    let isManual: Bool    // 是否来自手动配置
    let url: String?      // 手动指定的网页地址（启动后打开）
    let openBrowser: Bool // 是否自动打开浏览器
    let hasWebUI: Bool    // 是否具有可打开的 Web 端

    var needsConfig: Bool { command == nil }
}

/// 项目发现与启动命令推断（纯函数，非 UI）。
enum ProjectScanner {
    static let markers = [
        "package.json",
        "docker-compose.yml", "docker-compose.yaml",
        "compose.yml", "compose.yaml",
        "pyproject.toml", "Cargo.toml", "go.mod",
        "manage.py", "requirements.txt",
        "app.py", "main.py", "server.py", "streamlit_app.py",
        "Gemfile", "index.php",
    ]

    /// 判断某目录是否为「项目」：含项目特征文件，或含 dotnet 工程文件。
    static func isProjectDir(_ dir: String) -> Bool {
        if markers.contains(where: {
            FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent($0))
        }) {
            return true
        }
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) {
            if entries.contains(where: { $0.hasSuffix(".csproj") || $0.hasSuffix(".sln") }) {
                return true
            }
        }
        return false
    }

    /// 合并「手动配置」与「自动扫描」两路来源，按路径去重后返回。
    /// 只展示「可启动」的项目：必须解析出启动命令，否则不进入列表。
    static func scan(config: AppConfig, expandTilde: (String) -> String) -> [Project] {
        var byPath: [String: Project] = [:]

        // 被手动配置明确排除（enabled=false）的路径。
        let excluded = Set(config.projects.filter { !$0.isEnabled }.map { expandTilde($0.path) })

        // 1) 手动条目优先（也充当覆盖/排除）。
        for entry in config.projects {
            guard entry.isEnabled else { continue }
            let path = expandTilde(entry.path)
            let command = (entry.command?.isEmpty == false)
                ? entry.command
                : resolveCommand(for: path)
            // 关键判断：必须有可执行的启动命令才展示。
            guard let command = command else { continue }
            let name = (entry.name?.isEmpty == false)
                ? entry.name!
                : (path as NSString).lastPathComponent
            let hasWeb = (entry.url?.isEmpty == false) || detectWebCapability(path: path, command: command)
            byPath[path] = Project(
                id: path, name: name, path: path,
                command: command, isManual: true,
                url: (entry.url?.isEmpty == false) ? entry.url : nil,
                openBrowser: entry.shouldOpenBrowser,
                hasWebUI: hasWeb
            )
        }

        // 自动扫描用到的局部助手：去重 / 排除 / 必须有命令。
        func addScanned(_ path: String) {
            guard byPath[path] == nil else { return }
            guard !excluded.contains(path) else { return }
            guard let command = resolveCommand(for: path) else { return }
            let name = (path as NSString).lastPathComponent
            let hasWeb = detectWebCapability(path: path, command: command)
            byPath[path] = Project(
                id: path, name: name, path: path,
                command: command, isManual: false,
                url: nil, openBrowser: hasWeb,
                hasWebUI: hasWeb
            )
        }

        // 2) 自动扫描 roots。
        let depth = max(1, config.scanDepth)
        for root in config.roots {
            let rootPath = expandTilde(root)
            for path in projectPaths(in: rootPath, depth: depth) {
                addScanned(path)
            }
            addScanned(rootPath) // root 目录本身也可能是项目
        }

        // 3) 额外扫描用户目录顶层（深度 1）以及常见开发根目录（~/code、~/github、~/Projects 等）。
        if config.shouldScanHomeTopLevel {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            for path in homeTopLevelProjectPaths(in: home, depth: depth) {
                addScanned(path)
            }
        }

        return byPath.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private static let ignoredDirNames: Set<String> = [
        "node_modules", "build", "dist", "out", "target",
        "__pycache__", "venv", "logs", "data", "tmp", "coverage",
    ]

    /// 用户主目录下常见的代码集中目录名（不区分大小写），命中时按扫描深度继续向下发现子项目。
    private static let commonDevFolders: Set<String> = [
        "code", "codes", "github", "git", "projects", "project",
        "workspace", "workspaces", "dev", "src", "repos", "repo", "work",
    ]

    /// 扫描用户主目录：直接放在 ~ 下的项目（深度 1）+ 常见开发根目录（~/code、~/github、~/Projects 等）下的子项目。
    static func homeTopLevelProjectPaths(in home: String, depth: Int) -> [String] {
        var result = projectPaths(in: home, depth: 1)
        var seen = Set(result)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: home) else { return result }
        let devDepth = max(1, depth)
        for name in entries.sorted() {
            guard !name.hasPrefix("."), commonDevFolders.contains(name.lowercased()) else { continue }
            let full = (home as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { continue }
            if isNullfsMount(full) { continue }
            for path in projectPaths(in: full, depth: devDepth) where seen.insert(path).inserted {
                result.append(path)
            }
        }
        return result
    }

    /// 递归查找项目目录，`depth` 表示最大递归层数（1 = 只看根目录的直接子目录）。
    static func projectPaths(in dir: String, depth: Int, current: Int = 1) -> [String] {
        var result: [String] = []
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return result }
        for name in entries.sorted() {
            if name.hasPrefix(".") || ignoredDirNames.contains(name) { continue }
            let full = (dir as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { continue }

            // 跳过 nullfs 挂载点（例如 Downloads 目录中的 App Translocation）。
            if isNullfsMount(full) { continue }

            // 只有真正可启动的目录才作为独立项目停止递归；Monorepo 空壳根目录（有 package.json 但无启动命令）继续向下查找子包。
            if resolveCommand(for: full) != nil {
                result.append(full)
            } else if current < depth {
                result += projectPaths(in: full, depth: depth, current: current + 1)
            }
        }
        return result
    }

    /// 检查路径是否为 nullfs 挂载点。
    /// 某些系统路径（如 App Translocation）是 nullfs 挂载，statfs 会卡住。
    /// 这里用 statfs 检查文件系统类型，nullfs 类型则跳过。
    private static func isNullfsMount(_ path: String) -> Bool {
        var buf = statfs()
        let ret = path.withCString { fsRep in
            statfs(fsRep, &buf)
        }
        guard ret == 0 else { return false }
        let fstype = withUnsafePointer(to: &buf.f_fstypename) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: Int(MFSTYPENAMELEN)) { bytePtr in
                String(cString: bytePtr)
            }
        }
        return fstype == "nullfs"
    }

    /// 依据锁文件推断包管理器。
    static func packageManager(for path: String) -> String {
        let fm = FileManager.default
        let p = { (name: String) -> Bool in
            fm.fileExists(atPath: (path as NSString).appendingPathComponent(name))
        }
        if p("pnpm-lock.yaml") { return "pnpm" }
        if p("yarn.lock") { return "yarn" }
        if p("bun.lockb") || p("bun.lock") { return "bun" }
        return "npm"
    }

    /// 推断项目的默认启动命令。
    static func resolveCommand(for path: String) -> String? {
        let fm = FileManager.default
        let file = { (name: String) -> Bool in
            fm.fileExists(atPath: (path as NSString).appendingPathComponent(name))
        }

        // Node
        if let data = fm.contents(atPath: (path as NSString).appendingPathComponent("package.json")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let scripts = obj["scripts"] as? [String: String],
           let scriptKey = resolveNodeScriptKey(in: scripts, projectPath: path) {
            let pm = packageManager(for: path)
            return "\(pm) run \(scriptKey)"
        }

        // Docker
        for compose in ["docker-compose.yml", "docker-compose.yaml", "compose.yml", "compose.yaml"] {
            if file(compose) { return "docker compose up" }
        }

        // Python（优先使用项目内 .venv / venv）
        let py = pythonExecutable(for: path)
        if file("manage.py") { return "\(py) manage.py runserver" }
        if file("streamlit_app.py") {
            let st = file(".venv/bin/streamlit") ? "./.venv/bin/streamlit"
                : (file("venv/bin/streamlit") ? "./venv/bin/streamlit" : "streamlit")
            return "\(st) run streamlit_app.py"
        }
        if file("server.py") { return "\(py) server.py" }
        if file("app.py") { return "\(py) app.py" }
        if file("main.py") { return "\(py) main.py" }

        // Rust / Go / PHP
        if file("Cargo.toml") { return "cargo run" }
        if file("go.mod") { return "go run ." }
        if file("index.php") { return "php -S localhost:8000" }

        // dotnet
        if let entries = try? fm.contentsOfDirectory(atPath: path),
           entries.contains(where: { $0.hasSuffix(".csproj") || $0.hasSuffix(".sln") }) {
            return "dotnet run"
        }

        // Ruby（仅当看起来像 Rails 时才推断）
        if file("Gemfile") && (file("bin/rails") || file("config/routes.rb")) {
            return "bundle exec rails server"
        }

        // 含服务启动特征的 start.sh（如混合 Python + Next.js 一键脚本）
        if file("start.sh"),
           let sh = try? String(contentsOfFile: (path as NSString).appendingPathComponent("start.sh"), encoding: .utf8) {
            let lower = sh.lowercased()
            let serverHints = ["uvicorn", "streamlit", "fastapi", "flask", "next", "vite", "http.server", "manage.py"]
            if serverHints.contains(where: { lower.contains($0) }) {
                return "bash start.sh"
            }
        }

        // 纯静态 Web 入口兜底（要求目录含 package.json 或 .git，避免误扫应用数据/缓存目录下的 index.html）
        if file("package.json") || file(".git") {
            if file("index.html") { return "python3 -m http.server 8000 --bind 127.0.0.1" }
            if file("web/index.html") { return "python3 -m http.server 8000 --bind 127.0.0.1 -d web" }
            if file("public/index.html") { return "python3 -m http.server 8000 --bind 127.0.0.1 -d public" }
        }

        return nil
    }

    /// 判断项目是否具有「可打开的 Web 端」，用于区分纯桌面应用/纯 CLI 工具与 Web 服务。
    static func detectWebCapability(path: String, command: String) -> Bool {
        let fm = FileManager.default
        let file = { (name: String) -> Bool in
            fm.fileExists(atPath: (path as NSString).appendingPathComponent(name))
        }
        let read = { (name: String) -> String? in
            guard let data = fm.contents(atPath: (path as NSString).appendingPathComponent(name)) else { return nil }
            return String(data: data.prefix(65536), encoding: .utf8)
        }

        let lowerCmd = command.lowercased()
        // 1) 明确的非浏览器桌面端 / 纯编译器监听
        if lowerCmd.contains("electron-vite") || lowerCmd.contains("tauri") {
            return false
        }
        if let resolved = expandedNodeScript(path: path, command: command)?.lowercased() {
            if resolved.contains("electron-vite") || resolved.contains("tauri") {
                return false
            }
            if isPureWatcherCommand(resolved) {
                return false
            }
        }

        // 2) 命令本身就是明确 Web 框架或服务
        let webCmdTokens = [
            "vite", "next", "nuxt", "astro", "react-scripts", "svelte-kit",
            "vue-cli-service", "ng serve", "webpack", "vitepress", "docusaurus",
            "storybook", "http-server", "manage.py runserver", "streamlit",
            "uvicorn", "fastapi", "flask", "http.server", "php -s", "rails s",
        ]
        if webCmdTokens.contains(where: { lowerCmd.contains($0) }) {
            return true
        }
        if let resolved = expandedNodeScript(path: path, command: command) {
            if webCmdTokens.contains(where: { resolved.lowercased().contains($0) }) {
                return true
            }
            if let fileScore = scoreTargetScriptFile(script: resolved, projectPath: path), fileScore > 0 {
                return true
            }
        }

        // 3) 配置文件 / 目录信号
        let webFiles = [
            "vite.config.js", "vite.config.ts", "vite.config.mjs",
            "next.config.js", "next.config.mjs", "next.config.ts",
            "nuxt.config.js", "nuxt.config.ts", "astro.config.mjs", "astro.config.ts",
            "server.config.js", "server.config.ts", "Caddyfile",
            "index.html", "web/index.html", "public/index.html", "web", "frontend",
        ]
        if webFiles.contains(where: file) {
            return true
        }

        // 4) package.json 依赖含常见 Web 框架
        if let pkg = read("package.json")?.lowercased() {
            let webDeps = [
                "\"next\"", "\"vite\"", "\"nuxt\"", "\"astro\"", "\"react-scripts\"",
                "\"@sveltejs/kit\"", "\"express\"", "\"fastify\"", "\"koa\"", "\"hono\"",
                "\"vitepress\"", "\"docusaurus\"", "\"@angular/core\"",
            ]
            if webDeps.contains(where: { pkg.contains($0) }) {
                return true
            }
        }

        // 5) docker-compose 暴露了端口
        for compose in ["docker-compose.yml", "docker-compose.yaml", "compose.yml", "compose.yaml"] {
            if let text = read(compose), text.contains("ports:") {
                return true
            }
        }

        // 6) Python 入口或 start.sh 含 Web 服务特征
        for pyFile in ["server.py", "app.py", "main.py", "streamlit_app.py", "start.sh"] {
            if let text = read(pyFile)?.lowercased() {
                let pyWebTokens = [
                    "uvicorn", "fastapi", "flask", "gradio", "streamlit",
                    "aiohttp", "tornado", "httpserver", "comfyui", "0.0.0.0", "127.0.0.1",
                ]
                if pyWebTokens.contains(where: { text.contains($0) }) {
                    return true
                }
            }
        }

        return false
    }

    private static func expandedNodeScript(path: String, command: String) -> String? {
        let parts = command.split(separator: " ").map(String.init)
        guard let first = parts.first, ["npm", "pnpm", "yarn", "bun"].contains(first) else { return nil }
        let keyIndex = (parts.count > 1 && parts[1] == "run") ? 2 : 1
        guard parts.count > keyIndex else { return nil }
        let key = parts[keyIndex]
        let pkgPath = (path as NSString).appendingPathComponent("package.json")
        guard let data = FileManager.default.contents(atPath: pkgPath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scripts = obj["scripts"] as? [String: String] else { return nil }
        return scripts[key]
    }

    private static func pythonExecutable(for path: String) -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: (path as NSString).appendingPathComponent(".venv/bin/python3")) {
            return "./.venv/bin/python3"
        }
        if fm.fileExists(atPath: (path as NSString).appendingPathComponent("venv/bin/python3")) {
            return "./venv/bin/python3"
        }
        return "python3"
    }

    /// 对 package.json scripts 按「是否为常驻服务 / Web 端」打分选择最合适入口：
    /// 排除构建/测试/纯 tsc --watch；优先 Web 框架脚本或包含 HTTP Server 的入口文件。
    private static func resolveNodeScriptKey(in scripts: [String: String], projectPath: String) -> String? {
        var scored: [(key: String, score: Int)] = []

        for (key, cmd) in scripts {
            if isBuildOrTestKey(key) || isPureWatcherCommand(cmd) || isNonServerBuildCommand(cmd) {
                continue
            }
            var score = 0
            let k = key.lowercased()
            let c = cmd.lowercased()

            // 脚本名权重
            switch k {
            case "dev:web", "web", "ui", "start:web": score += 45
            case "dev": score += 30
            case "serve", "server": score += 28
            case "start": score += 22
            case "preview": score += 18
            case "start:local": score += 15
            default: break
            }

            // 命令本身含 Web 框架/服务特征
            let webTokens = [
                "vite", "next", "nuxt", "astro", "react-scripts", "svelte-kit",
                "vue-cli-service", "ng serve", "webpack", "storybook", "vitepress",
                "docusaurus", "http-server", "uvicorn", "flask", "concurrently", "turbo",
            ]
            if webTokens.contains(where: { c.contains($0) }) {
                score += 70
            } else if c.contains("electron-vite") {
                score += 40
            }

            // 读取直接指向的源码文件（如 tsx src/points-server.ts vs tsx src/cli/index.ts）
            if let fileScore = scoreTargetScriptFile(script: cmd, projectPath: projectPath) {
                score += fileScore
            }

            if c.contains("/cli/") || c.contains("cli.") {
                score -= 40
            }

            // 若既不是标准运行脚本名，也没有任何 Web/Server 得分，则不作为候选
            let standardNames: Set<String> = ["dev", "dev:web", "start", "serve", "web", "ui", "server", "preview", "start:local"]
            if standardNames.contains(k) || score > 0 {
                scored.append((key: key, score: score))
            }
        }

        return scored.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.key < b.key
        }.first?.key
    }

    private static func scoreTargetScriptFile(script: String, projectPath: String) -> Int? {
        let tokens = script.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let runners = ["tsx", "ts-node", "node", "bun"]
        guard let idx = tokens.firstIndex(where: { runners.contains(($0 as NSString).lastPathComponent.lowercased()) }) else {
            return nil
        }
        guard let rel = tokens.dropFirst(idx + 1).first(where: { !$0.hasPrefix("-") })?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'")),
              !rel.isEmpty else { return nil }

        let fullPath = rel.hasPrefix("/") ? rel : (projectPath as NSString).appendingPathComponent(rel)
        guard let data = FileManager.default.contents(atPath: fullPath),
              let content = String(data: data.prefix(65536), encoding: .utf8) else { return nil }

        let lower = content.lowercased()
        let hasServer = lower.contains("createserver")
            || lower.contains(".listen(")
            || lower.contains("express(")
            || lower.contains("fastify(")
            || lower.contains("hono")
            || lower.contains("koa")
            || lower.contains("next(")
            || lower.contains("web/")
            || lower.contains(".html")
        if hasServer { return 70 }

        let isCLI = lower.contains("commander") || lower.contains("yargs") || lower.contains("program.parse")
        return isCLI ? -60 : 0
    }

    private static func isPureWatcherCommand(_ cmd: String) -> Bool {
        let s = cmd.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return (s.contains("tsc ") || s.hasSuffix("tsc"))
            && !s.contains("vite") && !s.contains("next") && !s.contains("server")
    }

    private static func isNonServerBuildCommand(_ cmd: String) -> Bool {
        let s = cmd.lowercased()
        return s.contains("vitepress build") || s.contains("next build") || s.contains("astro build")
    }

    private static func isBuildOrTestKey(_ key: String) -> Bool {
        let k = key.lowercased()
        let blocked = ["build", "test", "lint", "format", "typecheck", "type-check", "check", "clean", "prepare", "prod"]
        return blocked.contains(where: { k == $0 || k.hasPrefix("\($0):") || k.hasSuffix(":\($0)") || k.contains(":\($0):") })
    }
}
