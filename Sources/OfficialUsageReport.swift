import Foundation

/// The JSON envelope returned by the official CLI for its built-in /usage command.
enum OfficialUsageReport {
    enum ReportError: LocalizedError {
        case invalidReport
        case invalidBucket
        case noGeminiQuota

        var errorDescription: String? {
            switch self {
            case .invalidReport: return "官方 CLI 返回的额度格式异常，稍后自动重试。"
            case .invalidBucket: return "官方 CLI 返回的额度窗口数据异常，稍后自动重试。"
            case .noGeminiQuota: return "本次报告未包含 Gemini 额度数据，稍后自动重试。"
            }
        }
    }

    private struct ErrorEnvelope: Decodable {
        let status: String?
        let error: String?
    }

    private struct Envelope: Decodable {
        struct Command: Decodable {
            struct Body: Decodable { let groups: [Group] }
            let name: String
            let data: Body
        }
        let status: String
        let num_turns: Int
        let usage: [String: Int]?
        let error: String?
        let command: Command?
    }

    private struct Group: Decodable {
        let name: String?
        let buckets: [Bucket]
    }

    private struct Bucket: Decodable {
        let id: String
        let window: String?
        let disabled: Bool?
        let remaining_fraction: Double?
        let remaining_amount: Double?
        let reset_time: String?
    }

    /// Extracts an error message when the CLI returns a JSON error envelope.
    static func extractError(from data: Data) -> String? {
        guard !data.isEmpty, data.count <= 1_048_576,
              let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data) else {
            return nil
        }
        if let message = envelope.error?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
            return message
        }
        if let status = envelope.status, status != "SUCCESS" {
            return "status=\(status)"
        }
        return nil
    }

    static func parse(_ data: Data, asOf: Date = Date()) throws -> QuotaSnapshot {
        guard data.count <= 1_048_576 else { throw ReportError.invalidReport }
        let report = try JSONDecoder().decode(Envelope.self, from: data)
        guard report.status == "SUCCESS",
              let command = report.command, command.name == "usage",
              report.error?.isEmpty != false,
              report.num_turns == 0,
              (report.usage?.values.allSatisfy({ $0 == 0 }) ?? true) else {
            throw ReportError.invalidReport
        }

        let iso = ISO8601DateFormatter()
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var seenCore = Set<String>()
        var snapshot = QuotaSnapshot(source: .officialUsage, updatedAt: asOf)

        for group in command.data.groups {
            for bucket in group.buckets {
                let core = bucket.id == "gemini-weekly" || bucket.id == "gemini-5h"
                if core {
                    guard seenCore.insert(bucket.id).inserted else {
                        throw ReportError.invalidBucket
                    }
                    if let window = bucket.window, "gemini-" + window != bucket.id {
                        throw ReportError.invalidBucket
                    }
                }
                guard bucket.disabled != true else { continue }
                let rawFraction = bucket.remaining_fraction ?? bucket.remaining_amount
                guard let fraction = rawFraction, fraction.isFinite, (0...1).contains(fraction) else {
                    if core { throw ReportError.invalidBucket }
                    continue
                }

                var reset: Date?
                if let raw = bucket.reset_time, !raw.isEmpty {
                    guard let date = iso.date(from: raw) ?? precise.date(from: raw) else {
                        if core { throw ReportError.invalidBucket }
                        continue
                    }
                    // The CLI uses the Unix epoch when a bucket has no active reset window.
                    if date.timeIntervalSince1970 > 0 {
                        reset = date
                    }
                }

                let quota = QuotaWindow(remaining: fraction, resetsAt: reset)
                switch bucket.id {
                case "gemini-weekly": snapshot.weekly = quota
                case "gemini-5h": snapshot.fiveHour = quota
                default:
                    guard let name = group.name, !name.isEmpty, name.count <= 120,
                          name.rangeOfCharacter(from: .controlCharacters) == nil,
                          let period = bucket.window, period == "5h" || period == "weekly" else { continue }
                    let label = period == "5h" ? "五小时" : "每周"
                    snapshot.models.append(ModelQuota(name: "\(name) · \(label)", quota: quota))
                }
            }
        }
        guard snapshot.weekly != nil || snapshot.fiveHour != nil else { throw ReportError.noGeminiQuota }
        return snapshot
    }
}
