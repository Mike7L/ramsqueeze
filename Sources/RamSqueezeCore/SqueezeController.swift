import Darwin
import Foundation

/// Options controlling `status`, `enter`, `exit`, `run`, and `headless-prep`.
public struct ModeOptions: Sendable {
    public var level: ModeLevel
    public var dryRun: Bool
    public var wiredLimitMB: Int?
    public var keepApps: [String]
    public var extraKillProcs: [String]
    public var killFinder: Bool
    public var force: Bool
    public var noSudo: Bool
    public var stopDaemons: Bool
    public var disableWiFi: Bool
    public var keepSleep: Bool
    public var noMemoryPressure: Bool
    public var reopenApps: Bool
    public var allowKillAncestors: Bool
    public var caffeinate: Bool
    public var authRestart: Bool
    public var paths: StoragePaths

    public init(
        level: ModeLevel = .hard,
        dryRun: Bool = false,
        wiredLimitMB: Int? = nil,
        keepApps: [String] = [],
        extraKillProcs: [String] = [],
        killFinder: Bool = false,
        force: Bool = false,
        noSudo: Bool = false,
        stopDaemons: Bool = false,
        disableWiFi: Bool = false,
        keepSleep: Bool = false,
        noMemoryPressure: Bool = false,
        reopenApps: Bool = false,
        allowKillAncestors: Bool = false,
        caffeinate: Bool = false,
        authRestart: Bool = false,
        paths: StoragePaths = StoragePaths()
    ) {
        self.level = level
        self.dryRun = dryRun
        self.wiredLimitMB = wiredLimitMB
        self.keepApps = keepApps
        self.extraKillProcs = extraKillProcs
        self.killFinder = killFinder
        self.force = force
        self.noSudo = noSudo
        self.stopDaemons = stopDaemons
        self.disableWiFi = disableWiFi
        self.keepSleep = keepSleep
        self.noMemoryPressure = noMemoryPressure
        self.reopenApps = reopenApps
        self.allowKillAncestors = allowKillAncestors
        self.caffeinate = caffeinate
        self.authRestart = authRestart
        self.paths = paths
    }
}

/// Action plan computed before entering a memory reclamation mode.
public struct EnterPlan: Sendable {
    public let snapshot: MemorySnapshot
    public let processes: [ProcessEntry]
    public let ancestorPIDs: Set<Int32>
    public let consoleUser: String
    public let guiLoggedIn: Bool
    public let inSSH: Bool
    public let appsToQuit: [GUIApp]
    public let appsKept: [(app: GUIApp, reason: String)]
    public let quitFinder: Bool
    public let forceQuit: Bool
    public let bgProcs: [ProcessEntry]
    public let userAgents: [LaunchAgentEntry]
    public let globalAgents: [LaunchAgentEntry]
    public let optDaemons: [String]
    public let appleAgents: [AppleAgentTarget]
    public let squeezeRootProcs: [ProcessEntry]
    public let squeezeSystemDaemons: [ProcessEntry]
    public let dietRestartProcs: [DietRestartTarget]
    public let memoryPressurePasses: Int
    public let disableTM: Bool
    public let disableSleep: Bool
    public let wifiDev: String?
    public let targetWiredMB: Int
    public let useSudo: Bool
}

/// Core controller for entering, inspecting, and exiting macOS memory squeeze modes.
public enum SqueezeController {
    public static func fmtGB(_ mb: Double) -> String {
        if mb >= 1024.0 {
            return String(format: "%.2f GB", mb / 1024.0)
        }
        return String(format: "%.0f MB", mb)
    }

    public static func loadUserConfig(from paths: StoragePaths) -> UserConfig {
        guard let data = try? Data(contentsOf: paths.configFile),
              let cfg = try? JSONDecoder().decode(UserConfig.self, from: data)
        else {
            return UserConfig()
        }
        return cfg
    }

    public static func loadState(from paths: StoragePaths) -> ModeState? {
        guard let data = try? Data(contentsOf: paths.stateFile) else { return nil }
        return try? JSONDecoder().decode(ModeState.self, from: data)
    }

    public static func saveState(_ state: ModeState, to paths: StoragePaths) {
        try? paths.ensureDirectories()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(state) {
            try? data.write(to: paths.stateFile)
        }
    }

    public static func isSSHSession() -> Bool {
        let env = ProcessInfo.processInfo.environment
        return env["SSH_CONNECTION"] != nil || env["SSH_TTY"] != nil
    }

    private static func makeTimestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }

    private static func makeISO() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date())
    }

    public static func printMemorySummary(_ snap: MemorySnapshot, title: String = "Memory Budget") {
        print("\n=== \(title) ===")
        print("Total Unified RAM : \(fmtGB(snap.totalMB))")
        print("Wired (OS + GPU)  : \(fmtGB(snap.wiredMB))")
        print(
            "Compressor        : \(fmtGB(snap.compressorMB)) " +
                "(holding \(fmtGB(snap.compressedStoredMB)) compressed)"
        )
        print(
            "Active / Inactive : \(fmtGB(snap.activeMB)) / \(fmtGB(snap.inactiveMB)) " +
                "(Free: \(fmtGB(snap.freeMB)), File-backed: \(fmtGB(snap.fileBackedMB)))"
        )
        print("Swap used         : \(fmtGB(snap.swapUsedMB)) / \(fmtGB(snap.swapTotalMB))")
        let limitNote = snap.wiredLimitMB > 0
            ? "\(snap.wiredLimitMB) MB (custom)"
            : "0 (default -> ~\(fmtGB(snap.effectiveMetalLimitMB)) Metal cap)"
        print("iogpu.wired_limit : \(limitNote)")
        if let freePct = snap.freePercent {
            print("Memory pressure   : \(freePct)% free")
        }
    }

    public static func logMemorySnapshot(_ logger: FileLogger, snap: MemorySnapshot, label: String) {
        let pct = snap.freePercent.map { "\($0)%" } ?? "n/a"
        logger.info(
            "\(label): total=\(fmtGB(snap.totalMB)) wired=\(fmtGB(snap.wiredMB)) " +
                "compressor=\(fmtGB(snap.compressorMB)) (stored=\(fmtGB(snap.compressedStoredMB))) " +
                "active=\(fmtGB(snap.activeMB)) inactive=\(fmtGB(snap.inactiveMB)) " +
                "free=\(fmtGB(snap.freeMB)) file_backed=\(fmtGB(snap.fileBackedMB)) " +
                "swap=\(fmtGB(snap.swapUsedMB))/\(fmtGB(snap.swapTotalMB)) " +
                "wired_limit=\(snap.wiredLimitMB)MB pressure_free=\(pct)"
        )
    }

    // MARK: - Discovery helpers

    private static func findTargetBGProcesses(
        level: ModeLevel,
        processes: [ProcessEntry],
        ancestorPIDs: Set<Int32>,
        extraTargets: [String]
    ) -> [ProcessEntry] {
        let uid = getuid()
        var targetSet = Set(Targets.bgProcessTargets).union(extraTargets)
        if level.isSqueezeOrHeadless {
            targetSet.formUnion(Targets.squeezeBgProcessTargets)
        }
        return processes.filter { p in
            guard p.uid == uid, !ancestorPIDs.contains(p.pid), p.pid != getpid() else { return false }
            if targetSet.contains(p.name) { return true }
            if level.isSqueezeOrHeadless {
                return Targets.squeezeBgSuffixes.contains(where: { p.name.hasSuffix($0) })
            }
            return false
        }.sorted { $0.footprintMB > $1.footprintMB }
    }

    private static func findNonUserProcesses(
        targetNames: Set<String>,
        processes: [ProcessEntry],
        ancestorPIDs: Set<Int32>
    ) -> [ProcessEntry] {
        processes.filter { p in
            p.uid < 500 && !ancestorPIDs.contains(p.pid) && p.pid != getpid() && targetNames.contains(p.name)
        }.sorted { $0.footprintMB > $1.footprintMB }
    }

    private static func findDietRestartTargets(
        processes: [ProcessEntry],
        ancestorPIDs: Set<Int32>,
        systemOnly: Bool
    ) -> [DietRestartTarget] {
        let uid = getuid()
        var targets: [DietRestartTarget] = []
        for p in processes where !ancestorPIDs.contains(p.pid) && p.pid != getpid() {
            if !systemOnly && Targets.dietUserProcs.contains(p.name) && p.uid == uid {
                targets.append(DietRestartTarget(pid: p.pid, name: p.name, footprintMB: p.footprintMB, needsRoot: false))
            } else if Targets.dietSystemProcs.contains(p.name) {
                targets.append(DietRestartTarget(pid: p.pid, name: p.name, footprintMB: p.footprintMB, needsRoot: true))
            }
        }
        return targets.sorted { $0.footprintMB > $1.footprintMB }
    }

    private static func findExistingOptionalDaemons() -> [String] {
        let fm = FileManager.default
        return Targets.optionalSystemDaemons.compactMap { name in
            let p = "/Library/LaunchDaemons/\(name)"
            return fm.fileExists(atPath: p) ? p : nil
        }
    }

    // MARK: - Plan Builder

    public static func buildPlan(options: ModeOptions) -> EnterPlan {
        let config = loadUserConfig(from: options.paths)
        let processes = SystemInspect.listAllProcesses()
        let ancestorPIDs = SystemInspect.getAncestorPIDs(from: processes)
        let ancestorApps = SystemInspect.getAncestorAppNames(ancestorPIDs: ancestorPIDs, from: processes)

        let isHeadless = options.level == .headless
        let isSqueezeLike = options.level.isSqueezeOrHeadless
        let isExtraPlus = options.level.isExtraOrAbove
        let isHardPlus = options.level.isHardOrAbove

        let consoleUser = SystemInspect.getConsoleUser()
        let guiLoggedIn = SystemInspect.isGUILoggedIn(consoleUser)
        let inSSH = isSSHSession()

        var extraKeep = Set(options.keepApps)
        if let cfgKeep = config.extraKeepApps {
            extraKeep.formUnion(cfgKeep)
        }

        var appsToQuit: [GUIApp] = []
        var appsKept: [(app: GUIApp, reason: String)] = []

        if !isHeadless {
            var keepApps: Set<String>
            if isExtraPlus {
                if !ancestorApps.isDisjoint(with: Targets.terminalApps) {
                    keepApps = extraKeep
                } else {
                    keepApps = Targets.terminalApps.union(extraKeep)
                }
            } else {
                keepApps = Targets.defaultKeepApps.union(extraKeep)
                if options.killFinder {
                    keepApps.remove("Finder")
                }
            }
            if !options.allowKillAncestors {
                keepApps.formUnion(ancestorApps)
            }

            let guiApps = SystemInspect.listGUIApps(processes: processes)
            for app in guiApps {
                if ancestorPIDs.contains(app.pid) && !options.allowKillAncestors {
                    appsKept.append((app: app, reason: "ancestor of current shell"))
                } else if keepApps.contains(app.name)
                    || keepApps.contains(where: { $0.caseInsensitiveCompare(app.name) == .orderedSame })
                {
                    let reason = ancestorApps.contains(app.name) ? "ancestor" : "keep-list"
                    appsKept.append((app: app, reason: reason))
                } else {
                    appsToQuit.append(app)
                }
            }
        }

        let extraBG = options.extraKillProcs + (config.extraBgProcesses ?? [])
        let bgProcs = findTargetBGProcesses(
            level: options.level,
            processes: processes,
            ancestorPIDs: ancestorPIDs,
            extraTargets: extraBG
        )

        let baseKeepPatterns = Targets.keepLaunchAgentPatterns + (config.keepLaunchAgentPatterns ?? [])
        let keepTailscale = isHeadless || extraKeep.contains(where: { $0.lowercased().contains("tailscale") })
        let userKeepPatterns = (!isExtraPlus || keepTailscale) ? baseKeepPatterns : (config.keepLaunchAgentPatterns ?? [])
        let globalKeepPatterns = keepTailscale ? baseKeepPatterns : (config.keepLaunchAgentPatterns ?? [])

        let launchctlRows = SystemInspect.launchctlList()
        let loadedLabels = Set(launchctlRows.map(\.label))

        let userAgentsDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        let userAgents = isHardPlus
            ? SystemInspect.listLoadedLaunchAgents(in: userAgentsDir, scope: "user", keepPatterns: userKeepPatterns, loadedLabels: loadedLabels)
            : []
        let globalAgents = isExtraPlus
            ? SystemInspect.listLoadedLaunchAgents(in: URL(fileURLWithPath: "/Library/LaunchAgents"), scope: "global", keepPatterns: globalKeepPatterns, loadedLabels: loadedLabels)
            : []

        let optDaemons = (isExtraPlus || (options.level == .hard && options.stopDaemons))
            ? findExistingOptionalDaemons()
            : []

        let appleAgents = isExtraPlus
            ? SystemInspect.listRunningAppleAgents(level: options.level, processes: processes, launchctlRows: launchctlRows)
            : []

        let squeezeRootProcs = isSqueezeLike
            ? findNonUserProcesses(targetNames: Set(Targets.squeezeRootProcessTargets), processes: processes, ancestorPIDs: ancestorPIDs)
            : []
        let squeezeSystemDaemons = isSqueezeLike
            ? findNonUserProcesses(targetNames: Set(Targets.squeezeSystemDaemonProcs), processes: processes, ancestorPIDs: ancestorPIDs)
            : []

        let dietRestartProcs: [DietRestartTarget]
        if isHeadless {
            dietRestartProcs = findDietRestartTargets(processes: processes, ancestorPIDs: ancestorPIDs, systemOnly: true)
        } else if options.level == .extraHardSqueeze {
            dietRestartProcs = findDietRestartTargets(processes: processes, ancestorPIDs: ancestorPIDs, systemOnly: false)
        } else {
            dietRestartProcs = []
        }

        let snap = SystemInspect.getMemorySnapshot()
        let targetWiredMB = options.wiredLimitMB ?? Targets.recommendedWiredLimitMB(totalMB: snap.totalMB, level: options.level)

        let quitFinder = appsToQuit.contains(where: { $0.name == "Finder" })
        let forceQuit = options.force || (isExtraPlus && !isHeadless)

        let mpPasses: Int
        if options.noMemoryPressure {
            mpPasses = 0
        } else if isSqueezeLike {
            mpPasses = 2
        } else if options.level == .extraHard {
            mpPasses = 1
        } else {
            mpPasses = 0
        }

        let disableTM = isExtraPlus && SystemInspect.isTimeMachineAutoBackupEnabled()
        let disableSleep = isHeadless && !options.keepSleep && !SystemInspect.isSleepDisabled()
        let wifiDev = options.disableWiFi ? SystemInspect.getWiFiDevice() : nil
        let useSudo = isHardPlus && !options.noSudo

        return EnterPlan(
            snapshot: snap,
            processes: processes,
            ancestorPIDs: ancestorPIDs,
            consoleUser: consoleUser,
            guiLoggedIn: guiLoggedIn,
            inSSH: inSSH,
            appsToQuit: appsToQuit,
            appsKept: appsKept,
            quitFinder: quitFinder,
            forceQuit: forceQuit,
            bgProcs: bgProcs,
            userAgents: userAgents,
            globalAgents: globalAgents,
            optDaemons: optDaemons,
            appleAgents: appleAgents,
            squeezeRootProcs: squeezeRootProcs,
            squeezeSystemDaemons: squeezeSystemDaemons,
            dietRestartProcs: dietRestartProcs,
            memoryPressurePasses: mpPasses,
            disableTM: disableTM,
            disableSleep: disableSleep,
            wifiDev: wifiDev,
            targetWiredMB: targetWiredMB,
            useSudo: useSudo
        )
    }

    // MARK: - Headless Readiness Display

    @discardableResult
    public static func printHeadlessReadiness(consoleUser: String, guiLoggedIn: Bool, inSSH: Bool) -> NetworkEndpoints {
        let endpoints = SystemInspect.getNetworkEndpoints()
        let sshdUp = SystemInspect.isSSHDListening()
        let fvOn = SystemInspect.isFileVaultOn()
        let sleepDis = SystemInspect.isSleepDisabled()
        let guiDisplay = guiLoggedIn ? "LOGGED IN (\(consoleUser))" : "logged out (\(consoleUser.isEmpty ? "none" : consoleUser))"
        let fvStr = fvOn == true ? "On" : (fvOn == false ? "Off" : "Unknown")
        let userName = ProcessInfo.processInfo.environment["USER"] ?? (consoleUser.isEmpty ? "<user>" : consoleUser)

        print("\n=== Headless / SSH Readiness ===")
        print("  SSH session active : \(inSSH ? "yes" : "no (local shell)")")
        print("  GUI console user   : \(guiDisplay)")
        print("  Remote Login (22)  : \(sshdUp ? "ENABLED (listening)" : "DISABLED (System Settings -> Sharing -> Remote Login)")")
        print("  FileVault          : \(fvStr)")
        print("  SleepDisabled      : \(sleepDis ? "1 (sleep disabled)" : "0 (will sleep at login screen unless disabled)")")
        if let hn = endpoints.localHostname {
            print("  SSH (mDNS)         : ssh \(userName)@\(hn)")
        }
        if let lan = endpoints.lanIP {
            print("  SSH (LAN)          : ssh \(userName)@\(lan)")
        }
        if let ts = endpoints.tailscaleIP {
            print("  SSH (Tailscale)    : ssh \(userName)@\(ts)")
        }
        return endpoints
    }

    // MARK: - Status

    @discardableResult
    public static func status(options: ModeOptions) -> Int32 {
        let plan = buildPlan(options: options)
        let snap = plan.snapshot
        let isHeadless = options.level == .headless
        let isSqueezeLike = options.level.isSqueezeOrHeadless
        let isExtraPlus = options.level.isExtraOrAbove

        printMemorySummary(snap, title: "Current Memory Budget")

        if let state = loadState(from: options.paths) {
            print("\n[ACTIVE] LLM mode entered at \(state.enteredAt) (level=\(state.level)). Run `exit` to restore.")
        } else {
            print("\n[INACTIVE] Normal macOS mode.")
        }

        if isHeadless {
            printHeadlessReadiness(consoleUser: plan.consoleUser, guiLoggedIn: plan.guiLoggedIn, inSSH: plan.inSSH)
        }

        let topConsumers = Array(SystemInspect.aggregateMemoryByApp(plan.processes).prefix(15))
        print("\n=== Top Memory Consumers (Physical Footprint) ===")
        for item in topConsumers {
            print(String(format: "  %7.1f MB (%2d proc)  %@", item.footprintMB, item.count, item.name))
        }

        let guiMB = plan.appsToQuit.reduce(0.0) { $0 + $1.footprintMB }
        let bgMB = plan.bgProcs.reduce(0.0) { $0 + $1.footprintMB }
        let appleMB = plan.appleAgents.reduce(0.0) { $0 + $1.footprintMB }
        let rootMB = plan.squeezeRootProcs.reduce(0.0) { $0 + $1.footprintMB }
        let sysdMB = plan.squeezeSystemDaemons.reduce(0.0) { $0 + $1.footprintMB }
        let dietMB = plan.dietRestartProcs.reduce(0.0) { $0 + $1.footprintMB }
        let reclaimableMB = guiMB + bgMB + appleMB + rootMB + sysdMB

        print("\n=== Reclaimable Candidates (enter --level \(options.level.rawValue)) ===")
        if !isHeadless {
            print("  GUI apps to quit   : \(plan.appsToQuit.count) (~\(fmtGB(guiMB)) footprint)")
            if plan.quitFinder {
                print("  Finder             : will quit cleanly via QuitMenuItem (reopened on exit)")
            }
        } else {
            print("  GUI apps / Finder  : skipped (headless mode expects GUI logged out)")
        }
        print("  BG processes       : \(plan.bgProcs.count) (~\(fmtGB(bgMB)) footprint)")
        print("  User LaunchAgents  : \(plan.userAgents.count) loaded")
        if isExtraPlus {
            print("  Global LaunchAgents: \(plan.globalAgents.count) loaded")
            print("  System Daemons     : \(plan.optDaemons.count) optional targets")
            print("  Apple BG Agents    : \(plan.appleAgents.count) running (~\(fmtGB(appleMB)) footprint)")
        }
        if isSqueezeLike {
            print("  Root/AI Workers    : \(plan.squeezeRootProcs.count) running (~\(fmtGB(rootMB)) footprint)")
            print("  Squeeze Sys Daemons: \(plan.squeezeSystemDaemons.count) running (~\(fmtGB(sysdMB)) footprint)")
            let dietLabel = isHeadless ? "System CoreAudio   " : "Diet-Restart Procs "
            print("  \(dietLabel): \(plan.dietRestartProcs.count) bloated KeepAlive (~\(fmtGB(dietMB)) current footprint)")
        }
        if isHeadless {
            let sleepNote = plan.disableSleep ? "will set to 1 (restored on exit)" : "already 1 / skipped"
            print("  pmset disablesleep : \(sleepNote)")
        }
        print("  Metal limit target : \(plan.targetWiredMB) MB (currently \(snap.wiredLimitMB) MB)")
        if reclaimableMB > 0 {
            print("  Est. footprint free: ~\(fmtGB(reclaimableMB)) (+ diet-restart, file cache & synthetic pressure)")
        }

        if !isExtraPlus {
            let exApples = SystemInspect.listRunningAppleAgents(level: .extraHard, processes: plan.processes)
            let finderMB = SystemInspect.aggregateMemoryByApp(plan.processes).first(where: { $0.name == "Finder" })?.footprintMB ?? 0.0
            let exMB = finderMB + exApples.reduce(0.0) { $0 + $1.footprintMB }
            let exCap = Targets.recommendedWiredLimitMB(totalMB: snap.totalMB, level: .extraHard)
            print("  [extra-hard bonus] : +\(exApples.count) Apple BG agents & Finder (~\(fmtGB(exMB)) footprint, Metal cap \(exCap) MB)")
        }
        if !isSqueezeLike {
            let sqApples = SystemInspect.listRunningAppleAgents(level: .extraHardSqueeze, processes: plan.processes)
            let sqRoots = findNonUserProcesses(targetNames: Set(Targets.squeezeRootProcessTargets), processes: plan.processes, ancestorPIDs: plan.ancestorPIDs)
            let sqSysd = findNonUserProcesses(targetNames: Set(Targets.squeezeSystemDaemonProcs), processes: plan.processes, ancestorPIDs: plan.ancestorPIDs)
            let sqDiet = findDietRestartTargets(processes: plan.processes, ancestorPIDs: plan.ancestorPIDs, systemOnly: false)
            let sqBG = findTargetBGProcesses(level: .extraHardSqueeze, processes: plan.processes, ancestorPIDs: plan.ancestorPIDs, extraTargets: options.extraKillProcs)
            let sqMB = sqApples.reduce(0.0) { $0 + $1.footprintMB }
                + sqRoots.reduce(0.0) { $0 + $1.footprintMB }
                + sqSysd.reduce(0.0) { $0 + $1.footprintMB }
                + sqBG.reduce(0.0) { $0 + $1.footprintMB }
            let sqCap = Targets.recommendedWiredLimitMB(totalMB: snap.totalMB, level: .extraHardSqueeze)
            print("  [squeeze bonus]    : \(sqApples.count) Apple agents, \(sqRoots.count) root/AI, \(sqSysd.count) sys daemons & \(sqBG.count) widget/BG procs (~\(fmtGB(sqMB))), \(sqDiet.count) diet-restart (Metal cap \(sqCap) MB)")
        }
        if !isHeadless {
            let wsMB = SystemInspect.aggregateMemoryByApp(plan.processes).first(where: { $0.name == "WindowServer" })?.footprintMB ?? 0.0
            let hdCap = Targets.recommendedWiredLimitMB(totalMB: snap.totalMB, level: .headless)
            print("  [headless bonus]   : log out of GUI + run `--level headless` via SSH to shed WindowServer (~\(fmtGB(wsMB))) + GUI session (Metal cap \(hdCap) MB)")
        }

        if snap.swapUsedMB > 2048 {
            print("\n[TIP] Swap is currently \(fmtGB(snap.swapUsedMB)). For maximum free RAM on 8 GB Macs, a clean reboot (with 'Reopen windows' unchecked) followed by `ramsqueeze enter --level \(options.level.rawValue)` yields the cleanest baseline.")
        }

        let runtimes = SystemInspect.detectLLMRuntimes()
        print("\n=== Local LLM Runtimes ===")
        if runtimes.isEmpty {
            print("  None installed yet.")
            print("  Lightest option for Apple Silicon 8 GB: llama.cpp")
            print("    Install : brew install llama.cpp")
            print("    Example : llama-cli -hf bartowski/Qwen2.5-7B-Instruct-GGUF:Q4_K_M -fa on -ctk q8_0 -ctv q8_0 -c 4096 -ngl 99")
            print("    Server  : llama-server -hf bartowski/Qwen2.5-7B-Instruct-GGUF:Q4_K_M -fa on -ctk q8_0 -ctv q8_0 -c 4096 -np 1 -ngl 99 --port 8080")
        } else {
            for rt in runtimes {
                print("  \(rt.name): \(rt.path)")
            }
        }
        return 0
    }

    // MARK: - Enter

    private static func stopAppleAgent(uid: uid_t, label: String, pid: Int32, useSudo: Bool) -> (ok: Bool, detail: String) {
        if useSudo {
            let rGui = Shell.runPrivileged("/bin/launchctl", ["kill", "SIGTERM", "gui/\(uid)/\(label)"])
            if rGui.exitCode == 0 { return (true, "gui") }
            var err = rGui.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if err.contains("Could not find service") {
                let rUser = Shell.runPrivileged("/bin/launchctl", ["kill", "SIGTERM", "user/\(uid)/\(label)"])
                if rUser.exitCode == 0 { return (true, "user") }
                let uErr = rUser.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                if !uErr.isEmpty { err = uErr }
            }
            let rPid = Shell.runPrivileged("/bin/kill", ["-TERM", "\(pid)"])
            if rPid.exitCode == 0 { return (true, "pid") }
            let pErr = rPid.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, pErr.isEmpty ? err : pErr)
        }

        if Darwin.kill(pid, SIGTERM) == 0 {
            return (true, "pid")
        }
        if errno == ESRCH {
            return (true, "already-exited")
        }
        return (false, String(cString: strerror(errno)))
    }

    private static func runMemoryPressurePass(seconds: Double, logger: FileLogger) {
        if geteuid() == 0 {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/memory_pressure")
            proc.arguments = ["-S", "-l", "critical"]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                Thread.sleep(forTimeInterval: seconds)
                Darwin.kill(proc.processIdentifier, SIGINT)
                proc.waitUntilExit()
                logger.info("Completed synthetic memory_pressure reclaim pass (\(seconds)s).")
            } catch {
                logger.warning("memory_pressure pass warning: \(error.localizedDescription)")
            }
        } else {
            let secInt = max(1, Int(seconds.rounded()))
            let script = "/usr/bin/memory_pressure -S -l critical >/dev/null 2>&1 & p=$!; sleep \(secInt); kill -INT $p 2>/dev/null; wait $p 2>/dev/null || true"
            _ = Shell.runPrivileged("/bin/sh", ["-c", script], timeout: seconds + 10.0)
            logger.info("Completed synthetic memory_pressure reclaim pass (\(seconds)s).")
        }
    }

    @discardableResult
    public static func enter(options: ModeOptions) -> Int32 {
        try? options.paths.ensureDirectories()
        let suffix = options.dryRun ? "_dryrun" : ""
        let logURL = options.paths.logDir.appendingPathComponent("ramsqueeze_enter\(suffix)_\(makeTimestamp()).log")
        let logger = FileLogger(url: logURL)

        let plan = buildPlan(options: options)
        let snapBefore = plan.snapshot
        let isHeadless = options.level == .headless
        let isSqueezeLike = options.level.isSqueezeOrHeadless
        let isExtraPlus = options.level.isExtraOrAbove
        let isHardPlus = options.level.isHardOrAbove

        let prefix = options.dryRun ? "[DRY-RUN] " : ""
        printMemorySummary(snapBefore, title: "\(prefix)Before Entering LLM Mode (level=\(options.level.rawValue))")
        logMemorySnapshot(logger, snap: snapBefore, label: "\(prefix)BEFORE (level=\(options.level.rawValue))")

        if isHeadless && plan.guiLoggedIn {
            print("\n[WARN] GUI user '\(plan.consoleUser)' is still logged in! For maximum headless RAM (~6.7-7.0 GB), log out of GUI (Cmd+Shift+Q) or run `ramsqueeze headless-prep` first, then connect via SSH.")
        }
        if isHeadless && plan.wifiDev != nil && plan.inSSH {
            print("\n[WARN] --disable-wifi is set inside an active SSH session: turning off Wi-Fi will drop a Wi-Fi SSH connection!")
        }

        print("\n=== \(prefix)Action Plan ===")
        if !isHeadless {
            print("Keep GUI apps:")
            for item in plan.appsKept {
                print("  [keep] \(item.app.name) (pid \(item.app.pid), \(item.reason))")
            }
            print("\nQuit GUI apps:")
            if plan.appsToQuit.isEmpty {
                print("  (none)")
            }
            for app in plan.appsToQuit {
                let note = app.name == "Finder" ? " (via QuitMenuItem + AppleScript; reopened on exit)" : ""
                print(String(format: "  [quit] %@ (pid %d, ~%.0f MB footprint)%@", app.name, app.pid, app.footprintMB, note))
            }
        } else {
            print("GUI apps / Finder: skipped (headless mode)")
        }

        print("\nStop background processes:")
        if plan.bgProcs.isEmpty {
            print("  (none)")
        }
        for p in plan.bgProcs {
            print(String(format: "  [term] %@ (pid %d, ~%.0f MB footprint)", p.name, p.pid, p.footprintMB))
        }

        if isHardPlus {
            print("\nUnload LaunchAgents (restored on exit):")
            let allAgents = plan.userAgents + plan.globalAgents
            if allAgents.isEmpty {
                print("  (none)")
            }
            for agent in allAgents {
                let fname = URL(fileURLWithPath: agent.plist).lastPathComponent
                print("  [bootout:\(agent.scope)] \(agent.label) (\(fname))")
            }
        }

        if isExtraPlus {
            let totalAppleMB = plan.appleAgents.reduce(0.0) { $0 + $1.footprintMB }
            print("\nStop non-critical Apple background agents (\(plan.appleAgents.count) running, ~\(fmtGB(totalAppleMB)) footprint, respawn on demand):")
            if plan.appleAgents.isEmpty {
                print("  (none)")
            } else {
                let tag = plan.useSudo ? "[sudo kill SIGTERM]" : "[kill SIGTERM (no-sudo)]"
                for ag in plan.appleAgents.prefix(20) {
                    print(String(format: "  %@ %@ (pid %d, ~%.0f MB)", tag, ag.label, ag.pid, ag.footprintMB))
                }
                if plan.appleAgents.count > 20 {
                    print("  ... and \(plan.appleAgents.count - 20) more (full list written to log)")
                }
                if !plan.useSudo {
                    print("  [NOTE] Apple BG agents usually require sudo to signal; omit --no-sudo to stop them.")
                }
            }
        }

        if isSqueezeLike {
            let rootMB = plan.squeezeRootProcs.reduce(0.0) { $0 + $1.footprintMB }
            print("\nSqueeze root/on-device processes (\(plan.squeezeRootProcs.count) running, ~\(fmtGB(rootMB)) footprint):")
            if plan.squeezeRootProcs.isEmpty {
                print("  (none)")
            }
            for p in plan.squeezeRootProcs {
                print(String(format: "  [sudo kill -TERM] %@ (pid %d, ~%.0f MB footprint)", p.name, p.pid, p.footprintMB))
            }

            let sysdMB = plan.squeezeSystemDaemons.reduce(0.0) { $0 + $1.footprintMB }
            print("\nSqueeze system daemons (\(plan.squeezeSystemDaemons.count) running, ~\(fmtGB(sysdMB)) footprint, respawn on demand):")
            if plan.squeezeSystemDaemons.isEmpty {
                print("  (none)")
            }
            for p in plan.squeezeSystemDaemons {
                print(String(format: "  [sudo kill -TERM] %@ (pid %d, ~%.0f MB footprint)", p.name, p.pid, p.footprintMB))
            }

            if !plan.dietRestartProcs.isEmpty || !isHeadless {
                let dietMB = plan.dietRestartProcs.reduce(0.0) { $0 + $1.footprintMB }
                print("\nDiet-restart bloated KeepAlive processes (\(plan.dietRestartProcs.count) running, ~\(fmtGB(dietMB)) current footprint -> respawn slim):")
                if plan.dietRestartProcs.isEmpty {
                    print("  (none)")
                }
                for d in plan.dietRestartProcs {
                    let tag = d.needsRoot ? "[sudo diet-restart]" : "[diet-restart]"
                    print(String(format: "  %@ %@ (pid %d, ~%.0f MB footprint)", tag, d.name, d.pid, d.footprintMB))
                }
            }
        }

        if isHardPlus {
            if plan.useSudo {
                print("\nSystem tuning (requires sudo):")
                print("  [sudo] mdutil -a -i off  (pause Spotlight indexing)")
                if options.level == .extraHard {
                    print("  [sudo] killall -TERM mds_stores")
                }
                if plan.disableTM {
                    print("  [sudo] tmutil disable  (pause Time Machine auto-backups)")
                }
                if plan.disableSleep {
                    print("  [sudo] pmset -a disablesleep 1  (prevent sleep at login screen)")
                }
                print("  [sudo] sysctl iogpu.wired_limit_mb=\(plan.targetWiredMB)")
                for p in plan.optDaemons {
                    print("  [sudo] launchctl bootout system \(p)")
                }
                if plan.memoryPressurePasses == 1 {
                    print("  [sudo] memory_pressure -S -l critical (\(Int(Targets.memoryPressurePass1Seconds))s synthetic Jetsam reclaim)")
                    print("  [sudo] purge  (flush inactive file cache)")
                } else if plan.memoryPressurePasses >= 2 {
                    print("  [sudo] memory_pressure -S -l critical (\(Int(Targets.memoryPressurePass1Seconds))s pass 1) + purge")
                    print("  [sudo] memory_pressure -S -l critical (\(Int(Targets.memoryPressurePass2Seconds))s pass 2) + purge")
                } else {
                    print("  [sudo] purge  (flush inactive file cache)")
                }
                if let dev = plan.wifiDev {
                    print("  [sudo] networksetup -setairportpower \(dev) off")
                }

                let headroom = snapBefore.totalMB - Double(plan.targetWiredMB)
                if headroom < 1500 {
                    let hint: String
                    if isHeadless {
                        hint = "`--wired-limit-mb 7168` or `6912`"
                    } else if isSqueezeLike {
                        hint = "`--wired-limit-mb 6912` or `6656`"
                    } else {
                        hint = "`--wired-limit-mb 6656`"
                    }
                    print("\n  [NOTE] Target iogpu.wired_limit_mb=\(plan.targetWiredMB) leaves ~\(Int(headroom)) MB for OS. If macOS feels unstable or sluggish, pass \(hint).")
                }
                if isSqueezeLike && !isHeadless && plan.wifiDev == nil {
                    print("  [TIP] For offline inference with already-downloaded models, add `--disable-wifi` to free additional driver/network buffers.")
                }
            } else {
                print("\nSystem tuning skipped (--no-sudo).")
            }
        } else if let dev = plan.wifiDev {
            print("\nSystem tuning (requires sudo):")
            print("  [sudo] networksetup -setairportpower \(dev) off")
        }

        if options.dryRun {
            if isExtraPlus {
                for ag in plan.appleAgents {
                    logger.info("[DRY-RUN] Apple agent target: \(ag.label) (pid \(ag.pid), \(String(format: "%.1f", ag.footprintMB)) MB)")
                }
            }
            if isSqueezeLike {
                for p in plan.squeezeRootProcs {
                    logger.info("[DRY-RUN] Squeeze root target: \(p.name) (pid \(p.pid), \(String(format: "%.1f", p.footprintMB)) MB)")
                }
                for d in plan.dietRestartProcs {
                    logger.info("[DRY-RUN] Diet-restart target: \(d.name) (pid \(d.pid), \(String(format: "%.1f", d.footprintMB)) MB)")
                }
            }
            print("\nDry-run complete. No changes were made. Log: \(logURL.path)")
            return 0
        }

        // Authenticate sudo upfront before quitting any GUI apps or unloading LaunchAgents.
        let needsSudoSteps = plan.useSudo || (plan.wifiDev != nil && !options.noSudo)
        if needsSudoSteps {
            if geteuid() != 0 {
                print("\nRequesting sudo for system tuning...")
            }
            guard Shell.ensureSudo() else {
                print("[WARN] sudo authentication failed or cancelled; aborting without making changes. Pass --no-sudo for user-space cleanup only.")
                logger.warning("sudo authentication failed or cancelled; aborted before modifying system.")
                return 1
            }
        }

        var state = loadState(from: options.paths) ?? ModeState(
            enteredAt: makeISO(),
            level: options.level.rawValue,
            prevWiredLimitMB: snapBefore.wiredLimitMB
        )
        state.level = options.level.rawValue

        // 1. Quit Finder cleanly if scheduled (never SIGTERM/SIGKILL Finder).
        if plan.quitFinder {
            let prevQM = SystemInspect.getFinderQuitMenuItem()
            if !state.finderQuit {
                state.finderQuitMenuItemPrev = prevQM
            }
            _ = Shell.runCmd("/usr/bin/defaults", ["write", "com.apple.finder", "QuitMenuItem", "-bool", "true"])
            state.finderQuit = true
            logger.info("Quitting Finder cleanly (QuitMenuItem prev=\(prevQM ?? "nil"))")
            _ = Shell.runCmd("/usr/bin/osascript", ["-e", #"tell application "Finder" to quit"#])
            if !state.quitApps.contains("Finder") {
                state.quitApps.append("Finder")
            }
        }

        // 2. Quit all other GUI apps cleanly.
        let nonFinderApps = plan.appsToQuit.filter { $0.name != "Finder" }
        for app in nonFinderApps {
            logger.info("Quitting GUI app: \(app.name) (pid \(app.pid))")
            let escaped = app.name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            _ = Shell.runCmd("/usr/bin/osascript", ["-e", "tell application \"\(escaped)\" to quit"])
            if !state.quitApps.contains(app.name) {
                state.quitApps.append(app.name)
            }
        }
        if !nonFinderApps.isEmpty {
            Thread.sleep(forTimeInterval: Targets.guiQuitWaitSeconds)
            if plan.forceQuit {
                for app in nonFinderApps {
                    if Darwin.kill(app.pid, SIGTERM) == 0 {
                        logger.info("Sent SIGTERM to stubborn app \(app.name) (pid \(app.pid))")
                    } else if errno != ESRCH {
                        logger.warning("Could not SIGTERM \(app.name) (pid \(app.pid)): \(String(cString: strerror(errno)))")
                    }
                }
            }
        }

        // 3. Stop target user-space background processes.
        for p in plan.bgProcs {
            if Darwin.kill(p.pid, SIGTERM) == 0 {
                logger.info("Sent SIGTERM to bg process \(p.name) (pid \(p.pid))")
            } else if errno != ESRCH {
                logger.warning("Could not SIGTERM \(p.name) (pid \(p.pid)): \(String(cString: strerror(errno)))")
            }
        }

        // 4. Unload user & global LaunchAgents.
        let uid = getuid()
        for agent in plan.userAgents + plan.globalAgents {
            let res = Shell.runCmd("/bin/launchctl", ["bootout", "gui/\(uid)", agent.plist])
            if res.exitCode == 0 {
                logger.info("Unloaded LaunchAgent: \(agent.label)")
                if !state.unloadedAgents.contains(agent) {
                    state.unloadedAgents.append(agent)
                }
            } else {
                logger.warning("Failed to unload \(agent.label): \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }

        // 5. Stop non-critical Apple background agents (no-sudo fallback).
        if !plan.useSudo && !plan.appleAgents.isEmpty {
            var stopped = 0
            for ag in plan.appleAgents {
                let res = stopAppleAgent(uid: uid, label: ag.label, pid: ag.pid, useSudo: false)
                if res.ok {
                    stopped += 1
                    logger.info("Stopped Apple agent (\(res.detail)): \(ag.label) (pid \(ag.pid), \(String(format: "%.1f", ag.footprintMB)) MB)")
                    if !state.stoppedAppleAgents.contains(ag.label) {
                        state.stoppedAppleAgents.append(ag.label)
                    }
                } else {
                    logger.warning("Could not stop Apple agent \(ag.label) (no-sudo): \(res.detail)")
                }
            }
            print("Stopped \(stopped)/\(plan.appleAgents.count) Apple BG agents (no-sudo).")
        }

        // 6. Privileged system tuning (sudo already verified upfront).
        if needsSudoSteps {
            if plan.useSudo {
                    let rMD = Shell.runPrivileged("/usr/bin/mdutil", ["-a", "-i", "off"])
                    if rMD.exitCode == 0 {
                        state.spotlightDisabled = true
                        logger.info("Spotlight indexing disabled.")
                    }

                    if isSqueezeLike {
                        var stoppedSys = 0
                        for p in plan.squeezeSystemDaemons {
                            let rSD = Shell.runPrivileged("/bin/kill", ["-TERM", "\(p.pid)"])
                            if rSD.exitCode == 0 {
                                stoppedSys += 1
                                logger.info("Stopped system daemon: \(p.name) (pid \(p.pid), \(String(format: "%.1f", p.footprintMB)) MB)")
                            } else {
                                logger.warning("Could not stop system daemon \(p.name) (pid \(p.pid)): \(rSD.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                            }
                        }
                        print("Stopped \(stoppedSys)/\(plan.squeezeSystemDaemons.count) system daemons.")
                    } else if options.level == .extraHard {
                        _ = Shell.runPrivileged("/usr/bin/killall", ["-TERM", "mds_stores"])
                        logger.info("Sent SIGTERM to mds_stores via killall.")
                    }

                    if !plan.squeezeRootProcs.isEmpty {
                        var stoppedRoot = 0
                        for p in plan.squeezeRootProcs {
                            let rRK = Shell.runPrivileged("/bin/kill", ["-TERM", "\(p.pid)"])
                            if rRK.exitCode == 0 {
                                stoppedRoot += 1
                                logger.info("Stopped root/AI process: \(p.name) (pid \(p.pid), \(String(format: "%.1f", p.footprintMB)) MB)")
                            } else {
                                logger.warning("Could not stop root/AI process \(p.name) (pid \(p.pid)): \(rRK.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                            }
                        }
                        print("Stopped \(stoppedRoot)/\(plan.squeezeRootProcs.count) root/on-device processes.")
                    }

                    if plan.disableTM {
                        let rTM = Shell.runPrivileged("/usr/bin/tmutil", ["disable"])
                        if rTM.exitCode == 0 {
                            state.tmDisabled = true
                            logger.info("Time Machine auto-backup disabled.")
                        }
                    }

                    if plan.disableSleep {
                        let rSL = Shell.runPrivileged("/usr/bin/pmset", ["-a", "disablesleep", "1"])
                        if rSL.exitCode == 0 {
                            state.sleepDisabledChanged = true
                            logger.info("Set pmset -a disablesleep 1.")
                        } else {
                            logger.warning("Failed to set disablesleep 1: \(rSL.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                        }
                    }

                    let rSys = Shell.runPrivileged("/usr/sbin/sysctl", ["iogpu.wired_limit_mb=\(plan.targetWiredMB)"])
                    if rSys.exitCode == 0 {
                        state.wiredLimitChanged = true
                        logger.info("Set iogpu.wired_limit_mb=\(plan.targetWiredMB)")
                    } else {
                        print("[WARN] Could not set iogpu.wired_limit_mb: \(rSys.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                    }

                    for daemonPlist in plan.optDaemons {
                        let rD = Shell.runPrivileged("/bin/launchctl", ["bootout", "system", daemonPlist])
                        if rD.exitCode == 0 {
                            logger.info("Stopped daemon: \(daemonPlist)")
                            if !state.stoppedDaemons.contains(daemonPlist) {
                                state.stoppedDaemons.append(daemonPlist)
                            }
                        }
                    }

                    if !plan.appleAgents.isEmpty {
                        var stopped = 0
                        for ag in plan.appleAgents {
                            let res = stopAppleAgent(uid: uid, label: ag.label, pid: ag.pid, useSudo: true)
                            if res.ok {
                                stopped += 1
                                logger.info("Stopped Apple agent (\(res.detail)): \(ag.label) (pid \(ag.pid), \(String(format: "%.1f", ag.footprintMB)) MB)")
                                if !state.stoppedAppleAgents.contains(ag.label) {
                                    state.stoppedAppleAgents.append(ag.label)
                                }
                            } else {
                                logger.warning("Could not stop Apple agent \(ag.label): \(res.detail)")
                            }
                        }
                        print("Stopped \(stopped)/\(plan.appleAgents.count) Apple BG agents.")
                    }

                    if !plan.dietRestartProcs.isEmpty {
                        var restarted = 0
                        for d in plan.dietRestartProcs {
                            let ok: Bool
                            if d.needsRoot {
                                ok = Shell.runPrivileged("/bin/kill", ["-TERM", "\(d.pid)"]).exitCode == 0
                            } else {
                                ok = Darwin.kill(d.pid, SIGTERM) == 0
                            }
                            if ok {
                                restarted += 1
                                logger.info("Diet-restarted \(d.name) (pid \(d.pid), \(String(format: "%.1f", d.footprintMB)) MB)")
                            } else {
                                logger.warning("Could not diet-restart \(d.name) (pid \(d.pid))")
                            }
                        }
                        print("Diet-restarted \(restarted)/\(plan.dietRestartProcs.count) bloated KeepAlive processes.")
                        Thread.sleep(forTimeInterval: 1.5)
                    }

                    if plan.memoryPressurePasses >= 1 {
                        print("Running synthetic critical memory pressure pass 1 (\(Int(Targets.memoryPressurePass1Seconds))s)...")
                        runMemoryPressurePass(seconds: Targets.memoryPressurePass1Seconds, logger: logger)
                        _ = Shell.runPrivileged("/usr/sbin/purge", [])
                        logger.info("Executed purge (pass 1).")
                        if plan.memoryPressurePasses >= 2 {
                            Thread.sleep(forTimeInterval: 1.5)
                            print("Running synthetic critical memory pressure pass 2 (\(Int(Targets.memoryPressurePass2Seconds))s)...")
                            runMemoryPressurePass(seconds: Targets.memoryPressurePass2Seconds, logger: logger)
                            _ = Shell.runPrivileged("/usr/sbin/purge", [])
                            logger.info("Executed purge (pass 2).")
                        }
                    } else {
                        _ = Shell.runPrivileged("/usr/sbin/purge", [])
                        logger.info("Executed purge.")
                    }
                }

                if let dev = plan.wifiDev {
                    let rWF = Shell.runPrivileged("/usr/sbin/networksetup", ["-setairportpower", dev, "off"])
                    if rWF.exitCode == 0 {
                        state.wifiDisabledDev = dev
                        logger.info("Disabled Wi-Fi on \(dev)")
                    }
                }
        }

        saveState(state, to: options.paths)
        Thread.sleep(forTimeInterval: 1.5)
        let snapAfter = SystemInspect.getMemorySnapshot()
        printMemorySummary(snapAfter, title: "After Entering LLM Mode")
        let deltaFree = snapAfter.immediatelyAvailableMB - snapBefore.immediatelyAvailableMB
        let deltaComp = snapBefore.compressorMB - snapAfter.compressorMB
        logMemorySnapshot(logger, snap: snapAfter, label: "AFTER (level=\(options.level.rawValue))")
        logger.info(String(format: "DELTA: Free+Inactive+Spec %+.0f MB | Compressor %+.0f MB reclaimed", deltaFree, deltaComp))
        print(String(format: "\nDelta: Free+Inactive+Spec %+.0f MB | Compressor %+.0f MB reclaimed", deltaFree, deltaComp))
        print("State saved to \(options.paths.stateFile.path)")
        print("Log written to \(logURL.path)")

        if isHeadless {
            let endpoints = SystemInspect.getNetworkEndpoints()
            print("\n=== Ready for Headless LLM Server ===")
            print("  Example: llama-server -hf bartowski/Qwen2.5-7B-Instruct-GGUF:Q4_K_M -fa on -ctk q8_0 -ctv q8_0 -c 8192 -np 1 -ngl 99 --host 0.0.0.0 --port 8080")
            if let hn = endpoints.localHostname {
                print("  Web UI (mDNS)     : http://\(hn):8080")
            }
            if let lan = endpoints.lanIP {
                print("  Web UI (LAN)      : http://\(lan):8080")
            }
            if let ts = endpoints.tailscaleIP {
                print("  Web UI (Tailscale): http://\(ts):8080")
            }
        }
        print("Run `ramsqueeze exit` when done to restore normal settings.")
        return 0
    }

    // MARK: - Exit

    @discardableResult
    public static func exit(options: ModeOptions) -> Int32 {
        try? options.paths.ensureDirectories()
        let suffix = options.dryRun ? "_dryrun" : ""
        let logURL = options.paths.logDir.appendingPathComponent("ramsqueeze_exit\(suffix)_\(makeTimestamp()).log")
        let logger = FileLogger(url: logURL)

        guard let state = loadState(from: options.paths) else {
            print("No active LLM mode state found (nothing to restore).")
            return 0
        }

        let prefix = options.dryRun ? "[DRY-RUN] " : ""
        print("\n=== \(prefix)Restoring Normal Mode (from \(state.enteredAt)) ===")

        if state.wiredLimitChanged {
            print("  [sudo] sysctl iogpu.wired_limit_mb=\(state.prevWiredLimitMB)")
        }
        if state.spotlightDisabled {
            print("  [sudo] mdutil -a -i on")
        }
        if state.tmDisabled {
            print("  [sudo] tmutil enable")
        }
        if state.sleepDisabledChanged {
            print("  [sudo] pmset -a disablesleep 0")
        }
        if let dev = state.wifiDisabledDev {
            print("  [sudo] networksetup -setairportpower \(dev) on")
        }
        for plist in state.stoppedDaemons {
            print("  [sudo] launchctl bootstrap system \(plist)")
        }
        for ag in state.unloadedAgents {
            print("  [bootstrap] \(ag.label) (\(URL(fileURLWithPath: ag.plist).lastPathComponent))")
        }
        if state.finderQuit {
            print("  [restore] Finder QuitMenuItem + open -a Finder")
        }
        if options.reopenApps {
            for app in state.quitApps where !(app == "Finder" && state.finderQuit) {
                print("  [open] \(app)")
            }
        }
        if !state.stoppedAppleAgents.isEmpty {
            print("  [info] \(state.stoppedAppleAgents.count) Apple BG agents stopped earlier respawn automatically on demand.")
        }

        if options.dryRun {
            print("\nDry-run complete. Log: \(logURL.path)")
            return 0
        }

        let needsSudo = state.wiredLimitChanged
            || state.spotlightDisabled
            || state.tmDisabled
            || state.sleepDisabledChanged
            || state.wifiDisabledDev != nil
            || !state.stoppedDaemons.isEmpty

        if needsSudo && !options.noSudo {
            if Shell.ensureSudo() {
                if state.wiredLimitChanged {
                    _ = Shell.runPrivileged("/usr/sbin/sysctl", ["iogpu.wired_limit_mb=\(state.prevWiredLimitMB)"])
                    logger.info("Restored iogpu.wired_limit_mb=\(state.prevWiredLimitMB)")
                }
                if state.spotlightDisabled {
                    _ = Shell.runPrivileged("/usr/bin/mdutil", ["-a", "-i", "on"])
                    logger.info("Re-enabled Spotlight.")
                }
                if state.tmDisabled {
                    _ = Shell.runPrivileged("/usr/bin/tmutil", ["enable"])
                    logger.info("Re-enabled Time Machine auto-backup.")
                }
                if state.sleepDisabledChanged {
                    _ = Shell.runPrivileged("/usr/bin/pmset", ["-a", "disablesleep", "0"])
                    logger.info("Restored pmset -a disablesleep 0.")
                }
                if let dev = state.wifiDisabledDev {
                    _ = Shell.runPrivileged("/usr/sbin/networksetup", ["-setairportpower", dev, "on"])
                    logger.info("Re-enabled Wi-Fi on \(dev).")
                }
                for plist in state.stoppedDaemons {
                    _ = Shell.runPrivileged("/bin/launchctl", ["bootstrap", "system", plist])
                    logger.info("Bootstrapped daemon: \(plist)")
                }
            } else {
                print("[WARN] sudo authentication failed; system settings were not restored.")
            }
        }

        let uid = getuid()
        for ag in state.unloadedAgents {
            let res = Shell.runCmd("/bin/launchctl", ["bootstrap", "gui/\(uid)", ag.plist])
            if res.exitCode == 0 {
                logger.info("Bootstrapped LaunchAgent: \(ag.label)")
            } else {
                logger.warning("Could not bootstrap \(ag.label): \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }

        if state.finderQuit {
            if let prevQM = state.finderQuitMenuItemPrev {
                let val = ["1", "true", "yes"].contains(prevQM.lowercased()) ? "true" : "false"
                _ = Shell.runCmd("/usr/bin/defaults", ["write", "com.apple.finder", "QuitMenuItem", "-bool", val])
            } else {
                _ = Shell.runCmd("/usr/bin/defaults", ["delete", "com.apple.finder", "QuitMenuItem"])
            }
            _ = Shell.runCmd("/usr/bin/open", ["-a", "Finder"])
            logger.info("Restored Finder QuitMenuItem and reopened Finder.")
        }

        if options.reopenApps {
            for app in state.quitApps where !(app == "Finder" && state.finderQuit) {
                _ = Shell.runCmd("/usr/bin/open", ["-a", app])
                logger.info("Reopened app: \(app)")
            }
        }

        try? FileManager.default.removeItem(at: options.paths.stateFile)
        print("Normal mode restored. Log: \(logURL.path)")
        return 0
    }

    // MARK: - Run Wrapper

    public static func run(options: ModeOptions, commandArgs: [String]) -> Int32 {
        let useCaff = options.caffeinate || options.level.isExtraOrAbove
        let caffFlags = options.level == .headless ? "-is" : "-di"
        let cmdDisplay = commandArgs.joined(separator: " ")

        if options.dryRun {
            _ = enter(options: options)
            let prefix = useCaff ? "caffeinate \(caffFlags) -- " : ""
            print("\n[DRY-RUN] Would run: \(prefix)\(cmdDisplay)")
            print("[DRY-RUN] Then restore via `exit`.")
            return 0
        }

        _ = enter(options: options)

        var rc: Int32 = 0
        signal(SIGINT, SIG_IGN)
        let sigSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        sigSrc.setEventHandler {
            print("\nInterrupted by user.")
        }
        sigSrc.resume()

        defer {
            sigSrc.cancel()
            signal(SIGINT, SIG_DFL)
            print("\n=== Exiting LLM Mode ===")
            _ = exit(options: options)
        }

        if useCaff {
            let finalArgs = [caffFlags, "--"] + commandArgs
            print("\n=== Running LLM command ===\n$ caffeinate \(finalArgs.joined(separator: " "))\n")
            rc = Shell.runInteractive("/usr/bin/caffeinate", finalArgs)
        } else {
            print("\n=== Running LLM command ===\n$ \(cmdDisplay)\n")
            rc = Shell.runInteractive("/bin/zsh", ["-lc", cmdDisplay])
        }
        return rc
    }

    // MARK: - Headless Prep

    public static func headlessPrep(options: ModeOptions) -> Int32 {
        try? options.paths.ensureDirectories()
        let suffix = options.dryRun ? "_dryrun" : ""
        let logURL = options.paths.logDir.appendingPathComponent("ramsqueeze_headless_prep\(suffix)_\(makeTimestamp()).log")
        let logger = FileLogger(url: logURL)

        let consoleUser = SystemInspect.getConsoleUser()
        let guiLoggedIn = SystemInspect.isGUILoggedIn(consoleUser)
        let inSSH = isSSHSession()
        let endpoints = printHeadlessReadiness(consoleUser: consoleUser, guiLoggedIn: guiLoggedIn, inSSH: inSSH)
        let sshdUp = SystemInspect.isSSHDListening()
        let fvOn = SystemInspect.isFileVaultOn()
        let sleepDis = SystemInspect.isSleepDisabled()
        let willDisableSleep = !options.noSudo && !options.keepSleep && !sleepDis

        let prefix = options.dryRun ? "[DRY-RUN] " : ""
        print("\n=== \(prefix)Headless Prep Actions ===")
        if willDisableSleep {
            print("  [sudo] pmset -a disablesleep 1  (prevents Mac from sleeping after Log Out)")
        } else {
            let reason = sleepDis ? "already enabled" : (options.keepSleep ? "--keep-sleep" : "--no-sudo")
            print("  [skip] pmset disablesleep (\(reason))")
        }
        if options.authRestart {
            print("  [sudo] fdesetup authrestart  (one-time reboot past FileVault to login screen)")
        }

        if options.dryRun {
            if options.authRestart && !sshdUp {
                print("\n[NOTE] --authrestart will refuse to run until Remote Login (port 22) is enabled.")
            }
            print("\nDry-run complete. No changes were made. Log: \(logURL.path)")
            return 0
        }

        if options.authRestart && !sshdUp {
            print("\n[ERROR] Remote Login (SSH port 22) is NOT listening. Refusing `--authrestart` so you don't reboot into headless mode without SSH access.")
            print("Enable Remote Login in System Settings -> General -> Sharing -> Remote Login, or run: sudo systemsetup -setremotelogin on")
            return 1
        }

        if willDisableSleep {
            print("\nRequesting sudo to disable sleep on login screen...")
            if Shell.ensureSudo() {
                let rSL = Shell.runPrivileged("/usr/bin/pmset", ["-a", "disablesleep", "1"])
                if rSL.exitCode == 0 {
                    let snap = SystemInspect.getMemorySnapshot(includeMemoryPressurePercent: false)
                    var state = loadState(from: options.paths) ?? ModeState(
                        enteredAt: makeISO(),
                        level: "headless-prep",
                        prevWiredLimitMB: snap.wiredLimitMB
                    )
                    state.sleepDisabledChanged = true
                    saveState(state, to: options.paths)
                    logger.info("Set pmset -a disablesleep 1 during headless-prep.")
                } else {
                    print("[WARN] Could not set disablesleep 1: \(rSL.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
                }
            } else {
                print("[WARN] sudo authentication failed; sleep was not disabled.")
            }
        }

        if options.authRestart {
            print("\nRunning `sudo fdesetup authrestart` (rebooting to login screen with SSH up)...")
            logger.info("Executing sudo fdesetup authrestart.")
            return Shell.runInteractive("/usr/bin/sudo", ["/usr/bin/fdesetup", "authrestart"])
        }

        let userName = ProcessInfo.processInfo.environment["USER"] ?? (guiLoggedIn ? consoleUser : "<user>")
        let sshTarget = endpoints.lanIP ?? endpoints.localHostname ?? endpoints.tailscaleIP ?? "<mac-ip>"
        let exeName = URL(fileURLWithPath: CommandLine.arguments.first ?? "ramsqueeze").lastPathComponent

        print("\n=== Next Steps for Headless SSH Mode ===")
        if !sshdUp {
            print("  1. Enable Remote Login (SSH): System Settings -> General -> Sharing -> Remote Login")
            print("     (or run: sudo systemsetup -setremotelogin on)")
        } else {
            print("  1. Remote Login (SSH) is already enabled.")
        }
        if guiLoggedIn {
            if fvOn == true {
                print("  2. Log Out of GUI (Cmd+Shift+Q) — keeps FileVault unlocked and drops WindowServer/GUI.")
                print("     (Or re-run `\(exeName) headless-prep --authrestart` for a clean reboot straight to login screen.)")
            } else {
                print("  2. Log Out of GUI (Cmd+Shift+Q) to drop WindowServer and the entire GUI session.")
            }
        } else {
            print("  2. GUI is already logged out.")
        }
        print("  3. Connect from another device: ssh \(userName)@\(sshTarget)")
        print("  4. Run: \(exeName) enter --level headless")
        print("\nLog written to \(logURL.path)")
        return 0
    }
}
