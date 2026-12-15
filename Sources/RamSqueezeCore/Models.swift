import Foundation

/// Memory reclamation aggressiveness level.
public enum ModeLevel: String, Codable, CaseIterable, Sendable {
    case soft
    case hard
    case extraHard = "extra-hard"
    case extraHardSqueeze = "extra-hard-squeeze"
    case headless

    /// Parse level name or accepted CLI alias (`light`, `deep`, `max`, `squeeze`, `ssh`).
    public static func parse(_ raw: String) -> ModeLevel? {
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch low {
        case "light", "soft":
            return .soft
        case "deep", "hard":
            return .hard
        case "extra-hard":
            return .extraHard
        case "max", "squeeze", "extra-hard-squeeze":
            return .extraHardSqueeze
        case "headless", "ssh":
            return .headless
        default:
            return nil
        }
    }

    public var isHardOrAbove: Bool {
        self != .soft
    }

    public var isExtraOrAbove: Bool {
        self == .extraHard || self == .extraHardSqueeze || self == .headless
    }

    public var isSqueezeOrHeadless: Bool {
        self == .extraHardSqueeze || self == .headless
    }
}

/// System memory statistics snapshot captured via Mach `host_statistics64` and `sysctlbyname`.
public struct MemorySnapshot: Codable, Sendable {
    public let totalMB: Double
    public let pageSize: Int
    public let freeMB: Double
    public let activeMB: Double
    public let inactiveMB: Double
    public let speculativeMB: Double
    public let wiredMB: Double
    public let compressorMB: Double
    public let compressedStoredMB: Double
    public let fileBackedMB: Double
    public let swapUsedMB: Double
    public let swapTotalMB: Double
    public let wiredLimitMB: Int
    public let freePercent: Int?

    public init(
        totalMB: Double,
        pageSize: Int,
        freeMB: Double,
        activeMB: Double,
        inactiveMB: Double,
        speculativeMB: Double,
        wiredMB: Double,
        compressorMB: Double,
        compressedStoredMB: Double,
        fileBackedMB: Double,
        swapUsedMB: Double,
        swapTotalMB: Double,
        wiredLimitMB: Int,
        freePercent: Int?
    ) {
        self.totalMB = totalMB
        self.pageSize = pageSize
        self.freeMB = freeMB
        self.activeMB = activeMB
        self.inactiveMB = inactiveMB
        self.speculativeMB = speculativeMB
        self.wiredMB = wiredMB
        self.compressorMB = compressorMB
        self.compressedStoredMB = compressedStoredMB
        self.fileBackedMB = fileBackedMB
        self.swapUsedMB = swapUsedMB
        self.swapTotalMB = swapTotalMB
        self.wiredLimitMB = wiredLimitMB
        self.freePercent = freePercent
    }

    /// Effective Metal GPU wired allocation cap in MB (reflecting macOS ~66%/75% defaults when unset).
    public var effectiveMetalLimitMB: Double {
        if wiredLimitMB > 0 {
            return Double(wiredLimitMB)
        }
        let ratio = totalMB >= 36000 ? 0.75 : 0.667
        return (totalMB * ratio).rounded()
    }

    /// Approximate RAM immediately claimable without heavy swapping.
    public var immediatelyAvailableMB: Double {
        freeMB + inactiveMB + speculativeMB
    }
}

/// Running process entry with kernel physical footprint.
public struct ProcessEntry: Codable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let uid: UInt32
    public let name: String
    public let appName: String
    public let path: String
    public let footprintMB: Double

    public init(
        pid: Int32,
        ppid: Int32,
        uid: UInt32,
        name: String,
        appName: String,
        path: String,
        footprintMB: Double
    ) {
        self.pid = pid
        self.ppid = ppid
        self.uid = uid
        self.name = name
        self.appName = appName
        self.path = path
        self.footprintMB = footprintMB
    }
}

/// Foreground GUI app discovered via LaunchServices (`lsappinfo`).
public struct GUIApp: Codable, Sendable {
    public let name: String
    public let pid: Int32
    public let footprintMB: Double

    public init(name: String, pid: Int32, footprintMB: Double) {
        self.name = name
        self.pid = pid
        self.footprintMB = footprintMB
    }
}

/// Loaded LaunchAgent descriptor.
public struct LaunchAgentEntry: Codable, Equatable, Sendable {
    public let scope: String
    public let label: String
    public let plist: String

    public init(scope: String, label: String, plist: String) {
        self.scope = scope
        self.label = label
        self.plist = plist
    }
}

/// Running Apple background agent candidate.
public struct AppleAgentTarget: Codable, Sendable {
    public let label: String
    public let pid: Int32
    public let footprintMB: Double

    public init(label: String, pid: Int32, footprintMB: Double) {
        self.label = label
        self.pid = pid
        self.footprintMB = footprintMB
    }
}

/// Diet-restart candidate (`KeepAlive` process restarted slim).
public struct DietRestartTarget: Codable, Sendable {
    public let pid: Int32
    public let name: String
    public let footprintMB: Double
    public let needsRoot: Bool

    public init(pid: Int32, name: String, footprintMB: Double, needsRoot: Bool) {
        self.pid = pid
        self.name = name
        self.footprintMB = footprintMB
        self.needsRoot = needsRoot
    }
}

/// Battery and AC power status from IOKit.
public struct PowerStatus: Codable, Sendable {
    public let onAC: Bool
    public let batteryPercent: Int?

    public init(onAC: Bool, batteryPercent: Int?) {
        self.onAC = onAC
        self.batteryPercent = batteryPercent
    }
}

/// Network endpoints for SSH and local LLM server access.
public struct NetworkEndpoints: Codable, Sendable {
    public let localHostname: String?
    public let lanIP: String?
    public let tailscaleIP: String?

    public init(localHostname: String?, lanIP: String?, tailscaleIP: String?) {
        self.localHostname = localHostname
        self.lanIP = lanIP
        self.tailscaleIP = tailscaleIP
    }
}

/// Optional user overrides stored in `<stateDir>/config.json`.
public struct UserConfig: Codable, Sendable {
    public var extraKeepApps: [String]?
    public var extraBgProcesses: [String]?
    public var keepLaunchAgentPatterns: [String]?

    public init(
        extraKeepApps: [String]? = nil,
        extraBgProcesses: [String]? = nil,
        keepLaunchAgentPatterns: [String]? = nil
    ) {
        self.extraKeepApps = extraKeepApps
        self.extraBgProcesses = extraBgProcesses
        self.keepLaunchAgentPatterns = keepLaunchAgentPatterns
    }
}

/// Persistent state saved on `--enter` / `headless-prep` and restored on `--exit`.
public struct ModeState: Codable, Sendable {
    public var enteredAt: String
    public var level: String
    public var prevWiredLimitMB: Int
    public var quitApps: [String]
    public var finderQuit: Bool
    public var finderQuitMenuItemPrev: String?
    public var unloadedAgents: [LaunchAgentEntry]
    public var stoppedDaemons: [String]
    public var stoppedAppleAgents: [String]
    public var spotlightDisabled: Bool
    public var tmDisabled: Bool
    public var wiredLimitChanged: Bool
    public var sleepDisabledChanged: Bool
    public var wifiDisabledDev: String?

    public init(
        enteredAt: String,
        level: String,
        prevWiredLimitMB: Int,
        quitApps: [String] = [],
        finderQuit: Bool = false,
        finderQuitMenuItemPrev: String? = nil,
        unloadedAgents: [LaunchAgentEntry] = [],
        stoppedDaemons: [String] = [],
        stoppedAppleAgents: [String] = [],
        spotlightDisabled: Bool = false,
        tmDisabled: Bool = false,
        wiredLimitChanged: Bool = false,
        sleepDisabledChanged: Bool = false,
        wifiDisabledDev: String? = nil
    ) {
        self.enteredAt = enteredAt
        self.level = level
        self.prevWiredLimitMB = prevWiredLimitMB
        self.quitApps = quitApps
        self.finderQuit = finderQuit
        self.finderQuitMenuItemPrev = finderQuitMenuItemPrev
        self.unloadedAgents = unloadedAgents
        self.stoppedDaemons = stoppedDaemons
        self.stoppedAppleAgents = stoppedAppleAgents
        self.spotlightDisabled = spotlightDisabled
        self.tmDisabled = tmDisabled
        self.wiredLimitChanged = wiredLimitChanged
        self.sleepDisabledChanged = sleepDisabledChanged
        self.wifiDisabledDev = wifiDisabledDev
    }
}

/// Specification written by `night arm` and executed by `_daemon-run`.
public struct NightJobSpec: Codable, Sendable {
    public var cmd: String
    public var user: String
    public var uid: UInt32
    public var gid: UInt32
    public var home: String
    public var cwd: String
    public var pathEnv: String
    public var level: ModeLevel
    public var wiredLimitMB: Int?
    public var waitLogout: Bool
    public var waitTimeoutMin: Int
    public var at: String?
    public var deadline: String?
    public var maxRuntimeMin: Int
    public var requireAC: Bool
    public var minBattery: Int
    public var abortOnLogin: Bool
    public var keepDaemon: Bool
    public var notifySound: Bool
    public var wakeTimeStr: String?
    public var armedAt: String
    public var stateDir: String
    public var logDir: String
}

/// Machine-readable result written by `_daemon-run` upon job completion or abort.
public struct NightJobResult: Codable, Sendable {
    public var status: String
    public var reason: String
    public var exitCode: Int32?
    public var startedAt: String
    public var finishedAt: String?
    public var durationSec: Double
    public var cmd: String
    public var level: String
    public var ramBefore: MemorySnapshot?
    public var ramAfterEnter: MemorySnapshot?
    public var outputLog: String
    public var daemonLog: String
}

/// Resolved directories for state, config, and logs.
public struct StoragePaths: Sendable {
    public let stateDir: URL
    public let logDir: URL

    public var stateFile: URL { stateDir.appendingPathComponent("state.json") }
    public var configFile: URL { stateDir.appendingPathComponent("config.json") }
    public var specFile: URL { stateDir.appendingPathComponent("night_job_spec.json") }
    public var resultFile: URL { stateDir.appendingPathComponent("night_job_last_result.json") }
    public var launchdLogFile: URL { logDir.appendingPathComponent("night_job_launchd.log") }

    public init(stateDirOverride: String? = nil, logDirOverride: String? = nil) {
        let envHome = ProcessInfo.processInfo.environment["RAMSQUEEZE_HOME"]
        let fm = FileManager.default
        if let custom = stateDirOverride ?? envHome, !custom.isEmpty {
            let expanded = (custom as NSString).expandingTildeInPath
            let dir = URL(fileURLWithPath: expanded, isDirectory: true)
            self.stateDir = dir
            if let explicitLog = logDirOverride, !explicitLog.isEmpty {
                self.logDir = URL(fileURLWithPath: (explicitLog as NSString).expandingTildeInPath, isDirectory: true)
            } else {
                self.logDir = dir.appendingPathComponent("logs", isDirectory: true)
            }
        } else {
            let appSupport = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/ramsqueeze", isDirectory: true)
            let logs = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/ramsqueeze", isDirectory: true)
            self.stateDir = appSupport
            if let explicitLog = logDirOverride, !explicitLog.isEmpty {
                self.logDir = URL(fileURLWithPath: (explicitLog as NSString).expandingTildeInPath, isDirectory: true)
            } else {
                self.logDir = logs
            }
        }
    }

    public func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: logDir, withIntermediateDirectories: true)
    }
}
