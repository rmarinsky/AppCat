import Foundation
import Observation
import os

@Observable
@MainActor
final class StatsManager {
    private(set) var dailyStats: [DailyStats] = []
    private(set) var firstUseDate: Date?

    private static let maxDays = 365
    private static let maxRulesPerDay = 50
    private static let pickerTargetRetentionDays = 7

    private let urlRuleMatcher = URLRuleMatcher()
    private let storage: StatsStoring

    // MARK: - Lifecycle

    init(storage: StatsStoring = StatsStorage.shared) {
        self.storage = storage
    }

    func load(today: Date = Date()) {
        let entries = storage.load()
        dailyStats = entries
        if removeManualPickerTargetsOutsideRetentionWindow(today: today) {
            storage.save(dailyStats)
        }
        firstUseDate = entries.compactMap(\.date).min()
        Log.settings.debug("StatsManager loaded \(entries.count) days")
    }

    func reset() {
        dailyStats = []
        firstUseDate = nil
        storage.save([])
    }

    // MARK: - Recording

    func record(_ source: OpenSource, profileTargeted: Bool = false, at date: Date = Date()) {
        let key = DailyStats.dayKey(for: date)
        var entry: DailyStats
        if let idx = dailyStats.firstIndex(where: { $0.day == key }) {
            entry = dailyStats[idx]
            dailyStats.remove(at: idx)
        } else {
            entry = DailyStats(day: key)
        }

        switch source {
        case let .autoRoute(ruleID):
            entry.autoRouteCount += 1
            if entry.rulesCounts.count < Self.maxRulesPerDay || entry.rulesCounts[ruleID] != nil {
                entry.rulesCounts[ruleID, default: 0] += 1
            }
        case .pickerHotkey:
            entry.pickerHotkeyCount += 1
        case .pickerClick:
            entry.pickerClickCount += 1
        case .cli:
            return
        }
        entry.secondsSaved += Int(source.secondsSaved)
        if profileTargeted { entry.secondsSaved += Int(TimeSavedConstants.profileRouteBonus) }
        dailyStats.append(entry)

        trimAndSave()
        if firstUseDate == nil { firstUseDate = entry.date }
    }

    func recordManualPickerSwitch(targetID: String, at date: Date = Date()) {
        let key = DailyStats.dayKey(for: date)
        var entry: DailyStats
        if let idx = dailyStats.firstIndex(where: { $0.day == key }) {
            entry = dailyStats[idx]
            dailyStats.remove(at: idx)
        } else {
            entry = DailyStats(day: key)
        }

        entry.manualPickerSwitchCount += 1
        entry.manualPickerTargetCounts[targetID.lowercased(), default: 0] += 1
        entry.secondsSaved += Int(TimeSavedConstants.manualPickerSwitch)
        dailyStats.append(entry)

        _ = removeManualPickerTargetsOutsideRetentionWindow(today: date)
        trimAndSave()
        if firstUseDate == nil { firstUseDate = entry.date }
    }

    /// One-time migration: rebuild stats from existing history if stats.json is empty.
    /// Re-runs the URL rule matcher against past URLs to estimate auto-route counts.
    func backfillIfNeeded(history: [HistoryEntry], rules: [URLRule]) {
        guard dailyStats.isEmpty, !history.isEmpty else { return }

        var byDay: [String: DailyStats] = [:]
        for entry in history {
            let key = DailyStats.dayKey(for: entry.openedAt)
            var day = byDay[key] ?? DailyStats(day: key)
            let profileBonus = entry.profileName != nil ? Int(TimeSavedConstants.profileRouteBonus) : 0
            if entry.itemKind == .link,
               let sourceRuleID = entry.sourceRuleID
            {
                day.autoRouteCount += 1
                day.secondsSaved += Int(TimeSavedConstants.autoRoute) + profileBonus
                if day.rulesCounts.count < Self.maxRulesPerDay || day.rulesCounts[sourceRuleID] != nil {
                    day.rulesCounts[sourceRuleID, default: 0] += 1
                }
            } else if entry.itemKind == .link,
               let url = URL(string: entry.url),
               let rule = urlRuleMatcher.findMatchingRule(for: url, rules: rules)
            {
                day.autoRouteCount += 1
                day.secondsSaved += Int(TimeSavedConstants.autoRoute) + profileBonus
                if day.rulesCounts.count < Self.maxRulesPerDay || day.rulesCounts[rule.id] != nil {
                    day.rulesCounts[rule.id, default: 0] += 1
                }
            } else {
                // Best-guess: assume the user clicked rather than used a hotkey.
                day.pickerClickCount += 1
                day.secondsSaved += Int(TimeSavedConstants.pickerClick)
            }
            byDay[key] = day
        }

        dailyStats = byDay.values.sorted { $0.day < $1.day }
        firstUseDate = dailyStats.compactMap(\.date).min()
        trimAndSave()
        let backfilledCount = dailyStats.count
        Log.settings.info("StatsManager backfilled \(backfilledCount) days from history")
    }

    private func trimAndSave() {
        // dailyStats is already kept in chronological order: load() and backfillIfNeeded() produce
        // a sorted array, and record() appends the touched day at the tail. So trimming to the most
        // recent maxDays is a plain suffix — no need to re-sort all ~365 days on every single open.
        if dailyStats.count > Self.maxDays {
            dailyStats = Array(dailyStats.suffix(Self.maxDays))
        }
        storage.save(dailyStats)
    }

    @discardableResult
    private func removeManualPickerTargetsOutsideRetentionWindow(today: Date) -> Bool {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: today)
        guard let cutoff = calendar.date(
            byAdding: .day,
            value: -(Self.pickerTargetRetentionDays - 1),
            to: today
        ) else { return false }

        var changed = false
        for index in dailyStats.indices {
            guard !dailyStats[index].manualPickerTargetCounts.isEmpty else { continue }
            guard let date = dailyStats[index].date, cutoff ... today ~= date else {
                dailyStats[index].manualPickerTargetCounts = [:]
                changed = true
                continue
            }
        }
        return changed
    }

    // MARK: - Derived metrics

    var secondsSavedToday: Int {
        let key = DailyStats.dayKey(for: Date())
        return dailyStats.first(where: { $0.day == key })?.secondsSaved ?? 0
    }

    var secondsSavedThisWeek: Int {
        sumSeconds(in: rangeOfThisWeek())
    }

    var secondsSavedThisMonth: Int {
        sumSeconds(in: rangeOfThisMonth())
    }

    var secondsSavedTotal: Int {
        dailyStats.reduce(0) { $0 + $1.secondsSaved }
    }

    var totalOpenCount: Int {
        dailyStats.reduce(0) { $0 + $1.autoRouteCount + $1.pickerHotkeyCount + $1.pickerClickCount }
    }

    var manualPickerSwitchCountTotal: Int {
        dailyStats.reduce(0) { $0 + $1.manualPickerSwitchCount }
    }

    func recentManualPickerTargetCounts(days: Int = 7, today: Date = Date()) -> [String: Int] {
        guard days > 0 else { return [:] }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: today)
        guard let cutoff = calendar.date(byAdding: .day, value: -(days - 1), to: today) else { return [:] }

        var counts: [String: Int] = [:]
        for entry in dailyStats where entry.date.map({ cutoff ... today ~= $0 }) == true {
            for (targetID, count) in entry.manualPickerTargetCounts {
                counts[targetID.lowercased(), default: 0] += count
            }
        }
        return counts
    }

    /// Percentage of all opens that were auto-routed by a rule (0–100).
    var autoRoutedPercent: Int {
        let total = totalOpenCount
        guard total > 0 else { return 0 }
        let autoRouted = dailyStats.reduce(0) { $0 + $1.autoRouteCount }
        return Int((Double(autoRouted) / Double(total) * 100).rounded())
    }

    var secondsSavedThisYear: Int {
        let calendar = Calendar.current
        let year = calendar.component(.year, from: Date())
        return dailyStats.reduce(0) { acc, day in
            guard let date = day.date, calendar.component(.year, from: date) == year else { return acc }
            return acc + day.secondsSaved
        }
    }

    /// Per-day total opens for the current calendar week (Monday→Sunday), with future
    /// days flagged so the chart can render them as empty placeholders.
    func currentWeekOpens() -> [(date: Date, count: Int, isFuture: Bool)] {
        var calendar = Calendar.current
        calendar.firstWeekday = 2 // Monday
        let today = calendar.startOfDay(for: Date())
        let comps = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: today)
        let weekStart = calendar.date(from: comps) ?? today
        var result: [(Date, Int, Bool)] = []
        for offset in 0 ..< 7 {
            guard let date = calendar.date(byAdding: .day, value: offset, to: weekStart) else { continue }
            let key = DailyStats.dayKey(for: date)
            let day = dailyStats.first(where: { $0.day == key })
            let count = (day?.autoRouteCount ?? 0) + (day?.pickerHotkeyCount ?? 0) + (day?.pickerClickCount ?? 0)
            result.append((date, count, date > today))
        }
        return result
    }

    /// Last 7 calendar days, including today, oldest → newest.
    /// This is better for Overview than the current Monday→Sunday week because the chart never
    /// shows future placeholders and always reflects the user's recent activity.
    func trailingWeekOpens(today: Date = Date()) -> [(date: Date, count: Int, isFuture: Bool)] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: today)
        var result: [(Date, Int, Bool)] = []
        for offset in (0 ..< 7).reversed() {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let key = DailyStats.dayKey(for: date)
            let count = dailyStats.first(where: { $0.day == key })?.openCount ?? 0
            result.append((date, count, false))
        }
        return result
    }

    /// Last `days` days, oldest → newest. Days with no opens get a 0-second entry so charts
    /// render a continuous timeline.
    func dailySeries(lastDays: Int) -> [(date: Date, seconds: Int)] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var result: [(Date, Int)] = []
        for offset in (0 ..< lastDays).reversed() {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let key = DailyStats.dayKey(for: date)
            let seconds = dailyStats.first(where: { $0.day == key })?.secondsSaved ?? 0
            result.append((date, seconds))
        }
        return result
    }

    /// Top rules over the last `days` days. Rules deleted from the user's rule list show up
    /// with `rule == nil` so their saved time is still credited.
    func topRules(lastDays: Int, limit: Int, currentRules: [URLRule]) -> [(rule: URLRule?, seconds: Int)] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        guard let cutoff = calendar.date(byAdding: .day, value: -(lastDays - 1), to: today) else { return [] }

        var counts: [UUID: Int] = [:]
        for day in dailyStats {
            guard let date = day.date, date >= cutoff else { continue }
            for (ruleID, count) in day.rulesCounts {
                counts[ruleID, default: 0] += count
            }
        }

        let secondsPerAutoRoute = Int(TimeSavedConstants.autoRoute)
        let sorted = counts
            .map { (id: $0.key, seconds: $0.value * secondsPerAutoRoute) }
            .sorted { $0.seconds > $1.seconds }
            .prefix(limit)

        return sorted.map { entry -> (rule: URLRule?, seconds: Int) in
            let rule = currentRules.first { $0.id == entry.id }
            return (rule, entry.seconds)
        }
    }

    /// Month-over-month delta, e.g. 0.32 = +32%. nil when previous month has no data.
    var monthOverMonthDelta: Double? {
        let current = secondsSavedThisMonth
        let prev = sumSeconds(in: rangeOfPreviousMonth())
        guard prev > 0 else { return nil }
        return (Double(current) - Double(prev)) / Double(prev)
    }

    // MARK: - Date helpers

    private func sumSeconds(in range: ClosedRange<Date>) -> Int {
        dailyStats.reduce(0) { acc, day in
            guard let date = day.date, range.contains(date) else { return acc }
            return acc + day.secondsSaved
        }
    }

    private func rangeOfThisWeek() -> ClosedRange<Date> {
        let calendar = Calendar.current
        let now = Date()
        let comps = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: now)
        let start = calendar.date(from: comps) ?? now
        return start ... now
    }

    private func rangeOfThisMonth() -> ClosedRange<Date> {
        let calendar = Calendar.current
        let now = Date()
        let comps = calendar.dateComponents([.year, .month], from: now)
        let start = calendar.date(from: comps) ?? now
        return start ... now
    }

    private func rangeOfPreviousMonth() -> ClosedRange<Date> {
        let calendar = Calendar.current
        let now = Date()
        let comps = calendar.dateComponents([.year, .month], from: now)
        let startOfThis = calendar.date(from: comps) ?? now
        guard let startOfPrev = calendar.date(byAdding: .month, value: -1, to: startOfThis),
              let endOfPrev = calendar.date(byAdding: .day, value: -1, to: startOfThis)
        else { return now ... now }
        return startOfPrev ... endOfPrev
    }
}

private extension DailyStats {
    var openCount: Int {
        autoRouteCount + pickerHotkeyCount + pickerClickCount
    }
}
