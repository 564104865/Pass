import SwiftUI

struct QuickOverview: View {
    @ObservedObject var model: DashboardModel
    let open: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            Divider().padding(.horizontal, 8)

            if model.rows.isEmpty {
                Label(model.text("暂无会话", "No sessions"), systemImage: "bubble.left")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 76)
            } else {
                VStack(spacing: 2) {
                    ForEach(model.rows.prefix(6)) { row in
                        Button { open(row.id) } label: { session(row) }
                            .help([row.title, row.model, row.project].filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                }
            }

            Divider().padding(.horizontal, 8)

            Button { open(nil) } label: {
                HStack {
                    Text(model.text("打开会话中心", "Open Session Center"))
                    Spacer(minLength: 8)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 8)
                .frame(minHeight: 28)
            }
        }
        .buttonStyle(OverviewButtonStyle())
        .padding(12)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.locale, Locale(identifier: model.english ? "en" : "zh-Hans"))
    }

    private var header: some View {
        HStack(alignment: .center) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 30, height: 30)
            Text("Pass")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 2) {
                Text(model.text("今日新增", "Added Today"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let today = model.days.last, Calendar.current.isDateInToday(today.day) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(today.tokens, format: .number)
                            .font(.callout.weight(.semibold).monospacedDigit())
                        Text("tokens")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("—")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(model.text("暂无数据", "Unavailable"))
                }
            }
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    private func session(_ row: DashboardRow) -> some View {
        HStack(spacing: 9) {
            Image(nsImage: ProviderIcon.image(for: row.provider))
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .truncationMode(.tail)
                HStack(spacing: 4) {
                    Text(row.provider).fixedSize()
                    if !row.project.isEmpty {
                        Text("·")
                        Text(URL(fileURLWithPath: row.project).lastPathComponent).truncationMode(.middle)
                    }
                    if row.activity != .distantPast {
                        Text("·")
                        Text(row.activity, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                            .fixedSize()
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)

            usage(row)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(minHeight: 48)
    }

    private func usage(_ row: DashboardRow) -> some View {
        VStack(alignment: .trailing, spacing: 5) {
            if row.provider != "Antigravity", row.window > 0, row.used >= 0 {
                let ratio = Double(row.used) / Double(row.window)
                let tint: Color = ratio >= 0.95 ? .red : ratio >= 0.8 ? .orange : .accentColor

                Text(ratio, format: .percent.precision(.fractionLength(0)))
                    .foregroundStyle(ratio >= 0.8 ? tint : Color.primary)

                Capsule()
                    .fill(Color.primary.opacity(0.12))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(tint)
                            .frame(width: 54 * min(ratio, 1))
                    }
                    .frame(width: 54, height: 3)
                    .accessibilityHidden(true)
            } else {
                Text("—")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(model.text("用量未知", "Usage unavailable"))
            }
        }
        .font(.system(size: 11, weight: .semibold).monospacedDigit())
        .frame(minWidth: 54, alignment: .trailing)
    }
}

private struct OverviewButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(OverviewButtonHighlight(pressed: configuration.isPressed))
    }
}

private struct OverviewButtonHighlight: ViewModifier {
    let pressed: Bool
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background(
                Color.primary.opacity(pressed ? 0.13 : hovered ? 0.075 : 0),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
    }
}
