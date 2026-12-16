import Foundation

/// Pure numeric helpers for benchmark statistics and locale-stable formatting.
public enum EvalStats {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Nearest-rank percentile for `p` in `0...1`, matching `LatencyHistogram`. Returns `0` when empty.
    public static func percentile(_ values: [Double], _ p: Double) -> Double {
        let valid = values.filter(\.isFinite)
        guard !valid.isEmpty else { return 0 }
        let clamped = min(max(p, 0), 1)
        let sorted = valid.sorted()
        if sorted.count == 1 { return sorted[0] }
        let index = Int(ceil(clamped * Double(sorted.count))) - 1
        return sorted[min(max(index, 0), sorted.count - 1)]
    }

    /// Nearest-rank percentile, or `nil` when there are no finite values.
    public static func percentileOrNil(_ values: [Double], _ p: Double) -> Double? {
        let valid = values.filter(\.isFinite)
        guard !valid.isEmpty else { return nil }
        return percentile(valid, p)
    }

    /// Arithmetic mean of finite values, or `0` when empty.
    public static func mean(_ values: [Double]) -> Double {
        let valid = values.filter(\.isFinite)
        guard !valid.isEmpty else { return 0 }
        return valid.reduce(0, +) / Double(valid.count)
    }

    /// Speed multiplier (`baselineMs / superdiveMs`), or `nil` when either side is non-positive or non-finite.
    public static func speedMultiplier(baselineMs: Double, superdiveMs: Double) -> Double? {
        guard baselineMs.isFinite, superdiveMs.isFinite, baselineMs > 0, superdiveMs > 0 else { return nil }
        return baselineMs / superdiveMs
    }

    /// Locale-independent decimal formatting (`en_US_POSIX`), so reports always use `.` as decimal separator.
    public static func format(_ value: Double, decimals: Int = 1) -> String {
        String(format: "%.\(max(0, decimals))f", locale: posixLocale, value)
    }
}
