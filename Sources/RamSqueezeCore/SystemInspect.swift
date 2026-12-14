import Darwin
import Foundation
import IOKit.ps

/// Native macOS system inspection via Mach, sysctl, IOKit, and libproc.
public enum SystemInspect {
    /// Read an integer sysctl value, supporting both 32-bit and 64-bit kernel integers.
    public static func sysctlInt(_ name: String) -> Int? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        if size == MemoryLayout<Int32>.size {
            var val: Int32 = 0
            guard sysctlbyname(name, &val, &size, nil, 0) == 0 else { return nil }
            return Int(val)
        } else if size == MemoryLayout<Int64>.size {
            var val: Int64 = 0
            guard sysctlbyname(name, &val, &size, nil, 0) == 0 else { return nil }
            return Int(val)
        }
        return nil
    }

    /// Read a UInt64 sysctl value (e.g. `hw.memsize`).
    public static func sysctlUInt64(_ name: String) -> UInt64? {
        var val: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        guard sysctlbyname(name, &val, &size, nil, 0) == 0 else { return nil }
        return val
    }

    /// Capture live system memory snapshot using Mach `host_statistics64` and `sysctlbyname`.
    public static func getMemorySnapshot(includeMemoryPressurePercent: Bool = true) -> MemorySnapshot {
        let totalBytes = sysctlUInt64("hw.memsize") ?? 0
        let totalMB = Double(totalBytes) / (1024.0 * 1024.0)
        let wiredLimitMB = sysctlInt("iogpu.wired_limit_mb") ?? 0

        let pageSize = Int(vm_kernel_page_size)
        let toMB = Double(pageSize) / (1024.0 * 1024.0)

        var vmStats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }

        let freePages = kr == KERN_SUCCESS ? Double(vmStats.free_count) : 0
        let activePages = kr == KERN_SUCCESS ? Double(vmStats.active_count) : 0
        let inactivePages = kr == KERN_SUCCESS ? Double(vmStats.inactive_count) : 0
        let specPages = kr == KERN_SUCCESS ? Double(vmStats.speculative_count) : 0
        let wiredPages = kr == KERN_SUCCESS ? Double(vmStats.wire_count) : 0
        let compPages = kr == KERN_SUCCESS ? Double(vmStats.compressor_page_count) : 0
        let storedPages = kr == KERN_SUCCESS ? Double(vmStats.total_uncompressed_pages_in_compressor) : 0
        let fileBackedPages = kr == KERN_SUCCESS ? Double(vmStats.external_page_count) : 0

        var xsw = xsw_usage()
        var xswSize = MemoryLayout<xsw_usage>.stride
        var swapTotalMB = 0.0
        var swapUsedMB = 0.0
        if sysctlbyname("vm.swapusage", &xsw, &xswSize, nil, 0) == 0 {
            swapTotalMB = Double(xsw.xsu_total) / (1024.0 * 1024.0)
            swapUsedMB = Double(xsw.xsu_used) / (1024.0 * 1024.0)
        }

        var freePct: Int?
        if includeMemoryPressurePercent {
            let mp = Shell.runCmd("/usr/bin/memory_pressure", [], timeout: 5.0)
            if let range = mp.stdout.range(
                of: #"System-wide memory free percentage:\s*(\d+)%"#,
                options: .regularExpression
            ) {
                let sub = String(mp.stdout[range])
                if let digits = sub.range(of: #"\d+"#, options: .regularExpression) {
                    freePct = Int(sub[digits])
                }
            }
        }

        return MemorySnapshot(
            totalMB: totalMB,
            pageSize: pageSize,
            freeMB: freePages * toMB,
            activeMB: activePages * toMB,
            inactiveMB: inactivePages * toMB,
            speculativeMB: specPages * toMB,
            wiredMB: wiredPages * toMB,
            compressorMB: compPages * toMB,
            compressedStoredMB: storedPages * toMB,
            fileBackedMB: fileBackedPages * toMB,
            swapUsedMB: swapUsedMB,
            swapTotalMB: swapTotalMB,
            wiredLimitMB: wiredLimitMB,
            freePercent: freePct
        )
    }

    /// Read AC power & battery percentage directly from IOKit (zero fork/exec).
    public static func getPowerStatus() -> PowerStatus {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef],
              !list.isEmpty
        else {
            return PowerStatus(onAC: true, batteryPercent: nil)
        }

        var onAC = true
        var batteryPct: Int?
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let state = desc[kIOPSPowerSourceStateKey as String] as? String {
                onAC = (state == kIOPSACPowerValue as String)
            }
            if let cur = desc[kIOPSCurrentCapacityKey as String] as? Int,
               let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int,
               maxCap > 0
            {
                batteryPct = Int((Double(cur) / Double(maxCap) * 100.0).rounded())
            }
        }
        return PowerStatus(onAC: onAC, batteryPercent: batteryPct)
    }

    /// Return current `/dev/console` owner directly via `stat(2)` + `getpwuid(3)` (zero fork/exec).
    public static func getConsoleUser() -> String {
        var st = Darwin.stat()
        guard lstat("/dev/console", &st) == 0 else { return "" }
        guard let pw = getpwuid(st.st_uid), let namePtr = pw.pointee.pw_name else {
            return ""
        }
        return String(cString: namePtr)
    }

    /// Return true if a user GUI session owns `/dev/console`.
    public static func isGUILoggedIn(_ consoleUser: String? = nil) -> Bool {
        let user = consoleUser ?? getConsoleUser()
        return !user.isEmpty && user != "root" && user != "_windowserver" && user != "loginwindow"
    }

    /// Check whether Remote Login (`sshd`) is listening on `127.0.0.1:22` via non-blocking POSIX socket.
    public static func isSSHDListening() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(22).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res == 0 {
            return true
        }
        if errno != EINPROGRESS {
            return false
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRc = poll(&pfd, 1, 350)
        guard pollRc > 0 else { return false }

        var sockErr: Int32 = 0
        var errLen = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockErr, &errLen)
        return sockErr == 0
    }

    /// Enumerate all running processes natively via `sysctl(KERN_PROC_ALL)` + `libproc` (`proc_pidpath`, `proc_pid_rusage`).
    public static func listAllProcesses(includeRootRSSFallback: Bool = true) -> [ProcessEntry] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var byteLen = 0
        guard sysctl(&mib, 3, nil, &byteLen, nil, 0) == 0, byteLen > 0 else {
            return []
        }

        let capacity = byteLen / MemoryLayout<kinfo_proc>.stride + 64
        var kprocs = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        var actualBytes = kprocs.count * MemoryLayout<kinfo_proc>.stride
        guard kprocs.withUnsafeMutableBytes({ buf in
            sysctl(&mib, 3, buf.baseAddress, &actualBytes, nil, 0)
        }) == 0 else {
            return []
        }
        let procCount = actualBytes / MemoryLayout<kinfo_proc>.stride

        var rssFallback: [Int32: Double]?
        func getFallbackMap() -> [Int32: Double] {
            if let existing = rssFallback { return existing }
            var map: [Int32: Double] = [:]
            let ps = Shell.runCmd("/bin/ps", ["-axo", "pid,rss"], timeout: 5.0)
            for line in ps.stdout.split(separator: "\n").dropFirst() {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count == 2, let pid = Int32(parts[0]), let rssKB = Double(parts[1]) {
                    map[pid] = rssKB / 1024.0
                }
            }
            rssFallback = map
            return map
        }

        var entries: [ProcessEntry] = []
        entries.reserveCapacity(procCount)
        var pathBuf = [CChar](repeating: 0, count: 4096)

        for i in 0..<procCount {
            let kp = kprocs[i]
            let pid = kp.kp_proc.p_pid
            if pid <= 0 { continue }

            let ppid = kp.kp_eproc.e_ppid
            let uid = kp.kp_eproc.e_ucred.cr_uid

            let pathLen = pathBuf.withUnsafeMutableBufferPointer { buf in
                proc_pidpath(pid, buf.baseAddress, UInt32(buf.count))
            }
            let path = pathLen > 0 ? String(cString: pathBuf) : ""

            let commName: String = withUnsafePointer(to: kp.kp_proc.p_comm) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) { cPtr in
                    String(cString: cPtr)
                }
            }
            let baseName = path.isEmpty ? commName : URL(fileURLWithPath: path).lastPathComponent
            let appName = extractAppBundleName(from: path) ?? baseName

            var footprintMB = 0.0
            var rusage = rusage_info_v4()
            let ruGot = withUnsafeMutableBytes(of: &rusage) { rawPtr -> Int32 in
                guard let base = rawPtr.baseAddress else { return -1 }
                let ruPtr = base.assumingMemoryBound(to: rusage_info_t?.self)
                return proc_pid_rusage(pid, RUSAGE_INFO_V4, ruPtr)
            }
            if ruGot == 0 {
                footprintMB = Double(rusage.ri_phys_footprint) / (1024.0 * 1024.0)
            } else {
                var taskInfo = proc_taskinfo()
                let tiSize = Int32(MemoryLayout<proc_taskinfo>.size)
                let tiGot = withUnsafeMutablePointer(to: &taskInfo) { ptr in
                    proc_pidinfo(pid, PROC_PIDTASKINFO, 0, ptr, tiSize)
                }
                if tiGot == tiSize {
                    footprintMB = Double(taskInfo.pti_resident_size) / (1024.0 * 1024.0)
                } else if includeRootRSSFallback {
                    footprintMB = getFallbackMap()[pid] ?? 0.0
                }
            }

            entries.append(
                ProcessEntry(
                    pid: pid,
                    ppid: ppid,
                    uid: uid,
                    name: baseName,
                    appName: appName,
                    path: path,
                    footprintMB: footprintMB
                )
            )
        }
        return entries
    }

    private static func extractAppBundleName(from path: String) -> String? {
        guard let appRange = path.range(of: #"/([^/]+)\.app/"#, options: .regularExpression) else {
            return nil
        }
        let matched = path[appRange]
        // Strip leading "/" and trailing ".app/"
        return String(matched.dropFirst().dropLast(5))
    }

    /// Return all ancestor PIDs from current process up to PID 1.
    public static func getAncestorPIDs(from processes: [ProcessEntry]) -> Set<Int32> {
        var ppidMap: [Int32: Int32] = [:]
        ppidMap.reserveCapacity(processes.count)
        for p in processes {
            ppidMap[p.pid] = p.ppid
        }
        var ancestors = Set<Int32>()
        var cur = getpid()
        while cur > 1 && !ancestors.contains(cur) {
            ancestors.insert(cur)
            cur = ppidMap[cur] ?? 1
        }
        return ancestors
    }

    /// Return app/process names owning any ancestor PID.
    public static func getAncestorAppNames(
        ancestorPIDs: Set<Int32>,
        from processes: [ProcessEntry]
    ) -> Set<String> {
        var names = Set<String>()
        for p in processes where ancestorPIDs.contains(p.pid) {
            if !p.appName.isEmpty { names.insert(p.appName) }
            if !p.name.isEmpty { names.insert(p.name) }
        }
        return names
    }

    /// Aggregate footprint (MB) and process count per app/process name.
    public static func aggregateMemoryByApp(_ processes: [ProcessEntry]) -> [(name: String, footprintMB: Double, count: Int)] {
        var totals: [String: (Double, Int)] = [:]
        for p in processes {
            let key = p.appName.isEmpty ? p.name : p.appName
            guard !key.isEmpty else { continue }
            let prev = totals[key] ?? (0.0, 0)
            totals[key] = (prev.0 + p.footprintMB, prev.1 + 1)
        }
        return totals
            .map { (name: $0.key, footprintMB: $0.value.0, count: $0.value.1) }
            .sorted { $0.footprintMB > $1.footprintMB }
    }

    /// Discover foreground GUI apps via `lsappinfo list` (never called in headless mode).
    public static func listGUIApps(processes: [ProcessEntry]) -> [GUIApp] {
        let res = Shell.runCmd("/usr/bin/lsappinfo", ["list"], timeout: 10.0)
        guard res.exitCode == 0 else { return [] }

        var appFootprints: [String: Double] = [:]
        var pidFootprints: [Int32: Double] = [:]
        for p in processes {
            let key = p.appName.isEmpty ? p.name : p.appName
            appFootprints[key, default: 0.0] += p.footprintMB
            pidFootprints[p.pid] = p.footprintMB
        }

        var apps: [GUIApp] = []
        var curName: String?
        var curPID: Int32?
        var curIsFG = false

        func flush() {
            guard let name = curName, let pid = curPID, curIsFG else { return }
            var mb = appFootprints[name] ?? 0.0
            if mb == 0.0 {
                mb = pidFootprints[pid] ?? 0.0
            }
            apps.append(GUIApp(name: name, pid: pid, footprintMB: mb))
        }

        for lineSub in res.stdout.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(lineSub)
            if let m = line.range(of: #"^\d+\)\s+"([^"]+)""#, options: .regularExpression) {
                flush()
                let header = String(line[m])
                if let q1 = header.firstIndex(of: "\""), let q2 = header.lastIndex(of: "\""), q1 < q2 {
                    curName = String(header[header.index(after: q1)..<q2])
                } else {
                    curName = nil
                }
                curPID = nil
                curIsFG = false
                continue
            }
            guard curName != nil else { continue }
            if curPID == nil, let pidRange = line.range(of: #"\bpid\s*=\s*(\d+)"#, options: .regularExpression) {
                let sub = String(line[pidRange])
                if let numRange = sub.range(of: #"\d+"#, options: .regularExpression) {
                    curPID = Int32(sub[numRange])
                }
            }
            if line.contains(#"type="Foreground""#) {
                curIsFG = true
            }
        }
        flush()
        return apps
    }

    /// Parse `launchctl list` into `(pid, label)` rows.
    public static func launchctlList() -> [(pid: Int32?, label: String)] {
        let res = Shell.runCmd("/bin/launchctl", ["list"], timeout: 10.0)
        guard res.exitCode == 0 else { return [] }
        var rows: [(pid: Int32?, label: String)] = []
        for line in res.stdout.split(separator: "\n").dropFirst() {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.count >= 3 {
                let pid = Int32(parts[0].trimmingCharacters(in: .whitespaces))
                let label = parts[2].trimmingCharacters(in: .whitespaces)
                rows.append((pid: pid, label: label))
            }
        }
        return rows
    }

    /// Return loaded LaunchAgents in `directory` using native `PropertyListSerialization`.
    public static func listLoadedLaunchAgents(
        in directory: URL,
        scope: String,
        keepPatterns: [String],
        loadedLabels: Set<String>? = nil
    ) -> [LaunchAgentEntry] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        let activeLabels = loadedLabels ?? Set(launchctlList().map(\.label))
        let lowKeep = keepPatterns.map { $0.lowercased() }

        var entries: [LaunchAgentEntry] = []
        for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard url.pathExtension == "plist" else { continue }
            let fileLow = url.lastPathComponent.lowercased()
            if lowKeep.contains(where: { fileLow.contains($0) }) {
                continue
            }
            var label = url.deletingPathExtension().lastPathComponent
            if let data = try? Data(contentsOf: url),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let plistLabel = plist["Label"] as? String,
               !plistLabel.isEmpty
            {
                label = plistLabel
            }
            if activeLabels.contains(label) {
                entries.append(LaunchAgentEntry(scope: scope, label: label, plist: url.path))
            }
        }
        return entries
    }

    /// Return running Apple background agents matching `level`'s target list.
    public static func listRunningAppleAgents(
        level: ModeLevel,
        processes: [ProcessEntry],
        launchctlRows: [(pid: Int32?, label: String)]? = nil
    ) -> [AppleAgentTarget] {
        var targets = Set(Targets.extraHardAppleAgents)
        if level.isSqueezeOrHeadless {
            targets.formUnion(Targets.squeezeExtraAppleAgents)
        }
        let pidFootprint = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0.footprintMB) })
        let rows = launchctlRows ?? launchctlList()
        var running: [AppleAgentTarget] = []
        for row in rows {
            guard let pid = row.pid, targets.contains(row.label) else { continue }
            let mb = pidFootprint[pid] ?? 0.0
            running.append(AppleAgentTarget(label: row.label, pid: pid, footprintMB: mb))
        }
        return running.sorted { $0.footprintMB > $1.footprintMB }
    }

    public static func isFileVaultOn() -> Bool? {
        let res = Shell.runCmd("/usr/bin/fdesetup", ["status"], timeout: 5.0)
        let combined = res.stdout + res.stderr
        if combined.contains("FileVault is On") { return true }
        if combined.contains("FileVault is Off") { return false }
        return nil
    }

    public static func isSleepDisabled() -> Bool {
        let res = Shell.runCmd("/usr/bin/pmset", ["-g"], timeout: 5.0)
        guard res.exitCode == 0 else { return false }
        return res.stdout.range(of: #"(?m)^\s*SleepDisabled\s+1\b"#, options: .regularExpression) != nil
    }

    public static func isTimeMachineAutoBackupEnabled() -> Bool {
        let res = Shell.runCmd(
            "/usr/bin/defaults",
            ["read", "/Library/Preferences/com.apple.TimeMachine", "AutoBackup"],
            timeout: 5.0
        )
        return res.exitCode == 0 && res.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    public static func getFinderQuitMenuItem() -> String? {
        let res = Shell.runCmd(
            "/usr/bin/defaults",
            ["read", "com.apple.finder", "QuitMenuItem"],
            timeout: 5.0
        )
        guard res.exitCode == 0 else { return nil }
        return res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func getWiFiDevice() -> String? {
        let res = Shell.runCmd("/usr/sbin/networksetup", ["-listallhardwareports"], timeout: 5.0)
        guard res.exitCode == 0 else { return nil }
        let lines = res.stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for idx in lines.indices where lines[idx].trimmingCharacters(in: .whitespaces) == "Hardware Port: Wi-Fi" {
            let end = min(idx + 4, lines.count)
            for sub in lines[(idx + 1)..<end] {
                let trimmed = sub.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("Device:") {
                    let dev = trimmed.dropFirst("Device:".count).trimmingCharacters(in: .whitespaces)
                    if !dev.isEmpty { return dev }
                }
            }
        }
        return nil
    }

    public static func getNetworkEndpoints() -> NetworkEndpoints {
        var localHost: String?
        let hn = Shell.runCmd("/usr/sbin/scutil", ["--get", "LocalHostName"], timeout: 3.0)
        let hnTrim = hn.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if hn.exitCode == 0 && !hnTrim.isEmpty {
            localHost = "\(hnTrim).local"
        }

        var lanIP: String?
        for iface in ["en0", "en1"] {
            let ip = Shell.runCmd("/usr/sbin/ipconfig", ["getifaddr", iface], timeout: 3.0)
            let ipTrim = ip.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if ip.exitCode == 0 && !ipTrim.isEmpty {
                lanIP = ipTrim
                break
            }
        }

        var tailscaleIP: String?
        if let tsBin = Shell.which("tailscale") {
            let ts = Shell.runCmd(tsBin, ["ip", "-4"], timeout: 2.0)
            if ts.exitCode == 0,
               let first = ts.stdout.split(separator: "\n").first?.trimmingCharacters(in: .whitespacesAndNewlines),
               first.range(of: #"^\d{1,3}(?:\.\d{1,3}){3}$"#, options: .regularExpression) != nil
            {
                tailscaleIP = first
            }
        }

        return NetworkEndpoints(localHostname: localHost, lanIP: lanIP, tailscaleIP: tailscaleIP)
    }

    public static func detectLLMRuntimes() -> [(name: String, path: String)] {
        let binaries = ["llama-server", "llama-cli", "mlx_lm.server", "mlx_lm.generate", "ollama"]
        return binaries.compactMap { bin in
            guard let path = Shell.which(bin) else { return nil }
            return (name: bin, path: path)
        }
    }

    public static func isDaemonLoaded(label: String) -> Bool {
        Shell.runCmd("/bin/launchctl", ["print", "system/\(label)"], timeout: 5.0).exitCode == 0
    }
}
