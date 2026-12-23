import Foundation

enum AntigravitySource: String, Codable {
    case officialCLI, officialUsage

    var title: String { "Antigravity · 自动同步官方额度" }
}

struct QuotaWindow: Codable, Equatable {
    let remaining: Double?
    let resetsAt: Date?
}

struct ModelQuota: Codable, Equatable {
    let name: String
    let quota: QuotaWindow
}

struct QuotaSnapshot: Codable, Equatable {
    var fiveHour: QuotaWindow? = nil
    var weekly: QuotaWindow? = nil
    var models: [ModelQuota] = []
    var source: AntigravitySource? = nil
    var updatedAt: Date? = nil
    var note: String? = nil
    var isCached = false
}
