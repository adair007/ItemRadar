import Foundation

/// 同步运行一个外部命令，返回 stdout 文本（失败返回 nil）。
/// 统一封装 Process+Pipe 样板，避免散落各处。
enum ProcessRunner {
    static func run(_ executable: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let str = String(data: data, encoding: .utf8) else { return nil }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 回收已退出的直接子进程，避免僵尸进程让 kill(pid, 0) 误判为存活。
    static func reapExitedChildren() {
        while waitpid(-1, nil, WNOHANG) > 0 {}
    }

    /// 找出 pid 的所有后代进程（递归，跨进程组）。
    static func descendantPIDs(of pid: Int32) -> [Int32] {
        guard let output = run("/bin/ps", ["-eo", "pid=,ppid="]) else { return [] }
        var childrenMap: [Int32: [Int32]] = [:]
        for line in output.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0.isWhitespace }).compactMap { Int32($0) }
            guard parts.count >= 2 else { continue }
            childrenMap[parts[1], default: []].append(parts[0])
        }
        var result: [Int32] = []
        var queue: [Int32] = [pid]
        var visited: Set<Int32> = [pid]
        while !queue.isEmpty {
            let current = queue.removeFirst()
            guard let children = childrenMap[current] else { continue }
            for child in children where visited.insert(child).inserted {
                result.append(child)
                queue.append(child)
            }
        }
        return result
    }

    /// 判断 pid 或其任意后代进程是否仍在运行。
    static func isTreeAlive(rootPID pid: Int32) -> Bool {
        reapExitedChildren()
        if kill(pid, 0) == 0 || kill(-pid, 0) == 0 { return true }
        return descendantPIDs(of: pid).contains { kill($0, 0) == 0 }
    }
}