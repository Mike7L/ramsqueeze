import Foundation
import RamSqueezeCore

private func printUsage() {
    let text = """
    ramsqueeze \(Targets.version) - Free RAM & raise Metal GPU memory on Apple Silicon Macs for local LLMs.

    QUICK START:
      ramsqueeze                     Show current RAM, Metal GPU cap, and reclaimable memory
      ramsqueeze preview [level]     Dry-run preview of what will be closed or tuned (safe)
      ramsqueeze on [level]          Enter LLM mode (default: deep). Shorthand: `ramsqueeze max`
      ramsqueeze off                 Restore Finder, LaunchAgents, Spotlight, and Metal limit
      ramsqueeze run [level] -- <cmd>  Squeeze, run <cmd>, and auto-restore on exit or Ctrl-C

    LEVELS & TRADEOFFS:
      light      Safe & minimal (no sudo). Quits GUI apps (keeps Finder & terminals) + sync helpers.
                 Tradeoff: modest savings (~0.5-1.5 GB), Metal GPU cap unchanged.
      deep       Balanced (default, uses sudo). + Unloads user LaunchAgents, pauses Spotlight,
                 raises Metal GPU cap (total - 1.75 GB), runs purge.
                 Tradeoff: Spotlight & background sync paused until `ramsqueeze off`.
      max        Maximum GUI squeeze (uses sudo). + Quits Finder & unused terminals, pauses 100+
                 Apple background/AI agents, diet-restarts Dock/ControlCenter, synthetic Jetsam
                 reclaim, raises Metal GPU cap (total - 1 GB).
                 Tradeoff: Finder & widgets close until `ramsqueeze off` (active terminal stays open).

    ADVANCED MODES (for maximum RAM via GUI Log Out):
      headless-prep                  Check SSH/FileVault/sleep readiness for GUI Log Out
      ramsqueeze headless            SSH mode after Log Out (Metal cap: total - 896 MB)
      ramsqueeze night arm "<cmd>"   One-shot overnight LaunchDaemon job (survives Log Out)
      ramsqueeze night status        Show night job status, power, and last JSON report
      ramsqueeze night disarm        Cancel night job and restore normal macOS state

    COMMON OPTIONS:
      --dry-run               Preview actions without changing anything
      --keep <AppName>        Keep a specific app/agent open (repeatable)
      --kill-proc <ProcName>  Also stop a specific background process (repeatable)
      --wired-limit-mb <MB>   Override iogpu.wired_limit_mb
      --no-sudo               Skip privileged steps
      --reopen-apps           With `off`/`exit`, reopen GUI apps closed during `on`/`enter`
      --disable-wifi          Temporarily disable Wi-Fi (restored on `off`)
      --caffeinate            Wrap `run` command in `caffeinate`
      --kill-finder           Also quit Finder in light/deep mode
      --force                 Send SIGTERM to GUI apps that ignore AppleScript quit
      --stop-daemons          Also unload optional third-party /Library/LaunchDaemons in deep mode
      --keep-sleep            Do not disable sleep in headless / headless-prep
      --authrestart           With headless-prep, run `sudo fdesetup authrestart`
      --no-memory-pressure    Skip synthetic critical memory_pressure passes
      --allow-kill-ancestors  Allow quitting ancestor processes of this CLI (dangerous)
      --state-dir <path>      Override state/config directory (or set RAMSQUEEZE_HOME)
      --log-dir <path>        Override log directory
      --level <level>         Explicit level flag (aliases: soft, hard, extra-hard, squeeze, ssh)

    NIGHT JOB OPTIONS (ramsqueeze night arm "<cmd>" ...):
      --at <HH:MM>            Schedule start time (24h) and wake Mac 2 min earlier via pmset
      --deadline <HH:MM>      Hard stop time (24h, e.g. 06:30)
      --max-runtime-min <N>   Max runtime in minutes (default: 240)
      --wait-timeout-min <N>  Max minutes to wait for GUI Log Out (default: 480)
      --no-wait-logout        Start immediately without waiting for GUI Log Out
      --allow-battery         Allow starting on battery power
      --min-battery <N>       Abort if on battery and level <= N% (default: 40)
      --no-abort-on-login     Keep running even if user logs back into GUI
      --keep-daemon           Keep LaunchDaemon plist after completion
      --logout                Trigger GUI Log Out immediately after arming
      --notify-sound          Play Glass.aiff when job succeeds
      --cwd <dir>             Working directory for <cmd> (default: current directory)
    """
    print(text)
}

private func fail(_ message: String) -> Never {
    fputs("[ERROR] \(message)\n", stderr)
    Darwin.exit(2)
}

private func nextValue(_ args: [String], _ idx: inout Int, flag: String) -> String {
    idx += 1
    guard idx < args.count else {
        fail("Missing value for \(flag)")
    }
    return args[idx]
}

private func splitFlagEquals(_ arg: String) -> (flag: String, inlineValue: String?) {
    if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
        let flag = String(arg[..<eq])
        let val = String(arg[arg.index(after: eq)...])
        return (flag, val)
    }
    return (arg, nil)
}

private func parseCommonModeOptions(_ args: [String], defaultLevel: ModeLevel = .hard) -> (options: ModeOptions, positional: [String]) {
    var opts = ModeOptions(level: defaultLevel)
    var stateDir: String?
    var logDir: String?
    var positional: [String] = []

    var i = 0
    while i < args.count {
        let raw = args[i]
        if raw == "--" {
            positional.append(contentsOf: args[(i + 1)...])
            break
        }
        let (flag, inlineVal) = splitFlagEquals(raw)
        func takeValue() -> String {
            if let v = inlineVal { return v }
            return nextValue(args, &i, flag: flag)
        }

        switch flag {
        case "-h", "--help":
            printUsage()
            Darwin.exit(0)
        case "--version":
            print("ramsqueeze \(Targets.version)")
            Darwin.exit(0)
        case "--level":
            let v = takeValue()
            guard let parsed = ModeLevel.parse(v) else {
                fail("Invalid --level \(v). Choose from: light, deep, max, headless")
            }
            opts.level = parsed
        case "--dry-run":
            opts.dryRun = true
        case "--wired-limit-mb":
            let v = takeValue()
            guard let mb = Int(v), mb > 0 else {
                fail("Invalid --wired-limit-mb \(v)")
            }
            opts.wiredLimitMB = mb
        case "--keep":
            opts.keepApps.append(takeValue())
        case "--kill-proc":
            opts.extraKillProcs.append(takeValue())
        case "--kill-finder":
            opts.killFinder = true
        case "--force":
            opts.force = true
        case "--no-sudo":
            opts.noSudo = true
        case "--stop-daemons":
            opts.stopDaemons = true
        case "--disable-wifi":
            opts.disableWiFi = true
        case "--keep-sleep":
            opts.keepSleep = true
        case "--authrestart":
            opts.authRestart = true
        case "--no-memory-pressure":
            opts.noMemoryPressure = true
        case "--reopen-apps":
            opts.reopenApps = true
        case "--caffeinate":
            opts.caffeinate = true
        case "--allow-kill-ancestors":
            opts.allowKillAncestors = true
        case "--state-dir":
            stateDir = takeValue()
        case "--log-dir":
            logDir = takeValue()
        default:
            if flag.hasPrefix("-") {
                fail("Unknown option: \(flag). Run `ramsqueeze --help`.")
            }
            positional.append(raw)
        }
        i += 1
    }

    opts.paths = StoragePaths(stateDirOverride: stateDir, logDirOverride: logDir)
    return (opts, positional)
}

private func parseNightOptions(_ args: [String]) -> (action: String, options: NightJobOptions) {
    var action = "status"
    var rest = args
    if let first = rest.first, !first.hasPrefix("-") {
        action = first
        rest.removeFirst()
    }

    var opts = NightJobOptions()
    var stateDir: String?
    var logDir: String?
    var positional: [String] = []

    var i = 0
    while i < rest.count {
        let raw = rest[i]
        if raw == "--" {
            positional.append(contentsOf: rest[(i + 1)...])
            break
        }
        let (flag, inlineVal) = splitFlagEquals(raw)
        func takeValue() -> String {
            if let v = inlineVal { return v }
            return nextValue(rest, &i, flag: flag)
        }

        switch flag {
        case "-h", "--help":
            printUsage()
            Darwin.exit(0)
        case "--dry-run":
            opts.dryRun = true
        case "--level":
            let v = takeValue()
            guard let parsed = ModeLevel.parse(v), parsed == .headless || parsed == .extraHardSqueeze || parsed == .extraHard else {
                fail("Invalid night --level \(v). Choose from: headless, extra-hard-squeeze, extra-hard")
            }
            opts.level = parsed
        case "--wired-limit-mb":
            let v = takeValue()
            guard let mb = Int(v), mb > 0 else { fail("Invalid --wired-limit-mb \(v)") }
            opts.wiredLimitMB = mb
        case "--at":
            opts.at = takeValue()
        case "--deadline":
            opts.deadline = takeValue()
        case "--max-runtime-min":
            let v = takeValue()
            guard let n = Int(v), n > 0 else { fail("Invalid --max-runtime-min \(v)") }
            opts.maxRuntimeMin = n
        case "--wait-timeout-min":
            let v = takeValue()
            guard let n = Int(v), n > 0 else { fail("Invalid --wait-timeout-min \(v)") }
            opts.waitTimeoutMin = n
        case "--no-wait-logout":
            opts.waitLogout = false
        case "--allow-battery":
            opts.requireAC = false
        case "--min-battery":
            let v = takeValue()
            guard let n = Int(v), (0...100).contains(n) else { fail("Invalid --min-battery \(v)") }
            opts.minBattery = n
        case "--no-abort-on-login":
            opts.abortOnLogin = false
        case "--keep-daemon":
            opts.keepDaemon = true
        case "--logout":
            opts.logout = true
        case "--notify-sound":
            opts.notifySound = true
        case "--cwd":
            opts.cwd = takeValue()
        case "--no-sudo":
            opts.noSudo = true
        case "--state-dir":
            stateDir = takeValue()
        case "--log-dir":
            logDir = takeValue()
        default:
            if flag.hasPrefix("-") {
                fail("Unknown night option: \(flag). Run `ramsqueeze --help`.")
            }
            positional.append(raw)
        }
        i += 1
    }

    opts.paths = StoragePaths(stateDirOverride: stateDir, logDirOverride: logDir)
    if action == "arm" {
        let cmd = positional.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if cmd.isEmpty {
            fail("`night arm` requires a command, e.g. `ramsqueeze night arm \"llama-server ...\"`")
        }
        opts.cmd = cmd
    }
    return (action, opts)
}

// MARK: - Entry Point

let rawArgs = Array(CommandLine.arguments.dropFirst())
if rawArgs.isEmpty {
    let opts = ModeOptions(level: .hard)
    Darwin.exit(SqueezeController.status(options: opts))
}

let first = rawArgs[0]
if first == "-h" || first == "--help" {
    printUsage()
    Darwin.exit(0)
}
if first == "--version" || first == "version" {
    print("ramsqueeze \(Targets.version)")
    Darwin.exit(0)
}

if first == "_daemon-run" {
    guard rawArgs.count >= 2 else {
        fail("_daemon-run requires <spec.json>")
    }
    Darwin.exit(NightJobController.daemonRun(specPath: rawArgs[1]))
}

if first == "night" {
    let (action, nOpts) = parseNightOptions(Array(rawArgs.dropFirst()))
    switch action {
    case "status":
        Darwin.exit(NightJobController.status(paths: nOpts.paths))
    case "arm":
        Darwin.exit(NightJobController.arm(options: nOpts))
    case "disarm":
        Darwin.exit(NightJobController.disarm(options: nOpts))
    default:
        fail("Unknown `night` subcommand: \(action). Expected: status, arm, disarm")
    }
}

let subcommand: String
let subArgs: [String]
if first.hasPrefix("-") {
    subcommand = "status"
    subArgs = rawArgs
} else {
    subcommand = first
    subArgs = Array(rawArgs.dropFirst())
}

switch subcommand {
case "status":
    let (opts, extra) = parseCommonModeOptions(subArgs, defaultLevel: .hard)
    if !extra.isEmpty { fail("Unexpected positional arguments: \(extra.joined(separator: " "))") }
    Darwin.exit(SqueezeController.status(options: opts))
case "preview":
    var (opts, extra) = parseCommonModeOptions(subArgs, defaultLevel: .hard)
    if let firstPos = extra.first, extra.count == 1, let parsed = ModeLevel.parse(firstPos) {
        opts.level = parsed
    } else if !extra.isEmpty {
        fail("Unexpected positional arguments: \(extra.joined(separator: " ")). Example: `ramsqueeze preview max`")
    }
    opts.dryRun = true
    Darwin.exit(SqueezeController.enter(options: opts))
case "on", "enter":
    var (opts, extra) = parseCommonModeOptions(subArgs, defaultLevel: .hard)
    if let firstPos = extra.first, extra.count == 1, let parsed = ModeLevel.parse(firstPos) {
        opts.level = parsed
    } else if !extra.isEmpty {
        fail("Unexpected positional arguments: \(extra.joined(separator: " ")). Example: `ramsqueeze on max`")
    }
    Darwin.exit(SqueezeController.enter(options: opts))
case "off", "exit":
    let (opts, extra) = parseCommonModeOptions(subArgs, defaultLevel: .hard)
    if !extra.isEmpty { fail("Unexpected positional arguments: \(extra.joined(separator: " "))") }
    Darwin.exit(SqueezeController.exit(options: opts))
case "headless-prep":
    let (opts, extra) = parseCommonModeOptions(subArgs, defaultLevel: .headless)
    if !extra.isEmpty { fail("Unexpected positional arguments: \(extra.joined(separator: " "))") }
    Darwin.exit(SqueezeController.headlessPrep(options: opts))
case "run":
    if let dashIdx = subArgs.firstIndex(of: "--") {
        let beforeDash = Array(subArgs[..<dashIdx])
        let afterDash = Array(subArgs[(dashIdx + 1)...])
        var (opts, extraBefore) = parseCommonModeOptions(beforeDash, defaultLevel: .hard)
        if let firstPos = extraBefore.first, extraBefore.count == 1, let parsed = ModeLevel.parse(firstPos) {
            opts.level = parsed
        } else if !extraBefore.isEmpty {
            fail("Unexpected arguments before `--`: \(extraBefore.joined(separator: " ")). Example: `ramsqueeze run max -- llama-cli ...`")
        }
        guard !afterDash.isEmpty else {
            fail("`run` requires a command after `--`, e.g. `ramsqueeze run max -- llama-cli ...`")
        }
        Darwin.exit(SqueezeController.run(options: opts, commandArgs: afterDash))
    } else {
        let (opts, cmdArgs) = parseCommonModeOptions(subArgs, defaultLevel: .hard)
        guard !cmdArgs.isEmpty else {
            fail("`run` requires a command, e.g. `ramsqueeze run max -- llama-cli ...`")
        }
        Darwin.exit(SqueezeController.run(options: opts, commandArgs: cmdArgs))
    }
default:
    if let shorthandLevel = ModeLevel.parse(subcommand) {
        let (opts, extra) = parseCommonModeOptions(subArgs, defaultLevel: shorthandLevel)
        if !extra.isEmpty { fail("Unexpected positional arguments: \(extra.joined(separator: " "))") }
        Darwin.exit(SqueezeController.enter(options: opts))
    }
    fail("Unknown subcommand: \(subcommand). Run `ramsqueeze --help`.")
}
