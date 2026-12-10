import Foundation
import TokenBarWidgetShared

struct ResetCalendarEvent: Identifiable, Equatable {
    enum Status: Equatable {
        case scheduled, stale, expired

        var label: String? {
            switch self {
            case .scheduled: return nil
            case .stale: return nil
            case .expired: return "已过期"
            }
        }
    }

    struct ID: Hashable {
        let accountID: UUID
        let windowID: String
        let group: String
        let model: String?
        let resetsAt: Date
    }

    let id: ID
    let accountName: String
    let service: String
    let windowLabel: String
    let resetsAt: Date
    let status: Status
    var observedAt: Date? = nil

    var freshnessLevel: FreshnessLevel = .fresh
    var fiveHour = false

    func resetTime(calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: resetsAt)
        let value = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        // A remembered reset remains an observed date even without a legacy sample time.
        return status != .expired && freshnessLevel == .stale ? "~" + value : value
    }

    func observationText(at now: Date, calendar: Calendar) -> String? {
        guard status != .expired, freshnessLevel == .stale else { return nil }
        return freshnessLevel.observationText(observedAt: observedAt, at: now, calendar: calendar)
    }
}

/// A projection of the current readings, never a prediction or a reset action.
/// Dates remain absolute instants; the selected calendar controls civil-day grouping.
struct ResetCalendarModel {
    let events: [ResetCalendarEvent]
    let missingAccounts: Int
    let missingWindows: Int
    private let hidesExpired: Bool

    init(accounts: [AccountConfig], readings: [UUID: AccountReading], history: ResetCalendarHistory = ResetCalendarHistory(), now: Date,
         codingOnly: Bool = false, showFiveHour: Bool = true, hideExpired: Bool = false,
         identity: (AccountConfig) -> String) {
        var events: [ResetCalendarEvent] = []
        var missingAccounts = 0, missingWindows = 0
        var seenAccounts = Set<UUID>()
        for account in accounts where account.enabled && seenAccounts.insert(account.id).inserted {
            let reading = readings[account.id]
            if reading?.calendarEligible == false || (reading?.calendarEligible == nil && reading?.category == "api") { continue }
            if codingOnly && !account.isCoding(reading: reading) { continue }
            if reading?.visibleWindows.isEmpty ?? true { missingAccounts += 1 }
            let remembered = history.records(for: account, reading: reading) + (reading?.resetHistory ?? []).filter { $0.resetsAt <= now }
            let rememberedStarts = Dictionary(remembered.compactMap { record -> (QuotaResetRecord.DedupeKey, Date)? in
                guard let start = record.startsAt, ResetCalendarInstant.isValid(start), start < record.resetsAt else { return nil }
                return (record.dedupeKey, start)
            }, uniquingKeysWith: { _, last in last })
            var seen = Set<ResetCalendarEvent.ID>()
            func append(_ id: ResetCalendarEvent.ID, label: String, reset: Date, status: ResetCalendarEvent.Status,
                        observedAt: Date?, freshness: FreshnessLevel, fiveHour: Bool) {
                guard seen.insert(id).inserted else { return }
                guard (showFiveHour || !fiveHour) && (!hideExpired || reset > now) else { return }
                events.append(ResetCalendarEvent(id: id, accountName: identity(account), service: account.menuAgentPrefix,
                    windowLabel: label, resetsAt: reset, status: status, observedAt: observedAt, freshnessLevel: freshness, fiveHour: fiveHour))
            }
            if let reading {
                for window in reading.visibleWindows {
                    guard let reset = window.resetsAt, ResetCalendarInstant.isValid(reset) else {
                        missingWindows += 1
                        continue
                    }
                    append(ResetCalendarEvent.ID(accountID: account.id, windowID: window.id, group: window.group, model: window.model, resetsAt: reset),
                           label: window.title + (window.model.map { " · " + $0 } ?? ""), reset: reset,
                           status: reset <= now ? .expired : reading.freshnessLevel(at: now) == .fresh ? .scheduled : .stale,
                           observedAt: reading.observationTime, freshness: reading.freshnessLevel(at: now),
                           fiveHour: ResetCalendarFilter.isFiveHour(id: window.id, label: window.label,
                               startsAt: window.startsAt ?? rememberedStarts[.init(id: window.id, group: window.group, model: window.model, resetsAt: reset)],
                               resetsAt: reset))
                }
            }
            for record in remembered where record.group != "reserve" && ResetCalendarInstant.isValid(record.resetsAt) {
                append(ResetCalendarEvent.ID(accountID: account.id, windowID: record.id, group: record.group, model: record.model, resetsAt: record.resetsAt),
                       label: Self.displayLabel(group: record.group, label: record.label, model: record.model), reset: record.resetsAt,
                       status: record.resetsAt <= now ? .expired : .stale,
                       observedAt: history.lastObservation(for: account, reading: reading), freshness: .stale,
                       fiveHour: ResetCalendarFilter.isFiveHour(id: record.id, label: record.label,
                                                              startsAt: record.startsAt, resetsAt: record.resetsAt))
            }
        }
        self.events = events.sorted {
            if $0.resetsAt != $1.resetsAt { return $0.resetsAt < $1.resetsAt }
            if $0.accountName != $1.accountName { return $0.accountName < $1.accountName }
            if $0.windowLabel != $1.windowLabel { return $0.windowLabel < $1.windowLabel }
            return $0.id.accountID.uuidString < $1.id.accountID.uuidString
        }
        self.missingAccounts = missingAccounts
        self.missingWindows = missingWindows
        self.hidesExpired = hideExpired
    }

    /// The count follows the same filtered projection as the grid and day list.
    func summary(in events: [ResetCalendarEvent]) -> String {
        guard !events.isEmpty else { return hidesExpired ? "本月暂无未过期重置" : "本月暂无已知重置" }
        return "本月 \(events.count) 项重置"
    }

    private static func displayLabel(group: String, label: String, model: String?) -> String {
        let prefix = group == "reserve" ? "Reserve" : group == "code-review" ? "代码审查" : group == "additional" ? "附加" : ""
        let title = prefix.isEmpty ? label : "\(prefix) · \(label)"
        return title + (model.map { " · " + $0 } ?? "")
    }

    func events(on day: Date, calendar: Calendar) -> [ResetCalendarEvent] {
        events.filter { calendar.isDate($0.resetsAt, inSameDayAs: day) }
    }

    func eventsByDay(inGrid days: [Date], calendar: Calendar) -> [Date: [ResetCalendarEvent]] {
        guard let first = days.first, let last = days.last,
              let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: last)) else { return [:] }
        let start = calendar.startOfDay(for: first)
        let visibleEvents = events.lazy.filter { $0.resetsAt >= start && $0.resetsAt < end }
        return Dictionary(grouping: visibleEvents) { calendar.startOfDay(for: $0.resetsAt) }
    }

    func events(inMonth month: Date, calendar: Calendar) -> [ResetCalendarEvent] {
        guard let interval = calendar.dateInterval(of: .month, for: month) else { return [] }
        return events.filter { $0.resetsAt >= interval.start && $0.resetsAt < interval.end }
    }

    var missingLabel: String? {
        let parts = [missingAccounts > 0 ? "\(missingAccounts) 个账号" : nil,
                     missingWindows > 0 ? "\(missingWindows) 项额度" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "、") + "未提供日期"
    }
}

enum ResetCalendarFilter {
    /// Prefer the declared cycle, then exact identifiers or labels. A reset five
    /// hours from now, "primary", and names containing "5" do not declare a cycle.
    static func isFiveHour(id: String, label: String, startsAt: Date? = nil, resetsAt: Date? = nil) -> Bool {
        if let startsAt, let resetsAt, ResetCalendarInstant.isValid(startsAt), ResetCalendarInstant.isValid(resetsAt),
           resetsAt > startsAt {
            return abs(resetsAt.timeIntervalSince(startsAt) - 18_000) < 1
        }
        if ["five_hour", "five-hour", "5h"].contains(id.lowercased()) { return true }
        return label.trimmingCharacters(in: .whitespacesAndNewlines).range(
            of: #"^(?:(?:Gemini|Claude/GPT|默认额度)\s+)?5[\s-]*(?:小时|hours?|h)(?:\s*(?:额度|窗口|重置|window|quota))?$"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }
}

enum ResetCalendarDates {
    static func calendar(timeZone: TimeZone = .autoupdatingCurrent) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = 2
        return calendar
    }

    static func monthDays(containing date: Date, calendar: Calendar) -> [Date] {
        guard let first = calendar.dateInterval(of: .month, for: date)?.start else { return [] }
        let offset = (calendar.component(.weekday, from: first) + 5) % 7
        guard let start = calendar.date(byAdding: .day, value: -offset, to: first) else { return [] }
        // Calendar arithmetic preserves local dates across 23/25-hour DST days.
        return (0..<42).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    static func movingMonth(_ date: Date, by amount: Int, calendar: Calendar) -> Date {
        calendar.date(byAdding: .month, value: amount, to: date) ?? date
    }
}

enum ResetTimeZoneCatalog {
    struct Option: Identifiable {
        let id: String
        let title: String
    }

    static let options: [Option] = [
        Option(id: "local", title: "本机时间"),
        Option(id: "UTC", title: "UTC"),
        Option(id: "Asia/Shanghai", title: "北京时间"),
        Option(id: "Asia/Singapore", title: "新加坡时间"),
        Option(id: "Asia/Tokyo", title: "东京时间"),
        Option(id: "Europe/London", title: "伦敦时间"),
        Option(id: "America/New_York", title: "纽约时间"),
        Option(id: "America/Los_Angeles", title: "洛杉矶时间"),
        Option(id: "Pacific/Auckland", title: "奥克兰时间")
    ]

    static func displayTitle(for identifier: String) -> String {
        if let match = options.first(where: { $0.id == identifier }) { return match.title }
        let zone = TimeZone(identifier: identifier) ?? .autoupdatingCurrent
        return zone.localizedName(for: .shortGeneric, locale: Locale(identifier: "zh_CN")) ?? zone.identifier
    }
}
