import Foundation
import RamSqueezeCore

private func printUsage() {
    let text = """
    ramsqueeze \(Targets.version) - Maximize free RAM & Metal GPU memory on macOS for a single local LLM.

    USAGE:
      ramsqueeze <subcommand> [options]

    SUBCOMMANDS:
      status              Show current memory budget, top consumers, and reclaimable targets (default)
      enter               Enter LLM mode (close apps/daemons, raise iogpu.wired_limit_mb, purge)
      exit                Restore LaunchAgents, Spotlight, Finder, sleep settings, and Metal limit
      run -- <cmd...>     Enter LLM mode, run <cmd>, and automatically restore on exit/Ctrl-C
      headless-prep       Check SSH/FileVault/sleep readiness and prep for GUI Log Out
      night status        Show autonomous night LaunchDaemon status, power, and last JSON result
      night arm "<cmd>"   Arm a one-shot root LaunchDaemon job (survives GUI Log Out)
      night disarm        Unload LaunchDaemon, cancel wake timer, and exit active LLM mode

    LEVELS (--level <name>):
      soft                Quit GUI apps (keeping Finder & terminals) + heavy user background processes
      hard                + Unload user LaunchAgents, pause Spotlight, raise Metal limit, purge (default)
      extra-hard          + Quit Finder & unused terminals, global LaunchAgents/daemons, ~60 Apple agents,
                            synthetic memory_pressure reclaim, higher Metal limit (total - 1280 MB)
      extra-hard-squeeze  + ~140 Apple agents, root/on-device AI workers, system daemons, widgets/runtimes,
        (aliases:           diet-restart bloated KeepAlive daemons, 2x pressure+purge, Metal total - 1024 MB
         squeeze, max)
      headless            + For SSH after GUI Log Out: skips GUI/Finder, protects Tailscale, disables sleep
        (alias: ssh)        at login screen, squeezes daemons/AI workers, Metal total - 896 MB

    COMMON OPTIONS:
      --level <level>         Reclamation level (default: hard; `night arm` defaults to headless)
      --dry-run               Preview actions and generated plists without changing anything
      --wired-limit-mb <MB>   Override iogpu.wired_limit_mb
      --keep <AppName>        Extra GUI app/agent pattern to keep (repeatable)
      --kill-proc <ProcName>  Extra background process basename to stop (repeatable)
      --kill-finder           Also quit Finder in soft/hard mode
      --force                 Send SIGTERM to GUI apps that ignore AppleScript quit
      --no-sudo               Skip privileged steps
      --stop-daemons          Also unload optional third-party /Library/LaunchDaemons in hard mode
      --disable-wifi          Temporarily disable Wi-Fi (restored on exit)
      --keep-sleep            Do not set `pmset -a disablesleep 1` in headless / headless-prep
      --authrestart           With headless-prep, run `sudo fdesetup authrestart` when SSH is up
      --no-memory-pressure    Skip synthetic critical memory_pressure passes
      --reopen-apps           With exit, reopen GUI apps closed during enter
      --caffeinate            Wrap `run` command in `caffeinate`
      --allow-kill-ancestors  Allow quitting ancestor processes of this CLI (dangerous)
      --state-dir <path>      Override state/config directory (or set RAMSQUEEZE_HOME)
      --log-dir <path>        Override log directory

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
                fail("Invalid --level \(v). Choose from: soft, hard, extra-hard, extra-hard-squeeze, headless")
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
case "enter":
    let (opts, extra) = parseCommonModeOptions(subArgs, defaultLevel: .hard)
    if !extra.isEmpty { fail("Unexpected positional arguments: \(extra.joined(separator: " "))") }
    Darwin.exit(SqueezeController.enter(options: opts))
case "exit":
    let (opts, extra) = parseCommonModeOptions(subArgs, defaultLevel: .hard)
    if !extra.isEmpty { fail("Unexpected positional arguments: \(extra.joined(separator: " "))") }
    Darwin.exit(SqueezeController.exit(options: opts))
case "headless-prep":
    let (opts, extra) = parseCommonModeOptions(subArgs, defaultLevel: .headless)
    if !extra.isEmpty { fail("Unexpected positional arguments: \(extra.joined(separator: " "))") }
    Darwin.exit(SqueezeController.headlessPrep(options: opts))
case "run":
    let (opts, cmdArgs) = parseCommonModeOptions(subArgs, defaultLevel: .hard)
    guard !cmdArgs.isEmpty else {
        fail("`run` requires a command after options or `--`, e.g. `ramsqueeze run --level extra-hard-squeeze -- llama-cli ...`")
    }
    Darwin.exit(SqueezeController.run(options: opts, commandArgs: cmdArgs))
default:
    fail("Unknown subcommand: \(subcommand). Run `ramsqueeze --help`.")
}
