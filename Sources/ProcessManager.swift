import Foundation

/// 一条已启动服务的记录。
struct RunningInfo: Codable {
    var pid: Int32
    var logFile: String
    var startedAt: Date
    /// 启动前预分配给 Web 端的端口；非 Web 项目或未注入时为 nil。
    var port: Int? = nil
}

/// 负责服务的启动 / 停止 / 状态跟踪与持久化。
/// 启动使用 posix_spawn 建立独立进程组，便于一键停止整棵进程树。
final class ProcessManager {
    private struct State: Codable {
        var running: [String: RunningInfo]
    }

    private(set) var running: [String: RunningInfo] = [:]
    private let stateURL: URL
    private let logsDir: URL

    init(stateURL: URL, logsDir: URL) {
        self.stateURL = stateURL
        self.logsDir = logsDir
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        loadState()
    }

    // MARK: - 对外接口

    func isRunning(path: String) -> Bool {
        guard let info = running[path] else { return false }
        return isAlive(pid: info.pid)
    }

    func runningInfo(path: String) -> RunningInfo? {
        running[path]
    }

    func isAlive(pid: Int32) -> Bool {
        ProcessRunner.reapExitedChildren()
        if kill(pid, 0) == 0 { return true }
        return kill(-pid, 0) == 0
    }

    @discardableResult
    func start(path: String, command: String, env: [String: String] = [:], port: Int? = nil) throws -> RunningInfo {
        if let existing = running[path], isAlive(pid: existing.pid) {
            return existing
        }
        let base = (path as NSString).lastPathComponent
        let logFile = logsDir
            .appendingPathComponent("\(base)-\(UUID().uuidString.prefix(6)).log")
            .path
        let pid = try spawn(command: command, cwd: path, logFile: logFile, env: env)
        let info = RunningInfo(pid: pid, logFile: logFile, startedAt: Date(), port: port)
        running[path] = info
        saveState()
        return info
    }

    func stop(path: String) {
        guard let info = running.removeValue(forKey: path) else { return }
        saveState()
        terminate(pid: info.pid)
    }

    /// 进程已自行退出时清理持久化的运行记录，避免 state.json 残留失效记录。
    func markExited(path: String) {
        guard running.removeValue(forKey: path) != nil else { return }
        saveState()
    }

    /// 优雅停止整棵进程树：先 SIGTERM，3 秒后仍存活则 SIGKILL。
    /// 同时向 pid 本身、进程组 -pid 以及跨进程组的所有后代发信号（兼容外部启动的进程）。
    func terminate(pid: Int32) {
        let descendants = ProcessRunner.descendantPIDs(of: pid)
        kill(pid, SIGTERM)
        kill(-pid, SIGTERM)
        for d in descendants {
            kill(d, SIGTERM)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            if kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
            }
            kill(-pid, SIGKILL)
            for d in descendants where self.isAlive(pid: d) {
                kill(d, SIGKILL)
            }
        }
    }

    // MARK: - posix_spawn

    private func spawn(command: String, cwd: String, logFile: String, env: [String: String] = [:]) throws -> Int32 {
        var pid: pid_t = 0
        var fileActions: posix_spawn_file_actions_t?
        var attrs: posix_spawnattr_t?
        posix_spawn_file_actions_init(&fileActions)
        posix_spawnattr_init(&attrs)
        defer {
            posix_spawn_file_actions_destroy(&fileActions)
            posix_spawnattr_destroy(&attrs)
        }

        // stdin 来自 /dev/null；stdout/stderr 追加写入日志文件。
        posix_spawn_file_actions_addopen(&fileActions, 0, "/dev/null", O_RDONLY, 0)
        let logC = strdup(logFile)
        defer { free(logC) }
        posix_spawn_file_actions_addopen(&fileActions, 1, logC, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_addopen(&fileActions, 2, logC, O_WRONLY | O_CREAT | O_APPEND, 0o644)

        // 切换到项目目录。
        let cwdC = strdup(cwd)
        defer { free(cwdC) }
        posix_spawn_file_actions_addchdir_np(&fileActions, cwdC)

        // 新进程组：pgid = 子进程 pid，从而可以 kill(-pid) 停止整棵树。
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attrs, 0)

        // 通过登录 shell 运行，使用用户实际 shell 以便继承正确的 PATH 配置。
        let shell = CommandValidator.userShell
        let argv: [UnsafeMutablePointer<CChar>?] =
            [shell, "-l", "-c", command].map { $0.withCString { strdup($0) } } + [nil]
        defer { argv.forEach { $0.map { free($0) } } }

        // 追加环境变量（如 PORT / HOST）：在继承环境之上覆盖，PATH 等仍由登录 shell 补齐。
        var envp: [UnsafeMutablePointer<CChar>?] = []
        if !env.isEmpty {
            var environment = ProcessInfo.processInfo.environment
            for (key, value) in env { environment[key] = value }
            envp = environment.map { strdup("\($0.key)=\($0.value)") }
            envp.append(nil)
        }
        defer { envp.forEach { $0.map { free($0) } } }

        let status: Int32
        if envp.isEmpty {
            status = posix_spawn(&pid, shell, &fileActions, &attrs, argv, nil)
        } else {
            status = posix_spawn(&pid, shell, &fileActions, &attrs, argv, envp)
        }
        guard status == 0 else {
            throw NSError(
                domain: "ItemRadar.ProcessManager",
                code: Int(status),
                userInfo: [
                    NSLocalizedDescriptionKey: "posix_spawn 失败: \(String(cString: strerror(status)))"
                ]
            )
        }
        return pid
    }

    // MARK: - 状态持久化

    private func loadState() {
        guard let data = try? Data(contentsOf: stateURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let state = try? decoder.decode(State.self, from: data) else { return }
        for (path, info) in state.running where isAlive(pid: info.pid) {
            running[path] = info
        }
        saveState() // 清理已失效记录
    }

    private func saveState() {
        let state = State(running: running)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }
}
