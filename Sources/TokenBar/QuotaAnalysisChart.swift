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
    let primary: [QuotaBalancePoint]
    let secondary: [QuotaBalancePoint]
    let resetDates: [Date]
    let from: Date
    let to: Date
    let primaryStale: Bool
    let secondaryStale: Bool
    let chartLabel: String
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
        case .sample(let at): return primary.first { $0.at == at }
        }
    }

    var body: some View {
        let point = visiblePoint
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("剩余额度").font(.subheadline.weight(.semibold))
                Spacer()
                if let point {
                    Text("采样 " + dateText(point.at) + " · " + percent(point))
                        .monospacedDigit()
                } else {
                    Text("此处没有采样").foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 6) {
                VStack(alignment: .trailing) {
                    Text("100%")
                    Spacer()
                    Text("50%")
                    Spacer()
                    Text("0%")
                }
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                GeometryReader { geometry in
                    QuotaAnalysisPlot(primary: primary, secondary: secondary, resetDates: resetDates,
                        from: from, to: to, primaryStale: primaryStale, secondaryStale: secondaryStale,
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
            .frame(height: 186)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(chartLabel)
            .help("移动指针查看采样，点按保留选中的采样点")
            HStack {
                Text(dateText(from))
                Spacer()
                Text(dateText(to))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Slider(value: Binding(get: { Double(selectedIndex ?? 0) }, set: { value in
                guard !primary.isEmpty else { return }
                hover = .outside
                inspectionAt = primary[min(primary.count - 1, max(0, Int(value.rounded())))].at
            }), in: 0...Double(max(1, primary.count - 1)), step: 1)
            .disabled(primary.count < 2)
            .accessibilityLabel("查看真实采样点")
            .accessibilityValue(selectedIndex.map { dateText(primary[$0].at) + "，剩余 " + percent(primary[$0]) } ?? "暂无采样")
            if !resetDates.isEmpty {
                Text("虚线标出已记录的重置时间").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator, lineWidth: 0.5).allowsHitTesting(false) }
    }

    private func sample(at x: CGFloat, width: CGFloat) -> Date? {
        let plotWidth = width - 2 * QuotaAnalysisPlot.inset
        guard plotWidth > 0 else { return nil }
        return QuotaSampleLookup.hit(x: min(max(0, x - QuotaAnalysisPlot.inset), plotWidth), width: plotWidth,
                                     from: from, to: to, points: primary)
    }

    private func percent(_ point: QuotaBalancePoint) -> String {
        point.remaining.formatted(.number.precision(.fractionLength(0...1))) + "%"
    }
}

private struct QuotaAnalysisGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for part in [0.0, 0.25, 0.5, 0.75, 1.0] {
            let y = rect.minY + rect.height * part
            path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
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
private struct QuotaAnalysisDots: Shape {
    let points: [QuotaBalancePoint]
    let from: Date
    let to: Date
    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard to > from else { return path }
        for (index, point) in points.enumerated() {
            if index > 0 && point.connect && index < points.count - 1 && points[index + 1].connect { continue }
            let center = QuotaTrendLine.position(point, from: from, to: to, in: rect)
            path.addEllipse(in: CGRect(x: center.x - 2, y: center.y - 2, width: 4, height: 4))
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
    let primaryStale: Bool
    let secondaryStale: Bool
    let selectedPoint: QuotaBalancePoint?
    var body: some View {
        Canvas { context, size in
            guard size.width > 2 * Self.inset, size.height > 2 * Self.inset else { return }
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: Self.inset, dy: Self.inset)
            let grid = QuotaAnalysisGrid().path(in: rect)
            context.stroke(grid, with: .color(Color.primary.opacity(0.08)), lineWidth: 1)
            let resets = QuotaAnalysisResetLines(dates: resetDates, from: from, to: to).path(in: rect)
            context.stroke(resets, with: .color(Color.secondary.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
            let secondaryColor = secondaryStale ? Color.secondary.opacity(0.65) : Color.orange
            let primaryColor = primaryStale ? Color.secondary : Color.accentColor
            let secondaryLine = QuotaTrendLine(points: secondary, from: from, to: to).path(in: rect)
            let secondaryDots = QuotaAnalysisDots(points: secondary, from: from, to: to).path(in: rect)
            context.stroke(secondaryLine, with: .color(secondaryColor), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [5, 4]))
            context.fill(secondaryDots, with: .color(secondaryColor))
            let primaryLine = QuotaTrendLine(points: primary, from: from, to: to).path(in: rect)
            let primaryDots = QuotaAnalysisDots(points: primary, from: from, to: to).path(in: rect)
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
