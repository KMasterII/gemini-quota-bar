import CryptoKit
import Darwin
import Foundation

/// Persists quota snapshots received from the official Antigravity CLI
/// (either via interactive statusLine or built-in headless /usage).
struct OfficialQuotaFeed {
    static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/GeminiQuotaBar", isDirectory: true)

    /// Tolerance for minor server clock/rounding drift within the same quota window.
    static let resetTolerance: TimeInterval = 120
    /// Maximum age of a pending cycle confirmation before it expires.
    static let pendingCycleTTL: TimeInterval = 1800
    /// Maximum age of a pending account switch confirmation from statusLine.
    static let pendingAccountTTL: TimeInterval = 600

    private let directory: URL
    private var file: URL { directory.appendingPathComponent("official-quota.json") }

    init(directory: URL = Self.defaultDirectory) {
        self.directory = directory
    }

    enum SaveOutcome: Equatable {
        case saved
        case switchedCycle
        case pendingCycleConfirmation
        case ignoredStale
    }

    private struct PendingCycle: Codable, Equatable {
        let weeklyReset: Date?
        let fiveHourReset: Date?
        let firstSeenAt: Date
    }

    private struct PendingAccount: Codable, Equatable {
        let digest: String
        let firstSeenAt: Date
    }

    private struct Saved: Codable {
        let accountDigest: String?
        let snapshot: QuotaSnapshot
        let pendingCycle: PendingCycle?
        let pendingAccount: PendingAccount?
    }

    private struct Report: Decodable {
        let product: String?
        let email: String?
        let quota: [String: Bucket]?
    }

    private struct Bucket: Decodable {
        let disabled: Bool?
        let remaining_fraction: Double?
        let remaining_amount: Double?
        let reset_time: String?
        let reset_in_seconds: Int?
    }

    func read() throws -> QuotaSnapshot? {
        try saved()?.snapshot
    }

    private func saved() throws -> Saved? {
        do {
            let data = try Data(contentsOf: file)
            return try JSONDecoder().decode(Saved.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    @discardableResult
    func receive(_ data: Data, receivedAt: Date = Date()) throws -> Bool {
        guard data.count <= 1_048_576 else { return false }
        let report = try JSONDecoder().decode(Report.self, from: data)
        guard report.product == nil || report.product == "antigravity",
              let account = report.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !account.isEmpty, let buckets = report.quota, !buckets.isEmpty else { return false }
        let iso = ISO8601DateFormatter()
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var snapshot = QuotaSnapshot(source: .officialCLI, updatedAt: receivedAt)
        for id in buckets.keys.sorted() {
            guard let bucket = buckets[id], bucket.disabled != true else { continue }
            let rawFraction = bucket.remaining_fraction ?? bucket.remaining_amount
            guard let fraction = rawFraction, fraction.isFinite, (0...1).contains(fraction) else { continue }
            let parsedAbsolute = bucket.reset_time.flatMap { iso.date(from: $0) ?? precise.date(from: $0) }
            let absolute = parsedAbsolute.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
            let reset = absolute ?? bucket.reset_in_seconds.flatMap { $0 > 0 ? receivedAt.addingTimeInterval(Double($0)) : nil }
            let window = QuotaWindow(remaining: fraction, resetsAt: reset)
            switch id {
            case "gemini-5h": snapshot.fiveHour = window
            case "gemini-weekly": snapshot.weekly = window
            default:
                guard let label = Self.modelLabel(id) else { continue }
                snapshot.models.append(ModelQuota(name: label, quota: window))
            }
        }
        guard snapshot.fiveHour != nil || snapshot.weekly != nil || !snapshot.models.isEmpty else { return false }
        let digest = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()

        let outcome = try save(snapshot, digest: digest)
        return outcome == .saved || outcome == .switchedCycle
    }

    @discardableResult
    func saveUsage(_ snapshot: QuotaSnapshot) throws -> SaveOutcome {
        try save(snapshot, digest: nil)
    }

    private func save(_ snapshot: QuotaSnapshot, digest: String?) throws -> SaveOutcome {
        // Separate CLI sessions may call the hook concurrently. Lock the stable
        // directory inode across the read/compare/replace; readers see whole snapshots.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        let previous = try saved()
        let observed = snapshot.updatedAt ?? Date()

        if let previous {
            if (previous.snapshot.updatedAt ?? .distantPast) > observed {
                return .ignoredStale
            }

            if let digest {
                // StatusLine carries the active CLI email digest. Allow switching accounts
                // after two consecutive consistent observations instead of permanently locking out.
                if let bound = previous.accountDigest, bound != digest {
                    if let pending = previous.pendingAccount,
                       pending.digest == digest,
                       observed.timeIntervalSince(pending.firstSeenAt) <= Self.pendingAccountTTL {
                        try write(Saved(accountDigest: digest, snapshot: snapshot, pendingCycle: nil, pendingAccount: nil))
                        return .switchedCycle
                    }
                    let nextPending = PendingAccount(digest: digest, firstSeenAt: observed)
                    try write(Saved(
                        accountDigest: previous.accountDigest,
                        snapshot: previous.snapshot,
                        pendingCycle: previous.pendingCycle,
                        pendingAccount: nextPending
                    ))
                    return .pendingCycleConfirmation
                }
                try write(Saved(accountDigest: digest, snapshot: snapshot, pendingCycle: nil, pendingAccount: nil))
                return .saved
            }

            // /usage does not include an email. Guard against a single transient pool flip,
            // but automatically switch once two consecutive official reports agree on the new cycle.
            if hasConflictingActiveWindow(previous: previous.snapshot, incoming: snapshot, asOf: observed) {
                let candidate = PendingCycle(
                    weeklyReset: snapshot.weekly?.resetsAt,
                    fiveHourReset: snapshot.fiveHour?.resetsAt,
                    firstSeenAt: observed
                )
                if let pending = previous.pendingCycle,
                   observed.timeIntervalSince(pending.firstSeenAt) <= Self.pendingCycleTTL,
                   cyclesMatch(pending, candidate) {
                    try write(Saved(accountDigest: nil, snapshot: snapshot, pendingCycle: nil, pendingAccount: nil))
                    return .switchedCycle
                }
                try write(Saved(
                    accountDigest: previous.accountDigest,
                    snapshot: previous.snapshot,
                    pendingCycle: candidate,
                    pendingAccount: previous.pendingAccount
                ))
                return .pendingCycleConfirmation
            }
        }

        try write(Saved(
            accountDigest: digest ?? previous?.accountDigest,
            snapshot: snapshot,
            pendingCycle: nil,
            pendingAccount: nil
        ))
        return .saved
    }

    private func write(_ state: Saved) throws {
        let serialized = try JSONEncoder().encode(state)
        try serialized.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func hasConflictingActiveWindow(previous: QuotaSnapshot, incoming: QuotaSnapshot, asOf: Date) -> Bool {
        for (old, new) in [(previous.weekly, incoming.weekly), (previous.fiveHour, incoming.fiveHour)] {
            guard let reset = old?.resetsAt,
                  reset > asOf.addingTimeInterval(Self.resetTolerance),
                  let remaining = old?.remaining, remaining < 1 else { continue }
            guard let next = new?.resetsAt,
                  abs(next.timeIntervalSince(reset)) <= Self.resetTolerance else {
                return true
            }
        }
        return false
    }

    private func cyclesMatch(_ lhs: PendingCycle, _ rhs: PendingCycle) -> Bool {
        datesClose(lhs.weeklyReset, rhs.weeklyReset) && datesClose(lhs.fiveHourReset, rhs.fiveHourReset)
    }

    private func datesClose(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?): return abs(x.timeIntervalSince(y)) <= Self.resetTolerance
        default: return false
        }
    }

    private static func modelLabel(_ id: String) -> String? {
        // Only render quota bucket identifiers with model and window components.
        guard id.utf8.count <= 96, id.utf8.allSatisfy({
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45
        }), let split = id.lastIndex(of: "-"), split != id.startIndex else { return nil }
        let period: String
        switch id[id.index(after: split)...] {
        case "weekly": period = "每周"
        case "5h": period = "五小时"
        default: return nil
        }
        let family = id[..<split]
        let name = family == "3p" ? "Claude and GPT models" : family.replacingOccurrences(of: "-", with: " ").capitalized
        return "\(name) · \(period)"
    }
}
