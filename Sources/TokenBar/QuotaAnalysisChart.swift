import SwiftUI

/// The hit area uses the same time axis as the plot. A break in the series can
/// only be inspected near its observed endpoints, never as a made-up balance.
enum QuotaSampleLookup {
    static func splitAtResets(_ points: [QuotaBalancePoint], resets: [Date]) -> [QuotaBalancePoint] {
        guard points.count > 1, !resets.isEmpty else { return points }
        var result = points
        for index in 1..<points.count where points[index].connect {
            if resets.contains(where: { $0 > points[index - 1].at && $0 <= points[index].at }) {
                result[index].connect = false
            }
        }
        return result
    }

    static func closestIndex(to time: Date, in points: [QuotaBalancePoint]) -> Int? {
        guard !points.isEmpty else { return nil }
        var lower = 0
        var upper = points.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if points[middle].at < time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        guard lower > 0 else { return 0 }
        guard lower < points.count else { return lower - 1 }
        return time.timeIntervalSince(points[lower - 1].at) <= points[lower].at.timeIntervalSince(time) ? lower - 1 : lower
    }

    static func exact(at time: Date, in points: [QuotaBalancePoint]) -> QuotaBalancePoint? {
        guard let index = closestIndex(to: time, in: points), points[index].at == time else { return nil }
        return points[index]
    }

    static func hit(x: CGFloat, width: CGFloat, from: Date, to: Date, points: [QuotaBalancePoint]) -> Date? {
        let span = to.timeIntervalSince(from)
        guard width.isFinite, width > 0, x.isFinite, (0...width).contains(x), span > 0 else { return nil }
        let time = from.addingTimeInterval(Double(x / width) * span)
        guard let index = closestIndex(to: time, in: points) else { return nil }
        let point = points[index]
        let offset = time.timeIntervalSince(point.at)
        if abs(offset) * Double(width) / span <= 7 { return point.at }
        if offset < 0, index > 0, point.connect { return point.at }
        if offset > 0, index + 1 < points.count, points[index + 1].connect { return point.at }
        return nil
    }
}

struct QuotaAnalysisChart: View {
    enum Origin: String {
        case source = "采样"
        case local = "本机采样"
        case demo = "演示数据"
    }

    let primary: [QuotaBalancePoint]
    let secondary: [QuotaBalancePoint]
    let resetDates: [Date]
    let from: Date
    let to: Date
    let primaryStale: Bool
    let secondaryStale: Bool
    let chartLabel: String
    let primaryName: String
    let secondaryName: String?
    let origin: Origin
    let dateText: (Date) -> String
    @Binding var inspectionAt: Date?

    private enum Hover: Equatable {
        case outside, gap, sample(Date)
    }
    @State private var hover: Hover = .outside

    private var selectedIndex: Int? {
        if let inspectionAt { return QuotaSampleLookup.closestIndex(to: inspectionAt, in: primary) }
        return primary.indices.last
    }

    private var visiblePoint: QuotaBalancePoint? {
        switch hover {
        case .outside: return selectedIndex.map { primary[$0] }
        case .gap: return nil
        case .sample(let at): return QuotaSampleLookup.exact(at: at, in: primary)
        }
    }

    var body: some View {
        let point = visiblePoint
        let match = point.flatMap { QuotaSampleLookup.exact(at: $0.at, in: secondary) }
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("剩余额度趋势").font(.headline)
                if primaryStale { Text("历史记录").foregroundStyle(.secondary) }
                Spacer(minLength: 4)
                Text(origin.rawValue + " · \(primary.count) 个点")
                    .monospacedDigit().fontWeight(origin == .demo ? .semibold : .regular)
                    .foregroundStyle(origin == .demo ? PanelStyle.caution : Color.secondary)
            }
            legend(name: primaryName, color: primaryColor, point: point, stale: primaryStale, dashed: false)
            if let secondaryName {
                legend(name: secondaryName, color: secondaryColor, point: match ?? secondary.last, stale: secondaryStale,
                       dashed: true, showLatest: match == nil)
            }
            HStack(spacing: 8) {
                VStack(alignment: .trailing, spacing: 0) {
                    ForEach([100, 75, 50, 25, 0], id: \.self) { percent in
                        if percent != 100 { Spacer() }
                        Text("\(percent)%")
                    }
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
                GeometryReader { geometry in
                    QuotaAnalysisPlot(primary: primary, secondary: secondary, resetDates: resetDates,
                        from: from, to: to, primaryColor: primaryColor, secondaryColor: secondaryColor,
                        selectedPoint: point)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                let at = sample(at: location.x, width: geometry.size.width)
                                let next = at.map(Hover.sample) ?? .gap
                                if next != hover { hover = next }
                            case .ended: hover = .outside
                            }
                        }
                        .onTapGesture { location in
                            if let at = sample(at: location.x, width: geometry.size.width) { inspectionAt = at }
                        }
                }
            }
            .frame(height: 168)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(origin.rawValue + "，" + chartLabel)
            .help("移动指针查看采样，点按保留选中的采样点")
            HStack {
                Text(dateText(from))
                Spacer()
                Text(dateText(from.addingTimeInterval(to.timeIntervalSince(from) / 2)))
                Spacer()
                Text(dateText(to))
            }
            .padding(.leading, 42)
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if primary.count > 1 {
                HStack(spacing: 12) {
                    Slider(value: Binding(get: { Double(selectedIndex ?? 0) }, set: { value in
                        guard !primary.isEmpty else { return }
                        hover = .outside
                        inspectionAt = primary[min(primary.count - 1, max(0, Int(value.rounded())))].at
                    }), in: 0...Double(max(1, primary.count - 1)), step: 1)
                    .controlSize(.small)
                    .accessibilityLabel(origin == .demo ? "查看演示采样点" : "查看真实采样点")
                    .accessibilityValue(selectedIndex.map { dateText(primary[$0].at) + "，剩余 " + percent(primary[$0]) } ?? "暂无采样")
                    Button("回到最新") {
                        inspectionAt = nil
                        hover = .outside
                    }
                    .controlSize(.small)
                    .disabled(inspectionAt == nil)
                }
            }
            if !primary.dropFirst().contains(where: \.connect) {
                Label("连续采样不足，暂时只能查看单个采样点。", systemImage: "clock")
                    .foregroundStyle(.secondary)
            } else if !resetDates.isEmpty || secondaryName != nil {
                Text((resetDates.isEmpty ? "" : "竖虚线标出重置时刻。") + (secondaryName == nil ? "" : "对比比例按各自套餐计算，仅对齐同时刻的采样。"))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .tokenSurface(padding: 14)
    }

    private var primaryColor: Color { primaryStale ? .secondary : PanelStyle.tint }
    private var secondaryColor: Color { secondaryStale ? .secondary.opacity(0.7) : PanelStyle.caution }

    private func legend(name: String, color: Color, point: QuotaBalancePoint?, stale: Bool, dashed: Bool,
                        showLatest: Bool = false) -> some View {
        HStack(spacing: 8) {
            Path { path in
                path.move(to: .init(x: 0, y: 4))
                path.addLine(to: .init(x: 22, y: 4))
            }
            .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: dashed ? [4, 4] : []))
            .frame(width: 22, height: 8)
            .accessibilityHidden(true)
            Text(name).font(.system(size: 12, weight: .medium))
                .lineLimit(1).truncationMode(.middle).help(name)
            Spacer(minLength: 4)
            if let point {
                Text((showLatest ? "最近 " : "") + dateText(point.at))
                    .foregroundStyle(.secondary).fixedSize()
                Text(AnalysisText.percent(point.remaining, stale: stale))
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(color).fixedSize()
            } else {
                Text(dashed ? "时段内无采样" : "此处没有采样").foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .accessibilityElement(children: .combine)
    }

    private func sample(at x: CGFloat, width: CGFloat) -> Date? {
        let plotWidth = width - 2 * QuotaAnalysisPlot.inset
        guard plotWidth > 0 else { return nil }
        return QuotaSampleLookup.hit(x: min(max(0, x - QuotaAnalysisPlot.inset), plotWidth), width: plotWidth,
                                     from: from, to: to, points: primary)
    }

    private func percent(_ point: QuotaBalancePoint) -> String {
        AnalysisText.percent(point.remaining, stale: primaryStale)
    }
}

private struct QuotaAnalysisResetLines: Shape {
    let dates: [Date]
    let from: Date
    let to: Date
    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard to > from else { return path }
        for date in dates {
            let x = rect.minX + rect.width * date.timeIntervalSince(from) / to.timeIntervalSince(from)
            path.move(to: CGPoint(x: x, y: rect.minY)); path.addLine(to: CGPoint(x: x, y: rect.maxY))
        }
        return path
    }
}
private struct QuotaAnalysisPlot: View {
    // Leave room for an entire endpoint dot at 0%, 100%, or either time boundary.
    static let inset: CGFloat = 4.5
    let primary: [QuotaBalancePoint]
    let secondary: [QuotaBalancePoint]
    let resetDates: [Date]
    let from: Date
    let to: Date
    let primaryColor: Color
    let secondaryColor: Color
    let selectedPoint: QuotaBalancePoint?
    var body: some View {
        Canvas { context, size in
            guard size.width > 2 * Self.inset, size.height > 2 * Self.inset else { return }
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: Self.inset, dy: Self.inset)
            let grid = QuotaTrendGrid(fractions: [0, 0.25, 0.5, 0.75, 1]).path(in: rect)
            context.stroke(grid, with: .color(Color.primary.opacity(0.08)), lineWidth: 1)
            let resets = QuotaAnalysisResetLines(dates: resetDates, from: from, to: to).path(in: rect)
            context.stroke(resets, with: .color(Color.secondary.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
            let area = QuotaTrendArea(points: primary, from: from, to: to).path(in: rect)
            context.fill(area, with: .linearGradient(Gradient(colors: [primaryColor.opacity(0.16), primaryColor.opacity(0.01)]),
                startPoint: .init(x: rect.minX, y: rect.minY), endPoint: .init(x: rect.minX, y: rect.maxY)))
            let secondaryLine = QuotaTrendLine(points: secondary, from: from, to: to).path(in: rect)
            let secondaryDots = QuotaTrendDots(points: secondary, from: from, to: to).path(in: rect)
            context.stroke(secondaryLine, with: .color(secondaryColor), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [5, 4]))
            context.fill(secondaryDots, with: .color(secondaryColor))
            let primaryLine = QuotaTrendLine(points: primary, from: from, to: to).path(in: rect)
            let primaryDots = QuotaTrendDots(points: primary, from: from, to: to).path(in: rect)
            context.stroke(primaryLine, with: .color(primaryColor), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            context.fill(primaryDots, with: .color(primaryColor))
            if let selectedPoint, to > from {
                let center = QuotaTrendLine.position(selectedPoint, from: from, to: to, in: rect)
                var rule = Path()
                rule.move(to: CGPoint(x: center.x, y: rect.minY))
                rule.addLine(to: CGPoint(x: center.x, y: rect.maxY))
                context.stroke(rule, with: .color(primaryColor.opacity(0.4)), lineWidth: 1)
                let dot = Path(ellipseIn: CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7))
                context.fill(dot, with: .color(primaryColor))
                context.stroke(dot, with: .color(Color(nsColor: .controlBackgroundColor)), lineWidth: 1.5)
            }
        }
    }
}
