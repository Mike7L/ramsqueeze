# ramsqueeze

Maximize free RAM and Metal GPU memory on Apple Silicon Macs for local LLMs and heavy ML workloads.

Built in native **Swift** (`Mach` + `IOKit` + `libproc`) with **zero external dependencies** (~800 KB standalone binary) and no Python runtime overhead. Includes both the `ramsqueeze` CLI and the reusable `RamSqueezeCore` Swift Package library.

---

## Why This Exists

On 8 GB and 16 GB Apple Silicon Macs running macOS:
1. Background apps, browser helpers, Spotlight, Siri / Apple Intelligence, photo/media indexers, widgets, and compressed swap quietly hold **2–5 GB** of unified memory.
2. By default, macOS caps Metal GPU wired allocations (`iogpu.wired_limit_mb = 0`) at **~66% of total RAM** (~5.34 GB on an 8 GB Mac), even when more physical RAM is available.

`ramsqueeze` cleanly and reversibly clears non-essential processes, raises `iogpu.wired_limit_mb`, triggers synthetic Jetsam memory reclamation, and restores your normal macOS setup on `exit`.

---

## Real Measured Results (Apple M1, 8 GB Unified Memory)

Measured end-to-end on macOS with `ramsqueeze`:

| Metric | Normal Mac (before) | `extra-hard` (GUI) | `extra-hard-squeeze` / `max` (GUI) | **`headless` (`night` + Log Out)** |
|---|---:|---:|---:|---:|
| **Free RAM (unallocated)** | `61–82 MB` | `1.43 GB` | `2.61 GB` | **`5.03 GB`** |
| **Inactive + Speculative** | `1.25–1.30 GB` | `1.56 GB` | `1.64 GB` | **`0.75 GB`** |
| **Active** | `1.34–2.60 GB` | `1.70 GB` | `1.76 GB` | **`0.51 GB`** |
| **Wired (OS + GPU)** | `1.39–1.84 GB` | `1.71 GB` | `1.31 GB` | **`1.14 GB`** |
| **Compressor** | `3.05–3.35 GB` | `535 MB` | `148 MB` | **`92 MB`** |
| **Swap used** | `743 MB` | `0 MB` | `102 MB` | **`30 MB`** |
| **Memory pressure** | `35–36% free` | `69% free` | `80% free` | **`83% free`** |
| **Metal GPU wired cap** | `~5.34 GB` | `6912 MB` | `7168 MB` | **`7296 MB`** |

In `headless` mode on an 8 GB M1, macOS + kernel overhead drops to **~1.23 GB** (`wired + compressor`), leaving **~6.4–6.7 GB** usable without swap for a single model — enough for 7B–9B Q4/Q5/Q6 models or 12B–14B Q3 models.

---

## Installation

### Homebrew (recommended)

```bash
brew install Mike7L/tap/ramsqueeze
```

### Prebuilt binary (GitHub Releases)

Download the latest macOS binary from [Releases](https://github.com/Mike7L/ramsqueeze/releases):

```bash
curl -fsSL https://github.com/Mike7L/ramsqueeze/releases/latest/download/ramsqueeze-macos-arm64.tar.gz | tar -xz
sudo install -m 755 ramsqueeze /usr/local/bin/ramsqueeze
```

### Build from source

Requires macOS 13+ and Xcode or Apple Command Line Tools (`swift` 5.9+):

```bash
git clone https://github.com/Mike7L/ramsqueeze.git
cd ramsqueeze
PREFIX=/opt/homebrew make install   # or: sudo make install
```

Run tests:

```bash
swift test
```

---

## Quick Start

```bash
# 1. Inspect current RAM, Metal GPU cap, and reclaimable memory
ramsqueeze

# 2. Preview what will be closed or tuned (safe dry-run, changes nothing)
ramsqueeze preview max

# 3. Run your local LLM in squeezed mode (auto-restores everything on exit or Ctrl-C)
ramsqueeze run max -- \
  llama-cli -hf bartowski/Qwen2.5-7B-Instruct-GGUF:Q4_K_M -fa on -ctk q8_0 -ctv q8_0 -c 4096 -ngl 99
```

Or toggle manually:

```bash
ramsqueeze max      # enter max mode (same as: ramsqueeze on max)
# ... run your LLM / ML workload ...
ramsqueeze off      # restore Finder, LaunchAgents, Spotlight, and default Metal cap
```

> **Tip:** `deep`, `max`, and `headless` authenticate `sudo` upfront before closing any apps (required for `iogpu.wired_limit_mb`, `mdutil`, `memory_pressure`, and `purge`). To approve `sudo` with Touch ID, enable `auth sufficient pam_tid.so` in `/etc/pam.d/sudo_local`. Pass `--no-sudo` for user-space cleanup only.

### 3 Levels & Tradeoffs

| Level | Command | What It Adds | Tradeoff | Metal Cap (8 GB) |
|---|---|---|---|---|
| **`light`** | `ramsqueeze light` | Quits GUI apps (keeps Finder & terminals) + heavy cloud/sync helpers | **No `sudo`.** Modest savings (~0.5–1.5 GB); macOS feels normal | Default (~5.34 GB) |
| **`deep`** *(default)* | `ramsqueeze on` | + Unloads user `LaunchAgents`, pauses Spotlight, raises Metal cap, runs `purge` | Needs `sudo`; Spotlight & background sync paused until `ramsqueeze off` | `total - 1792 MB` (`6400 MB`) |
| **`max`** | `ramsqueeze max` | + Quits Finder & unused terminals, pauses 100+ Apple BG/AI agents, diet-restarts Dock/ControlCenter, 2× `memory_pressure` + `purge` | Finder & widgets close until `ramsqueeze off` (your active terminal stays protected) | `total - 1024 MB` (`7168 MB`) |

*(Need even more? See **Headless SSH** and **Night Mode** below for `ramsqueeze headless` — Metal cap `total - 896 MB` (`7296 MB`) after GUI Log Out. Legacy commands `enter`/`exit` and `--level soft|hard|extra-hard|extra-hard-squeeze` remain supported.)*

---

### 2. Headless SSH Mode (Maximum Memory)

When no GUI user is logged in, `WindowServer` drops from ~500+ MB to ~40 MB and the entire `gui/<uid>` session disappears.

1. Enable **Remote Login (SSH)** once in *System Settings → General → Sharing → Remote Login*.
2. Check readiness and disable sleep on the login screen:
   ```bash
   ramsqueeze headless-prep
   ```
   *(If FileVault is enabled and you want a clean reboot straight to the login screen with SSH up, pass `--authrestart` after verifying Remote Login is enabled.)*
3. Log Out of macOS GUI (`Cmd+Shift+Q`), connect via SSH from another device (or Tailscale), and enter headless mode:
   ```bash
   ramsqueeze headless
   llama-server -hf bartowski/Qwen2.5-7B-Instruct-GGUF:Q4_K_M \
     -fa on -ctk q8_0 -ctv q8_0 -c 8192 -np 1 -ngl 99 --host 0.0.0.0 --port 8080
   ```
4. Restore when done:
   ```bash
   ramsqueeze off
   ```

---

### 3. Autonomous Night / Batch Jobs (`night`)

Run heavy local LLM batch jobs (e.g. overnight knowledge synthesis, indexing, or translations) without a second computer. `ramsqueeze night arm` installs a temporary one-shot root `LaunchDaemon` that survives GUI **Log Out**, runs `enter --level headless`, executes your command under your user `uid`/`gid`/`PATH`, monitors safety guards with zero-fork IOKit/`lstat` polling, runs `exit`, writes a JSON report, and removes itself:

```bash
# Preview armed job and generated LaunchDaemon plist
ramsqueeze night arm "llama-cli -m model.gguf -p 'Summarize...' > out.txt" \
  --at 02:00 --deadline 06:30 --dry-run

# Arm and trigger Log Out immediately (or log out manually with Cmd+Shift+Q)
ramsqueeze night arm "<your command>" --deadline 06:30 --notify-sound

# Inspect status and machine-readable JSON result the next morning
ramsqueeze night status

# Cancel an armed job or clean up anytime
ramsqueeze night disarm
```

#### Built-in Watchdog Protections
- **Waits for GUI Log Out** before entering `headless` mode (`--no-wait-logout` to override).
- **Requires AC Power** by default (`--allow-battery` to override) and aborts cleanly if battery drops to `--min-battery` (default `40%`).
- **Aborts cleanly on GUI re-login** (`--no-abort-on-login` to override): sends `SIGTERM` (then `SIGKILL` after 15s) to the entire process group and runs `exit` so your Mac is immediately responsive when you log back in.
- **Hard time caps:** `--deadline HH:MM` and `--max-runtime-min N` (default `240`).
- **Wake from sleep:** `--at HH:MM` schedules `pmset schedule wake` 2 minutes before start.
- **Machine-readable output:** writes `night_job_last_result.json` (status, exit code, duration, `ramBefore`, `ramAfterEnter`, log paths) owned by your user in `~/Library/Application Support/ramsqueeze/`.

---

## Configuration & Customization

- **CLI flags:** `--keep "<AppName>"`, `--kill-proc "<ProcName>"`, `--wired-limit-mb <MB>`, `--disable-wifi`, `--reopen-apps`.
- **Optional config file:** `~/Library/Application Support/ramsqueeze/config.json` (override location via `--state-dir` or `RAMSQUEEZE_HOME`):
  ```json
  {
    "extraKeepApps": ["Tailscale"],
    "extraBgProcesses": ["my-sync-helper"],
    "keepLaunchAgentPatterns": ["my-agent"]
  }
  ```

---

## Using `RamSqueezeCore` as a Swift Package

Add `ramsqueeze` to your `Package.swift` dependencies to control memory modes or schedule night jobs directly from a macOS Swift app:

```swift
import RamSqueezeCore

let snap = SystemInspect.getMemorySnapshot()
print("Free: \(snap.freeMB) MB, Metal limit: \(snap.effectiveMetalLimitMB) MB")

let opts = ModeOptions(level: .extraHardSqueeze, dryRun: true)
SqueezeController.enter(options: opts)
```

---

## Safety Notes

- **SIP-safe:** Never disables System Integrity Protection or unloads `/System/Library/` plists. Non-critical Apple agents are only sent `SIGTERM` and respawn automatically via XPC when needed.
- **Ancestor protection:** Automatically protects the terminal / IDE process tree running `ramsqueeze` so it will not close your active shell.
- **Finder & `KeepAlive` handling:** Finder is quit cleanly via `QuitMenuItem` + AppleScript (never `SIGKILL`) and reopened on `exit`.
- **Keychain & cloud sync during `Log Out`:** When logged out of GUI, macOS locks `login.keychain` and pauses iCloud / DriveFS sync. Night jobs in `headless` mode work best on local files/databases (or use `--level max` with Lock Screen if unlocked Keychain access is required).
- **Reversible:** Every change (Metal limit, Spotlight indexing, `pmset disablesleep`, Wi-Fi, LaunchAgents, Finder) is tracked in `state.json` and restored by `ramsqueeze exit`.

---

## Recommended `llama.cpp` Flags for 8 GB / 16 GB Macs

```bash
# Flash Attention + 8-bit KV cache + full GPU offload + 1 slot
llama-server \
  -hf bartowski/Qwen2.5-7B-Instruct-GGUF:Q4_K_M \
  -fa on -ctk q8_0 -ctv q8_0 \
  -c 8192 -np 1 -ngl 99 \
  --port 8080
```

## Feedback & Safety Review

`ramsqueeze` is early (`v0.2.0`) and interacts with `sudo`, `sysctl`, `launchctl`, and macOS background agents. If you try `ramsqueeze preview max` or run it on your Mac, [open an issue](https://github.com/Mike7L/ramsqueeze/issues) with:
- What worked (and your Mac model / RAM / macOS version)
- Any process that shouldn't be touched or failed to restore on `ramsqueeze off`
- Any safety edge cases you spot in the code

## License

[MIT](LICENSE)
