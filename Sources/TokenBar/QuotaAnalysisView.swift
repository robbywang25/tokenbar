import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct QuotaAnalysisView: View {
    @ObservedObject var store: AppStore
    @State private var selection: QuotaAnalysisSelection
    @State private var hasStoredSelection: Bool
    @State private var inspectionAt: Date?
    @State private var grouping: QuotaAnalysisGrouping
    @State private var sharing: QuotaShareScope?
    @State private var shareFeedback: String?
    @State private var exporting = false
    @State private var exportDocument = QuotaCSVDocument(text: "")
    @State private var exportFilename = "TokenBar.csv"
    @State private var exportMessage: String?
    @State private var exportSession: FileExportSession?
    private let generation: Int
    private let projectionDidBuild: ((QuotaAnalysisProjectionStep) -> Void)?

    init(store: AppStore, initialSelection: QuotaAnalysisSelection? = nil, initialGrouping: QuotaAnalysisGrouping = .account,
         projectionDidBuild: ((QuotaAnalysisProjectionStep) -> Void)? = nil) {
        self.store = store
        self.projectionDidBuild = projectionDidBuild
        self.generation = store.profileGeneration
        let initial = initialSelection ?? (store.isDemo ? nil : QuotaAnalysisSelection.load(from: store.preferences))
        _selection = State(initialValue: initial ?? QuotaAnalysisSelection())
        _hasStoredSelection = State(initialValue: initial != nil)
        _grouping = State(initialValue: initialGrouping)
    }

    private var timeZone: TimeZone {
        store.calendarTimeZoneID == "local" ? .autoupdatingCurrent : TimeZone(identifier: store.calendarTimeZoneID) ?? .autoupdatingCurrent
    }

    var body: some View {
        let session = exportSession
        let projection = QuotaAnalysisProjection(store: store, selection: selection, didBuild: projectionDidBuild)
        VStack(alignment: .leading, spacing: 10) {
            controls(projection)
            if let selected = projection.selected {
                analysis(selected, comparison: projection.comparison, events: projection.events)
            } else if !selection.accountID.isEmpty {
                placeholder("这个账号或额度窗口当前未提供读数", detail: "保留当前选择，等待数据恢复。也可在下方选择其他窗口。")
            } else {
                placeholder(projection.rows.isEmpty ? "暂无可分析的额度窗口" : "选择账号和额度窗口",
                            detail: projection.rows.isEmpty ? "需要启用的账号和可用的百分比额度窗口。不限量、点数和请求次数不参与对比。" : "可在下方复盘表中选择一个窗口查看历史。")
            }
            if !projection.rows.isEmpty { recap(projection) }
            if let exportMessage { Text(exportMessage).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tint(PanelStyle.tint)
        .onChange(of: projection.rows.first?.id, initial: true) { _, _ in restoreInitialSelection(rows: projection.rows) }
        .onDisappear { exporting = false; closeSummary() }
        .onChange(of: store.profileGeneration) { _, _ in exporting = false; closeSummary() }
        .onChange(of: store.trendRange) { _, _ in inspectionAt = nil; closeSummary() }
        .onChange(of: selection) { _, _ in closeSummary() }
        .onChange(of: store.accounts.map(\.id)) { _, ids in
            guard store.profileGeneration == generation else { return }
            // Failed reads do not remove account records. Do not discard a
            // remembered window merely because a transient response omitted it.
            let previous = selection
            if !selection.accountID.isEmpty && !ids.contains(where: { $0.uuidString == selection.accountID }) {
                selection = QuotaAnalysisSelection(); inspectionAt = nil
            } else if !selection.comparisonID.isEmpty && !ids.contains(where: { $0.uuidString == selection.comparisonID }) {
                selection.comparisonID = ""
            }
            // Opening a card is transient. If its account disappears, keep
            // any independent choice made in the main analysis tab.
            if selection != previous, !store.isDemo, QuotaAnalysisSelection.load(from: store.preferences) == previous {
                selection.save(to: store.preferences)
            }
        }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentTypes: [.commaSeparatedText],
                      defaultFilename: exportFilename) { result in
            guard finishExport(session) else { return }
            switch result {
            case .success: exportMessage = "CSV 已导出。"
            case .failure: exportMessage = "CSV 未能导出，请重试。"
            }
        } onCancellation: {
            finishExport(session)
        }
    }

    private func controls(_ projection: QuotaAnalysisProjection) -> some View {
        AnalysisColumns(controls: true) {
            accountPicker(projection)
            windowPicker(projection.windowChoices)
            comparisonPicker(projection)
            rangePicker
        }
        .controlSize(.regular)
        .tokenSurface()
    }

    private func accountPicker(_ projection: QuotaAnalysisProjection) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("账号").font(.caption).foregroundStyle(.secondary)
            Picker("分析账号", selection: Binding(get: {
                projection.accounts.contains(where: { $0.id.uuidString == selection.accountID }) ? selection.accountID : ""
            }, set: { selectAccount($0, rows: projection.rows) })) {
                Text("选择账号").tag("")
                ForEach(projection.accounts) { account in
                    Text((projection.accountLabels[account.id] ?? account.name) + " · " + account.displayService)
                        .lineLimit(1).truncationMode(.middle).tag(account.id.uuidString)
                }
            }
            .labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func windowPicker(_ choices: [QuotaAnalysisRow]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("额度窗口").font(.caption).foregroundStyle(.secondary)
            Picker("分析额度窗口", selection: Binding(get: {
                choices.contains(where: { $0.semantics.selectionKey == selection.windowKey }) ? selection.windowKey : ""
            }, set: { value in
                select(QuotaAnalysisSelection(accountID: selection.accountID, windowKey: value))
            })) {
                Text("选择窗口").tag("")
                ForEach(choices) { row in Text(row.displayWindowTitle).tag(row.semantics.selectionKey) }
            }
            .labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
            .disabled(choices.isEmpty)
        }
    }

    private var rangePicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("历史时段").font(.caption).foregroundStyle(.secondary)
            Picker("历史时段", selection: Binding(get: { store.trendRange }, set: store.setTrendRange)) {
                ForEach([QuotaHistoryRange.hour, .day, .week], id: \.rawValue) { range in
                    Text(range.title).tag(range)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
        }
    }

    private func comparisonPicker(_ projection: QuotaAnalysisProjection) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("对比账号").font(.caption).foregroundStyle(.secondary)
            Picker("对比账号", selection: Binding(get: { projection.comparison?.account.id.uuidString ?? "" }, set: { id in
                var next = selection
                next.comparisonID = id
                select(next, resetInspection: false)
            })) {
                Text(projection.comparisonCandidates.isEmpty ? "无可对比账号" : "不对比").tag("")
                ForEach(projection.comparisonCandidates) { row in
                    Text(row.accountLabel).lineLimit(1).truncationMode(.middle).tag(row.account.id.uuidString)
                }
            }
            .labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
            .disabled(projection.comparisonCandidates.isEmpty)
            .help("仅对比同产品、同额度窗口的其他账号")
        }
    }

    @ViewBuilder
    private func analysis(_ row: QuotaAnalysisRow, comparison: QuotaAnalysisRow?, events: [ResetCalendarEvent]) -> some View {
        let range = store.trendRange
        let trend = row.trend(for: range)
        let result = trend?.analysis(window: row.window, reading: row.reading, now: store.now)
        let hasHistory = result.map { $0.status != "unavailable" } ?? false
        let fresh = row.reading.isFresh(at: store.now)
        let remaining = AnalysisText.remaining(row.window, reading: row.reading, at: store.now)
        AnalysisColumns {
            metric(fresh ? "当前剩余" : "上次剩余", remaining, color: fresh && remaining != "—" ? PanelStyle.tint : .secondary)
            metric("消耗（百分点）", AnalysisText.number(hasHistory ? result?.used : nil))
            metric("有效时长", AnalysisText.duration(hasHistory ? trend?.coverageSeconds : nil))
            metric("数据覆盖", AnalysisText.percent(hasHistory ? result?.coveragePercent : nil))
        }
        if let trend, let result, !result.points.isEmpty {
            plot(row, trend: trend, result: result, comparison: comparison, events: events)
        } else {
            let canSample = !store.localHistoryBlocked && row.window.usageTrend == nil &&
                LocalQuotaHistory.canRecord(account: row.account, reading: row.reading)
            placeholder("近 " + range.title + " 暂无趋势", detail: AnalysisText.guidance(
                direct: canSample, recording: store.localHistoryEnabled,
                loading: store.isRefreshing, demo: store.isDemo))
        }
    }

    private func metric(_ title: String, _ value: String, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 21, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.68)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tokenSurface()
        .accessibilityElement(children: .combine)
    }

    private func placeholder(_ title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "chart.xyaxis.line").font(.system(size: 20)).foregroundStyle(PanelStyle.tint)
                .padding(10).background(PanelStyle.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
        .tokenSurface(padding: 16)
    }

    private func plot(_ row: QuotaAnalysisRow, trend: QuotaUsageTrend, result: QuotaUsageAnalysis,
                      comparison: QuotaAnalysisRow?, events: [ResetCalendarEvent]) -> some View {
        let secondary = comparison.flatMap { other -> QuotaUsageAnalysis? in
            guard let otherTrend = other.trend(for: store.trendRange) else { return nil }
            return otherTrend.analysis(window: other.window, reading: other.reading, now: store.now)
        }
        let otherPoints = secondary?.points.filter { $0.at >= trend.from && $0.at <= trend.to } ?? []
        let markers = row.resetMarkers(in: events, from: trend.from, to: trend.to, now: store.now)
        let comparisonResets = comparison?.resetMarkers(in: events, from: trend.from, to: trend.to, now: store.now) ?? []
        let rawWindow = store.readingCache[row.account.id]?.reading?.windows.first { $0.id == row.window.id }
        let local = store.localHistoryEnabled && rawWindow?.usageTrend == nil && LocalQuotaHistory.canRecord(account: row.account, reading: row.reading)
        let chartLabel = "\(row.displayWindowTitle)，\(store.trendRange.title)剩余额度趋势，\(result.points.count) 个采样点，缺口保持断线。"
        return QuotaAnalysisChart(primary: QuotaSampleLookup.splitAtResets(result.points, resets: markers),
            secondary: QuotaSampleLookup.splitAtResets(otherPoints, resets: comparisonResets), resetDates: markers,
            from: trend.from, to: trend.to, primaryStale: result.status == "stale",
            secondaryStale: secondary?.status == "stale", chartLabel: chartLabel,
            primaryName: row.accountLabel, secondaryName: comparison?.accountLabel,
            origin: store.isDemo ? .demo : (local ? .local : .source),
            dateText: dateText, inspectionAt: $inspectionAt)
            .id(row.id + store.trendRange.rawValue)
    }

    private func recap(_ projection: QuotaAnalysisProjection) -> some View {
        let rows = projection.rows
        let preview = sharing == nil ? nil : summary(for: projection)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("用量复盘").font(.headline)
                Picker("复盘分组", selection: $grouping) {
                    ForEach(QuotaAnalysisGrouping.allCases) { value in Text(value.title).tag(value) }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).frame(maxWidth: 145)
                Spacer(minLength: 0)
                Menu {
                    Button("预览分享摘要") {
                        guard let value = summary(for: projection) else { return }
                        shareFeedback = nil
                        sharing = value.scope
                    }
                    .disabled(projection.selected == nil || (!selection.comparisonID.isEmpty && projection.comparison == nil))
                    Button("导出全部 CSV（含账号）") { prepareExport() }
                } label: {
                    Label("导出 CSV", systemImage: "square.and.arrow.up")
                } primaryAction: {
                    prepareExport()
                }
                .menuStyle(.button)
                .fixedSize()
                .disabled(rows.isEmpty || exporting)
                .help("点按钮导出全部账号。点箭头可预览不含账号名的分享摘要。")
            }
            if let preview, preview.scope == sharing {
                QuotaShareCard(text: preview.text, feedback: shareFeedback, copy: {
                    copySummary(preview)
                }, close: closeSummary)
                .onChange(of: preview.text) { _, _ in shareFeedback = nil }
            } else if sharing != nil {
                Text("所选窗口已变化，请重新打开分享摘要。")
                    .font(.caption).foregroundStyle(.secondary)
                    .onAppear(perform: closeSummary)
            }
            if grouping == .email {
                ForEach(QuotaAnalysisEmailGroup.make(rows: rows)) { group in
                    Text(group.title).font(.subheadline.weight(.semibold)).padding(.top, 4)
                        .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                    recapTable(group.rows)
                }
            } else {
                recapTable(rows)
            }
            Text("仅统计连续采样。各窗口独立计算，空缺以 — 表示。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .tokenSurface()
    }

    private func recapTable(_ rows: [QuotaAnalysisRow]) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            AnalysisTableHeader()
            ForEach(rows) { row in
                let value = row.summary(for: store.trendRange, now: store.now)
                let selected = row.account.id.uuidString == selection.accountID && row.semantics.selectionKey == selection.windowKey
                let rowLabel = "\(row.accountLabel)，\(row.displayWindowTitle)，查看用量分析"
                let rowValue = "消耗 \(AnalysisText.number(value.used))，覆盖 \(AnalysisText.percent(value.coveragePercent))，\(QuotaRecapCSV.statusLabel(value.status))"
                Button {
                    select(QuotaAnalysisSelection(accountID: row.account.id.uuidString, windowKey: row.semantics.selectionKey))
                } label: {
                    AnalysisTableRow(row: row, summary: value, selected: selected,
                                     date: value.observedAt.map(dateText) ?? "—")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(rowLabel))
                .accessibilityValue(Text(rowValue))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func restoreInitialSelection(rows: [QuotaAnalysisRow]) {
        guard store.profileGeneration == generation else { return }
        guard !hasStoredSelection, !rows.isEmpty else { return }
        hasStoredSelection = true
        if let row = rows.first {
            selection.accountID = row.account.id.uuidString; selection.windowKey = row.semantics.selectionKey
        }
        if !store.isDemo { selection.save(to: store.preferences) }
    }
    private func selectAccount(_ id: String, rows: [QuotaAnalysisRow]) {
        let key = rows.first(where: { $0.account.id.uuidString == id })?.semantics.selectionKey ?? ""
        select(QuotaAnalysisSelection(accountID: id, windowKey: key))
    }

    private func select(_ next: QuotaAnalysisSelection, resetInspection: Bool = true) {
        guard store.profileGeneration == generation else { return }
        hasStoredSelection = true
        selection = next
        if resetInspection { inspectionAt = nil }
        if !store.isDemo { next.save(to: store.preferences) }
    }
    private func summary(for projection: QuotaAnalysisProjection) -> QuotaShareSummary? {
        guard generation == store.profileGeneration, !store.isStopped,
              store.sessionIsChanging?() != true, !store.connecting,
              selection.comparisonID.isEmpty || projection.comparison != nil else { return nil }
        return QuotaShareSummary(primary: projection.selected, comparison: projection.comparison,
                                 generation: generation, range: store.trendRange, demo: store.isDemo, now: store.now)
    }

    private func copySummary(_ shown: QuotaShareSummary) {
        guard shown.scope == sharing, !exporting else { return }
        let current = summary(for: QuotaAnalysisProjection(store: store, selection: selection))
        guard shown == current else {
            shareFeedback = "记录已变化，请核对后再复制。"
            return
        }
        let copied = shown.copy(ifCurrent: current) { QuotaShareClipboard.put($0) }
        shareFeedback = copied ? "已复制到本机" : "未能复制，请重试。"
    }

    private func closeSummary() {
        sharing = nil
        shareFeedback = nil
    }

    private func prepareExport() {
        // A menu can stay open across account edits. Rebuild only on action.
        guard !exporting, generation == store.profileGeneration, !store.isStopped,
              store.sessionIsChanging?() != true, !store.connecting else { return }
        let rows = QuotaAnalysisProjection(store: store, selection: selection).rows
        guard !rows.isEmpty, let session = store.beginFileExport(generation: generation) else { return }
        closeSummary()
        exportSession = session
        let snapshot = rows, range = store.trendRange, now = store.now
        exportDocument = QuotaCSVDocument(text: QuotaRecapCSV.make(rows: snapshot, range: range, now: now))
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone; formatter.dateFormat = "yyyy-MM-dd"
        exportFilename = (store.isDemo ? "TokenBar-Demo-" : "TokenBar-") + range.rawValue + "-" + formatter.string(from: now) + ".csv"
        exportMessage = nil
        exporting = true
    }
    @discardableResult
    private func finishExport(_ session: FileExportSession?) -> Bool {
        guard let session else { return false }
        return store.finishFileExport(session)
    }
    private func dateText(_ date: Date) -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = timeZone
        formatter.dateFormat = store.trendRange == .hour ? "HH:mm" : "MM/dd HH:mm"
        return formatter.string(from: date)
    }
}

struct QuotaShareCard: View {
    let text: String
    let feedback: String?
    let copy: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("分享摘要").font(.subheadline.weight(.semibold))
                Spacer()
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("关闭分享摘要")
            }
            Text(verbatim: text)
                .font(.callout.monospacedDigit()).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.disabled)
                .accessibilityIdentifier("recap.share.text")
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack {
                    explanation
                    Spacer(minLength: 6)
                    copyButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    explanation
                    copyButton
                }
            }
        }
        .padding(12)
        .background(PanelStyle.secondarySurface, in: RoundedRectangle(cornerRadius: 8))
    }

    private var explanation: some View {
        Text(feedback ?? "不含账号名和具体时间。分享前请核对用量。")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var copyButton: some View {
        Button(action: copy) { Label("复制摘要", systemImage: "doc.on.doc") }
            .fixedSize()
            .help("仅复制上面的纯文本到本机剪贴板")
    }
}

private struct QuotaCSVDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    var text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
