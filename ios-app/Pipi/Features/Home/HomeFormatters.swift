import Foundation

/// Home、Chat 与 PlanReview 复用的无状态轻量格式化工具。
enum HomeFormatters {
    static func relativeTime(timestampMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(timestampMs) / 1000.0)
        return date.formatted(.relative(presentation: .named))
    }

    static func shortTime(timestampMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(timestampMs) / 1000.0)
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.relative(presentation: .named))
    }

    static func compactPath(_ path: String) -> String {
        if path.hasPrefix("/Users/") {
            let parts = path.split(separator: "/", omittingEmptySubsequences: true)
            if parts.count >= 2 {
                let tail = parts.dropFirst(2).joined(separator: "/")
                return tail.isEmpty ? "~" : "~/\(tail)"
            }
        }
        return path
    }
}
