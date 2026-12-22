import SwiftUI
import Charts

// Isolate pointer updates from the full session list.
struct SessionTrend: View {
    let row: DashboardRow
    let english: Bool
    let blue: Color
    let muted: Color
    @State private var hoveredDate: Date?

    private var selected: UsagePoint? {
        guard let hoveredDate else { return nil }
        return row.samples.first { $0.date == hoveredDate }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text((english ? "Total  " : "累计用量  ") + (selected?.total ?? row.total).formatted())
                    .monospacedDigit()
                Spacer(minLength: 0)
                if let point = selected {
                    Text(point.date, format: .dateTime.month(.twoDigits).day().hour().minute())
                        .foregroundColor(blue)
                } else if let first = row.samples.first, let last = row.samples.last, first.date < last.date {
                    let minutes = max(1, Int(last.date.timeIntervalSince(first.date) / 60))
                    Text(english ? "Span: \(minutes) min" : "跨度 \(minutes) 分钟")
                }
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(muted).lineLimit(1).minimumScaleFactor(0.8)
            if row.samples.count > 1 {
                chart
            } else {
                Text(english ? "The trend appears after usage changes." : "用量变化后显示趋势")
                    .foregroundColor(muted).font(.callout).frame(maxHeight: .infinity)
            }
        }
    }

    private var chart: some View {
        Chart {
            ForEach(row.samples) { point in
                AreaMark(x: .value("Time", point.date), y: .value("Tokens", point.total))
                    .foregroundStyle(LinearGradient(colors: [blue.opacity(0.21), blue.opacity(0)],
                                                    startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Time", point.date), y: .value("Tokens", point.total))
                    .foregroundStyle(blue).lineStyle(StrokeStyle(lineWidth: 2.2, lineJoin: .round))
            }
            if let selected {
                RuleMark(x: .value("Time", selected.date))
                    .foregroundStyle(blue.opacity(0.4)).lineStyle(StrokeStyle(dash: [3, 2]))
            }
            if let point = selected ?? row.samples.last {
                PointMark(x: .value("Time", point.date), y: .value("Tokens", point.total))
                    .foregroundStyle(blue).symbolSize(45)
            }
        }
        .chartXAxis(.hidden).chartYAxis(.hidden)
        .chartOverlay { proxy in
            GeometryReader { bounds in
                Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                    guard case let .active(position) = phase else { hoveredDate = nil; return }
                    let frame = bounds[proxy.plotAreaFrame]
                    let x = max(0, min(position.x - frame.minX, frame.width))
                    guard let date: Date = proxy.value(atX: x) else { return }
                    let nearest = row.samples.min {
                        abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
                    }
                    if hoveredDate != nearest?.date { hoveredDate = nearest?.date }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityLabel(english ? "Context usage" : "上下文用量")
    }
}
