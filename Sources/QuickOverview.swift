import SwiftUI

struct QuickOverview: View {
    @ObservedObject var model: DashboardModel
    let open: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Pass").font(.title2.bold())
                Spacer()
                Text(model.text("今日新增", "Today") + "  " + (model.days.last?.tokens ?? 0).formatted() + " tokens")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            if model.rows.isEmpty { Text(model.text("暂无会话", "No sessions")).foregroundStyle(.secondary) }
            ForEach(Array(model.rows.prefix(6))) { row in
                Button { open(row.id) } label: {
                    HStack(spacing: 10) {
                        Image(nsImage: ProviderIcon.image(for: row.provider)).resizable().frame(width: 24,height: 24)
                        Text(row.title).lineLimit(1)
                        Spacer()
                        if row.window > 0 {
                            let ratio = Double(row.used) / Double(row.window)
                            Text(ratio.formatted(.percent.precision(.fractionLength(0))))
                                .foregroundStyle(ratio >= 0.95 ? Color.red : ratio >= 0.8 ? .orange : .secondary)
                        }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Divider()
            Button(model.text("打开会话中心", "Open Session Center")) { open(nil) }.buttonStyle(.link)
        }.padding(18).frame(width: 340).fixedSize(horizontal: false, vertical: true)
    }
}
