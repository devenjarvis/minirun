import Foundation

/// The names of the files jobs leave in ~/Library/Logs/minirun/jobs.
public enum JobLog {
    /// "2027-01-01T23-43-09Z-test-0a1b2c3d.log". The last part is random: two jobs that start in the
    /// same second would otherwise write to one file.
    public static func fileName(_ label: String, at date: Date = Date()) -> String {
        let stamp = ISO8601DateFormatter().string(from: date).replacingOccurrences(of: ":", with: "-")
        let safe = String(label.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        return "\(stamp)-\(safe)-\(UUID().uuidString.prefix(8).lowercased()).log"
    }

    /// Whether a file there is a picture of a failed launch or test, which minirun deletes after a while.
    public static func isPicture(_ name: String) -> Bool {
        name.hasSuffix(".jpg") && (name.contains("Z-launch-") || name.contains("Z-test-"))
    }
}
