//
//  WeekCalendar.swift
//  週献立めも
//
//  週の扱い（technical-design 5章、data-design 2章 WeeklyPlan）
//  週はローカルカレンダーの月曜日開始とし、月曜日のローカル日付を yyyy-MM-dd の文字列（weekKey）で表す。
//  Date を識別キーにしない。日付の計算は、その日の正午を基準にして、時刻・夏時間による日付のずれを避ける。
//

import Foundation

enum WeekCalendar {

    // グレゴリオ暦と、端末の今のタイムゾーン（ローカル日付）
    static func localCalendar(timeZone: TimeZone = .current) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = Locale(identifier: "ja_JP")
        return calendar
    }

    // その日を含む週の月曜日の weekKey
    static func weekKey(containing date: Date, calendar: Calendar = localCalendar()) -> String {
        let day = calendar.dateComponents([.year, .month, .day, .weekday], from: date)
        // Calendar の weekday は日曜日=1〜土曜日=7。月曜日までさかのぼる日数
        let daysSinceMonday = ((day.weekday ?? 2) + 5) % 7
        let noon = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12)) ?? date
        let monday = calendar.date(byAdding: .day, value: -daysSinceMonday, to: noon) ?? noon
        return key(for: monday, calendar: calendar)
    }

    // weekKey が yyyy-MM-dd の形式で、実在する日付の月曜日であること
    static func isValidWeekKey(_ weekKey: String, calendar: Calendar = localCalendar()) -> Bool {
        guard let date = noon(ofWeekKey: weekKey, calendar: calendar) else { return false }
        return calendar.component(.weekday, from: date) == 2
    }

    // weeks 週あとの weekKey（負の数で前の週）
    static func weekKey(_ weekKey: String, offsetByWeeks weeks: Int, calendar: Calendar = localCalendar()) -> String? {
        guard isValidWeekKey(weekKey, calendar: calendar), let monday = noon(ofWeekKey: weekKey, calendar: calendar),
              let shifted = calendar.date(byAdding: .day, value: 7 * weeks, to: monday) else { return nil }
        return key(for: shifted, calendar: calendar)
    }

    // 週の月曜日〜日曜日の日付（その日の正午）。weekday は月曜日=1〜日曜日=7
    static func date(ofWeekKey weekKey: String, weekday: Int, calendar: Calendar = localCalendar()) -> Date? {
        guard (1...7).contains(weekday), isValidWeekKey(weekKey, calendar: calendar),
              let monday = noon(ofWeekKey: weekKey, calendar: calendar) else { return nil }
        return calendar.date(byAdding: .day, value: weekday - 1, to: monday)
    }

    static let weekdayNames = ["月", "火", "水", "木", "金", "土", "日"]

    // 画面に出す日付（例：「12月28日（月）」）
    static func dayLabel(weekKey: String, weekday: Int, calendar: Calendar = localCalendar()) -> String {
        guard let date = date(ofWeekKey: weekKey, weekday: weekday, calendar: calendar) else { return weekKey }
        let parts = calendar.dateComponents([.month, .day], from: date)
        return "\(parts.month ?? 0)月\(parts.day ?? 0)日（\(weekdayNames[weekday - 1])）"
    }

    // 画面に出す週の範囲（例：「2026年12月28日（月）〜1月3日（日）」）
    static func weekLabel(weekKey: String, calendar: Calendar = localCalendar()) -> String {
        guard let monday = date(ofWeekKey: weekKey, weekday: 1, calendar: calendar) else { return weekKey }
        let year = calendar.component(.year, from: monday)
        return "\(year)年\(dayLabel(weekKey: weekKey, weekday: 1, calendar: calendar))〜\(dayLabel(weekKey: weekKey, weekday: 7, calendar: calendar))"
    }

    // MARK: - 補助

    private static func key(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // yyyy-MM-dd の文字列を、その日の正午の Date にする。形式が違う、または実在しない日付なら nil
    private static func noon(ofWeekKey weekKey: String, calendar: Calendar) -> Date? {
        let parts = weekKey.split(separator: "-", omittingEmptySubsequences: false)
        guard weekKey.count == 10, parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.unicodeScalars.allSatisfy { ("0"..."9").contains($0) } }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              let date = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) else { return nil }
        // 2月30日のように繰り上がった日付は実在しない日付とする
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        return date
    }
}
