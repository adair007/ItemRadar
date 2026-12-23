# ItemRadar

[English](README-EN.md) · [更新日志](CHANGELOG.md)

![release](https://img.shields.io/github/v/release/adair007/ItemRadar)
![license](https://img.shields.io/github/license/adair007/ItemRadar)
![platform](https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey)
![stars](https://img.shields.io/github/stars/adair007/ItemRadar)

**一个专门治「下了 GitHub 项目却不知道怎么启动、怎么关」的 Mac 菜单栏小工具。**

很多开源项目没有桌面图标，平时得打开终端、记路径、敲启动命令、找端口、再手动关进程。ItemRadar 帮你把这些事变成一个菜单栏按钮：

- **自动找到项目**：扫一遍你电脑里的常见目录，把能启动的项目列出来。
- **一键启动和停止**：点「启动」就跑起来，点「停止」就把整套相关进程（包括 Docker 容器）干净关掉。
- **自动开网页**：只要项目有网页界面，它会自己找个没被占用的端口启动，等网页真正能打开了再弹浏览器，不用你再手动试 `localhost:3000` 还是 `5173`。

---

## 快速开始（3 步）

### 方式一：直接下载安装包（推荐）

1. 去 [Releases 页面](https://github.com/adair007/ItemRadar/releases/latest) 下载最新的 `ItemRadar-v1.2.0.zip`（支持 Apple Silicon M 芯片和 Intel Mac，需要 macOS 13 或更高版本）。
2. 解压后把 `ItemRadar.app` 拖进 `应用程序`（`~/Applications`）文件夹。
3. 双击打开。

> 首次打开如果系统提示「无法验证开发者」或「已损坏」：因为这是个人开源工具、未购买苹果开发者签名，去「系统设置 → 隐私与安全性」点一下「仍要打开」即可。

### 方式二：自己从源码编译

需要先装 Xcode 命令行工具（`xcode-select --install`）：

```sh
git clone https://github.com/adair007/ItemRadar.git
cd ItemRadar
./build.sh
cp -R build/ItemRadar.app ~/Applications/
open ~/Applications/ItemRadar.app
```

---

## 怎么用？

打开后，屏幕**右上角菜单栏**会出现一个小图标，点开就能看到你的项目列表。

### 1. 自动发现项目

首次打开会自动在后台扫一遍，默认看这些地方：
- 「文稿」「下载」「桌面」（往下找 3 层）
- 用户主目录顶层，以及 `~/code`、`~/github`、`~/Projects`、`~/workspace`、`~/dev` 这类放代码的常用文件夹

如果项目放在别处：
- 点右上角 📁 **「从指定文件夹获取项目」**，选中文件夹就行。
- 扫出来的列表会做本地缓存，下次打开秒开；新增了项目就点 🔄 **「刷新」**。

### 2. 一键启动 / 停止

- 点项目右边的蓝色 **「启动」** 按钮：
  - 状态变成绿色「运行中」，有网页端的话会显示它的端口号（比如 `:5173`），并自动帮你打开浏览器。
  - 如果你之前在终端里自己开过某个项目，只要端口对得上，它也会标出「外部运行」。
- 点红色 **「停止」** 按钮：
  - 会把项目启动出来的子进程一起关掉；如果是 Docker Compose 项目，还会顺带停掉后台容器，不留垃圾进程占端口。
  - 关掉 ItemRadar 菜单栏应用本身**不会**杀掉你已经启动的服务，下次打开还能接着管。

### 3. 启动失败了怎么办？

- 如果点启动后 3 秒内程序自己退出了，面板顶部会弹红色提示条，直接把日志里最关键的那句报错摘出来给你看。
- **右键项目 → 「打开日志」** 可以看完整输出（就算程序已经崩了退出了，依然能点开看）。

### 4. 右键能干嘛？

在任意项目上右键：
- **在 Finder 中显示**：直接打开项目文件夹
- **打开日志**：看启动输出和报错
- **在浏览器打开**：网页关掉了可以重新点开
- **编辑…**：改显示名、启动命令、固定网址、要不要自动开浏览器（改一次永久记住）
- **复制启动命令**：想自己去终端里跑也能一键复制
- **从列表中移除**：不想看见的项目可以藏起来（不会删你电脑里的文件）

### 5. 没扫到某个项目？

- **常见原因**：ItemRadar 只会显示「能找到启动方式」的项目。如果项目还没装依赖、或者它是个全局命令行工具（比如 `astrbot`、`dsh`）、或者启动方式比较冷门，扫描器可能会跳过它。
- **解决办法**：点面板底部 **「手动添加」**，选文件夹、填启动命令（可以点「自动识别」先让它帮你填一遍），保存就能一键管了。

### 6. 顺手设置

点右上角 ⚙ **「设置」**，可以：
- 增删要扫描的文件夹
- 开关「额外扫描用户目录顶层」
- 开关「开机自启动」

---

## 它是怎么帮我「自动开网页」的？

很多人最头疼的就是「端口被占」或者「不知道打开哪个地址」。ItemRadar 做了两层保险：

1. **启动前先抢一个空闲端口**  
   遇到常见 Web 框架（Vite、Next.js、Vue、Nuxt、Astro、Angular、SvelteKit、React、Django、Flask、FastAPI、Uvicorn、Streamlit、PHP、Rails、Python 静态服务器等），或者读取 `PORT` / `*PORT` 环境变量的自定义脚本、以及写了 `${变量:-端口}` 的 Docker Compose 项目，它会在启动前先帮你找一个**当前没被占用**的端口填进去，避免两个项目撞车。

2. **启动后再盯一遍真实端口**  
   对于那种一次同时开好几个子服务（比如 `concurrently`、`turbo` 或复杂 `start.sh`）的项目，它不硬改参数，而是在启动后最多等 30 秒：
   - 一边读启动日志里的网址（自动去掉终端颜色乱码）
   - 一边查整棵进程树（包括子进程、孙进程）和 Docker 映射的端口
   - 还会真的敲一下 HTTP，**跳过还没准备好的 `502`/`503` 页面**和数据库/调试端口，等网页真能打开了再弹浏览器；像 FastAPI 这种首页返回 404 但 `/docs` 能打开的接口服务，还会自动帮你打开 `/docs`。

> 小提醒：项目如果已经写死了地址，或者同时开了「用户端 + 管理端」两个网页，偶尔可能不是你最想看的那个；**右键 →「编辑…」**把「网页地址」填死一次，以后就永远开对了。

---

## 它会自动识别哪些项目？（大致规则）

按从上到下的顺序猜，手动配置永远优先：

1. **Node.js 项目（有 `package.json`）**：自动识别 `pnpm` / `yarn` / `bun` / `npm`，并给脚本打分挑最像「Web 服务」的那个（会避开 `build`/`test`/`lint`/`tsc --watch`，还会扫一眼入口代码，避免把命令行脚本误当成网站）。
2. **Docker 项目（有 `docker-compose.yml` / `compose.yml`）**：用 `docker compose up`。
3. **Python 项目**：优先用项目自带的 `.venv` / `venv`，依次识别 `manage.py`（Django）、`streamlit_app.py`、`server.py`、`app.py`、`main.py`。
4. **其他常见语言**：Rust（`cargo run`）、Go（`go run .`）、PHP（`php -S`）、.NET（`dotnet run`）、Ruby on Rails。
5. **一键脚本 `start.sh`**：如果里面明显在启动 Web 服务，会用 `bash start.sh`。
6. **纯静态网页**：有 `.git` 或 `package.json` 且含 `index.html` / `web/index.html` / `public/index.html`，自动用 Python 起个本地静态服务。
7. **大仓库套小项目（Monorepo）**：根目录本身没法直接启动时，会自动继续往下找子目录（比如 `apps/web`）。

---

## 常见小问题

| 遇到什么情况 | 怎么办 |
|---|---|
| 点「启动」没反应 / 弹出红条 | 看红条上的报错摘要，或者右键 →「打开日志」；通常是项目还没装依赖（如没跑 `npm install`） |
| 网页打开是白的 / 不是想看的页面 | 右键 →「编辑…」把「网页地址」写死；不想自动弹浏览器就关掉「自动打开浏览器」 |
| 冷启动特别慢（超过 30 秒），浏览器没自动弹 | 等服务启动完，点项目行里的地球图标（🌐）手动补开一次 |
| 名字显示成 `web`、`front` 分不清是谁 | 右键 →「编辑…」改个顺眼的名字 |
| 某个项目根本不需要管 | 右键 →「从列表中移除」（不会删你的代码） |
| 不想把东西乱装到系统里 | 本工具**不会**自动帮你 `npm install` / `pip install` / 拉镜像，缺依赖需要你自己先装好 |

---

## 轻量、不费电

- 纯原生 macOS 应用（SwiftUI + AppKit），不嵌浏览器内核，没有花里胡哨的动画。
- 平时放菜单栏里几乎不占 CPU 和内存，只有你点「刷新」、改配置、或者刚点「启动」等网页就绪的那几秒才会干活。
- 不上传任何数据，所有配置和日志都在你本地：`~/.projectbar/`。

---

## 进阶用法（用不到可以跳过）

### 配置文件位置

- 应用本体：`~/Applications/ItemRadar.app`
- 配置文件：`~/.projectbar/config.json`（改完保存会自动刷新，不用重启）
- 运行状态与缓存：`~/.projectbar/state.json`、`~/.projectbar/scan-cache.json`
- 服务日志：`~/.projectbar/logs/`

### 命令行模式

```sh
BIN=~/Applications/ItemRadar.app/Contents/MacOS/ItemRadar
"$BIN" --scan                  # 看看扫到了哪些项目、识别出什么命令、有没有 Web 端
"$BIN" --plan <项目名或路径>    # 只看它会怎么挑端口，不真正启动
"$BIN" --start <项目名或路径>   # 启动
"$BIN" --stop <项目名或路径>    # 停止
"$BIN" --status <项目名或路径>  # 查看状态
"$BIN" --test-url "<命令>"      # 测试某条命令启动后能不能探测到网页地址
```

### 卸载

```sh
launchctl unload ~/Library/LaunchAgents/local.itemradar.plist 2>/dev/null || true
rm -f ~/Library/LaunchAgents/local.itemradar.plist
rm -rf ~/Applications/ItemRadar.app
# 如果连配置和日志也想一起删掉，取消下面这行注释：
# rm -rf ~/.projectbar
```

### 跑自动化测试

```sh
./Tests/run-tests.sh
```
