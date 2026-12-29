import TokenBarWidgetShared
import SwiftUI

/// Missing history and a zero measured across a covered interval have different meanings.
enum AnalysisText {
    static func number(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        if value > 0 && value < 0.1 { return "<0.1" }
        return (value == 0 ? 0 : value).formatted(.number.precision(.fractionLength(0...1)))
    }

    static func percent(_ value: Double?, stale: Bool = false) -> String {
        guard let label = QuotaDisplay.percent(value) else { return "—" }
        return (stale ? "~" : "") + label
    }

    static func remaining(_ window: QuotaWindow, reading: AccountReading, at now: Date) -> String {
        guard [.connected, .stale, .unavailable, .awaitingClientRefresh].contains(reading.status),
              reading.reason != "invalid_data", reading.trustedObservation(at: now) != nil else { return "—" }
        return percent(window.remainingPercent, stale: !reading.isFresh(at: now))
    }

    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, (0...604_800).contains(seconds) else { return "—" }
        if seconds > 0 && seconds < 60 { return "不足 1 分钟" }
        let minutes = Int(seconds / 60)
        guard minutes >= 60 else { return "\(minutes) 分钟" }
        let part = minutes % 60
        return "\(minutes / 60) 小时" + (part == 0 ? "" : " \(part) 分")
    }

    static func guidance(direct: Bool, recording: Bool, loading: Bool, demo: Bool) -> String {
        if loading { return "正在读取所选时段的采样…" }
        if demo { return "演示账号不记录真实用量。" }
        if direct {
            return recording ? "本机趋势记录已开启，等待此窗口的有效采样。" : "可在设置中开启本机趋势记录，积累此窗口的采样。"
        }
        return "此来源暂未提供该时段的历史。可切换时段或选择其他额度窗口。"
    }
}

/// Keep the four fields in reading order when a narrow window needs two rows.
struct AnalysisColumns: Layout {
    var spacing: CGFloat = 10
    var controls = false
    private var threshold: CGFloat { controls ? 680 : 570 }

    private func widths(in width: CGFloat) -> [CGFloat] {
        if width < threshold { return Array(repeating: max(0, width - spacing) / 2, count: 2) }
        let available = width - 3 * spacing
        guard controls else { return Array(repeating: available / 4, count: 4) }
        let range = min(205, available * 0.26)
        let window = min(158, available * 0.17)
        let account = (available - range - window) / 2
        return [account, window, account, range]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? threshold
        let sizes = widths(in: width)
        let itemHeight = subviews.enumerated().map { index, view in
            view.sizeThatFits(.init(width: sizes[index % sizes.count], height: nil)).height
        }.max() ?? 0
        let rows = (subviews.count + sizes.count - 1) / sizes.count
        return CGSize(width: width, height: max(0, CGFloat(rows) * (itemHeight + spacing) - spacing))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = widths(in: bounds.width)
        let rows = max(1, (subviews.count + sizes.count - 1) / sizes.count)
        let dy = (bounds.height + spacing) / CGFloat(rows)
        var x = bounds.minX
        for (index, view) in subviews.enumerated() {
            let column = index % sizes.count
            if column == 0 { x = bounds.minX }
            let size = ProposedViewSize(width: sizes[column], height: max(0, dy - spacing))
            view.place(at: CGPoint(x: x, y: bounds.minY + CGFloat(index / sizes.count) * dy), anchor: .topLeading, proposal: size)
            x += sizes[column] + spacing
        }
    }
}

private struct AnalysisTableColumns<Identity: View>: View {
    let used: String
    let coverage: String
    let date: String
    let status: String
    let statusColor: Color
    @ViewBuilder let identity: () -> Identity

    var body: some View {
        HStack(spacing: 12) {
            identity().frame(maxWidth: .infinity, alignment: .leading)
            Text(used).frame(width: 102, alignment: .trailing)
            Text(coverage).frame(width: 68, alignment: .trailing)
            Text(date).frame(width: 98, alignment: .trailing)
            Text(status).foregroundStyle(statusColor).frame(width: 66, alignment: .trailing)
        }
        .lineLimit(1).monospacedDigit()
        .frame(minWidth: 610, maxWidth: .infinity)
    }
}

struct AnalysisTableHeader: View {
    var body: some View {
        ViewThatFits(in: .horizontal) {
            AnalysisTableColumns(used: "消耗（百分点）", coverage: "覆盖", date: "最近采样",
                                 status: "状态", statusColor: .secondary) {
                Text("账号 / 额度窗口")
            }
            HStack { Text("账号 / 额度窗口"); Spacer(); Text("状态") }
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(PanelStyle.secondarySurface, in: RoundedRectangle(cornerRadius: 6))
    }
}

struct AnalysisTableRow: View {
    let row: QuotaAnalysisRow
    let summary: QuotaRecapSummary
    let selected: Bool
    let date: String

    private var statusColor: Color { summary.status == "ready" ? PanelStyle.tint : .secondary }
    private var identity: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.accountLabel).font(.system(size: 12, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? PanelStyle.tint : Color.primary)
                .lineLimit(1).truncationMode(.middle)
            Text(row.account.displayService + " · " + row.displayWindowTitle)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
    }

    var body: some View {
        let used = AnalysisText.number(summary.used)
        let coverage = AnalysisText.percent(summary.coveragePercent)
        let status = QuotaRecapCSV.statusLabel(summary.status)
        ViewThatFits(in: .horizontal) {
            AnalysisTableColumns(used: used, coverage: coverage, date: date, status: status, statusColor: statusColor) {
                identity
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack { identity; Spacer(minLength: 6); Text(status).foregroundStyle(statusColor).fixedSize() }
                HStack {
                    Text("消耗 " + used + (summary.used == nil ? "" : " 个百分点"))
                    Spacer(minLength: 4)
                    Text("覆盖 " + coverage)
                    Spacer(minLength: 4)
                    Text(date)
                }
                .font(.caption).monospacedDigit()
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(selected ? PanelStyle.tint.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) {
            if selected { Capsule().fill(PanelStyle.tint).frame(width: 3).padding(.vertical, 7) }
        }
        .overlay(alignment: .bottom) { PanelStyle.border.frame(height: selected ? 0 : 0.5) }
        .contentShape(Rectangle())
        .help(row.accountLabel + " · " + row.displayWindowTitle)
        .accessibilityElement(children: .combine)
        .accessibilityHint("查看此窗口的用量分析")
    }
}
