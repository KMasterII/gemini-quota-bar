import Foundation

@main enum ReportChecks {
    static func main() throws {
        let fixture = #"{"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-5h","remaining_fraction":0.75},{"id":"gemini-weekly","remaining_fraction":0.5}]}]}}}"#
        let result = try OfficialUsageReport.parse(Data(fixture.utf8))
        precondition(result.fiveHour?.remaining == 0.75)
        precondition(result.weekly?.remaining == 0.5)
        for (from, to) in [("0.75", "2.0"), ("gemini-5h", "gemini-weekly"), ("turns\":0", "turns\":1"), ("usage", "chat")] {
            let invalid = fixture.replacingOccurrences(of: from, with: to)
            precondition((try? OfficialUsageReport.parse(Data(invalid.utf8))) == nil)
        }
        print("PASS: quota windows and invalid reports")
    }
}
