import Darwin
import Foundation

/// Captured result from running a subprocess.
public struct CmdResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Subprocess, privilege, `posix_spawn`, and file logging helpers.
public enum Shell {
    /// Run an executable synchronously, capturing stdout and stderr up to `timeout` seconds.
    @discardableResult
    public static func runCmd(
        _ executable: String,
        _ args: [String],
        timeout: TimeInterval = 15.0,
        env: [String: String]? = nil
    ) -> CmdResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        if let env = env {
            proc.environment = env
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let outLock = NSLock()
        let errLock = NSLock()
        var outData = Data()
        var errData = Data()

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty {
                outLock.lock()
                outData.append(chunk)
                outLock.unlock()
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty {
                errLock.lock()
                errData.append(chunk)
                errLock.unlock()
            }
        }

        let sema = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in
            sema.signal()
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return CmdResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        if sema.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            _ = sema.wait(timeout: .now() + 2.0)
        }

        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil

        let remOut = outPipe.fileHandleForReading.readDataToEndOfFile()
        let remErr = errPipe.fileHandleForReading.readDataToEndOfFile()
        outLock.lock()
        outData.append(remOut)
        outLock.unlock()
        errLock.lock()
        errData.append(remErr)
        errLock.unlock()

        let stdoutStr = String(data: outData, encoding: .utf8) ?? ""
        let stderrStr = String(data: errData, encoding: .utf8) ?? ""
        return CmdResult(exitCode: proc.terminationStatus, stdout: stdoutStr, stderr: stderrStr)
    }

    /// Run an executable interactively attached to the current TTY and foreground process group (e.g. `sudo -v`).
    public static func runInteractive(
        _ executable: String,
        _ args: [String],
        cwd: String? = nil,
        env: [String: String]? = nil
    ) -> Int32 {
        fflush(stdout)
        fflush(stderr)

        var fileActions: posix_spawn_file_actions_t?
        var hasFileActions = false
        if let cwd = cwd {
            if posix_spawn_file_actions_init(&fileActions) != 0 {
                return -1
            }
            hasFileActions = true
            if posix_spawn_file_actions_addchdir_np(&fileActions, cwd) != 0 {
                posix_spawn_file_actions_destroy(&fileActions)
                return -1
            }
        }
        defer {
            if hasFileActions {
                posix_spawn_file_actions_destroy(&fileActions)
            }
        }

        let fullArgs = [executable] + args
        var cArgs: [UnsafeMutablePointer<CChar>?] = fullArgs.map { strdup($0) }
        cArgs.append(nil)
        defer { cArgs.forEach { if let p = $0 { free(p) } } }

        let envDict = env ?? ProcessInfo.processInfo.environment
        var cEnv: [UnsafeMutablePointer<CChar>?] = envDict.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer { cEnv.forEach { if let p = $0 { free(p) } } }

        var childPID: pid_t = 0
        let rc: Int32 = cArgs.withUnsafeMutableBufferPointer { argvPtr in
            cEnv.withUnsafeMutableBufferPointer { envpPtr in
                if hasFileActions {
                    return posix_spawn(&childPID, executable, &fileActions, nil, argvPtr.baseAddress, envpPtr.baseAddress)
                }
                return posix_spawn(&childPID, executable, nil, nil, argvPtr.baseAddress, envpPtr.baseAddress)
            }
        }
        guard rc == 0 else {
            return -1
        }

        // Ignore SIGINT in parent while waiting so foreground child restores TTY echo cleanly on Ctrl+C.
        let prevSigInt = signal(SIGINT, SIG_IGN)
        defer { _ = signal(SIGINT, prevSigInt) }

        var status: Int32 = 0
        while waitpid(childPID, &status, 0) == -1 {
            if errno != EINTR {
                return -1
            }
        }

        let wstatus = status & 0x7f
        if wstatus == 0 {
            return (status >> 8) & 0xff
        }
        if wstatus != 0x7f {
            return 128 + wstatus
        }
        return -1
    }

    /// Authenticate sudo upfront if not already running as root.
    public static func ensureSudo() -> Bool {
        if geteuid() == 0 {
            return true
        }
        return runInteractive("/usr/bin/sudo", ["-v"]) == 0
    }

    /// Run a privileged command directly when EUID is root, or via `/usr/bin/sudo` otherwise.
    @discardableResult
    public static func runPrivileged(
        _ executable: String,
        _ args: [String],
        timeout: TimeInterval = 15.0
    ) -> CmdResult {
        if geteuid() == 0 {
            return runCmd(executable, args, timeout: timeout)
        }
        return runCmd("/usr/bin/sudo", ["-n", executable] + args, timeout: timeout)
    }

    /// Spawn a command in a brand-new session (`POSIX_SPAWN_SETSID`) using `posix_spawn`.
    /// Redirects stdout & stderr to `outputLogPath` when provided. Returns child PID (= PGID) or nil.
    public static func spawnInNewSession(
        executable: String,
        args: [String],
        env: [String: String]? = nil,
        outputLogPath: String? = nil
    ) -> pid_t? {
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        if let outPath = outputLogPath {
            posix_spawn_file_actions_addopen(
                &fileActions,
                STDOUT_FILENO,
                outPath,
                O_WRONLY | O_CREAT | O_TRUNC,
                0o644
            )
            posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO)
        }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

        let fullArgs = [executable] + args
        var cArgs: [UnsafeMutablePointer<CChar>?] = fullArgs.map { strdup($0) }
        cArgs.append(nil)
        defer { cArgs.forEach { if let p = $0 { free(p) } } }

        let envDict = env ?? ProcessInfo.processInfo.environment
        var cEnv: [UnsafeMutablePointer<CChar>?] = envDict.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer { cEnv.forEach { if let p = $0 { free(p) } } }

        var childPID: pid_t = 0
        let rc = cArgs.withUnsafeMutableBufferPointer { argvPtr in
            cEnv.withUnsafeMutableBufferPointer { envpPtr in
                posix_spawn(&childPID, executable, &fileActions, &attr, argvPtr.baseAddress, envpPtr.baseAddress)
            }
        }
        return rc == 0 ? childPID : nil
    }

    /// Chown `path` to `(uid, gid)` when running as root.
    public static func chownIfRoot(_ path: URL, uid: uid_t, gid: gid_t) {
        guard geteuid() == 0, FileManager.default.fileExists(atPath: path.path) else { return }
        _ = Darwin.chown(path.path, uid, gid)
    }

    /// Resolve an executable name on PATH (checking Homebrew + standard locations).
    public static func which(_ name: String) -> String? {
        let current = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let combined = buildCleanUserPath(current)
        let fm = FileManager.default
        for dir in combined.split(separator: ":") {
            let candidate = "\(dir)/\(name)"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Deduplicate PATH and ensure Homebrew and system binary directories are included.
    public static func buildCleanUserPath(_ currentPath: String) -> String {
        let required = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
        var seen = Set<String>()
        var ordered: [String] = []
        for raw in currentPath.split(separator: ":").map(String.init) + required {
            let entry = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !entry.isEmpty && !seen.contains(entry) {
                seen.insert(entry)
                ordered.append(entry)
            }
        }
        return ordered.joined(separator: ":")
    }
}

/// Lightweight append-only timestamped file logger.
public final class FileLogger {
    public let url: URL
    private let handle: FileHandle?
    private let lock = NSLock()
    private let formatter: DateFormatter

    public init(url: URL) {
        self.url = url
        self.formatter = DateFormatter()
        self.formatter.dateFormat = "yyyy-MM-dd HH:mm:ss,SSS"
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        self.handle = try? FileHandle(forWritingTo: url)
        _ = try? self.handle?.seekToEnd()
    }

    deinit {
        try? handle?.close()
    }

    public func info(_ message: String) {
        write(level: "INFO", message: message)
    }

    public func warning(_ message: String) {
        write(level: "WARNING", message: message)
    }

    public func error(_ message: String) {
        write(level: "ERROR", message: message)
    }

    private func write(level: String, message: String) {
        lock.lock()
        defer { lock.unlock() }
        let ts = formatter.string(from: Date())
        let line = "\(ts) [\(level)] \(message)\n"
        if let data = line.data(using: .utf8) {
            try? handle?.write(contentsOf: data)
        }
    }
}
