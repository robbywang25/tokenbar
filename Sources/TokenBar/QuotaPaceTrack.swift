import SwiftUI

extension QuotaCyclePace {
    /// The fill shows remaining allowance, so its reference must use the same scale.
    var expectedRemainingPercent: Double { 100 - elapsedPercent }

    var markerDescription: String {
        let precision = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...1))
        let expected = expectedRemainingPercent.formatted(precision)
        let difference = ((elapsedPercent - usedPercent) * 10).rounded() / 10
        let reference = "刻度为采样时的匀速余量 " + expected + "%"
        if difference == 0 { return reference + "，与实际余量相当" }
        let comparison = difference > 0 ? "，实际多 " : "，实际少 "
        return reference + comparison + abs(difference).formatted(precision) + " 个百分点"
    }
}

struct QuotaPaceTrack: View {
    let remainingPercent: Double
    let tint: Color
    let pace: QuotaCyclePace?

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.09))
                Capsule().fill(tint)
                    .frame(width: width * min(max(remainingPercent, 0), 100) / 100)
            }
            .overlay(alignment: .leading) {
                if let pace {
                    let position = width * pace.expectedRemainingPercent / 100
                    Capsule().fill(.primary)
                        .frame(width: 2, height: 8)
                        .background {
                            Capsule().fill(Color(nsColor: .controlBackgroundColor)).padding(-1)
                        }
                        .offset(x: min(max(0, position - 1), max(0, width - 2)))
                }
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}
