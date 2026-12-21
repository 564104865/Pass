import SwiftUI

struct QuickOverview: View {
    @ObservedObject var model: DashboardModel
    let open: (String?) -> Void
    @FocusState private var focus: Focus?

    private enum Focus: Hashable {
        case source
        case session(String)
        case center
    }

    private var current: DashboardRow? {
        model.rows.first { $0.id == model.ringSessionID }
    }

    var body: some View {
        let recent = model.rows.lazy.filter { $0.id != model.ringSessionID }.prefix(3)
        VStack(alignment: .leading, spacing: 16) {
            header
            if let row = current {
                Button { open(row.id) } label: {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            icon(row, size: 34)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.displayTitle).font(.headline).lineLimit(1)
                                metadata(row)
                            }
                            Spacer(minLength: 0)
                            usage(row).font(.system(size: 21, weight: .semibold, design: .rounded))
                        }
                        if let ratio = fraction(row) {
                            ContextMeter(fraction: ratio).padding(.vertical, 2)
                            HStack {
                                Text(model.text("已用 ", "Used ") + row.used.formatted())
                                Spacer()
                                Text(model.text("剩余 ", "Free ") + max(0, row.window - row.used).formatted())
                            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }.padding(.horizontal, 8).padding(.vertical, 5)
                }.focused($focus, equals: .session(row.id))
            } else {
                Text(model.ringPinned ? model.text("固定会话暂不可用", "Pinned session unavailable")
                     : model.text("暂无可用的上下文数据", "No context data available"))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 52)
            }
            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.text("最近会话", "Recent Sessions"))
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.bottom, 3)
                    ForEach(Array(recent)) { row in
                        Button { open(row.id) } label: {
                            HStack(spacing: 10) {
                                icon(row, size: 23)
                                Text(row.displayTitle).font(.callout).lineLimit(1)
                                Spacer(minLength: 4)
                                usage(row).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            }.padding(.horizontal, 8).frame(height: 34)
                        }
                        .focused($focus, equals: .session(row.id))
                        .contextMenu {
                            if row.provider != "Antigravity" {
                                Button(model.text("固定到菜单栏", "Pin to Menu Bar")) {
                                    model.send(.toggleStatusSession, row.id)
                                }
                            }
                        }
                    }
                }
            }
            HStack {
                Button { open(nil) } label: {
                    Label(model.text("会话中心", "Session Center"), systemImage: "rectangle.split.2x1")
                        .padding(.horizontal, 8).frame(height: 30)
                }.focused($focus, equals: .center)
                Spacer()
                Button { model.send(.moreOptions) } label: {
                    Image(systemName: "ellipsis").frame(width: 34, height: 30)
                }.accessibilityLabel(model.text("更多", "More"))
            }.font(.callout.weight(.medium))
        }
        .defaultFocus($focus, .source)
        .buttonStyle(OverviewButtonStyle())
        .quietFocus()
        .padding(14)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.93))
        .environment(\.locale, Locale(identifier: model.english ? "en" : "zh-Hans"))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button { model.send(.chooseSource) } label: {
                HStack(spacing: 5) {
                    Image(systemName: model.ringPinned ? "pin.fill" : "circle.dotted")
                    Text(model.ringPinned ? model.text("已固定", "Pinned") : model.text("进度环来源", "Progress Ring"))
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }.frame(height: 26).padding(.horizontal, 8)
            }.focused($focus, equals: .source)
            Spacer(minLength: 0)
            if let day = model.days.last, Calendar.current.isDateInToday(day.day) {
                Text(model.text("今日 ", "Today ") + day.tokens.formatted() + " tokens")
                    .lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(.secondary)
                    .padding(.trailing, 8)
            }
        }.font(.caption.weight(.medium))
    }

    private func icon(_ row: DashboardRow, size: CGFloat) -> some View {
        Image(nsImage: ProviderIcon.image(for: row.provider))
            .resizable().scaledToFit().frame(width: size, height: size)
            .accessibilityLabel(row.provider)
    }

    private func metadata(_ row: DashboardRow) -> some View {
        let project = row.project.isEmpty ? "" : URL(fileURLWithPath: row.project).lastPathComponent
        return Text([row.provider, project].filter { !$0.isEmpty }.joined(separator: " · "))
            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
    }

    private func fraction(_ row: DashboardRow) -> Double? {
        guard row.provider != "Antigravity", row.window > 0, row.used >= 0 else { return nil }
        return Double(row.used) / Double(row.window)
    }

    @ViewBuilder private func usage(_ row: DashboardRow) -> some View {
        if let ratio = fraction(row) {
            Text(ratio, format: .percent.precision(.fractionLength(0))).fixedSize()
        } else {
            Text("—").accessibilityLabel(model.text("用量未知", "Usage unavailable"))
        }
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
    @Environment(\.isFocused) private var focused
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background(
                Color.primary.opacity(pressed ? 0.13 : hovered || focused ? 0.075 : 0),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(Rectangle())
            .passPointer()
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
    }
}


private extension View {
    @ViewBuilder func quietFocus() -> some View {
        if #available(macOS 14, *) { focusEffectDisabled() }
        else { self }
    }
}
