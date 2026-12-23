import CFNetwork
import Darwin
import Foundation

enum OfficialUsageCommand {
    enum Failure: LocalizedError {
        case unsupportedCLI
        case authRequired
        case networkError
        case timedOut
        case memoryLimit
        case largeReport
        case unavailable(exitCode: Int32?, detail: String?)

        var isAuthError: Bool {
            if case .authRequired = self { return true }
            return false
        }

        var logTag: String {
            switch self {
            case .unsupportedCLI: return "unsupported_cli"
            case .authRequired: return "auth_required"
            case .networkError: return "network_error"
            case .timedOut: return "timed_out"
            case .memoryLimit: return "memory_limit"
            case .largeReport: return "large_report"
            case .unavailable(let code, let detail):
                let codeText = code.map(String.init) ?? "none"
                let suffix = detail.map { ":\($0)" } ?? ""
                return "unavailable(exit=\(codeText)\(suffix))"
            }
        }

        var errorDescription: String? {
            switch self {
            case .unsupportedCLI:
                return "未找到支持 /usage 的官方 Antigravity CLI（需要 1.1.11 或更高版本）。"
            case .authRequired:
                return "官方 CLI 登录已失效，请在终端运行 agy 重新登录，之后点击「立即刷新」。"
            case .networkError:
                return "暂时无法连接 Google 服务，请检查网络或代理，恢复后将自动刷新。"
            case .timedOut:
                return "官方 CLI 读取额度超时，稍后将自动重试。"
            case .memoryLimit:
                return "本次官方 CLI 查询达到内存上限，已自动停止。"
            case .largeReport:
                return "官方 CLI 返回的额度报告过大。"
            case .unavailable:
                return "官方 CLI 暂时无法提供额度，稍后将自动重试。"
            }
        }
    }

    private struct Installation: Decodable {
        let version: String
        let size: Int64
        let ino: UInt64
    }

    private struct BinaryFingerprint: Equatable {
        let path: String
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private static let cacheLock = NSLock()
    private static var cachedFingerprint: BinaryFingerprint?
    private static var cachedVersion: String?

    static func locateCLI() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".gemini/bin/agy"),
            URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
            URL(fileURLWithPath: "/usr/local/bin/agy")
        ]
        for candidate in candidates {
            var info = stat()
            if stat(candidate.path, &info) == 0,
               (info.st_mode & S_IFMT) == S_IFREG,
               access(candidate.path, X_OK) == 0 {
                return candidate
            }
        }
        return nil
    }

    static func resolvedVersion(for cli: URL) -> String? {
        var info = stat()
        guard stat(cli.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let fingerprint = BinaryFingerprint(
            path: cli.path,
            dev: info.st_dev,
            ino: info.st_ino,
            size: info.st_size,
            mtimeSec: info.st_mtimespec.tv_sec,
            mtimeNsec: info.st_mtimespec.tv_nsec
        )

        cacheLock.lock()
        if cachedFingerprint == fingerprint, let version = cachedVersion {
            cacheLock.unlock()
            return version
        }
        cacheLock.unlock()

        // Fast path: sibling agy.version.json matches current binary inode and size.
        let metadata = cli.deletingLastPathComponent().appendingPathComponent("agy.version.json")
        if let data = try? Data(contentsOf: metadata),
           let installed = try? JSONDecoder().decode(Installation.self, from: data),
           installed.size == info.st_size, installed.ino == info.st_ino,
           !installed.version.isEmpty {
            storeCachedVersion(installed.version, for: fingerprint)
            return installed.version
        }

        // Fallback path: query `agy --version` directly so CLI auto-updates never break checks.
        if let probed = probeVersion(cli: cli) {
            storeCachedVersion(probed, for: fingerprint)
            return probed
        }
        return nil
    }

    private static func storeCachedVersion(_ version: String, for fingerprint: BinaryFingerprint) {
        cacheLock.lock()
        cachedFingerprint = fingerprint
        cachedVersion = version
        cacheLock.unlock()
    }

    private static func probeVersion(cli: URL) -> String? {
        let directory = FileManager.default.temporaryDirectory
        guard let result = try? runProcess(
            executable: cli,
            arguments: ["--version"],
            directory: directory,
            timeout: 5,
            memoryLimit: 512 * 1024 * 1024,
            maxOutputBytes: 4096
        ), result.exitCode == 0 else { return nil }
        guard let text = String(data: result.stdout, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if parseSemver(trimmed) != nil {
                return trimmed
            }
            for token in trimmed.split(whereSeparator: \.isWhitespace) {
                let candidate = String(token)
                if parseSemver(candidate) != nil {
                    return candidate
                }
            }
        }
        return nil
    }

    static func run() throws -> Data {
        guard let cli = locateCLI(),
              let version = resolvedVersion(for: cli),
              supportsUsage(version) else {
            throw Failure.unsupportedCLI
        }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let directory = home.appendingPathComponent("Library/Caches/io.github.kmasterii.GeminiQuotaBar/usage-workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try capture(cli: cli, directory: directory)
    }

    // Earlier versions can interpret a slash command in print mode as a model prompt.
    static func supportsUsage(_ version: String) -> Bool {
        guard let semver = parseSemver(version) else { return false }
        return semver >= (1, 1, 11)
    }

    private static func parseSemver(_ raw: String) -> (UInt, UInt, UInt)? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        if let idx = text.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            text = String(text[..<idx])
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              let major = UInt(parts[0]),
              let minor = UInt(parts[1]) else { return nil }
        let patch: UInt
        if parts.count == 3 {
            guard let parsed = UInt(parts[2]) else { return nil }
            patch = parsed
        } else {
            patch = 0
        }
        return (major, minor, patch)
    }

    static func capture(cli: URL, directory: URL, timeout: TimeInterval = 45,
                        memoryLimit: UInt64 = 768 * 1024 * 1024) throws -> Data {
        let result = try runProcess(
            executable: cli,
            arguments: ["--log-file", "/dev/null", "--print", "/usage", "--output-format", "json", "--print-timeout", "35s"],
            directory: directory,
            timeout: timeout,
            memoryLimit: memoryLimit,
            maxOutputBytes: 524_288
        )
        if result.exitCode == 0 && !result.stdout.isEmpty {
            return result.stdout
        }

        let jsonError = OfficialUsageReport.extractError(from: result.stdout)
        let stderrText = String(data: result.stderr, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let combined = [jsonError, stderrText].compactMap { $0 }.joined(separator: " ").lowercased()

        if isAuthFailure(combined) {
            throw Failure.authRequired
        }
        if isTimeoutFailure(combined) {
            throw Failure.timedOut
        }
        if isNetworkFailure(combined) {
            throw Failure.networkError
        }

        let detail = sanitizeDiagnostic(jsonError ?? stderrText)
        throw Failure.unavailable(exitCode: result.exitCode, detail: detail)
    }

    static func diagnosticInfo() -> String {
        guard let cli = locateCLI() else { return "cli=missing" }
        let version = resolvedVersion(for: cli) ?? "unknown"
        let supported = supportsUsage(version)
        return "cli=\(cli.path) version=\(version) supported=\(supported)"
    }

    private static func isAuthFailure(_ text: String) -> Bool {
        let markers = [
            "authentication required", "not authenticated", "unauthenticated",
            "unauthorized", "login required", "re-authenticate", "please sign in",
            "invalid_grant", "token expired", "credentials"
        ]
        return markers.contains { text.contains($0) }
    }

    private static func isTimeoutFailure(_ text: String) -> Bool {
        let markers = ["deadline exceeded", "timed out", "timeout", "context deadline"]
        return markers.contains { text.contains($0) }
    }

    private static func isNetworkFailure(_ text: String) -> Bool {
        let markers = [
            "connection refused", "no such host", "network is unreachable",
            "temporary failure in name resolution", "dial tcp", "eof",
            "proxyconnect", "tls handshake", "connection reset", "broken pipe",
            "could not resolve", "failed to connect", "unavailable"
        ]
        return markers.contains { text.contains($0) }
    }

    private static func sanitizeDiagnostic(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let singleLine = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return nil }
        // Strip anything looking like an email or bearer token before logging.
        if singleLine.contains("@") || singleLine.lowercased().contains("bearer ") {
            return "redacted"
        }
        return String(singleLine.prefix(120))
    }

    private struct ProcessOutput {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

    private static func runProcess(
        executable: URL,
        arguments: [String],
        directory: URL,
        timeout: TimeInterval,
        memoryLimit: UInt64,
        maxOutputBytes: Int,
        maxStderrBytes: Int = 16_384
    ) throws -> ProcessOutput {
        let child = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        child.executableURL = executable
        child.arguments = arguments
        child.currentDirectoryURL = directory
        child.environment = environment()
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = outPipe
        child.standardError = errPipe

        let outFD = outPipe.fileHandleForReading.fileDescriptor
        let errFD = errPipe.fileHandleForReading.fileDescriptor
        for fd in [outFD, errFD] {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw Failure.unavailable(exitCode: nil, detail: "pipe_fcntl")
            }
        }

        do {
            try child.run()
        } catch {
            throw Failure.unavailable(exitCode: nil, detail: "spawn_failed")
        }

        // Close parent's write ends so EOF is delivered as soon as the child exits.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        var terminated = false
        defer {
            if !terminated {
                terminate(child)
            }
        }

        var stdout = Data()
        var stderr = Data()
        var outOpen = true
        var errOpen = true
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout

        while outOpen || errOpen {
            let now = ProcessInfo.processInfo.systemUptime
            if now >= deadline {
                throw Failure.timedOut
            }
            if child.isRunning && footprint(of: child.processIdentifier) > memoryLimit {
                throw Failure.memoryLimit
            }

            var fds: [pollfd] = []
            if outOpen { fds.append(pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)) }
            if errOpen { fds.append(pollfd(fd: errFD, events: Int16(POLLIN), revents: 0)) }

            let remainingMs = max(10, min(200, Int32((deadline - now) * 1000)))
            let ready = fds.withUnsafeMutableBufferPointer { ptr -> Int32 in
                guard let base = ptr.baseAddress else { return 0 }
                return poll(base, nfds_t(ptr.count), remainingMs)
            }
            if ready < 0 {
                if errno == EINTR { continue }
                throw Failure.unavailable(exitCode: nil, detail: "poll_error")
            }

            if outOpen {
                while true {
                    let n = Darwin.read(outFD, &buffer, buffer.count)
                    if n > 0 {
                        guard stdout.count + n <= maxOutputBytes else { throw Failure.largeReport }
                        stdout.append(buffer, count: n)
                        continue
                    }
                    if n == 0 {
                        outOpen = false
                        break
                    }
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    outOpen = false
                    break
                }
            }

            if errOpen {
                while true {
                    let n = Darwin.read(errFD, &buffer, buffer.count)
                    if n > 0 {
                        let room = max(0, maxStderrBytes - stderr.count)
                        if room > 0 {
                            stderr.append(buffer, count: min(n, room))
                        }
                        continue
                    }
                    if n == 0 {
                        errOpen = false
                        break
                    }
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    errOpen = false
                    break
                }
            }
        }

        // Wait for process exit cleanly before reading terminationStatus.
        let waitDeadline = ProcessInfo.processInfo.systemUptime + 2.0
        while child.isRunning && ProcessInfo.processInfo.systemUptime < waitDeadline {
            usleep(25_000)
        }
        if child.isRunning {
            terminate(child)
        } else {
            child.waitUntilExit()
        }
        terminated = true
        return ProcessOutput(exitCode: child.terminationStatus, stdout: stdout, stderr: stderr)
    }

    private static func terminate(_ child: Process) {
        if child.isRunning {
            kill(child.processIdentifier, SIGTERM)
            let grace = ProcessInfo.processInfo.systemUptime + 0.5
            while child.isRunning && ProcessInfo.processInfo.systemUptime < grace {
                usleep(25_000)
            }
            if child.isRunning {
                kill(child.processIdentifier, SIGKILL)
            }
        }
        child.waitUntilExit()
    }

    private static func footprint(of pid: pid_t) -> UInt64 {
        var usage = rusage_info_v0()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
            }
        }
        return status == 0 ? usage.ri_phys_footprint : 0
    }

    private static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["BROWSER"] = "/usr/bin/false"
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return env }

        for scheme in ["HTTP", "HTTPS"] {
            let upper = scheme + "_PROXY"
            let lower = upper.lowercased()
            guard env[upper] == nil, env[lower] == nil,
                  settings[scheme + "Enable"] as? Int == 1,
                  let host = settings[scheme + "Proxy"] as? String, !host.isEmpty,
                  let port = settings[scheme + "Port"] as? Int, (1...65535).contains(port) else { continue }
            var proxy = URLComponents()
            proxy.scheme = "http"
            proxy.host = host
            proxy.port = port
            if let value = proxy.string {
                env[upper] = value
                env[lower] = value
            }
        }

        if env["ALL_PROXY"] == nil, env["all_proxy"] == nil,
           settings["SOCKSEnable"] as? Int == 1,
           let host = settings["SOCKSProxy"] as? String, !host.isEmpty,
           let port = settings["SOCKSPort"] as? Int, (1...65535).contains(port) {
            var proxy = URLComponents()
            proxy.scheme = "socks5"
            proxy.host = host
            proxy.port = port
            if let value = proxy.string {
                env["ALL_PROXY"] = value
                env["all_proxy"] = value
            }
        }

        if env["NO_PROXY"] == nil, env["no_proxy"] == nil {
            let rawExceptions = settings["ExceptionsList"] as? [String] ?? []
            var entries: [String] = []
            var seen = Set<String>()
            for item in rawExceptions.flatMap({ $0.split(separator: ",").map(String.init) }) + ["127.0.0.1", "localhost", "::1"] {
                let cleaned = item.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty, seen.insert(cleaned).inserted else { continue }
                entries.append(cleaned)
            }
            let joined = entries.joined(separator: ",")
            env["NO_PROXY"] = joined
            env["no_proxy"] = joined
        }
        return env
    }
}
