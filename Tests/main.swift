import Foundation

var failures = 0

func expect(_ condition: Bool, _ message: String, file: String = #file, line: Int = #line) {
    if !condition {
        fputs("❌ FAIL [\(file):\(line)] \(message)\n", stderr)
        failures += 1
    } else {
        print("✅ \(message)")
    }
}

let fm = FileManager.default
let tmpRoot = fm.temporaryDirectory.appendingPathComponent("itemradar-tests-\(UUID().uuidString.prefix(6))")
try? fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmpRoot) }

func makeProject(_ name: String, files: [String: String]) -> String {
    let dir = tmpRoot.appendingPathComponent(name)
    for (rel, content) in files {
        let fileURL = dir.appendingPathComponent(rel)
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? content.write(to: fileURL, atomically: true, encoding: .utf8)
    }
    return dir.path
}

// 1. CLI + Web server 混合项目：优先选择 Web server 脚本，且正确识别 *PORT 环境变量
let cliAndWeb = makeProject("cli-and-web", files: [
    "package.json": """
    {
      "name": "cli-and-web",
      "scripts": {
        "dev": "tsx src/cli/index.ts",
        "points": "tsx src/points-server.ts"
      }
    }
    """,
    "src/cli/index.ts": "import { Command } from 'commander'; const program = new Command(); program.parse();",
    "src/points-server.ts": "import { createServer } from 'node:http'; const PORT = Number(process.env.POINTS_PORT ?? 4888);",
    "web/points.html": "<html></html>"
])
let resolvedCLIWeb = ProjectScanner.resolveCommand(for: cliAndWeb)
expect(resolvedCLIWeb == "npm run points", "CLI+Web project picks 'npm run points' over 'npm run dev'")
expect(ProjectScanner.detectWebCapability(path: cliAndWeb, command: resolvedCLIWeb ?? ""), "CLI+Web project detected as hasWebUI=true")
let envPlan = WebLauncher.plan(path: cliAndWeb, command: "npm run points", occupied: [4888])
expect(envPlan?.port == 4889 && envPlan?.env["POINTS_PORT"] == "4889", "WebLauncher shifts occupied 4888 -> 4889 and sets POINTS_PORT")

// 2. 纯编译监听（tsc --watch）与 Electron 桌面端区分
let tscOnly = makeProject("tsc-only", files: [
    "package.json": #"{"scripts":{"dev":"npx tsc --watch","build":"tsc"}}"#
])
expect(ProjectScanner.resolveCommand(for: tscOnly) == nil, "Pure tsc --watch project is skipped as non-service")

let electronApp = makeProject("electron-app", files: [
    "package.json": #"{"scripts":{"dev":"electron-vite dev"}}"#,
    "pnpm-lock.yaml": ""
])
expect(ProjectScanner.resolveCommand(for: electronApp) == "pnpm run dev", "Electron project resolves pnpm run dev")
expect(!ProjectScanner.detectWebCapability(path: electronApp, command: "pnpm run dev"), "Electron project hasWebUI=false")
expect(WebLauncher.plan(path: electronApp, command: "pnpm run dev", occupied: []) == nil, "Electron project skips Web port injection")

// 3. Monorepo 空壳根目录继续向下发现 apps/web，且不匹配 vinext -> next
let monorepo = makeProject("monorepo", files: [
    "package.json": #"{"private":true,"workspaces":["apps/*"],"scripts":{"build":"turbo build"}}"#,
    "apps/web/package.json": #"{"scripts":{"dev":"vite"}}"#
])
let discovered = ProjectScanner.projectPaths(in: tmpRoot.path, depth: 3)
expect(discovered.contains("\(monorepo)/apps/web") && !discovered.contains(monorepo), "Monorepo recurses into apps/web when root has no run script")

let vinextProj = makeProject("vinext-proj", files: [
    "package.json": #"{"scripts":{"dev":"concurrently -k -n vinext,proxy \"vp run web#dev\" \"vp run proxy\""}}"#,
    "pnpm-lock.yaml": ""
])
expect(WebLauncher.plan(path: vinextProj, command: "pnpm run dev", occupied: []) == nil, "Orchestrator containing 'vinext' is not misclassified as 'next'")

// 4. 静态 HTML 守卫：有 .git/package.json 才托底，纯数据目录不误扫
let dataDir = makeProject("data-snapshots/item1", files: ["index.html": "<html></html>"])
let staticSite = makeProject("static-site", files: [".git/HEAD": "ref: refs/heads/main", "web/index.html": "<html></html>"])
expect(ProjectScanner.resolveCommand(for: dataDir) == nil, "Random data dir with index.html is ignored")
let staticCmd = ProjectScanner.resolveCommand(for: staticSite)
expect(staticCmd == "python3 -m http.server 8000 --bind 127.0.0.1 -d web", "Static web repo uses python http.server -d web")
let staticPlan = WebLauncher.plan(path: staticSite, command: staticCmd ?? "", occupied: [8000])
expect(staticPlan?.port == 8001 && (staticPlan?.command.contains("-d web") == true), "Static web plan shifts port 8000 -> 8001 and preserves -d web")

// 5. Docker Compose ${VAR:-PORT} 自动避让端口冲突
let composeProj = makeProject("compose-proj", files: [
    "docker-compose.yml": """
    services:
      postgres:
        ports:
          - "${PG_PORT:-5432}:5432"
      caddy:
        ports:
          - "${CADDY_HTTP_PORT:-8088}:80"
    """
])
let composePlan = WebLauncher.plan(path: composeProj, command: "docker compose up", occupied: [8088])
expect(composePlan?.port == 8089 && composePlan?.env["CADDY_HTTP_PORT"] == "8089", "Docker Compose injects CADDY_HTTP_PORT=8089 when 8088 is occupied")

// 6. URLDetector ANSI 剥离、纠错与解析
let ansiLog = "\u{001B}[32m  ➜  Local:   http://127.0.0.1:\u{001B}[1m5179\u{001B}[22m/\u{001B}[39m\n"
let parsedANSI = URLDetector.allURLs(in: ansiLog)
expect(parsedANSI.first?.port == 5179, "URLDetector strips ANSI escape sequences before parsing URLs")
expect(URLDetector.normalize("127.0.0.1.4888")?.absoluteString == "http://127.0.0.1:4888", "URLDetector fixes dot-instead-of-colon typo")

// 7. 用户主目录常见开发目录（~/code、~/github）深度发现，同时不误扫非开发目录
let fakeHome = tmpRoot.appendingPathComponent("fake-home")
let directHomeProj = makeProject("fake-home/direct-app", files: [
    "package.json": #"{"scripts":{"dev":"vite"}}"#
])
let codeSubProj = makeProject("fake-home/code/my-gh-repo", files: [
    "package.json": #"{"scripts":{"dev":"next dev"}}"#
])
let githubSubProj = makeProject("fake-home/github/org/demo-web", files: [
    "package.json": #"{"scripts":{"dev":"vite"}}"#
])
let ignoredPicturesProj = makeProject("fake-home/Pictures/nested-demo", files: [
    "package.json": #"{"scripts":{"dev":"vite"}}"#
])
let homeDiscovered = ProjectScanner.homeTopLevelProjectPaths(in: fakeHome.path, depth: 3)
expect(homeDiscovered.contains(directHomeProj), "homeTopLevelProjectPaths finds direct home project")
expect(homeDiscovered.contains(codeSubProj), "homeTopLevelProjectPaths finds project inside ~/code")
expect(homeDiscovered.contains(githubSubProj), "homeTopLevelProjectPaths finds project inside ~/github/org")
expect(!homeDiscovered.contains(ignoredPicturesProj), "homeTopLevelProjectPaths skips non-dev folders like ~/Pictures")

// 8. pidMatchesProject 精准匹配：不因通用解释器/CLI 误判其他项目，支持 cwd 与 open -a
expect(
    !URLDetector.commandArgsMatchProject(
        args: "/usr/local/bin/node /tmp/other-app/server.js",
        cwd: "/tmp/other-app",
        command: "node server.js",
        path: "/tmp/my-app"
    ),
    "Different project running node is NOT matched by generic 'node' token"
)
expect(
    !URLDetector.commandArgsMatchProject(
        args: "/opt/homebrew/bin/python3 -m uvicorn main:app",
        cwd: "/",
        command: "uvicorn main:app",
        path: "/tmp/my-api"
    ),
    "Generic 'uvicorn' token without matching path/cwd does NOT false-match"
)
expect(
    URLDetector.commandArgsMatchProject(
        args: "python3 server.py",
        cwd: "/tmp/my-api",
        command: "python3 server.py",
        path: "/tmp/my-api"
    ),
    "Exact process cwd matches project even when ps args omit project path"
)
expect(
    URLDetector.commandArgsMatchProject(
        args: "/Applications/QQ.app/Contents/MacOS/QQ",
        cwd: "/",
        command: "open -a QQ",
        path: "/Users/test/napcat"
    ),
    "open -a QQ matches running QQ process"
)
expect(
    URLDetector.isDockerComposeCommand("docker compose up") && URLDetector.isDockerComposeCommand("docker-compose up -d"),
    "Docker Compose command detection handles both v1 and v2"
)

// 9. 真实本地服务回归：FastAPI 风格（/ 返回 404，/docs 返回 HTML）保留 /docs 路径；503 -> 200 就绪等待
let probePort = PortAllocator.allocate(from: 18400, excluding: []) ?? 18400
let docsScript = """
import http.server, socketserver
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/docs':
            self.send_response(200)
            self.send_header('Content-Type', 'text/html; charset=utf-8')
            self.end_headers()
            self.wfile.write(b'<html><body>Swagger UI</body></html>')
        else:
            self.send_response(404)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(b'{"detail":"Not Found"}')
    def log_message(self, *args): pass
socketserver.TCPServer(('127.0.0.1', \(probePort)), H).serve_forever()
"""
let docsPM = ProcessManager(
    stateURL: tmpRoot.appendingPathComponent("docs-state.json"),
    logsDir: tmpRoot.appendingPathComponent("docs-logs")
)
let docsScriptPath = tmpRoot.appendingPathComponent("docs_server.py").path
try? docsScript.write(toFile: docsScriptPath, atomically: true, encoding: .utf8)
if let docsInfo = try? docsPM.start(path: tmpRoot.path, command: "python3 \(docsScriptPath)") {
    var detectedDocsURL: URL?
    var docsDone = false
    URLDetector.detect(manualURL: nil, logFile: docsInfo.logFile, pid: docsInfo.pid, timeout: 6) { url in
        detectedDocsURL = url
        docsDone = true
    }
    while !docsDone {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
    }
    expect(detectedDocsURL?.absoluteString == "http://localhost:\(probePort)/docs", "FastAPI-style 404 root + HTML /docs resolves to http://localhost:\(probePort)/docs (got \(detectedDocsURL?.absoluteString ?? "nil"))")

    var waitedReady = false
    var waitedPath: String?
    var waitDone = false
    URLDetector.waitForPort(probePort, timeout: 5) { ready, path in
        waitedReady = ready
        waitedPath = path
        waitDone = true
    }
    while !waitDone {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
    }
    expect(waitedReady && waitedPath == "/docs", "waitForPort reports HTTP ready and returns /docs path")
    docsPM.stop(path: tmpRoot.path)
    usleep(150_000)
} else {
    expect(false, "Failed to spawn local docs_server.py test server")
}

// 10. waitForPort 跳过 503 启动中状态，等到真正 200 HTML 才放行
let warmingPort = PortAllocator.allocate(from: probePort + 2, excluding: [probePort]) ?? (probePort + 2)
let warmingScript = """
import http.server, socketserver, time
start = time.time()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if time.time() - start < 1.2:
            self.send_response(503)
            self.send_header('Content-Type', 'text/plain')
            self.end_headers()
            self.wfile.write(b'starting')
        else:
            self.send_response(200)
            self.send_header('Content-Type', 'text/html')
            self.end_headers()
            self.wfile.write(b'<html>ready</html>')
    def log_message(self, *args): pass
socketserver.TCPServer(('127.0.0.1', \(warmingPort)), H).serve_forever()
"""
let warmingScriptPath = tmpRoot.appendingPathComponent("warming_server.py").path
try? warmingScript.write(toFile: warmingScriptPath, atomically: true, encoding: .utf8)
let warmingStart = Date()
if let _ = try? docsPM.start(path: tmpRoot.path, command: "python3 \(warmingScriptPath)") {
    var warmReady = false
    var warmDone = false
    URLDetector.waitForPort(warmingPort, timeout: 6) { ready, _ in
        warmReady = ready
        warmDone = true
    }
    while !warmDone {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
    }
    let elapsed = Date().timeIntervalSince(warmingStart)
    expect(warmReady && elapsed >= 1.0, "waitForPort waits out 503 responses until 200 HTML (elapsed: \(String(format: "%.2f", elapsed))s)")
    docsPM.stop(path: tmpRoot.path)
    usleep(150_000)
} else {
    expect(false, "Failed to spawn local warming_server.py test server")
}

if failures > 0 {
    fputs("❌ \(failures) test(s) failed\n", stderr)
    exit(1)
}
print("🎉 All logic tests passed!")
