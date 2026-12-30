import AppKit
import Foundation
import TokenBarWidgetShared

/// A sharing scope never leaves this view. It is deliberately separate from
/// the public text, which is built only from fixed labels and numeric fields.
struct QuotaShareScope: Equatable {
    private struct Window: Equatable {
        let id: String
        let source: String
        let identity: String
        let email: String?
        let product: String?

        init(_ row: QuotaAnalysisRow) {
            id = row.id
            source = AccountEmail.sourceSignature(row.account)
            identity = QuotaInsightState.identity(row.account, reading: row.reading, fallback: nil)
            email = row.verifiedEmail
            product = row.product
        }
    }

    private let primary: Window
    private let comparison: Window?
    let generation: Int
    let range: QuotaHistoryRange
    let demo: Bool

    init?(primary: QuotaAnalysisRow?, comparison: QuotaAnalysisRow?, generation: Int,
          range: QuotaHistoryRange, demo: Bool) {
        guard let primary, primary.account.enabled else { return nil }
        if let comparison {
            guard comparison.account.enabled, primary.isComparable(to: comparison) else { return nil }
        }
        self.primary = Window(primary)
        self.comparison = comparison.map(Window.init)
        self.generation = generation
        self.range = range
        self.demo = demo
    }
}

struct QuotaShareSummary: Equatable {
    let text: String
    let scope: QuotaShareScope

    // The same rounded string may refer to a different sample. Compare
    // the original metrics as well before accepting a delayed copy action.
    private let measurements: [QuotaRecapSummary]

    init?(primary: QuotaAnalysisRow?, comparison: QuotaAnalysisRow?, generation: Int,
          range: QuotaHistoryRange, demo: Bool, now: Date) {
        guard let primary,
              let scope = QuotaShareScope(primary: primary, comparison: comparison,
                                          generation: generation, range: range, demo: demo) else { return nil }
        self.scope = scope
        let first = primary.summary(for: range, now: now)
        let second = comparison?.summary(for: range, now: now)
        measurements = [first, second].compactMap { $0 }
        let title = "TokenBar 用量复盘 · " + range.title + (demo ? " · 演示数据" : "")
        var lines = [title, "", Self.line("当前窗口", primary, first, range, now)]
        if let comparison, let second {
            lines.append(Self.line("对照窗口", comparison, second, range, now))
        }
        lines += ["", "仅统计连续采样，缺口未估算。时效以生成时为准。"]
        if comparison != nil {
            lines.append("两个窗口的额度基数和采样时段可能不同，分别计算。")
        }
        text = lines.joined(separator: "\n")
    }

    private static func amount(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0, value <= 9_007_199_254_740_991 else { return "—" }
        if value == 0 { return "0 个百分点" }
        if value < 0.1 { return "不足 0.1 个百分点" }
        let qualifier = (value * 10).rounded() / 10 == value ? "" : "约 "
        return qualifier + AnalysisText.number(value) + " 个百分点"
    }

    private static func age(_ at: Date?, now: Date) -> String {
        guard let at else { return "采样时间未知" }
        let seconds = now.timeIntervalSince(at)
        guard seconds.isFinite, seconds >= 0 else { return "采样时间待核对" }
        switch seconds {
        case ..<120: return "采样在 2 分钟内"
        case ..<900: return "采样距今 2 至 15 分钟"
        case ..<3600: return "采样距今 15 至 60 分钟"
        case ..<86400: return "采样距今 1 至 24 小时"
        default: return "采样已满一天"
        }
    }

    private static func line(_ label: String, _ row: QuotaAnalysisRow, _ value: QuotaRecapSummary,
                             _ range: QuotaHistoryRange, _ now: Date) -> String {
        let start = "- " + label + " · "
        guard !MenuReadingCache.blocksFallback(row.reading),
              let observed = row.reading.trustedObservation(at: now),
              let coverage = value.coverageSeconds, coverage.isFinite,
              (0...range.duration).contains(coverage), let percent = QuotaDisplay.percent(value.coveragePercent)
        else { return start + "未提供记录" }
        let state: String
        switch value.status {
        case "stale": state = "历史记录"
        case "collecting": state = "积累中"
        case "ready": state = coverage == 0 ? "积累中" : (coverage < range.duration ? "部分记录" : "已观测")
        default: return start + "未提供记录"
        }
        // Historical observation, not a rate or an extrapolated total.
        let used = amount(coverage > 0 ? value.used : nil)
        let sample = value.observedAt.map { min($0, observed, row.trend(for: range)?.observedAt ?? $0) }
        return start + [state, "已观测消耗 " + used, "覆盖 " + percent, age(sample, now: now)]
            .joined(separator: " · ")
    }

    /// Reject stale actions before touching the pasteboard. A later refresh,
    /// account switch, or range change must not silently substitute new text.
    @MainActor
    func copy(ifCurrent current: Self?, write: @MainActor (String) -> Bool) -> Bool {
        guard self == current else { return false }
        return write(text)
    }
}

@MainActor
enum QuotaShareClipboard {
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    static func put(_ text: String, on pasteboard: NSPasteboard = .general) -> Bool {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string), item.setData(Data(), forType: transient) else { return false }
        pasteboard.prepareForNewContents(with: [.currentHostOnly])
        return pasteboard.writeObjects([item])
    }
}
