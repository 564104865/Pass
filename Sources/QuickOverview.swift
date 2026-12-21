import SwiftUI

struct QuickOverview: View {
    @ObservedObject var model: DashboardModel
    let open: (String?) -> Void
    @FocusState private var focus: Focus?
    @State private var enteredActions = false

    private enum Focus: Hashable {
        case header
        case session(String)
        case center
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            focusAnchor
            Divider().padding(.horizontal, 8)

            if model.rows.isEmpty {
                Label(model.text("暂无会话", "No sessions"), systemImage: "bubble.left")
                    .font(.callout)
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(maxWidth: .infinity, minHeight: 76)
            } else {
                VStack(spacing: 2) {
                    ForEach(model.rows.prefix(6)) { row in
                        Button { open(row.id) } label: { session(row) }
                            .focused($focus, equals: .session(row.id))
                    }
                }
            }

            Divider().padding(.horizontal, 8)

            Button { open(nil) } label: {
                HStack(spacing: 8) {
                    Text(model.text("打开会话中心", "Open Session Center"))
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .accessibilityHidden(true)
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .frame(minHeight: 32)
            }
            .focused($focus, equals: .center)
        }
        .defaultFocus($focus, enteredActions ? nil : .header)
        .onChange(of: focus) { newFocus in
            if let newFocus, newFocus != .header { enteredActions = true }
        }
        .buttonStyle(OverviewButtonStyle())
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 376)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.locale, Locale(identifier: model.english ? "en" : "zh-Hans"))
    }

    @ViewBuilder
    private var focusAnchor: some View {
        // Start at the heading, then keep the key loop on the actions.
        if #available(macOS 14, *) {
            header
                .focusable(!enteredActions)
                .focused($focus, equals: .header)
                .focusEffectDisabled()
        } else {
            header
                .focusable(!enteredActions)
                .focused($focus, equals: .header)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            Text("Pass")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 2) {
                Text(model.text("今日新增", "Added Today"))
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                if let today = model.days.last, Calendar.current.isDateInToday(today.day) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(today.tokens, format: .number)
                            .font(.callout.weight(.semibold).monospacedDigit())
                        Text("tokens")
                            .font(.caption)
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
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
        .padding(.vertical, 3)
    }

    private func session(_ row: DashboardRow) -> some View {
        HStack(spacing: 11) {
            Image(nsImage: ProviderIcon.image(for: row.provider))
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(row.displayTitle)
                    .font(.callout.weight(.semibold))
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
                .font(.caption)
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)

            usage(row)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .frame(minHeight: 50)
    }

    private func usage(_ row: DashboardRow) -> some View {
        VStack(alignment: .trailing, spacing: 5) {
            if row.provider != "Antigravity", row.window > 0, row.used >= 0 {
                let ratio = Double(row.used) / Double(row.window)
                let tint: Color = ratio >= 0.95 ? .red : ratio >= 0.8 ? .orange : .accentColor

                Text(ratio, format: .percent.precision(.fractionLength(0)))
                    .foregroundStyle(.primary)

                Capsule()
                    .fill(Color.primary.opacity(0.16))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(tint)
                            .frame(width: 54 * min(ratio, 1))
                    }
                    .frame(width: 54, height: 4)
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
            .passPointer()
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
    }
}
