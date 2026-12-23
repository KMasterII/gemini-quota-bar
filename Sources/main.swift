import AppKit
import Network
import OSLog

private let feedChanged = Notification.Name("io.github.kmasterii.GeminiQuotaBar.officialQuotaUpdated")
private let screenLockedNotification = Notification.Name("com.apple.screenIsLocked")
private let screenUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")
private let feed = OfficialQuotaFeed()

@MainActor
private final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: "io.github.kmasterii.GeminiQuotaBar", category: "refresh")
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "io.github.kmasterii.GeminiQuotaBar.network")

    private var menu: MenuController?
    private var timer: Timer?
    private var displayTimer: Timer?
    private var fetching = false
    private var latest = QuotaSnapshot()

    private var consecutiveFailures = 0
    private var authPaused = false
    private var asleep = false
    private var screenLocked = false
    private var networkAvailable = true
    private var pendingConfirmUsed = false

    private static let baseInterval: TimeInterval = 120
    private static let maxBackoffInterval: TimeInterval = 900

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.disableRelaunchOnLogin()
        menu = MenuController(onRefresh: { [weak self] in self?.manualRefresh() })

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            self, selector: #selector(feedDidChange), name: feedChanged, object: nil,
            suspensionBehavior: .coalesce
        )
        dnc.addObserver(
            self, selector: #selector(screenDidLock), name: screenLockedNotification, object: nil,
            suspensionBehavior: .coalesce
        )
        dnc.addObserver(
            self, selector: #selector(screenDidUnlock), name: screenUnlockedNotification, object: nil,
            suspensionBehavior: .coalesce
        )

        let wnc = NSWorkspace.shared.notificationCenter
        wnc.addObserver(
            self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil
        )
        wnc.addObserver(
            self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil
        )

        startNetworkMonitor()
        startDisplayTimer()

        readLocal()
        log.notice("GeminiQuotaBar started (\(OfficialUsageCommand.diagnosticInfo(), privacy: .public))")
        refresh(manual: false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        displayTimer?.invalidate()
        pathMonitor.cancel()
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            DispatchQueue.main.async {
                self?.handleNetworkChange(online: online)
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    private func handleNetworkChange(online: Bool) {
        let wasOnline = networkAvailable
        networkAvailable = online
        if !online {
            log.notice("Network became offline; pausing background refresh")
            timer?.invalidate()
            timer = nil
            if latest.updatedAt != nil {
                latest.isCached = true
            }
            latest.note = "当前处于离线状态，恢复联网后将自动刷新。"
            menu?.update(latest, fetching: fetching)
            return
        }
        if !wasOnline && online {
            log.notice("Network restored; scheduling refresh after settle delay")
            consecutiveFailures = 0
            if !asleep && !screenLocked && !authPaused {
                scheduleRefresh(in: 3)
            }
        }
    }

    private func startDisplayTimer() {
        let tick = Timer(timeInterval: 60, target: self, selector: #selector(displayTick), userInfo: nil, repeats: true)
        tick.tolerance = 5
        RunLoop.main.add(tick, forMode: .common)
        displayTimer = tick
    }

    @objc private func displayTick() {
        menu?.refreshDisplay()
    }

    @objc private func feedDidChange(_ notification: Notification) {
        authPaused = false
        consecutiveFailures = 0
        pendingConfirmUsed = false
        readLocal()
        if !asleep && !screenLocked && networkAvailable {
            scheduleRefresh(in: nextNormalInterval())
        }
    }

    @objc private func systemWillSleep(_ notification: Notification) {
        asleep = true
        timer?.invalidate()
        timer = nil
        log.notice("System going to sleep; paused refresh timer")
    }

    @objc private func systemDidWake(_ notification: Notification) {
        asleep = false
        consecutiveFailures = 0
        log.notice("System woke up; scheduling refresh after settle delay")
        if !screenLocked && !authPaused && networkAvailable {
            scheduleRefresh(in: 4)
        }
    }

    @objc private func screenDidLock(_ notification: Notification) {
        screenLocked = true
        timer?.invalidate()
        timer = nil
        log.notice("Screen locked; paused background refresh")
    }

    @objc private func screenDidUnlock(_ notification: Notification) {
        screenLocked = false
        consecutiveFailures = 0
        log.notice("Screen unlocked; scheduling refresh after settle delay")
        if !asleep && !authPaused && networkAvailable {
            scheduleRefresh(in: 2)
        }
    }

    private func readLocal() {
        do {
            latest = try feed.read() ?? QuotaSnapshot()
        } catch {
            latest.isCached = latest.updatedAt != nil
            latest.note = "暂时无法读取本机额度快照。"
        }
        menu?.update(latest, fetching: fetching)
    }

    private func manualRefresh() {
        authPaused = false
        consecutiveFailures = 0
        refresh(manual: true)
    }

    @objc private func scheduledRefreshFired() {
        refresh(manual: false)
    }

    private func refresh(manual: Bool) {
        guard !fetching else { return }
        if !manual {
            guard !asleep, !screenLocked, !authPaused else { return }
            if !networkAvailable {
                latest.isCached = latest.updatedAt != nil
                latest.note = "当前处于离线状态，恢复联网后将自动刷新。"
                menu?.update(latest, fetching: false)
                return
            }
        }

        fetching = true
        timer?.invalidate()
        timer = nil
        menu?.update(latest, fetching: true)

        DispatchQueue.global(qos: .utility).async {
            let started = Date()
            let result: Result<OfficialQuotaFeed.SaveOutcome, Error> = Result {
                let data = try OfficialUsageCommand.run()
                let snapshot = try OfficialUsageReport.parse(data, asOf: started)
                return try feed.saveUsage(snapshot)
            }
            DispatchQueue.main.async { [weak self] in
                self?.finishRefresh(result: result, started: started, manual: manual)
            }
        }
    }

    private func finishRefresh(result: Result<OfficialQuotaFeed.SaveOutcome, Error>, started: Date, manual: Bool) {
        fetching = false
        readLocal()

        switch result {
        case .success(let outcome):
            consecutiveFailures = 0
            authPaused = false
            switch outcome {
            case .saved:
                pendingConfirmUsed = false
                log.notice("Official CLI /usage refresh completed")
                scheduleNextIfActive(started: started, interval: nextNormalInterval())
            case .switchedCycle:
                pendingConfirmUsed = false
                log.notice("Official CLI /usage confirmed new quota cycle and switched")
                scheduleNextIfActive(started: started, interval: nextNormalInterval())
            case .pendingCycleConfirmation:
                latest.isCached = latest.updatedAt != nil
                latest.note = "检测到新的额度周期，正在自动二次核对同步…"
                menu?.update(latest, fetching: false)
                if !pendingConfirmUsed {
                    pendingConfirmUsed = true
                    log.notice("New quota cycle detected; scheduling one-shot confirmation check in 15s")
                    scheduleNextIfActive(started: started, interval: 15)
                } else {
                    pendingConfirmUsed = false
                    log.notice("New quota cycle pending; waiting for next regular cycle")
                    scheduleNextIfActive(started: started, interval: nextNormalInterval())
                }
            case .ignoredStale:
                pendingConfirmUsed = false
                log.notice("Ignored older /usage snapshot")
                scheduleNextIfActive(started: started, interval: nextNormalInterval())
            }

        case .failure(let error):
            pendingConfirmUsed = false
            consecutiveFailures += 1
            latest.isCached = latest.updatedAt != nil
            latest.note = (error as? LocalizedError)?.errorDescription ?? "本次官方额度查询失败，稍后将自动重试。"
            menu?.update(latest, fetching: false)

            if let cmdError = error as? OfficialUsageCommand.Failure {
                log.notice("Official CLI /usage failed: \(cmdError.logTag, privacy: .public) failures=\(self.consecutiveFailures, privacy: .public)")
                if cmdError.isAuthError {
                    authPaused = true
                    log.notice("Pausing background refresh until CLI is re-authenticated")
                    return
                }
            } else {
                log.notice("Official CLI /usage failed: \(String(describing: type(of: error)), privacy: .public) failures=\(self.consecutiveFailures, privacy: .public)")
            }

            let backoff = backoffInterval(failures: consecutiveFailures)
            scheduleNextIfActive(started: started, interval: backoff)
        }
    }

    private func nextNormalInterval() -> TimeInterval {
        Self.baseInterval + Double.random(in: -5...5)
    }

    private func backoffInterval(failures: Int) -> TimeInterval {
        guard failures > 1 else { return nextNormalInterval() }
        let multiplier = pow(2.0, Double(min(failures - 1, 4)))
        let base = min(Self.maxBackoffInterval, Self.baseInterval * multiplier)
        return base + Double.random(in: -5...5)
    }

    private func scheduleNextIfActive(started: Date, interval: TimeInterval) {
        guard !asleep, !screenLocked, !authPaused, networkAvailable else { return }
        let elapsed = Date().timeIntervalSince(started)
        scheduleRefresh(in: max(5, interval - elapsed))
    }

    private func scheduleRefresh(in delay: TimeInterval) {
        timer?.invalidate()
        let next = Timer(
            timeInterval: max(1, delay),
            target: self,
            selector: #selector(scheduledRefreshFired),
            userInfo: nil,
            repeats: false
        )
        next.tolerance = min(5, max(1, delay * 0.05))
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        manualRefresh()
        return false
    }
}

// Invoked by the official interactive CLI. Read only stdin; never start a menu or a CLI session.
private func receiveStatusLine() throws {
    let receivedAt = Date()
    let limit = 1_048_576
    var input = Data()
    while input.count <= limit {
        guard let chunk = try FileHandle.standardInput.read(upToCount: min(65536, limit + 1 - input.count)),
              !chunk.isEmpty else { break }
        input.append(chunk)
    }
    guard input.count <= limit, try feed.receive(input, receivedAt: receivedAt) else { return }
    DistributedNotificationCenter.default().postNotificationName(
        feedChanged, object: nil, userInfo: nil, deliverImmediately: true
    )
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--statusline"] {
    do {
        try receiveStatusLine()
    } catch {
        FileHandle.standardError.write(Data("未能保存本次本地额度快照。\n".utf8))
        exit(1)
    }
    exit(0)
}
if arguments == ["--check"] {
    do {
        guard let snapshot = try feed.read() else {
            FileHandle.standardError.write(Data("等待首次官方额度报告。\n".utf8))
            exit(2)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(snapshot))
        print()
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("暂时无法读取本机的 CLI 额度快照。\n".utf8))
        exit(1)
    }
}
if arguments == ["--diagnose"] {
    print(OfficialUsageCommand.diagnosticInfo())
    if let snapshot = try? feed.read() {
        let iso = ISO8601DateFormatter()
        let updated = snapshot.updatedAt.map { iso.string(from: $0) } ?? "none"
        let fiveH = snapshot.fiveHour?.remaining.map { String(format: "%.4f", $0) } ?? "nil"
        let weekly = snapshot.weekly?.remaining.map { String(format: "%.4f", $0) } ?? "nil"
        print("snapshot updatedAt=\(updated) fiveHour=\(fiveH) weekly=\(weekly)")
    } else {
        print("snapshot=none")
    }
    exit(0)
}
if !arguments.isEmpty && !arguments.allSatisfy({ $0.hasPrefix("-psn_") }) { exit(64) }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = ApplicationDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
