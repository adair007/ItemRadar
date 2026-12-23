# ItemRadar

[中文](README.md) · [Changelog](CHANGELOG.md)

![release](https://img.shields.io/github/v/release/adair007/ItemRadar)
![license](https://img.shields.io/github/license/adair007/ItemRadar)
![platform](https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey)
![stars](https://img.shields.io/github/stars/adair007/ItemRadar)

**A tiny Mac menu bar app for people who download GitHub projects and never remember how to start or stop them.**

Most open-source projects don't ship a desktop app. You have to open Terminal, remember the folder, type the right command, figure out the port, and kill the process later. ItemRadar turns all of that into a single menu bar popup:

- **Finds your projects automatically**: scans common folders on your Mac and lists what can be started.
- **One-click Start / Stop**: starts the project when you click **Start**, and cleanly stops its whole process tree (including Docker Compose containers) when you click **Stop**.
- **Opens the web page for you**: if the project has a web UI, ItemRadar picks a free port, waits until the page actually responds, and opens your browser automatically—no more guessing `localhost:3000` vs `5173`.

---

## Quick Start (3 steps)

### Option 1: Download the app (recommended)

1. Grab the latest `ItemRadar-v1.2.0.zip` from [Releases](https://github.com/adair007/ItemRadar/releases/latest) (Universal build for Apple Silicon & Intel, requires macOS 13+).
2. Unzip it and move `ItemRadar.app` into `~/Applications`.
3. Double-click to launch.

> If macOS warns on first launch, that's only because the app is ad-hoc signed (not notarized with a paid Apple Developer account). Go to **System Settings → Privacy & Security** and click **Open Anyway**.

### Option 2: Build from source

Requires Xcode Command Line Tools (`xcode-select --install`):

```sh
git clone https://github.com/adair007/ItemRadar.git
cd ItemRadar
./build.sh
cp -R build/ItemRadar.app ~/Applications/
open ~/Applications/ItemRadar.app
```

---

## How to Use

After launch, click the icon in the **top-right menu bar** to open your project list.

### 1. Automatic project discovery

ItemRadar scans in the background and remembers the list locally so it opens instantly next time. By default it checks:
- `~/Documents`, `~/Downloads`, and `~/Desktop` (up to 3 levels deep)
- Your home folder top level, plus common code folders like `~/code`, `~/github`, `~/Projects`, `~/workspace`, and `~/dev`

If your projects live somewhere else:
- Click the 📁 **folder icon** (top-right) to add that folder.
- Click the 🔄 **refresh icon** whenever you clone new repos.

### 2. One-click Start & Stop

- Click blue **Start**:
  - The dot turns green (**Running**). If the project has a web UI, you'll see its port (like `:5173`) and your browser will open automatically.
  - If you already started a project manually in Terminal on its configured port, ItemRadar can detect it too and label it as running externally.
- Click red **Stop**:
  - Stops the app and any child processes it spawned. For Docker Compose projects, it also runs `docker compose stop` so background containers don't linger and hold ports.
  - Quitting ItemRadar itself does **not** kill running services—they keep working, and ItemRadar picks them back up next time you open it.

### 3. What if a project crashes?

- If a service exits within 3 seconds of starting, a red banner appears at the top with the most relevant error line from the log.
- **Right-click → Open logs** lets you read the full output—even after the process has already exited.

### 4. Right-click menu

Right-click any project row to:
- **Show in Finder**: jump straight to the folder
- **Open logs**: inspect stdout/stderr output
- **Open in browser**: reopen the web page anytime
- **Edit…**: change the display name, start command, fixed URL, or auto-open toggle (saved permanently)
- **Copy start command**: grab the command for Terminal
- **Remove from list**: hide a project without deleting any files

### 5. Can't find a project?

ItemRadar only lists projects where it can figure out how to start them. Global CLI tools (like `astrbot` or `dsh`), injected runtimes, or unusual setups won't show up automatically.

Click **Add manually** at the bottom, pick the folder, enter the start command (you can click **Auto-detect** first to let it guess), and save.

### 6. Settings

Click ⚙ **Settings** (top-right) to add/remove scan folders, toggle scanning the home/code folders, and turn **Launch at login** on or off.

---

## How Automatic Browser Opening Works

To avoid port conflicts and blank error pages, ItemRadar uses two layers:

1. **Picks a free port before starting**  
   For common web frameworks (Vite, Next.js, Vue CLI, Nuxt, Astro, Angular, SvelteKit, CRA, Django, Flask, FastAPI, Uvicorn, Streamlit, PHP, Rails, Python `http.server`), custom scripts that read `PORT` / `*PORT` env vars, and Docker Compose files using `${VAR:-PORT}`, it finds an unused port and injects it automatically.

2. **Detects the real web port after starting**  
   For multi-process launchers (`concurrently`, `turbo`, custom `start.sh`) where flags shouldn't be forced, it watches for up to 30 seconds:
   - Reads URLs from the startup log (ANSI color codes stripped)
   - Checks every listening port in the entire process tree (even detached child processes) plus Docker Compose published ports
   - Sends a lightweight HTTP check to skip `502`/`503` warm-up pages and ignore database/debug ports; if a service returns 404 on `/` but HTML on `/docs` (like FastAPI), it opens `/docs` directly.

> Tip: if a project starts two web UIs at once or uses a custom subpath like `/webui`, right-click → **Edit…** and set the **Web URL** once so it always opens the exact page you want.

---

## How It Guesses the Start Command

Manual settings always win. Otherwise ItemRadar checks in this order:

1. **Node.js (`package.json`)**: detects `pnpm` / `yarn` / `bun` / `npm`, scores available scripts (skipping `build`/`test`/`lint`/`tsc --watch`), and peeks at the entry file so web servers beat CLI scripts.
2. **Docker Compose** (`docker-compose.yml` / `compose.yml`): `docker compose up`.
3. **Python** (prefers `.venv` / `venv` inside the project): `manage.py runserver`, `streamlit_app.py`, `server.py`, `app.py`, `main.py`.
4. **Other languages**: Rust (`cargo run`), Go (`go run .`), PHP (`php -S`), .NET (`dotnet run`), Rails (`bundle exec rails server`).
5. **`start.sh`**: used if it clearly launches a web server.
6. **Static HTML sites**: in a repo (`.git` or `package.json`) with `index.html`, `web/index.html`, or `public/index.html`, starts Python's built-in HTTP server.
7. **Monorepos**: if the root folder has no startable command, it keeps looking inside subfolders (like `apps/web`).

---

## Quick FAQ

| Issue | What to do |
|---|---|
| Clicking Start shows a red error | Read the error line in the banner or right-click → **Open logs**; usually dependencies aren't installed yet (e.g. `npm install`) |
| Wrong page or blank tab opens | Right-click → **Edit…** and set the Web URL; turn off **Auto-open browser** if you don't want it |
| Cold start took longer than 30s | Once it finishes starting, click the globe icon (🌐) on the row to open it |
| Name shows up as `web` or `front` | Right-click → **Edit…** to rename it |
| Project shouldn't be listed | Right-click → **Remove from list** (your files stay untouched) |
| Does it install dependencies? | **No.** ItemRadar never runs `npm install`, `pip install`, or `docker pull` behind your back—install dependencies once yourself first |

---

## Lightweight & Local

- Native SwiftUI/AppKit app—no bundled browser engine, no heavy background polling.
- Practically zero CPU/memory while sitting idle in the menu bar.
- Everything stays local in `~/.projectbar/`.

---

## Advanced (Optional)

### Files & folders

- App: `~/Applications/ItemRadar.app`
- Config: `~/.projectbar/config.json` (auto-reloads on save)
- State & cache: `~/.projectbar/state.json`, `~/.projectbar/scan-cache.json`
- Logs: `~/.projectbar/logs/`

### Command-line mode

```sh
BIN=~/Applications/ItemRadar.app/Contents/MacOS/ItemRadar
"$BIN" --scan                   # list discovered projects, commands, and web capability
"$BIN" --plan <name-or-path>    # preview port allocation without starting
"$BIN" --start <name-or-path>   # start
"$BIN" --stop <name-or-path>    # stop
"$BIN" --status <name-or-path>  # check status
"$BIN" --test-url "<command>"   # test URL detection for a command
```

### Uninstall

```sh
launchctl unload ~/Library/LaunchAgents/local.itemradar.plist 2>/dev/null || true
rm -f ~/Library/LaunchAgents/local.itemradar.plist
rm -rf ~/Applications/ItemRadar.app
# Uncomment to also remove config and logs:
# rm -rf ~/.projectbar
```

### Tests

```sh
./Tests/run-tests.sh
```
