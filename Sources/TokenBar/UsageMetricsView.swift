import SwiftUI

struct UsageMetricsView: View {
    let reading: AccountReading
    let now: Date
    var expanded = false

    var body: some View {
        let presentation = AccountReadingPresentation(reading: reading, at: now)
        let fresh = presentation.freshness == .fresh
        let observation = presentation.observation()
        VStack(alignment: .leading, spacing: 6) {
            ForEach(reading.usageMetrics ?? []) { metric in
                VStack(alignment: .leading, spacing: 3) {
                    Text(metric.label + " 已用 " + presentation.value(metric.displayValue))
                        .foregroundStyle(fresh ? .primary : .secondary)
                        .help(observation ?? metric.label)
                    if expanded {
                        Text("\(metric.startsAt.formatted(date: .abbreviated, time: .shortened)) — \(metric.endsAt.formatted(date: .abbreviated, time: .shortened))")
                            .foregroundStyle(.secondary)
                        if fresh {
                            Text("采样于 \(metric.observedAt.formatted(date: .abbreviated, time: .standard))")
                                .foregroundStyle(.tertiary)
                        } else if let observation {
                            Text(observation).foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
            }
        }
    }
}
