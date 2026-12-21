import SwiftUI

/// Text alongside the meter exposes the same value to VoiceOver.
struct ContextMeter: View {
    let fraction: Double

    var body: some View {
        let tint: Color = fraction >= 0.95 ? .red : fraction >= 0.8 ? .orange : .blue
        Capsule().fill(Color.primary.opacity(0.12))
            .overlay {
                GeometryReader { bounds in
                    Capsule().fill(tint)
                        .frame(width: bounds.size.width * min(1, max(0, fraction)))
                }
            }
            .frame(height: 5)
            .accessibilityHidden(true)
    }
}
