import Foundation

/// Curated target lists and tuning constants for Apple Silicon macOS memory reclamation.
public enum Targets {
    public static let version = "0.1.0"

    public static let terminalApps: Set<String> = [
        "Terminal",
        "iTerm",
        "iTerm2",
        "Ghostty",
        "WezTerm",
        "Alacritty",
        "kitty",
    ]

    public static let defaultKeepApps: Set<String> = Set(["Finder"]).union(terminalApps)

    /// Heavy user-space background processes stopped on `soft` and above.
    public static let bgProcessTargets: [String] = [
        "rclone",
        "codex",
        "Google Drive",
        "Dropbox",
        "DropboxMacUpdate",
        "MenuBarAgent",
    ]

    /// Additional user-space processes stopped in `extra-hard-squeeze` and `headless`
    /// (ancestors and the running `ramsqueeze` PID are always protected).
    public static let squeezeBgProcessTargets: [String] = [
        "node",
        "deno",
        "bun",
        "Python",
        "python3",
        "java",
        "ruby",
        "ollama",
        "WritingToolsViewService",
        "WallpaperAgent",
        "WallpaperImageExtension",
        "WallpaperAerialsExtension",
        "DockHelper",
        "QuickLookUIService",
        "CursorUIViewService",
        "ServiceExtension",
        "localspeechrecognition",
        "SetStoreUpdateService",
    ]

    public static let squeezeBgSuffixes: [String] = [
        "WidgetExtension",
        "WallpaperExtension",
    ]

    /// Non-user on-device model / wallpaper workers stopped via `sudo kill -TERM`.
    public static let squeezeRootProcessTargets: [String] = [
        "TGOnDeviceInferenceProviderService",
        "modelmanagerd",
        "wallpaperexportd",
    ]

    /// Non-critical system/root daemon executables signaled via `sudo kill -TERM <pid>`
    /// (SIP-clean list; respawned automatically by launchd/XPC on demand).
    public static let squeezeSystemDaemonProcs: [String] = [
        "mds",
        "mds_stores",
        "searchpartyd",
        "findmydeviced",
        "analyticsd",
        "audioanalyticsd",
        "ecosystemanalyticsd",
        "ecosystemd",
        "coreduetd",
        "contextstored",
        "gamepolicyd",
        "mediaremoted",
        "nearbyd",
        "wifip2pd",
        "mobileassetd",
        "netbiosd",
        "symptomsd",
        "apsd",
        "cloudd",
        "SetStoreUpdateService",
    ]

    /// Bloated `KeepAlive` services restarted slim in `extra-hard-squeeze`.
    public static let dietUserProcs: Set<String> = [
        "Dock",
        "ControlCenter",
        "NotificationCenter",
        "WindowManager",
    ]
    public static let dietSystemProcs: Set<String> = [
        "coreaudiod",
    ]

    public static let keepLaunchAgentPatterns: [String] = [
        "tailscale",
    ]

    /// Optional third-party `/Library/LaunchDaemons` unloaded when requested or in `extra-hard+`.
    public static let optionalSystemDaemons: [String] = [
        "com.adobe.acc.installer.v2.plist",
        "com.docker.socket.plist",
        "com.docker.vmnetd.plist",
        "com.expressvpn.expressvpnd.plist",
        "com.gopro.GoProWebcamDaemon.plist",
        "com.microsoft.autoupdate.helper.plist",
        "com.microsoft.teams.TeamsUpdaterDaemon.plist",
        "com.teamviewer.Helper.plist",
        "us.zoom.ZoomDaemon.plist",
    ]

    /// Non-critical Apple `gui/<uid>` background agents safe to stop in `extra-hard`+.
    public static let extraHardAppleAgents: [String] = [
        // Siri / AI / Proactive
        "com.apple.campo",
        "com.apple.Siri.agent",
        "com.apple.assistantd",
        "com.apple.corespeechd",
        "com.apple.generativeexperiencesd",
        "com.apple.intelligencecontextd",
        "com.apple.siri.context.service",
        "com.apple.siriactionsd",
        "com.apple.siriknowledged",
        "com.apple.suggestd",
        "com.apple.proactived",
        "com.apple.duetexpertd",
        "com.apple.milod",
        // Spotlight / Knowledge
        "com.apple.corespotlightd",
        "com.apple.spotlightknowledged.importer",
        "com.apple.spotlightknowledged.updater",
        "com.apple.metadata.mdbulkimport",
        "com.apple.metadata.mdwrite",
        "com.apple.knowledge-agent",
        "com.apple.BiomeAgent",
        "com.apple.ContextStoreAgent",
        "com.apple.linkd",
        // Photos / Media / Gaming
        "com.apple.photoanalysisd",
        "com.apple.mediaanalysisd",
        "com.apple.photolibraryd",
        "com.apple.cloudphotod",
        "com.apple.AMPLibraryAgent",
        "com.apple.AMPArtworkAgent",
        "com.apple.AMPDeviceDiscoveryAgent",
        "com.apple.GameOverlayUI",
        "com.apple.GameController.gamecontrolleragentd",
        "com.apple.GamePolicyAgent",
        "com.apple.replayd",
        // iCloud / Sync / FindMy
        "com.apple.bird",
        "com.apple.cloudd",
        "com.apple.FileProvider",
        "com.apple.syncdefaultsd",
        "com.apple.iCloudHelper",
        "com.apple.icloud.searchpartyuseragent",
        "com.apple.icloud.findmydeviced.findmydevice-user-agent",
        "com.apple.findmy.findmylocateagent",
        // Widgets / Continuity / UI extras
        "com.apple.chronod",
        "com.apple.wallpaper.agent",
        "com.apple.AirPlayUIAgent",
        "com.apple.cmio.ContinuityCaptureAgent",
        "com.apple.sidecar-relay",
        "com.apple.sharingd",
        "com.apple.rapportd",
        "com.apple.ScreenTimeSettingsAgent",
        "com.apple.applespell",
        "com.apple.quicklook.ThumbnailsAgent",
        "com.apple.liveactivitiesd",
        // PIM / Comms / Dev background
        "com.apple.email.maild",
        "com.apple.remindd",
        "com.apple.calaccessd",
        "com.apple.contactsd",
        "com.apple.imagent",
        "com.apple.imdpersistence.IMDPersistenceAgent",
        "com.apple.homed",
        "com.apple.routined",
        "com.apple.geod",
        "com.apple.triald",
        "com.apple.peopled",
        "com.apple.recentsd",
        "com.apple.CoreSimulator.CoreSimulatorService",
        "com.apple.CoreSimulator.SimulatorTrampoline",
        "com.apple.CoreDevice.CoreDeviceService",
        "com.apple.CoreDevice.remotepairingd",
    ]

    /// Additional Apple agents stopped in `extra-hard-squeeze` and `headless`.
    public static let squeezeExtraAppleAgents: [String] = [
        // AI / ML / Search
        "com.apple.CampoRemoteService",
        "com.apple.GenerativeFunctions.agentstored",
        "com.apple.ModelCatalogAgent",
        "com.apple.intelligenceflowd",
        "com.apple.sirittsd",
        "com.apple.siriappintentsd",
        "com.apple.speechmaintenanced",
        "com.apple.assistant_cdmd",
        "com.apple.textunderstandingd",
        "com.apple.mlhostd",
        "com.apple.hybridsearchd",
        "com.apple.parsecd",
        "com.apple.parsec-fbf",
        "com.apple.MTLAssetUpgraderD",
        // App Store / Updates / Safari / Web
        "com.apple.appstoreagent",
        "com.apple.commerce",
        "com.apple.managedappdistributionagent",
        "com.apple.SoftwareUpdateNotificationManager",
        "com.apple.Safari.PasswordBreachAgent",
        "com.apple.SafariLaunchAgent",
        "com.apple.webprivacyd",
        // Accounts / Cloud / Identity / Comms
        "com.apple.accountsd",
        "com.apple.akd",
        "com.apple.amsaccountsd",
        "com.apple.appleaccountd",
        "com.apple.cdpd",
        "com.apple.followupd",
        "com.apple.familycircled",
        "com.apple.identityservicesd",
        "com.apple.imcore.imtransferagent",
        "com.apple.telephonyutilities.callservicesd",
        "com.apple.sociallayerd",
        "com.apple.StatusKitAgent",
        "com.apple.cmfsyncagent",
        "com.apple.contacts.postersyncd",
        "com.apple.dataaccess.dataaccessd",
        "com.apple.protectedcloudstorage.protectedcloudkeysyncing",
        // Analytics / Telemetry / Diagnostics
        "com.apple.diagnostics_agent",
        "com.apple.feedbackd",
        "com.apple.analyticsagent",
        "com.apple.inputanalyticsd",
        "com.apple.assessmentagent",
        "com.apple.frauddefensed",
        "com.apple.transparencyd",
        "com.apple.ReportCrash",
        // Bluetooth / Audio / Camera / Continuity / Misc
        "com.apple.BTServer.cloudpairing",
        "com.apple.BTServer.le.agent",
        "com.apple.bluetoothuserd",
        "com.apple.videoconference.camera",
        "com.apple.mediaremoteagent",
        "com.apple.audio.AudioComponentRegistrar",
        "com.apple.coreservices.useractivityd",
        "com.apple.coreservices.sharedfilelistd",
        "com.apple.coreservices.uiagent",
        "com.apple.homeenergyd",
        "com.apple.ThreadCommissionerService",
        "com.apple.passd",
        "com.apple.powerchime",
        "com.apple.icdd",
        "com.apple.AssetCacheLocatorService",
        "com.apple.filederivatived",
        "com.apple.cache_delete",
        "com.apple.mobiledeviceupdater",
        "com.apple.replicatord",
        "com.apple.donotdisturbd",
        "com.apple.FeatureAccessAgent",
        "com.apple.DeviceConfigurationAgent",
        "com.apple.ManagedSettingsAgent",
        "com.apple.MENotificationService",
        "com.apple.WorkflowKit.ShortcutsViewService",
        "com.apple.CoreLocationAgent",
        "com.apple.accessibility.axassetsd",
        "com.apple.accessibility.heard",
        "com.apple.UserNotificationCenterAgent",
        "com.apple.talagent",
        "com.apple.ensemble",
        "com.apple.swcd",
        "com.apple.mbuseragent",
        "com.apple.ctcategories.service",
    ]

    public static let guiOSReserveMB = 1792.0
    public static let extraHardOSReserveMB = 1280.0
    public static let squeezeOSReserveMB = 1024.0
    public static let headlessOSReserveMB = 896.0

    public static let guiQuitWaitSeconds = 4.0
    public static let memoryPressurePass1Seconds = 4.0
    public static let memoryPressurePass2Seconds = 3.0

    /// Compute recommended `iogpu.wired_limit_mb` for a given total RAM (MB) and mode level.
    public static func recommendedWiredLimitMB(totalMB: Double, level: ModeLevel) -> Int {
        let reserve: Double
        switch level {
        case .headless:
            reserve = headlessOSReserveMB
        case .extraHardSqueeze:
            reserve = squeezeOSReserveMB
        case .extraHard:
            reserve = extraHardOSReserveMB
        case .soft, .hard:
            reserve = guiOSReserveMB
        }
        let limit = Int(totalMB - reserve)
        return max(limit, Int(totalMB * 0.66))
    }
}
