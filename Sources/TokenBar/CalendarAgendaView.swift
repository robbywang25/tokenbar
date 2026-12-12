import SwiftUI

struct CalendarAgendaView: View {
    let days: [ResetCalendarModel.AgendaDay]
    let now: Date
    let calendar: Calendar

    var body: some View {
        if days.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "calendar.badge.clock").font(.system(size: 26)).foregroundStyle(PanelStyle.tint)
                Text("暂无未来重置").font(.headline)
                Text("当前筛选下没有已知的未来日期。").font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
            .tokenSurface()
        } else {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(days) { day in
                    VStack(alignment: .leading, spacing: 6) {
                        dayHeading(day)
                        VStack(spacing: 0) {
                            ForEach(day.events) { event in
                                if event.id != day.events.first?.id {
                                    Divider().padding(.horizontal, 14)
                                }
                                row(event)
                            }
                        }
                        .tokenSurface(padding: 0)
                    }
                }
            }
        }
    }

    private func dayHeading(_ day: ResetCalendarModel.AgendaDay) -> some View {
        let parts = calendar.dateComponents([.year, .month, .day, .weekday], from: day.id)
        let year = calendar.isDate(day.id, equalTo: now, toGranularity: .year) ? "" : "\(parts.year ?? 0) 年 "
        let weekday = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"][(parts.weekday ?? 1) - 1]
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)
        return HStack(spacing: 8) {
            if calendar.isDate(day.id, inSameDayAs: now) {
                Text("今天").foregroundStyle(PanelStyle.tint)
            } else if let tomorrow, calendar.isDate(day.id, inSameDayAs: tomorrow) {
                Text("明天").foregroundStyle(PanelStyle.tint)
            }
            Text(year + "\(parts.month ?? 0) 月 \(parts.day ?? 0) 日")
            Text(weekday).foregroundStyle(.secondary)
            Spacer()
            Text("\(day.events.count) 项").font(.caption).foregroundStyle(.secondary)
        }
        .font(.system(size: 13, weight: .semibold))
        .padding(.horizontal, 3)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func row(_ event: ResetCalendarEvent) -> some View {
        let live = event.status == .scheduled
        return HStack(spacing: 12) {
            Text(event.resetTime(calendar: calendar))
                .font(.system(size: 17, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(live ? PanelStyle.tint : .secondary)
                .frame(width: 66, alignment: .leading)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    service(event).frame(width: 110, alignment: .leading)
                    account(event).frame(maxWidth: .infinity, alignment: .leading)
                    quota(event).frame(width: 150, alignment: .leading)
                    detail(event).frame(width: 140, alignment: .trailing)
                }
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        service(event)
                        account(event)
                    }
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 3) {
                        quota(event)
                        detail(event)
                    }
                }
            }
        }
        .foregroundStyle(live ? Color.primary : .secondary)
        .padding(.horizontal, 14).padding(.vertical, 12)
        .accessibilityElement(children: .combine)
        .help(event.calendarHelp(at: now, calendar: calendar))
    }

    private func service(_ event: ResetCalendarEvent) -> some View {
        Text(event.service).font(.system(size: 13, weight: .semibold)).lineLimit(2)
    }

    private func account(_ event: ResetCalendarEvent) -> some View {
        Text(event.accountName).font(.system(size: 12)).lineLimit(2).truncationMode(.middle)
    }

    private func quota(_ event: ResetCalendarEvent) -> some View {
        Text(event.windowLabel).font(.system(size: 12, weight: .medium))
    }

    private func detail(_ event: ResetCalendarEvent) -> some View {
        Text(event.agendaDetail(at: now, calendar: calendar))
            .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
    }
}
