import SwiftUI

struct ResetCalendarView: View {
    enum Mode { case month, agenda }

    @ObservedObject var store: AppStore
    @Binding var selectedDate: Date
    @State private var mode: Mode

    init(store: AppStore, selectedDate: Binding<Date>, initialMode: Mode = .month) {
        self.store = store
        _selectedDate = selectedDate
        _mode = State(initialValue: initialMode)
    }

    private var timeZoneID: String { store.calendarTimeZoneID }
    private var calendar: Calendar {
        ResetCalendarDates.calendar(timeZone: TimeZone(identifier: timeZoneID) ?? .autoupdatingCurrent)
    }

    var body: some View {
        let calendar = calendar
        let model = store.calendarModel(codingOnly: store.calendarCodingOnly,
            showFiveHour: store.calendarShowFiveHour, hideExpired: mode == .agenda || store.calendarHideExpired)
        let summary = mode == .month
            ? model.summary(in: model.events(inMonth: selectedDate, calendar: calendar))
            : "共 \(model.events.count) 项重置"
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    title(summary, calendar: calendar)
                    Spacer(minLength: 12)
                    modePicker
                    Divider().frame(height: 18)
                    filters
                }
                VStack(spacing: 10) {
                    HStack {
                        title(summary, calendar: calendar)
                        Spacer()
                        modePicker
                    }
                    HStack { Spacer(); filters }
                }
            }
            if mode == .month {
                monthGrid(model, calendar: calendar)
            } else {
                CalendarAgendaView(days: model.upcomingDays(calendar: calendar), now: store.now, calendar: calendar)
            }
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                Text(["仅展示平台已提供的日期", model.missingLabel].compactMap { $0 }.joined(separator: " · "))
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: timeZoneID) { oldValue, _ in
            let oldZone = TimeZone(identifier: oldValue) ?? .autoupdatingCurrent
            let oldCalendar = ResetCalendarDates.calendar(timeZone: oldZone)
            let day = oldCalendar.dateComponents([.year, .month, .day], from: selectedDate)
            selectedDate = calendar.date(from: day) ?? selectedDate
        }
    }

    private func title(_ summary: String, calendar: Calendar) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                let year = calendar.component(.year, from: selectedDate)
                let month = calendar.component(.month, from: selectedDate)
                Text(verbatim: mode == .month ? "\(year) 年 \(month) 月" : "未来重置")
                    .font(.system(size: 19, weight: .semibold)).monospacedDigit()
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
            if mode == .month {
                HStack(spacing: 8) {
                    Button { moveMonth(-1) } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("上一个月").help("上一个月")
                    Button("今天") { selectedDate = store.now }
                    Button { moveMonth(1) } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("下一个月").help("下一个月")
                }
                .font(.system(size: 12, weight: .medium))
                .buttonStyle(.borderless)
                .tint(PanelStyle.tint)
            }
        }
    }

    private var modePicker: some View {
        Picker("日历视图", selection: $mode) {
            Text("月历").tag(Mode.month)
            Text("未来清单").tag(Mode.agenda)
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
    }

    private var filters: some View {
        HStack(spacing: 12) {
            CodingOnlyPillToggle(isOn: Binding(
                get: { store.calendarCodingOnly }, set: { store.setCalendarCodingOnly($0) }))
            Menu {
                Toggle("5 小时重置", isOn: Binding(
                    get: { store.calendarShowFiveHour }, set: { store.setCalendarShowFiveHour($0) }))
                if mode == .month {
                    Toggle("隐藏已过期", isOn: Binding(
                        get: { store.calendarHideExpired }, set: { store.setCalendarHideExpired($0) }))
                }
            } label: {
                let filtered = !store.calendarShowFiveHour || (mode == .month && store.calendarHideExpired)
                Label("筛选", systemImage: filtered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .foregroundStyle(filtered ? PanelStyle.tint : .secondary)
            }
            .accessibilityLabel("日历筛选")
            Menu {
                Picker("日历时区", selection: Binding(get: { store.calendarTimeZoneID }, set: { store.setCalendarTimeZone($0) })) {
                    ForEach(ResetTimeZoneCatalog.options) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label(ResetTimeZoneCatalog.displayTitle(for: timeZoneID), systemImage: "globe")
            }
            .help(calendar.timeZone.identifier).accessibilityLabel("日历时区")
        }
        .menuStyle(.borderlessButton).fixedSize()
    }

    private func moveMonth(_ amount: Int) {
        selectedDate = ResetCalendarDates.movingMonth(selectedDate, by: amount, calendar: calendar)
    }

    private func monthGrid(_ model: ResetCalendarModel, calendar: Calendar) -> some View {
        let days = ResetCalendarDates.monthDays(containing: selectedDate, calendar: calendar)
        let events = model.eventsByDay(inGrid: days, calendar: calendar)
        return VStack(spacing: 1) {
            HStack(spacing: 1) {
                ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { day in
                    Text(day).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).frame(height: 28)
                }
            }
            .background(PanelStyle.secondarySurface,
                        in: UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12))
            .accessibilityHidden(true)
            ForEach(0..<6, id: \.self) { week in
                HStack(alignment: .top, spacing: 1) {
                    ForEach(Array(days.dropFirst(week * 7).prefix(7)), id: \.self) { day in
                        let shape = UnevenRoundedRectangle(bottomLeadingRadius: day == days.suffix(7).first ? 12 : 0,
                                                           bottomTrailingRadius: day == days.last ? 12 : 0)
                        dayCell(day, events: events[calendar.startOfDay(for: day)] ?? [], calendar: calendar, shape: shape)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(PanelStyle.border, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .tokenSurface(padding: 0)
    }

    private func dayCell(_ date: Date, events: [ResetCalendarEvent], calendar: Calendar,
                         shape: UnevenRoundedRectangle) -> some View {
        let today = calendar.isDate(date, inSameDayAs: store.now)
        let inMonth = calendar.isDate(date, equalTo: selectedDate, toGranularity: .month)
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let title = "\(parts.year ?? 0) 年 \(parts.month ?? 0) 月 \(parts.day ?? 0) 日"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 1) {
                Text("\(calendar.component(.day, from: date))")
                    .font(.system(size: 12, weight: today ? .bold : .medium)).monospacedDigit()
                    .foregroundStyle(today ? PanelStyle.surface : inMonth ? Color.primary : .secondary)
                    .frame(width: 23, height: 23)
                    .background(today ? PanelStyle.tint : Color.clear, in: Circle())
                Spacer(minLength: 0)
                if events.count > 1 {
                    Text("\(events.count)").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary).padding(.trailing, 5)
                        .accessibilityLabel("\(events.count) 项重置")
                }
            }
            ForEach(events) { event in
                inlineEvent(event, calendar: calendar)
            }
        }
        .padding(4)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 68, maxHeight: .infinity, alignment: .topLeading)
        .background(inMonth ? PanelStyle.surface : PanelStyle.background, in: shape)
        .overlay {
            if today { shape.strokeBorder(PanelStyle.tint.opacity(0.55), lineWidth: 1.5) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title + (today ? "，今天" : ""))
    }

    private func inlineEvent(_ event: ResetCalendarEvent, calendar: Calendar) -> some View {
        let live = event.status == .scheduled
        let observation = event.observationText(at: store.now, calendar: calendar)
        return VStack(alignment: .leading, spacing: 2) {
            let time = Text(event.resetTime(calendar: calendar)).monospacedDigit()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) { time; Text(event.service) }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 2) {
                    time
                    Text(event.service).lineLimit(event.service.count > 8 ? 2 : 1).minimumScaleFactor(0.8)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .foregroundStyle(live ? PanelStyle.tint : .secondary)
            .font(.system(size: 11, weight: .semibold))
            Text(event.accountName).font(.system(size: 11)).lineLimit(1).minimumScaleFactor(0.85)
                .truncationMode(.middle)
                .foregroundStyle(live ? Color.primary : .secondary)
            Text(event.windowLabel).font(.system(size: 10)).foregroundStyle(.secondary)
            if let detail = observation ?? event.status.label {
                Text(detail).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(4).frame(maxWidth: .infinity, alignment: .leading)
        .background(live ? PanelStyle.tint.opacity(0.09) : Color.secondary.opacity(0.07),
                    in: RoundedRectangle(cornerRadius: 5))
        .accessibilityElement(children: .combine)
        .help(event.calendarHelp(at: store.now, calendar: calendar))
    }
}

extension ResetCalendarEvent {
    func calendarHelp(at now: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: resetsAt)
        let zone = calendar.timeZone.abbreviation(for: resetsAt) ?? calendar.timeZone.identifier
        let stamp = String(format: "%04d-%02d-%02d %02d:%02d %@", parts.year ?? 0, parts.month ?? 0,
                           parts.day ?? 0, parts.hour ?? 0, parts.minute ?? 0, zone)
        return [service, accountName, windowLabel, stamp, observationText(at: now, calendar: calendar) ?? status.label]
            .compactMap { $0 }.joined(separator: " · ")
    }
}
