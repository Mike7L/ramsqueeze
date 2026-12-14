import Darwin
import Foundation

/// Options for `night arm` and `night disarm`.
public struct NightJobOptions: Sendable {
    public var cmd: String
    public var level: ModeLevel
    public var wiredLimitMB: Int?
    public var at: String?
    public var deadline: String?
    public var maxRuntimeMin: Int
    public var waitTimeoutMin: Int
    public var waitLogout: Bool
    public var requireAC: Bool
    public var minBattery: Int
    public var abortOnLogin: Bool
    public var keepDaemon: Bool
    public var logout: Bool
    public var notifySound: Bool
    public var cwd: String?
    public var dryRun: Bool
    public var noSudo: Bool
    public var paths: StoragePaths

    public init(
        cmd: String = "",
        level: ModeLevel = .headless,
        wiredLimitMB: Int? = nil,
        at: String? = nil,
        deadline: String? = nil,
        maxRuntimeMin: Int = NightJobController.defaultMaxRuntimeMin,
        waitTimeoutMin: Int = NightJobController.defaultWaitTimeoutMin,
        waitLogout: Bool = true,
        requireAC: Bool = true,
        minBattery: Int = NightJobController.defaultMinBatteryPct,
        abortOnLogin: Bool = true,
        keepDaemon: Bool = false,
        logout: Bool = false,
        notifySound: Bool = false,
        cwd: String? = nil,
        dryRun: Bool = false,
        noSudo: Bool = false,
        paths: StoragePaths = StoragePaths()
    ) {
        self.cmd = cmd
        self.level = level
        self.wiredLimitMB = wiredLimitMB
        self.at = at
        self.deadline = deadline
        self.maxRuntimeMin = maxRuntimeMin
        self.waitTimeoutMin = waitTimeoutMin
        self.waitLogout = waitLogout
        self.requireAC = requireAC
        self.minBattery = minBattery
        self.abortOnLogin = abortOnLogin
        self.keepDaemon = keepDaemon
        self.logout = logout
        self.notifySound = notifySound
        self.cwd = cwd
        self.dryRun = dryRun
        self.noSudo = noSudo
        self.paths = paths
    }
}

/// Autonomous night / headless job runner via a one-shot system `LaunchDaemon`.
public enum NightJobController {
    public static let daemonLabel = "com.ramsqueeze.night-job"
    public static let daemonPlistPath = "/Library/LaunchDaemons/\(daemonLabel).plist"

    public static let pollIntervalSec = 5.0
    public static let postLogoutSettleSec = 5.0
    public static let sigtermGraceSec = 15.0
    public static let defaultWaitTimeoutMin = 480
    public static let defaultMaxRuntimeMin = 240
    public static let defaultMinBatteryPct = 40
    public static let wakeLeadMinutes = 2

    /// Parse `HH:MM` (24-hour) string into `(hour, minute)`.
    public static func parseHHMM(_ raw: String) -> (hour: Int, minute: Int)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[1].count == 2,
              let hh = Int(parts[0]),
              let mm = Int(parts[1]),
              (0...23).contains(hh),
              (0...59).contains(mm)
        else {
            return nil
        }
        return (hour: hh, minute: mm)
    }

    /// Return the next future `Date` matching `(hour, minute)` after `now`.
    public static func nextOccurrence(hour: Int, minute: Int, now: Date = Date(), calendar: Calendar = .current) -> Date {
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        let today = calendar.date(from: comps) ?? now
        if today > now {
            return today
        }
        return calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86400)
    }

    /// Build `LaunchDaemon` property list dictionary.
    public static func buildDaemonPlist(
        executablePath: String,
        specPath: String,
        atHHMM: (hour: Int, minute: Int)?,
        launchdLogPath: String
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "Label": daemonLabel,
            "ProgramArguments": [executablePath, "_daemon-run", specPath],
            "StandardOutPath": launchdLogPath,
            "StandardErrorPath": launchdLogPath,
            "KeepAlive": false,
            "ProcessType": "Background",
        ]
        if let at = atHHMM {
            dict["RunAtLoad"] = false
            dict["StartCalendarInterval"] = [
                "Hour": at.hour,
                "Minute": at.minute,
            ]
        } else {
            dict["RunAtLoad"] = true
        }
        return dict
    }

    private static func resolveExecutablePath() -> String {
        let arg0 = CommandLine.arguments.first ?? "ramsqueeze"
        if arg0.hasPrefix("/") {
            return URL(fileURLWithPath: arg0).standardizedFileURL.path
        }
        if arg0.contains("/") {
            let rel = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(arg0)
            return rel.standardizedFileURL.path
        }
        return Shell.which(arg0) ?? arg0
    }

    private static func loadSpec(from paths: StoragePaths) -> NightJobSpec? {
        guard let data = try? Data(contentsOf: paths.specFile) else { return nil }
        return try? JSONDecoder().decode(NightJobSpec.self, from: data)
    }

    private static func loadResult(from paths: StoragePaths) -> NightJobResult? {
        guard let data = try? Data(contentsOf: paths.resultFile) else { return nil }
        return try? JSONDecoder().decode(NightJobResult.self, from: data)
    }

    private static func makeISO(_ date: Date = Date()) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    private static func makeTimestamp(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: date)
    }

    private static func gracefulTerminateGroup(pid: pid_t, graceSec: Double) {
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) != 0 {
            return
        }
        if killpg(pid, SIGTERM) != 0 {
            _ = Darwin.kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(graceSec)
        while Date() < deadline {
            if waitpid(pid, &status, WNOHANG) != 0 {
                return
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        if killpg(pid, SIGKILL) != 0 {
            _ = Darwin.kill(pid, SIGKILL)
        }
        _ = waitpid(pid, &status, 0)
    }

    // MARK: - Status

    @discardableResult
    public static func status(paths: StoragePaths = StoragePaths()) -> Int32 {
        let plistExists = FileManager.default.fileExists(atPath: daemonPlistPath)
        let loaded = SystemInspect.isDaemonLoaded(label: daemonLabel)
        let power = SystemInspect.getPowerStatus()
        let consoleUser = SystemInspect.getConsoleUser()
        let guiActive = SystemInspect.isGUILoggedIn(consoleUser)
        let llmState = SqueezeController.loadState(from: paths)

        print("\n=== Night Job Status ===")
        print("  Daemon plist (\(daemonLabel).plist): \(plistExists ? "present" : "not installed")")
        print("  Launchd system/\(daemonLabel)        : \(loaded ? "LOADED" : "not loaded")")
        let acStr = power.onAC ? "AC Power" : "Battery Power"
        let battStr = power.batteryPercent.map { "\($0)%" } ?? "n/a"
        print("  Power source                         : \(acStr) (battery \(battStr))")
        let guiStr = guiActive ? "LOGGED IN (\(consoleUser))" : "logged out (\(consoleUser.isEmpty ? "none" : consoleUser))"
        print("  GUI console                          : \(guiStr)")
        if let st = llmState {
            print("  ramsqueeze state                     : ACTIVE (level=\(st.level), since \(st.enteredAt))")
        } else {
            print("  ramsqueeze state                     : inactive")
        }

        let spec = loadSpec(from: paths)
        if let spec = spec {
            print("\n=== Armed Job Spec ===")
            print("  Armed at      : \(spec.armedAt)")
            print("  Command       : \(spec.cmd)")
            print("  Run as user   : \(spec.user) (uid=\(spec.uid), cwd=\(spec.cwd))")
            let wl = spec.wiredLimitMB.map(String.init) ?? "auto"
            print("  LLM level     : \(spec.level.rawValue) (wired_limit_mb=\(wl))")
            let sched = spec.at.map { "at \($0) (wake \(spec.wakeTimeStr ?? "none"))" } ?? "immediate on load"
            print("  Schedule      : \(sched)")
            print("  Guards        : wait_logout=\(spec.waitLogout), require_ac=\(spec.requireAC), abort_on_login=\(spec.abortOnLogin), max_runtime=\(spec.maxRuntimeMin)m, deadline=\(spec.deadline ?? "none"), min_battery=\(spec.minBattery)%")
        }

        if let res = loadResult(from: paths) {
            print("\n=== Last Job Result ===")
            let rcStr = res.exitCode.map(String.init) ?? "nil"
            print("  Status        : \(res.status) (exit_code=\(rcStr))")
            if !res.reason.isEmpty {
                print("  Reason        : \(res.reason)")
            }
            print("  Command       : \(res.cmd)")
            print("  Started       : \(res.startedAt)")
            print("  Finished      : \(res.finishedAt ?? "n/a") (duration \(String(format: "%.1f", res.durationSec))s)")
            if let ram = res.ramAfterEnter {
                let pct = ram.freePercent.map { "\($0)%" } ?? "n/a"
                print(String(format: "  RAM in mode   : free=%.1f MB, inactive=%.1f MB, wired=%.1f MB, comp=%.1f MB, swap=%.1f MB, limit=%d MB (%@ free)", ram.freeMB, ram.inactiveMB, ram.wiredMB, ram.compressorMB, ram.swapUsedMB, ram.wiredLimitMB, pct))
            }
            print("  Output log    : \(res.outputLog)")
            print("  Daemon log    : \(res.daemonLog)")
        } else if spec == nil {
            print("\nNo armed job and no previous run result yet.")
        }
        return 0
    }

    // MARK: - Arm

    @discardableResult
    public static func arm(options: NightJobOptions) -> Int32 {
        var atHHMM: (hour: Int, minute: Int)?
        if let atStr = options.at {
            guard let parsed = parseHHMM(atStr) else {
                print("[ERROR] Invalid --at time \(atStr) (expected HH:MM).")
                return 1
            }
            atHHMM = parsed
        }
        if let dlStr = options.deadline, parseHHMM(dlStr) == nil {
            print("[ERROR] Invalid --deadline time \(dlStr) (expected HH:MM).")
            return 1
        }

        let uid = getuid()
        let gid = getgid()
        guard let pw = getpwuid(uid),
              let namePtr = pw.pointee.pw_name,
              let homePtr = pw.pointee.pw_dir
        else {
            print("[ERROR] Could not resolve current user account via getpwuid.")
            return 1
        }
        let userName = String(cString: namePtr)
        let homeDir = String(cString: homePtr)
        let cwd = options.cwd.map { ($0 as NSString).expandingTildeInPath } ?? FileManager.default.currentDirectoryPath
        let absCwd = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let pathEnv = Shell.buildCleanUserPath(ProcessInfo.processInfo.environment["PATH"] ?? "")

        var wakeTimeStr: String?
        if let at = atHHMM {
            let startDt = nextOccurrence(hour: at.hour, minute: at.minute)
            let wakeDt = startDt.addingTimeInterval(-Double(wakeLeadMinutes * 60))
            let fmt = DateFormatter()
            fmt.dateFormat = "MM/dd/yy HH:mm:00"
            wakeTimeStr = fmt.string(from: wakeDt)
        }

        let spec = NightJobSpec(
            cmd: options.cmd,
            user: userName,
            uid: uid,
            gid: gid,
            home: homeDir,
            cwd: absCwd,
            pathEnv: pathEnv,
            level: options.level,
            wiredLimitMB: options.wiredLimitMB,
            waitLogout: options.waitLogout,
            waitTimeoutMin: options.waitTimeoutMin,
            at: options.at,
            deadline: options.deadline,
            maxRuntimeMin: options.maxRuntimeMin,
            requireAC: options.requireAC,
            minBattery: options.minBattery,
            abortOnLogin: options.abortOnLogin,
            keepDaemon: options.keepDaemon,
            notifySound: options.notifySound,
            wakeTimeStr: wakeTimeStr,
            armedAt: makeISO(),
            stateDir: options.paths.stateDir.path,
            logDir: options.paths.logDir.path
        )

        let exePath = resolveExecutablePath()
        let plistDict = buildDaemonPlist(
            executablePath: exePath,
            specPath: options.paths.specFile.path,
            atHHMM: atHHMM,
            launchdLogPath: options.paths.launchdLogFile.path
        )
        guard let plistData = try? PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0),
              let plistXML = String(data: plistData, encoding: .utf8)
        else {
            print("[ERROR] Failed to serialize LaunchDaemon property list.")
            return 1
        }

        let prefix = options.dryRun ? "[DRY-RUN] " : ""
        let wlStr = spec.wiredLimitMB.map(String.init) ?? "auto"
        print("\n=== \(prefix)Arming Night Job ===")
        print("  Command        : \(spec.cmd)")
        print("  Run as         : \(spec.user) (uid=\(uid), gid=\(gid))")
        print("  Working dir    : \(absCwd)")
        print("  PATH           : \(pathEnv)")
        print("  Executable     : \(exePath)")
        print("  LLM mode level : \(spec.level.rawValue) (wired_limit_mb=\(wlStr))")
        print("  Wait logout    : \(spec.waitLogout) (timeout \(spec.waitTimeoutMin) min)")
        print("  Require AC     : \(spec.requireAC) (abort battery <= \(spec.minBattery)%)")
        print("  Abort on login : \(spec.abortOnLogin)")
        print("  Max runtime    : \(spec.maxRuntimeMin) min | Deadline: \(spec.deadline ?? "none")")
        print("  Daemon plist   : \(daemonPlistPath)")
        print("  Spec file      : \(options.paths.specFile.path)")
        print("  Result JSON    : \(options.paths.resultFile.path)")
        if let wake = wakeTimeStr, let atStr = options.at {
            print("  Schedule wake  : \(wake) (before --at \(atStr))")
        }
        if options.logout {
            print("  Auto Log Out   : will trigger loginwindow logout after arming")
        }

        if options.dryRun {
            print("\n=== [DRY-RUN] LaunchDaemon Plist ===")
            print(plistXML.trimmingCharacters(in: .whitespacesAndNewlines))
            print("\n=== [DRY-RUN] Planned Privileged Commands ===")
            print("  [sudo] install -m 644 -o root -g wheel <tmp_plist> \(daemonPlistPath)")
            print("  [sudo] launchctl bootout system \(daemonPlistPath) (if loaded)")
            print("  [sudo] launchctl bootstrap system \(daemonPlistPath)")
            if let wake = wakeTimeStr {
                print("  [sudo] pmset schedule wake '\(wake)'")
            }
            print("\nDry-run complete. No changes were made.")
            return 0
        }

        do {
            try options.paths.ensureDirectories()
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let specData = try enc.encode(spec)
            try specData.write(to: options.paths.specFile)
        } catch {
            print("[ERROR] Failed to write spec file: \(error.localizedDescription)")
            return 1
        }

        let tmpPlist = options.paths.logDir.appendingPathComponent(".tmp_\(daemonLabel).plist")
        do {
            try plistData.write(to: tmpPlist)
        } catch {
            print("[ERROR] Failed to write temporary plist: \(error.localizedDescription)")
            return 1
        }

        if geteuid() != 0 {
            print("\nRequesting sudo to install LaunchDaemon...")
        }
        guard Shell.ensureSudo() else {
            try? FileManager.default.removeItem(at: tmpPlist)
            print("[ERROR] sudo authentication failed; night job was NOT armed.")
            return 1
        }

        let rInst = Shell.runPrivileged(
            "/usr/bin/install",
            ["-m", "644", "-o", "root", "-g", "wheel", tmpPlist.path, daemonPlistPath]
        )
        try? FileManager.default.removeItem(at: tmpPlist)
        if rInst.exitCode != 0 {
            print("[ERROR] Failed to install plist: \(rInst.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            return 1
        }

        _ = Shell.runPrivileged("/bin/launchctl", ["bootout", "system", daemonPlistPath])
        let rBoot = Shell.runPrivileged("/bin/launchctl", ["bootstrap", "system", daemonPlistPath])
        if rBoot.exitCode != 0 {
            print("[ERROR] launchctl bootstrap failed: \(rBoot.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            return 1
        }

        if let wake = wakeTimeStr {
            let rWake = Shell.runPrivileged("/usr/bin/pmset", ["schedule", "wake", wake])
            if rWake.exitCode != 0 {
                print("[WARN] Could not schedule wake (\(wake)): \(rWake.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }

        print("\nNight job ARMED.")
        if options.logout {
            print("Triggering GUI Log Out now...")
            _ = Shell.runCmd("/usr/bin/osascript", ["-e", #"tell application "loginwindow" to «event aevtrlgo»"#])
        } else {
            print("Next steps:")
            if spec.requireAC {
                print("  1. Make sure MacBook is plugged into AC power.")
            }
            if spec.waitLogout {
                print("  2. Log Out of GUI (Cmd+Shift+Q) — job starts automatically once GUI closes.")
            }
            print("  3. Check status/results later: \(exePath) night status")
            print("  4. Cancel anytime before/after: \(exePath) night disarm")
        }
        return 0
    }

    // MARK: - Disarm

    @discardableResult
    public static func disarm(options: NightJobOptions) -> Int32 {
        let spec = loadSpec(from: options.paths)
        let wakeStr = spec?.wakeTimeStr
        let llmActive = SqueezeController.loadState(from: options.paths) != nil
        let plistExists = FileManager.default.fileExists(atPath: daemonPlistPath)
        let loaded = SystemInspect.isDaemonLoaded(label: daemonLabel)

        let prefix = options.dryRun ? "[DRY-RUN] " : ""
        print("\n=== \(prefix)Disarming Night Job ===")
        if !plistExists && !loaded && spec == nil && !llmActive {
            print("  Nothing armed or active.")
            return 0
        }

        if loaded || plistExists {
            print("  [sudo] launchctl bootout system \(daemonPlistPath)")
            print("  [sudo] rm -f \(daemonPlistPath)")
        }
        if let wake = wakeStr {
            print("  [sudo] pmset schedule cancel wake '\(wake)'")
        }
        if spec != nil || FileManager.default.fileExists(atPath: options.paths.specFile.path) {
            print("  [rm] \(options.paths.specFile.path)")
        }
        if llmActive {
            print("  [run] exit (restore normal macOS mode)")
        }

        if options.dryRun {
            print("\nDry-run complete. No changes were made.")
            return 0
        }

        if !options.noSudo && (loaded || plistExists || wakeStr != nil) {
            guard Shell.ensureSudo() else {
                print("[WARN] sudo authentication failed; could not unload LaunchDaemon.")
                return 1
            }
            if loaded || plistExists {
                _ = Shell.runPrivileged("/bin/launchctl", ["bootout", "system", daemonPlistPath])
                _ = Shell.runPrivileged("/bin/rm", ["-f", daemonPlistPath])
            }
            if let wake = wakeStr {
                _ = Shell.runPrivileged("/usr/bin/pmset", ["schedule", "cancel", "wake", wake])
            }
        }

        try? FileManager.default.removeItem(at: options.paths.specFile)

        if llmActive {
            let exitOpts = ModeOptions(noSudo: options.noSudo, paths: options.paths)
            _ = SqueezeController.exit(options: exitOpts)
        }
        print("Night job disarmed.")
        return 0
    }

    // MARK: - Daemon Entry Point (runs as root under launchd)

    public static func daemonRun(specPath: String) -> Int32 {
        let specURL = URL(fileURLWithPath: specPath)
        guard let specData = try? Data(contentsOf: specURL),
              let spec = try? JSONDecoder().decode(NightJobSpec.self, from: specData)
        else {
            fputs("[ERROR] Spec file missing or invalid: \(specPath)\n", stderr)
            return 1
        }

        let paths = StoragePaths(stateDirOverride: spec.stateDir, logDirOverride: spec.logDir)
        try? paths.ensureDirectories()

        let startedDate = Date()
        let ts = makeTimestamp(startedDate)
        let daemonLog = paths.logDir.appendingPathComponent("night_job_\(ts)_daemon.log")
        let outputLog = paths.logDir.appendingPathComponent("night_job_\(ts)_output.log")
        let logger = FileLogger(url: daemonLog)

        var result = NightJobResult(
            status: "error",
            reason: "",
            exitCode: nil,
            startedAt: makeISO(startedDate),
            finishedAt: nil,
            durationSec: 0,
            cmd: spec.cmd,
            level: spec.level.rawValue,
            ramBefore: nil,
            ramAfterEnter: nil,
            outputLog: outputLog.path,
            daemonLog: daemonLog.path
        )

        let modeOpts = ModeOptions(
            level: spec.level,
            wiredLimitMB: spec.wiredLimitMB,
            paths: paths
        )
        var enteredLLMMode = false

        var deadlineDate: Date?
        if let dlStr = spec.deadline, let dl = parseHHMM(dlStr) {
            deadlineDate = nextOccurrence(hour: dl.hour, minute: dl.minute, now: startedDate)
        }

        defer {
            if enteredLLMMode {
                logger.info("Exiting LLM mode via SqueezeController.exit...")
                _ = SqueezeController.exit(options: modeOpts)
            }

            let finishedDate = Date()
            result.finishedAt = makeISO(finishedDate)
            result.durationSec = (finishedDate.timeIntervalSince(startedDate) * 10).rounded() / 10

            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(result) {
                try? data.write(to: paths.resultFile)
            }

            if spec.notifySound && result.status == "succeeded" {
                let sound = "/System/Library/Sounds/Glass.aiff"
                if FileManager.default.fileExists(atPath: sound) {
                    _ = Shell.runCmd("/usr/bin/afplay", [sound])
                }
            }

            for url in [paths.resultFile, daemonLog, outputLog, paths.launchdLogFile, paths.stateFile] {
                Shell.chownIfRoot(url, uid: spec.uid, gid: spec.gid)
            }
            if let logItems = try? FileManager.default.contentsOfDirectory(at: paths.logDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
                for item in logItems where item.lastPathComponent.hasPrefix("ramsqueeze_") {
                    if let mtime = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                       mtime >= startedDate.addingTimeInterval(-5)
                    {
                        Shell.chownIfRoot(item, uid: spec.uid, gid: spec.gid)
                    }
                }
            }

            if !spec.keepDaemon {
                try? FileManager.default.removeItem(atPath: daemonPlistPath)
                try? FileManager.default.removeItem(at: paths.specFile)
                logger.info("Cleaned up one-shot LaunchDaemon plist and spec.")
            }
        }

        logger.info("Daemon started for user=\(spec.user) level=\(spec.level.rawValue) cmd=\(spec.cmd)")

        // 1. Wait for GUI Log Out (zero fork/exec polling via Darwin.stat)
        if spec.waitLogout {
            let waitLimit = Date().addingTimeInterval(Double(spec.waitTimeoutMin) * 60.0)
            var loggedWait = false
            while SystemInspect.isGUILoggedIn() {
                if !loggedWait {
                    logger.info("Waiting for GUI user '\(SystemInspect.getConsoleUser())' to log out...")
                    loggedWait = true
                }
                if Date() >= waitLimit {
                    result.status = "timed_out_waiting_logout"
                    result.reason = "GUI session stayed logged in past waitTimeoutMin."
                    logger.warning(result.reason)
                    return 0
                }
                if let dl = deadlineDate, Date() >= dl {
                    result.status = "aborted_deadline"
                    result.reason = "Deadline reached while waiting for GUI logout."
                    logger.warning(result.reason)
                    return 0
                }
                Thread.sleep(forTimeInterval: pollIntervalSec)
            }
            logger.info("GUI logged out. Waiting \(Int(postLogoutSettleSec))s for WindowServer teardown...")
            Thread.sleep(forTimeInterval: postLogoutSettleSec)
        }

        // 2. Check AC Power via IOKit (zero fork/exec)
        let initPower = SystemInspect.getPowerStatus()
        if spec.requireAC && !initPower.onAC {
            result.status = "skipped_no_ac"
            let batt = initPower.batteryPercent.map { "\($0)%" } ?? "n/a"
            result.reason = "Mac is not on AC Power (battery=\(batt))."
            logger.warning(result.reason)
            return 0
        }

        // 3. Capture RAM before
        result.ramBefore = SystemInspect.getMemorySnapshot()

        // 4. Enter LLM mode in-process
        logger.info("Entering LLM mode (level=\(spec.level.rawValue))...")
        let enterRc = SqueezeController.enter(options: modeOpts)
        if enterRc != 0 {
            result.status = "failed_enter"
            result.reason = "SqueezeController.enter exited with \(enterRc)"
            logger.error(result.reason)
            return 1
        }
        enteredLLMMode = true

        let snapAfter = SystemInspect.getMemorySnapshot()
        result.ramAfterEnter = snapAfter
        logger.info(String(format: "Entered LLM mode. free=%.1f MB wired=%.1f MB comp=%.1f MB limit=%d MB", snapAfter.freeMB, snapAfter.wiredMB, snapAfter.compressorMB, snapAfter.wiredLimitMB))

        // 5. Spawn user command via sudo -u in a new session (`posix_spawn` + `POSIX_SPAWN_SETSID`)
        let sudoArgs = [
            "-u", spec.user,
            "-H",
            "/usr/bin/env",
            "HOME=\(spec.home)",
            "USER=\(spec.user)",
            "LOGNAME=\(spec.user)",
            "PATH=\(spec.pathEnv)",
            "SHELL=/bin/zsh",
            "LANG=en_US.UTF-8",
            "TMPDIR=/tmp",
            "/bin/zsh",
            "-lc",
            "cd \"\(spec.cwd.replacingOccurrences(of: "\"", with: "\\\""))\" && \(spec.cmd)",
        ]

        logger.info("Starting job command as uid=\(spec.uid) gid=\(spec.gid) cwd=\(spec.cwd)")
        guard let childPID = Shell.spawnInNewSession(
            executable: "/usr/bin/sudo",
            args: sudoArgs,
            outputLogPath: outputLog.path
        ) else {
            result.status = "failed_spawn"
            result.reason = "posix_spawn failed to start command."
            logger.error(result.reason)
            return 1
        }

        let jobStart = Date()
        let maxRunSec = Double(spec.maxRuntimeMin) * 60.0

        // Zero-fork watchdog loop
        while true {
            var waitStatus: Int32 = 0
            let wpid = waitpid(childPID, &waitStatus, WNOHANG)
            if wpid == childPID {
                // Decode POSIX wait status
                let exitedNormally = (waitStatus & 0x7f) == 0
                let rc: Int32 = exitedNormally ? ((waitStatus >> 8) & 0xff) : (128 + (waitStatus & 0x7f))
                result.exitCode = rc
                result.status = rc == 0 ? "succeeded" : "failed"
                result.reason = rc == 0 ? "" : "Command exited with code \(rc)."
                logger.info("Job finished with exit code \(rc).")
                break
            }

            if spec.abortOnLogin && SystemInspect.isGUILoggedIn() {
                result.status = "aborted_on_login"
                result.reason = "GUI user '\(SystemInspect.getConsoleUser())' logged back in."
                logger.warning("\(result.reason) Terminating job...")
                gracefulTerminateGroup(pid: childPID, graceSec: sigtermGraceSec)
                break
            }

            if let dl = deadlineDate, Date() >= dl {
                result.status = "aborted_deadline"
                result.reason = "Reached deadline \(spec.deadline ?? "")."
                logger.warning("\(result.reason) Terminating job...")
                gracefulTerminateGroup(pid: childPID, graceSec: sigtermGraceSec)
                break
            }

            if Date().timeIntervalSince(jobStart) >= maxRunSec {
                result.status = "aborted_max_runtime"
                result.reason = "Exceeded maxRuntimeMin (\(spec.maxRuntimeMin)m)."
                logger.warning("\(result.reason) Terminating job...")
                gracefulTerminateGroup(pid: childPID, graceSec: sigtermGraceSec)
                break
            }

            let power = SystemInspect.getPowerStatus()
            if !power.onAC, let pct = power.batteryPercent, pct <= spec.minBattery {
                result.status = "aborted_low_battery"
                result.reason = "On battery at \(pct)% (<= \(spec.minBattery)%)."
                logger.warning("\(result.reason) Terminating job...")
                gracefulTerminateGroup(pid: childPID, graceSec: sigtermGraceSec)
                break
            }

            Thread.sleep(forTimeInterval: pollIntervalSec)
        }

        return result.status == "succeeded" ? 0 : 1
    }
}
