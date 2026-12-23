import Foundation
import Combine
import AppKit

/// UI 与后端之间的桥梁：持有配置、扫描结果与进程管理状态。
final class ProjectStore: ObservableObject {
    @Published private(set) var projects: [Project] = []
    @Published private(set) var runningPaths: Set<String> = []
    @Published private(set) var startingPaths: Set<String> = []
    @Published private(set) var stoppingPaths: Set<String> = []
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var lastError: String?
    @Published private(set) var configPath: String
    @Published private(set) var statusMessage: String?
    @Published private(set) var statusIsWarning: Bool = false

    let configManager: ConfigManager
    private let processManager: ProcessManager
    private let scanCacheURL: URL
    private let scanQueue = DispatchQueue(label: "local.itemradar.scan", qos: .userInitiated)
    private var scanGeneration: Int = 0
    private var fileWatcher: DispatchSourceFileSystemObject?
    private var statusClearWorkItem: DispatchWorkItem?
    private var errorClearWorkItem: DispatchWorkItem?
    @Published private(set) var detectedURLs: [String: URL] = [:]
    @Published private(set) var externalPIDs: [String: Int32] = [:]
    /// 记录最近一次启动的日志路径，即使进程已异常退出也能在右键菜单中查看日志。
    @Published private(set) var lastLogFiles: [String: String] = [:]
    /// 本次运行期间已分配给项目的端口，防止两个项目同时启动时拿到同一个端口。
    private var reservedPorts: Set<Int> = []

    /// 防抖：记录上次 refreshRunning 的时间，避免短时间内重复执行。
    private var lastRefreshRunningTime: Date?
    private let refreshRunningDebounceInterval: TimeInterval = 5.0

    init() {
        configManager = ConfigManager()
        configManager.ensureExists()
        configPath = configManager.configURL.path

        let dir = configManager.directoryURL
        scanCacheURL = dir.appendingPathComponent("scan-cache.json")
        processManager = ProcessManager(
            stateURL: dir.appendingPathComponent("state.json"),
            logsDir: dir.appendingPathComponent("logs")
        )

        loadScanCache()
        refreshRunning()
        scanNow { [weak self] in
            self?.refreshRunning(force: true)
        }
        startWatchingConfig()
    }

    private func loadScanCache() {
        guard let data = try? Data(contentsOf: scanCacheURL),
              let cached = try? JSONDecoder().decode([Project].self, from: data) else { return }
        projects = cached
    }

    private func saveScanCache(_ items: [Project]) {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: scanCacheURL, options: .atomic)
        }
    }

    /// 异步扫描本地项目，避免在主线程遍历磁盘造成菜单栏卡顿；使用代数序号丢弃过期结果。
    func scanNow(completion: (() -> Void)? = nil) {
        scanGeneration += 1
        let gen = scanGeneration
        isScanning = true

        scanQueue.async { [weak self] in
            guard let self else { return }
            let config = self.configManager.load()
            var scanned = ProjectScanner.scan(config: config, expandTilde: self.configManager.expandTilde)
            if let order = config.projectOrder, !order.isEmpty {
                var ordered: [Project] = []
                var seen = Set<String>()
                for path in order {
                    if let project = scanned.first(where: { $0.id == path }) {
                        ordered.append(project)
                        seen.insert(path)
                    }
                }
                ordered += scanned.filter { !seen.contains($0.id) }
                scanned = ordered
            }
            self.saveScanCache(scanned)

            DispatchQueue.main.async {
                guard self.scanGeneration == gen else { return }
                self.projects = scanned
                self.isScanning = false
                completion?()
            }
        }
    }

    func refresh() {
        cleanupMissingManualProjects()
        scanNow { [weak self] in
            guard let self else { return }
            self.refreshRunning(force: true)
            self.setStatus("已刷新，当前 \(self.projects.count) 个可启动项目")
        }
    }

    /// 清理「手动添加的项目」中路径已不存在的条目（只清理手动项目，保留排除项）。
    private func cleanupMissingManualProjects() {
        var config = configManager.load()
        let before = config.projects.count
        config.projects.removeAll { entry in
            entry.isEnabled && !FileManager.default.fileExists(atPath: configManager.expandTilde(entry.path))
        }
        if config.projects.count != before {
            configManager.save(config)
        }
    }

    /// 根据进程管理器的实际状态，刷新运行状态集合。
    /// 本应用启动的进程同步识别；外部进程（端口监听）在后台探测，避免阻塞主线程。
    /// 默认带 5 秒防抖，force: true 可跳过防抖（用于手动刷新）。
    private func refreshRunning(force: Bool = false) {
        if !force,
           let last = lastRefreshRunningTime,
           Date().timeIntervalSince(last) < refreshRunningDebounceInterval {
            return
        }
        lastRefreshRunningTime = Date()

        let snapshot = projects
        let paths = Set(snapshot.filter { processManager.isRunning(path: $0.id) }.map { $0.id })
        runningPaths = paths
        externalPIDs = [:]
        // 进程已退出的项目，其端口归还候选池，避免端口被永久占用。
        reservedPorts = Set(paths.compactMap { processManager.runningInfo(path: $0)?.port })

        // 若本应用启动的进程已有预分配端口但重启后 detectedURLs 尚未回填，先补全
        for project in snapshot where paths.contains(project.id) && detectedURLs[project.id] == nil {
            if let port = processManager.runningInfo(path: project.id)?.port {
                detectedURLs[project.id] = URL(string: "http://localhost:\(port)")
            }
        }

        let toProbeExternal = snapshot.filter { !paths.contains($0.id) && probePort(for: $0) != nil }
        let toProbeSelfPorts = snapshot.filter {
            paths.contains($0.id) && detectedURLs[$0.id] == nil && processManager.runningInfo(path: $0.id) != nil
        }
        guard !toProbeExternal.isEmpty || !toProbeSelfPorts.isEmpty else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            // 批量获取所有监听端口，减少 lsof 调用次数
            let entries = URLDetector.allListeningPortEntries()
            var newPaths = paths
            var pids: [String: Int32] = [:]
            var discoveredURLs: [String: URL] = [:]

            for project in toProbeExternal {
                guard let port = self.probePort(for: project),
                      let match = entries.first(where: {
                          $0.port == port && URLDetector.pidMatchesProject($0.pid, command: project.command ?? "", path: project.id)
                      })
                else { continue }
                newPaths.insert(project.id)
                pids[project.id] = match.pid
                discoveredURLs[project.id] = URL(string: "http://localhost:\(port)")
            }

            for project in toProbeSelfPorts {
                guard let info = self.processManager.runningInfo(path: project.id) else { continue }
                let treePorts = URLDetector.listeningPorts(inTreeOf: info.pid)
                if let port = URLDetector.bestPort(from: treePorts) {
                    discoveredURLs[project.id] = URL(string: "http://localhost:\(port)")
                }
            }

            DispatchQueue.main.async {
                self.runningPaths = newPaths
                self.externalPIDs = pids
                for (id, url) in discoveredURLs where self.detectedURLs[id] == nil {
                    self.detectedURLs[id] = url
                }
            }
        }
    }

    private func probePort(for project: Project) -> Int? {
        urlOf(project)?.port ?? detectedURLs[project.id]?.port
    }

    private func portOf(_ project: Project) -> Int? {
        urlOf(project)?.port
    }

    private func urlOf(_ project: Project) -> URL? {
        guard let raw = project.url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URLDetector.normalize(raw),
              url.port != nil else { return nil }
        return url
    }

    /// 拖拽排序后更新顺序并持久化。
    func moveProjects(fromOffsets: IndexSet, toOffset: Int) {
        projects.move(fromOffsets: fromOffsets, toOffset: toOffset)
        configManager.saveProjectOrder(projects.map { $0.id })
    }

    func isRunning(_ project: Project) -> Bool {
        runningPaths.contains(project.id)
    }

    func isStarting(_ project: Project) -> Bool {
        startingPaths.contains(project.id)
    }

    func isStopping(_ project: Project) -> Bool {
        stoppingPaths.contains(project.id)
    }

    func activePort(for project: Project) -> Int? {
        guard isRunning(project) else { return nil }
        return detectedURLs[project.id]?.port
            ?? processManager.runningInfo(path: project.id)?.port
            ?? urlOf(project)?.port
    }

    func isExternal(_ project: Project) -> Bool {
        externalPIDs[project.id] != nil && !processManager.isRunning(path: project.id)
    }

    func hasLog(for project: Project) -> Bool {
        if let info = processManager.runningInfo(path: project.id),
           FileManager.default.fileExists(atPath: info.logFile) {
            return true
        }
        if let log = lastLogFiles[project.id],
           FileManager.default.fileExists(atPath: log) {
            return true
        }
        return false
    }

    func start(_ project: Project) {
        guard let command = project.command else {
            setError("「\(project.name)」没有可用的启动命令，请在配置文件中手动指定。")
            return
        }
        startingPaths.insert(project.id)
        // 已在运行检测：若配置了 url 且其端口已被本项目的进程监听，则直接打开浏览器，避免重复启动。
        if let url = urlOf(project),
           let port = url.port,
           let pid = URLDetector.pidsListening(on: port).first(where: {
               URLDetector.pidMatchesProject($0, command: command, path: project.id)
           }) {
            let finalURL = URLDetector.fixLocalhost(url)
            detectedURLs[project.id] = finalURL
            externalPIDs[project.id] = pid
            runningPaths.insert(project.id)
            NSWorkspace.shared.open(finalURL)
            setStatus("「\(project.name)」已在运行，已打开网页")
            finishStarting(project.id)
            return
        }
        do {
            // Web 端先规划端口再启动：分配到空闲端口并注入启动命令，避免端口被占导致启动失败。
            var launchCommand = command
            var launchEnv: [String: String] = ["BROWSER": "none", "NO_AUTO_OPEN": "1"]
            var assignedPort: Int?
            var plannedURL: URL?

            let occupied = Set(URLDetector.allListeningPorts().keys).union(reservedPorts)
            if let plan = WebLauncher.plan(path: project.id, command: command, preferredURL: project.url, occupied: occupied) {
                launchCommand = plan.command
                launchEnv = plan.env
                assignedPort = plan.port
                plannedURL = plan.url
                reservedPorts.insert(plan.port)
            }

            let info = try processManager.start(
                path: project.id,
                command: launchCommand,
                env: launchEnv,
                port: assignedPort
            )
            lastLogFiles[project.id] = info.logFile
            lastError = nil
            runningPaths.insert(project.id)
            if let port = assignedPort, let url = plannedURL {
                detectedURLs[project.id] = url
                setStatus("「\(project.name)」已启动 → 127.0.0.1:\(port)")
            } else {
                setStatus("「\(project.name)」已启动")
            }
            autoOpenBrowserIfNeeded(project: project, info: info, plannedURL: plannedURL)
            scheduleLivenessCheck(project: project)
            finishStarting(project.id)
        } catch {
            setError("「\(project.name)」启动失败，请检查启动命令是否正确")
            finishStarting(project.id)
        }
    }

    /// 延迟清除「启动中」状态，让按钮的过渡态可见。
    private func finishStarting(_ id: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Timing.startTransition) { [weak self] in
            self?.startingPaths.remove(id)
        }
    }

    /// 延迟清除「停止中」状态。
    private func finishStopping(_ id: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Timing.stopTransition) { [weak self] in
            self?.stoppingPaths.remove(id)
        }
    }

    /// 设置错误信息，自动清除。
    private func setError(_ message: String) {
        lastError = message
        errorClearWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.lastError = nil
        }
        errorClearWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Timing.noticeDuration, execute: workItem)
    }

    /// 手动关闭错误横幅。
    func dismissError() {
        errorClearWorkItem?.cancel()
        lastError = nil
    }

    /// 启动 3 秒后检查进程是否还活着；
    /// 若进程已退出但对应 Web 端口仍有本项目监听（如 start.sh 拉起后台服务后退出），保持运行状态；
    /// 否则清理状态并透出日志最后一行错误摘要，便于用户直接定位失败原因。
    private func scheduleLivenessCheck(project: Project) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Timing.livenessCheck) { [weak self] in
            guard let self else { return }
            guard let info = self.processManager.runningInfo(path: project.id) else { return }
            let alive = self.processManager.isRunning(path: project.id)
            if !alive {
                if let port = self.probePort(for: project),
                   let extPID = URLDetector.pidsListening(on: port).first(where: {
                       URLDetector.pidMatchesProject($0, command: project.command ?? "", path: project.id)
                   }) {
                    self.externalPIDs[project.id] = extPID
                    self.runningPaths.insert(project.id)
                    return
                }
                self.processManager.markExited(path: project.id)
                if let port = info.port {
                    self.reservedPorts.remove(port)
                }
                self.runningPaths.remove(project.id)
                if let summary = Self.crashSummary(fromLogFile: info.logFile) {
                    self.setError("「\(project.name)」异常退出：\(summary)")
                } else {
                    self.setStatus("「\(project.name)」启动后异常退出，可能是启动命令不对", warning: true)
                }
            }
        }
    }

    /// 从日志尾部提取最关键的报错摘要（优先匹配 error/failed/eaddrinuse 等关键词）。
    private static func crashSummary(fromLogFile path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let text = String(data: data.suffix(8192), encoding: .utf8) else { return nil }
        let clean = URLDetector.stripANSI(text)
        let lines = clean
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("> ") }
        guard !lines.isEmpty else { return nil }

        let errorKeywords = ["eaddrinuse", "error", "err!", "exception", "failed", "cannot find", "not found", "traceback", "失败", "找不到", "报错"]
        let chosen = lines.last(where: { line in
            let lower = line.lowercased()
            return errorKeywords.contains(where: { lower.contains($0) })
        }) ?? lines.last!

        return chosen.count > 90 ? String(chosen.prefix(90)) + "…" : chosen
    }

    func stop(_ project: Project) {
        let trackedPort = processManager.runningInfo(path: project.id)?.port
            ?? detectedURLs[project.id]?.port
            ?? urlOf(project)?.port
        if let port = processManager.runningInfo(path: project.id)?.port {
            reservedPorts.remove(port)
        }
        var stoppedPIDs = Set<Int32>()
        if let info = processManager.runningInfo(path: project.id) {
            stoppedPIDs.insert(info.pid)
            processManager.stop(path: project.id)
        } else if let pid = externalPIDs[project.id] {
            stoppedPIDs.insert(pid)
            processManager.terminate(pid: pid)
        }
        // 兜底：若目标端口上仍有匹配该项目的监听进程（例如外层壳启动后脱离原进程组），一并终止。
        if let port = trackedPort {
            let cmd = project.command ?? ""
            for portPID in URLDetector.pidsListening(on: port)
            where !stoppedPIDs.contains(portPID) && URLDetector.pidMatchesProject(portPID, command: cmd, path: project.id) {
                processManager.terminate(pid: portPID)
            }
        }
        // Docker Compose 项目的容器常配置 restart: unless-stopped，仅杀 CLI 进程容器仍在运行；补充执行 compose stop。
        if URLDetector.isDockerComposeCommand(project.command) {
            let projectDir = project.id
            let stopCmd = (project.command?.lowercased().contains("docker-compose") == true)
                ? "docker-compose stop"
                : "docker compose stop"
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: CommandValidator.userShell)
                p.arguments = ["-l", "-c", stopCmd]
                p.currentDirectoryURL = URL(fileURLWithPath: projectDir)
                p.standardOutput = Pipe()
                p.standardError = Pipe()
                try? p.run()
                p.waitUntilExit()
            }
        }
        detectedURLs[project.id] = nil
        externalPIDs[project.id] = nil
        runningPaths.remove(project.id)
        stoppingPaths.insert(project.id)
        finishStopping(project.id)
    }

    /// 启动后异步探测网页地址，需要时自动用默认浏览器打开。
    private func autoOpenBrowserIfNeeded(project: Project, info: RunningInfo, plannedURL: URL? = nil) {
        guard project.openBrowser else { return }
        let checkAlive: () -> Bool = { [weak self] in
            self?.processManager.isRunning(path: project.id) ?? false
        }

        // 1) 已预分配端口：等端口 HTTP 真正就绪再打开，避免浏览器抢先打开出现 502/空白页。
        if let port = info.port {
            let targetURL = plannedURL ?? URL(string: "http://localhost:\(port)")!
            URLDetector.waitForPort(port, timeout: Timing.portWaitTimeout, isAlive: checkAlive) { [weak self] ready, probedPath in
                guard let self else { return }
                if ready {
                    let finalURL = Self.applyingProbedPath(probedPath, to: targetURL)
                    self.detectedURLs[project.id] = finalURL
                    NSWorkspace.shared.open(finalURL)
                    self.setStatus("「\(project.name)」已启动 → 127.0.0.1:\(port)")
                    self.objectWillChange.send()
                } else if self.processManager.isRunning(path: project.id) {
                    self.probeURLByLog(project: project, info: info)
                }
            }
            return
        }

        // 2) 手动 url（非可注入端口的服务）：等其端口就绪后再打开，超时仍存活则回退到日志/进程树探测。
        if let manual = project.url?.trimmingCharacters(in: .whitespacesAndNewlines),
           !manual.isEmpty,
           let normalized = URLDetector.normalize(manual) {
            if let port = normalized.port {
                URLDetector.waitForPort(port, timeout: Timing.portWaitTimeout, isAlive: checkAlive) { [weak self] ready, probedPath in
                    guard let self else { return }
                    if ready {
                        let base = URLDetector.fixLocalhost(normalized)
                        let url = Self.applyingProbedPath(probedPath, to: base)
                        self.detectedURLs[project.id] = url
                        NSWorkspace.shared.open(url)
                        self.setStatus("「\(project.name)」已启动，正在浏览器打开")
                        self.objectWillChange.send()
                    } else if self.processManager.isRunning(path: project.id) {
                        self.probeURLByLog(project: project, info: info)
                    }
                }
            } else {
                // 未显式写端口（如 http://127.0.0.1）：短暂探测默认端口（80/443），若未监听则回退自动探测真实端口。
                let defaultPort = (normalized.scheme?.lowercased() == "https") ? 443 : 80
                URLDetector.waitForPort(defaultPort, timeout: 5.0, isAlive: checkAlive) { [weak self] ready, probedPath in
                    guard let self else { return }
                    if ready {
                        let base = URLDetector.fixLocalhost(normalized)
                        let url = Self.applyingProbedPath(probedPath, to: base)
                        self.detectedURLs[project.id] = url
                        NSWorkspace.shared.open(url)
                        self.setStatus("「\(project.name)」已启动，正在浏览器打开")
                        self.objectWillChange.send()
                    } else if self.processManager.isRunning(path: project.id) {
                        self.probeURLByLog(project: project, info: info)
                    }
                }
            }
            return
        }

        // 3) 自动探测：日志 + 进程树监听端口 + HTTP 探测
        probeURLByLog(project: project, info: info)
    }

    private static func applyingProbedPath(_ probedPath: String?, to url: URL) -> URL {
        guard let probedPath, !probedPath.isEmpty, probedPath != "/",
              url.path.isEmpty || url.path == "/",
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        comps.path = probedPath
        return comps.url ?? url
    }

    /// 兜底探测：从日志、进程树监听端口或 Docker 映射端口推断地址。
    private func probeURLByLog(project: Project, info: RunningInfo) {
        URLDetector.detect(
            manualURL: nil,
            logFile: info.logFile,
            pid: info.pid,
            projectPath: project.id,
            command: project.command,
            isAlive: { [weak self] in
                self?.processManager.isRunning(path: project.id) ?? false
            }
        ) { [weak self] url in
            guard let self else { return }
            if let url {
                self.detectedURLs[project.id] = url
                NSWorkspace.shared.open(url)
                self.setStatus("「\(project.name)」已启动 → \(url.host ?? "localhost"):\(url.port ?? 80)")
            } else if self.processManager.isRunning(path: project.id) {
                self.setStatus("「\(project.name)」已启动，未检测到 Web 端", warning: true)
            }
            self.objectWillChange.send()
        }
    }

    /// 手动打开项目的网页（自动探测失败时的兜底）。
    func openBrowser(_ project: Project) {
        if let url = detectedURLs[project.id] {
            NSWorkspace.shared.open(url)
            return
        }
        if let manual = project.url?.trimmingCharacters(in: .whitespacesAndNewlines),
           !manual.isEmpty,
           let url = URLDetector.normalize(manual) {
            NSWorkspace.shared.open(URLDetector.fixLocalhost(url))
            return
        }
        guard let info = processManager.runningInfo(path: project.id) else {
            setStatus("「\(project.name)」未在运行", warning: true)
            return
        }
        URLDetector.detect(
            manualURL: nil,
            logFile: info.logFile,
            pid: info.pid,
            projectPath: project.id,
            command: project.command,
            timeout: 3
        ) { [weak self] url in
            guard let self else { return }
            if let url {
                self.detectedURLs[project.id] = url
                NSWorkspace.shared.open(url)
            } else {
                self.setStatus("未检测到「\(project.name)」的网页地址", warning: true)
            }
        }
    }

    // MARK: - 列表管理（移除 / 编辑命令）

    /// 从列表移除项目：写入 enabled=false 的排除条目并刷新。
    func removeFromList(_ project: Project) {
        configManager.upsertManual(path: project.id) { entry in
            entry.enabled = false
        }
        scanNow()
    }

    /// 覆盖项目的启动命令并刷新。
    func updateCommand(_ project: Project, command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        configManager.upsertManual(path: project.id) { entry in
            entry.command = trimmed.isEmpty ? nil : trimmed
        }
        scanNow()
    }

    /// 设置项目的网页地址并刷新。
    func updateURL(_ project: Project, url: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        configManager.upsertManual(path: project.id) { entry in
            entry.url = trimmed.isEmpty ? nil : trimmed
        }
        if trimmed.isEmpty {
            detectedURLs[project.id] = nil
        } else if let normalized = URLDetector.normalize(trimmed) {
            detectedURLs[project.id] = URLDetector.fixLocalhost(normalized)
        }
        scanNow()
    }

    /// 设置项目的显示名称并刷新。
    func updateName(_ project: Project, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        configManager.upsertManual(path: project.id) { entry in
            entry.name = trimmed.isEmpty ? nil : trimmed
        }
        scanNow()
    }

    /// 开关「自动打开浏览器」并刷新。
    func updateOpenBrowser(_ project: Project, openBrowser: Bool) {
        configManager.upsertManual(path: project.id) { entry in
            entry.openBrowser = openBrowser
        }
        scanNow()
    }

    /// 一次性更新项目的名称 / 启动命令 / 网页地址 / 自动打开浏览器，只扫描一次。
    func updateProject(_ project: Project, name: String, command: String, url: String, openBrowser: Bool) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        configManager.upsertManual(path: project.id) { entry in
            entry.name = trimmedName.isEmpty ? nil : trimmedName
            entry.command = trimmedCommand.isEmpty ? nil : trimmedCommand
            entry.url = trimmedURL.isEmpty ? nil : trimmedURL
            entry.openBrowser = openBrowser
        }
        if trimmedURL.isEmpty {
            detectedURLs[project.id] = nil
        } else if let normalized = URLDetector.normalize(trimmedURL) {
            detectedURLs[project.id] = URLDetector.fixLocalhost(normalized)
        }
        scanNow()
    }

    /// 手动添加一个服务（用于扫描器识别不到的服务，如全局 CLI 工具 / 注入式运行时）。
    func addManualProject(name: String?, path: String, command: String, url: String?, openBrowser: Bool) {
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty, !trimmedCommand.isEmpty else { return }
        configManager.upsertManual(path: trimmedPath) { entry in
            entry.name = (name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? name : nil
            entry.command = trimmedCommand
            entry.url = (url?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? url : nil
            entry.openBrowser = openBrowser
            entry.enabled = true
        }
        scanNow()
    }

    /// 添加扫描根目录并刷新列表，给出明确的结果提示。
    func addRootAndRefresh(_ path: String) {
        let added = configManager.addRootIfNew(path)
        let before = Set(projects.map { $0.id })
        let name = (path as NSString).lastPathComponent
        scanNow { [weak self] in
            guard let self else { return }
            let after = Set(self.projects.map { $0.id })
            let newCount = after.subtracting(before).count

            if !added {
                self.setStatus("「\(name)」已在扫描列表中")
            } else if newCount > 0 {
                self.setStatus("已添加「\(name)」，发现 \(newCount) 个可启动项目")
            } else if after.isEmpty {
                self.setStatus("「\(name)」下没有找到可启动的项目", warning: true)
            } else {
                self.setStatus("已添加「\(name)」，但没有新增项目", warning: true)
            }
        }
    }

    // MARK: - 设置

    var currentRoots: [String] { configManager.load().roots }
    var isScanHomeTopLevel: Bool { configManager.load().shouldScanHomeTopLevel }

    func removeRoot(_ path: String) {
        var config = configManager.load()
        let expanded = configManager.expandTilde(path)
        config.roots.removeAll { configManager.expandTilde($0) == expanded }
        configManager.save(config)
        scanNow()
    }

    func setScanHomeTopLevel(_ enabled: Bool) {
        var config = configManager.load()
        config.scanHomeTopLevel = enabled
        configManager.save(config)
        scanNow()
    }

    func makeRelative(_ path: String) -> String {
        configManager.makeRelative(path)
    }

    // MARK: - 开机自启动

    func isAutoLaunchEnabled() -> Bool {
        FileManager.default.fileExists(atPath: AppInfo.launchAgentPath)
    }

    func setAutoLaunch(_ enabled: Bool) {
        if enabled {
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>Label</key>
              <string>\(AppInfo.launchAgentLabel)</string>
              <key>ProgramArguments</key>
              <array>
                <string>\(AppInfo.executablePath)</string>
              </array>
              <key>RunAtLoad</key>
              <true/>
              <key>KeepAlive</key>
              <false/>
            </dict>
            </plist>
            """
            try? plist.write(toFile: AppInfo.launchAgentPath, atomically: true, encoding: .utf8)
            _ = ProcessRunner.run("/bin/launchctl", ["load", AppInfo.launchAgentPath])
            setStatus("已开启开机自启动")
        } else {
            _ = ProcessRunner.run("/bin/launchctl", ["unload", AppInfo.launchAgentPath])
            try? FileManager.default.removeItem(atPath: AppInfo.launchAgentPath)
            setStatus("已关闭开机自启动")
        }
    }

    // MARK: - 状态提示

    private func setStatus(_ message: String, warning: Bool = false) {
        statusMessage = message
        statusIsWarning = warning
        statusClearWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.statusMessage = nil
        }
        statusClearWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Timing.noticeDuration, execute: workItem)
    }

    /// 复制项目的启动命令到剪贴板。
    func copyCommand(_ project: Project) {
        guard let command = project.command, !command.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(command, forType: .string)
        setStatus("已复制启动命令：\(command)")
    }

    // MARK: - 打开相关文件

    func openConfig() {
        configManager.ensureExists()
        NSWorkspace.shared.open(configManager.configURL)
    }

    func revealConfig() {
        configManager.ensureExists()
        NSWorkspace.shared.activateFileViewerSelecting([configManager.configURL])
    }

    func openLog(_ project: Project) {
        let logPath = processManager.runningInfo(path: project.id)?.logFile ?? lastLogFiles[project.id]
        guard let logPath, FileManager.default.fileExists(atPath: logPath) else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
    }

    func reveal(_ project: Project) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.path)])
    }

    // MARK: - 配置文件热更新

    private func startWatchingConfig() {
        let fd = open(configManager.configURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            self?.scanNow()
            self?.refreshRunning()
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        fileWatcher = source
    }
}
