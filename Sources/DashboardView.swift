import AppKit
import Charts
import SwiftUI

struct DashboardView: View {
    @ObservedObject var model: DashboardModel

    @State private var filter: SessionFilter = .all
    @State private var query = ""
    @State private var selection: DashboardRow.ID?
    @State private var showingHistory = false
    @State private var sortByRemaining = false
    @State private var trend: Trend = .context

    var body: some View {
        let rows = visibleRows
        let groups = projectGroups(rows)
        let firstID = groups.first?.rows.first?.id
        return VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                sidebar.frame(minWidth: 165, idealWidth: 182, maxWidth: 220)
                sessions(groups)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .frame(minWidth: 305, idealWidth: 350, maxWidth: 460)
                detail.frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 1000, minHeight: 620)
        .environment(\.locale, Locale(identifier: model.english ? "en" : "zh-Hans"))
        .onAppear { reconcileSelection(rows.map(\.id), firstID: firstID) }
        .onChange(of: rows.map(\.id)) { ids in reconcileSelection(ids, firstID: firstID) }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "rectangle.split.3x1")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 30, height: 30)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            Text(tr("Session Center", "会话中心"))
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button { model.send(.refresh) } label: {
                Label(tr("Refresh", "刷新"), systemImage: "arrow.clockwise")
            }
            Button { model.send(.settings) } label: {
                Label(tr("Settings", "设置"), systemImage: "gearshape")
            }
            Menu {
                Button(tr("Check for Updates", "检查更新")) { model.send(.update) }
                Button(model.english ? "切换至中文" : "Switch to English") { model.send(.language) }
            } label: {
                Label(tr("More", "更多"), systemImage: "ellipsis.circle")
            }
            .fixedSize()
        }
        .controlSize(.regular)
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(.bar)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 3) {
                sidebarHeading(tr("Library", "会话库"))
                ForEach(SessionFilter.allCases) { item in
                    sidebarButton(
                        item.title(english: model.english),
                        icon: item.icon,
                        count: model.rows.lazy.filter(item.includes).count,
                        selected: !showingHistory && filter == item
                    ) {
                        showingHistory = false
                        filter = item
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 3) {
                sidebarHeading(tr("Activity", "活动"))
                sidebarButton(
                    tr("Handoff History", "交接历史"),
                    icon: "clock.arrow.circlepath",
                    count: nil,
                    selected: showingHistory
                ) { showingHistory = true }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial)
    }

    private func sidebarHeading(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.bottom, 4)
    }

    private func sidebarButton(
        _ title: String, icon: String, count: Int?, selected: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 16)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
                if let count {
                    Text(count.formatted())
                        .monospacedDigit()
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.14))
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func sessions(_ groups: [ProjectGroup]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(tr("Search sessions", "搜索会话"), text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tr("Clear Search", "清除搜索"))
                }
                Menu {
                    Picker(tr("Sort", "排序"), selection: $sortByRemaining) {
                        Text(tr("Recent activity", "最近活跃")).tag(false)
                        Text(tr("Least remaining", "剩余比例从低到高")).tag(true)
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(tr("Sort within groups", "组内排序"))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .padding(9)
            Divider()

            if groups.isEmpty {
                emptyState(
                    query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? tr("No sessions", "暂无会话") : tr("No matching sessions", "没有匹配的会话"),
                    icon: query.isEmpty ? "tray" : "magnifyingglass"
                )
            } else {
                ScrollViewReader { proxy in
                    List(selection: listSelection) {
                        ForEach(groups) { group in
                            Section {
                                ForEach(group.rows) { row in
                                    sessionRow(row).id(row.id).tag(row.id)
                                }
                            } header: {
                                HStack(spacing: 6) {
                                    Image(systemName: "folder").accessibilityHidden(true)
                                    Text(projectName(group.id.path))
                                        .fontWeight(.semibold)
                                        .layoutPriority(1)
                                    Spacer(minLength: 4)
                                    Text(groupTitle(group.id.priority))
                                        .foregroundStyle(.secondary)
                                }
                                .font(.caption)
                                .lineLimit(1)
                                .help(group.id.path)
                            }
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: false))
                    .onChange(of: selection) { id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sessionRow(_ row: DashboardRow) -> some View {
        HStack(spacing: 8) {
            providerIcon(row.provider, size: 26)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(sessionTitle(row))
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if row.favorite {
                        Image(systemName: "star.fill").font(.caption)
                            .accessibilityLabel(tr("Favorite", "已收藏"))
                    }
                    if row.pinned {
                        Image(systemName: "pin.fill").font(.caption)
                            .accessibilityLabel(tr("Pinned", "已置顶"))
                    }
                    Text(row.activity, style: .relative)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
                HStack(spacing: 5) {
                    Text(row.provider)
                    Text("·").accessibilityHidden(true)
                    Image(systemName: statusIcon(row))
                        .foregroundStyle(statusColor(row))
                        .accessibilityHidden(true)
                    Text(statusTitle(row))
                    Spacer(minLength: 0)
                    if let fraction = usageFraction(row) {
                        miniUsage(fraction)
                            .layoutPriority(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func providerIcon(_ name: String, size: CGFloat) -> some View {
        Image(nsImage: ProviderIcon.image(for: name))
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private var detail: some View {
        VStack(spacing: 0) {
            if !model.notice.isEmpty || model.releasePage != nil {
                HStack {
                    if !model.notice.isEmpty { Label(model.notice, systemImage: "info.circle") }
                    if let url = model.releasePage {
                        Link(tr("View release", "打开发布页"), destination: url)
                    }
                }
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 9)
                    .background(Color.accentColor.opacity(0.1))
            }
            if showingHistory {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Text(tr("Handoff History", "交接历史")).font(.title2.weight(.semibold))
                            Spacer()
                            Button(tr("Clear History", "清除历史")) { model.send(.clearHistory) }
                        }
                        historyEntries(model.history)
                    }
                    .padding(20)
                    .frame(maxWidth: 900)
                    .frame(maxWidth: .infinity)
                }
            } else if let row = selectedRow {
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            sessionHeader(row)
                            if isAntigravity(row) {
                                Text(tr(
                                    "Session metadata only. Copy the handoff into a new chat.",
                                    "仅提供会话信息，可复制交接指令到新会话。"
                                ))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            } else {
                                usageCard(row)
                                trendCard(row)
                            }
                            linksCard(row)
                            card(tr("Session History", "会话历史")) { historyEntries(row.history) }
                        }
                        .padding(16)
                        .frame(maxWidth: 900)
                        .frame(maxWidth: .infinity)
                    }
                    .id(row.id)
                    Divider()
                    sessionActions(row)
                }
            } else {
                emptyState(tr("Select a session", "选择一个会话"), icon: "rectangle.split.2x1")
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func sessionHeader(_ row: DashboardRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 5) {
                Text(sessionTitle(row))
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                iconAction(
                    row.favorite ? tr("Remove Favorite", "取消收藏") : tr("Add Favorite", "收藏"),
                    icon: row.favorite ? "star.fill" : "star", active: row.favorite
                ) { model.send(.favorite, row.id) }
                iconAction(
                    row.pinned ? tr("Unpin", "取消置顶") : tr("Pin", "置顶"),
                    icon: row.pinned ? "pin.fill" : "pin", active: row.pinned
                ) { model.send(.pin, row.id) }
                if !isAntigravity(row) {
                    iconAction(
                        row.ignored ? tr("Stop Ignoring", "取消忽略") : tr("Ignore", "忽略"),
                        icon: row.ignored ? "eye.slash.fill" : "eye.slash", active: row.ignored
                    ) { model.send(.ignore, row.id) }
                }
            }
            HStack(spacing: 7) {
                HStack(spacing: 4) {
                    providerIcon(row.provider, size: 18)
                    Text(row.provider).fontWeight(.semibold).foregroundStyle(.primary)
                }
                if !row.model.isEmpty {
                    Text("·").accessibilityHidden(true)
                    Text(row.model)
                }
                Spacer()
                Label(statusTitle(row), systemImage: statusIcon(row))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(statusColor(row))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(statusColor(row).opacity(0.11), in: Capsule())
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            if !row.project.isEmpty {
                Label(row.project, systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.project)
                    .textSelection(.enabled)
            }
        }
    }

    private func iconAction(
        _ title: String, icon: String, active: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .foregroundStyle(active ? Color.accentColor : Color.primary)
                .frame(minWidth: 21)
        }
        .buttonStyle(.bordered)
        .help(title)
        .accessibilityLabel(title)
    }

    private func sessionActions(_ row: DashboardRow) -> some View {
        HStack(spacing: 8) {
            if row.busy {
                ProgressView().controlSize(.small)
                Text(tr("Session busy", "会话忙碌")).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if !isAntigravity(row) {
                Button {
                    sendSessionAction(.resume, id: row.id)
                } label: {
                    Label(tr("Resume", "续接"), systemImage: "play")
                }
                .disabled(row.busy)
            }
            Button {
                sendSessionAction(.immediate, id: row.id)
            } label: {
                if isAntigravity(row) {
                    Label(tr("Copy Handoff Instructions", "复制交接指令"), systemImage: "doc.on.doc")
                } else {
                    Label(tr("Handoff Now", "立即交接"), systemImage: "arrow.right.circle")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(row.busy)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.bar)
    }

    private func sendSessionAction(_ action: DashboardAction, id: DashboardRow.ID) {
        guard let row = model.rows.first(where: { $0.id == id }), !row.busy else { return }
        model.send(action, id)
    }

    private func usageCard(_ row: DashboardRow) -> some View {
        card(tr("Context Usage", "上下文用量")) {
            if let fraction = usageFraction(row) {
                HStack(alignment: .firstTextBaseline) {
                    Text(usagePercentage(fraction))
                        .font(.title.weight(.semibold).monospacedDigit())
                        .foregroundStyle(usageColor(fraction))
                    Spacer()
                    Text("\(max(0, row.used).formatted()) / \(row.window.formatted())")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                usageBar(fraction, height: 6)
                    .accessibilityHidden(true)
            } else {
                Text(tr("Context window unavailable", "暂无上下文窗口数据"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Divider()
            HStack(alignment: .top, spacing: 12) {
                metric(tr("Total Tokens", "累计 Token"), row.total)
                metric(tr("Requests", "请求"), row.requests)
                metric(tr("Compactions", "压缩"), row.compactions)
            }
        }
    }

    private func isAntigravity(_ row: DashboardRow) -> Bool {
        row.provider == "Antigravity"
    }

    private func usageFraction(_ row: DashboardRow) -> Double? {
        guard !isAntigravity(row), row.window > 0 else { return nil }
        return Double(max(0, row.used)) / Double(row.window)
    }

    private func usageColor(_ fraction: Double) -> Color {
        if fraction >= 0.95 { return .red }
        if fraction >= 0.8 { return .orange }
        return .accentColor
    }

    private func usagePercentage(_ fraction: Double) -> String {
        fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    private func usageBar(_ fraction: Double, height: CGFloat) -> some View {
        GeometryReader { geometry in
            Capsule()
                .fill(Color.primary.opacity(0.15))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(usageColor(fraction))
                        .frame(width: geometry.size.width * CGFloat(min(fraction, 1)))
                }
        }
        .frame(height: height)
    }

    private func miniUsage(_ fraction: Double) -> some View {
        HStack(spacing: 4) {
            usageBar(fraction, height: 3)
                .frame(width: 24)
            Text(usagePercentage(fraction))
                .font(.caption2.monospacedDigit())
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("Context used", "已用上下文"))
        .accessibilityValue(usagePercentage(fraction))
    }

    private func metric(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value.formatted()).font(.headline.monospacedDigit())
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func trendCard(_ row: DashboardRow) -> some View {
        card(tr("Usage Trend", "用量趋势")) {
            if row.samples.isEmpty {
                Text(tr("No usage samples yet", "暂无用量采样"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Picker(tr("Metric", "指标"), selection: $trend) {
                    Text(tr("Context", "上下文")).tag(Trend.context)
                    Text(tr("Total Tokens", "累计 Token")).tag(Trend.total)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 250)
                usageChart(row.samples.sorted { $0.date < $1.date })
            }
        }
    }

    private func usageChart(_ samples: [UsagePoint]) -> some View {
        let date = tr("Time", "时间")
        let tokens = tr("Tokens", "Token")
        let context = tr("Used", "已用")
        let limit = tr("Window", "窗口")
        let singleWindowSample = samples.lazy.filter { $0.window > 0 }.prefix(2).count == 1

        return Chart(samples) { sample in
            if trend == .context {
                if sample.window > 0 {
                    LineMark(x: .value(date, sample.date), y: .value(tokens, sample.window), series: .value(tokens, limit))
                        .foregroundStyle(by: .value(tokens, limit))
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    if singleWindowSample {
                        PointMark(x: .value(date, sample.date), y: .value(tokens, sample.window))
                            .foregroundStyle(by: .value(tokens, limit))
                    }
                }
                LineMark(x: .value(date, sample.date), y: .value(tokens, max(0, sample.used)), series: .value(tokens, context))
                    .foregroundStyle(by: .value(tokens, context))
                if samples.count == 1 {
                    PointMark(x: .value(date, sample.date), y: .value(tokens, max(0, sample.used)))
                        .foregroundStyle(by: .value(tokens, context))
                }
            } else {
                LineMark(x: .value(date, sample.date), y: .value(tokens, max(0, sample.total)))
                    .foregroundStyle(Color.accentColor)
                if samples.count == 1 {
                    PointMark(x: .value(date, sample.date), y: .value(tokens, max(0, sample.total)))
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .chartForegroundStyleScale([context: Color.accentColor, limit: Color.secondary])
        .chartLegend(trend == .context ? .visible : .hidden)
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let count = value.as(Double.self) {
                        Text(count.formatted(.number.notation(.compactName).locale(Locale(identifier: model.english ? "en" : "zh-Hans"))))
                    }
                }
            }
        }
        .frame(height: 150)
        .accessibilityLabel(tr("Usage Trend", "用量趋势"))
    }

    private func linksCard(_ row: DashboardRow) -> some View {
        let ids = Set(row.links)
        let linked = model.rows.filter { $0.id != row.id && ids.contains($0.id) }
        return card(tr("Related Sessions", "关联会话")) {
            if linked.isEmpty {
                Text(tr("No related sessions available", "暂无可查看的关联会话"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(linked) { target in
                Button {
                    showingHistory = false
                    if !visibleRows.contains(where: { $0.id == target.id }) {
                        filter = target.ignored ? .ignored : .all
                        query = ""
                    }
                    selection = target.id
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                        Text(sessionTitle(target)).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(target.provider).font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(tr("Show related session", "查看关联会话"))
            }
        }
    }

    private func historyEntries(_ entries: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if entries.isEmpty {
                Text(tr("No history yet", "暂无历史记录"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(entries.indices, id: \.self) { index in
                if index > entries.startIndex { Divider() }
                Text(entries[index])
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 7)
            }
        }
    }

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45))
                .allowsHitTesting(false)
        }
    }

    private func emptyState(_ title: String, icon: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 27))
                .accessibilityHidden(true)
            Text(title).font(.callout.weight(.medium))
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var visibleRows: [DashboardRow] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return model.rows.filter { row in
            filter.includes(row) && terms.allSatisfy { term in
                [row.title, row.project, row.provider, row.model, row.status, statusTitle(row)].contains {
                    $0.localizedStandardContains(term)
                }
            }
        }
    }

    private func projectGroups(_ rows: [DashboardRow]) -> [ProjectGroup] {
        let recent = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        let ranked = rows.map { row in
            let priority: ProjectGroup.Priority = row.pinned ? .pinned : (row.activity >= recent ? .recent : .older)
            return (key: ProjectGroup.Key(path: row.project, priority: priority), row: row)
        }.sorted { lhs, rhs in
            let priority = lhs.key.priority
            if priority != rhs.key.priority { return priority.rawValue < rhs.key.priority.rawValue }
            if sortByRemaining {
                let left = lhs.row.window > 0 ? Double(lhs.row.used) / Double(lhs.row.window) : -1
                let right = rhs.row.window > 0 ? Double(rhs.row.used) / Double(rhs.row.window) : -1
                if left != right { return left > right }
            }
            if lhs.row.activity != rhs.row.activity { return lhs.row.activity > rhs.row.activity }
            let titleOrder = sessionTitle(lhs.row).localizedStandardCompare(sessionTitle(rhs.row))
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            if lhs.row.activity != rhs.row.activity { return lhs.row.activity > rhs.row.activity }
            return lhs.row.id < rhs.row.id
        }
        let grouped = Dictionary(grouping: ranked, by: \.key)
        var seen = Set<ProjectGroup.Key>()
        return ranked.compactMap { key, _ in
            guard seen.insert(key).inserted, let rows = grouped[key] else { return nil }
            return ProjectGroup(id: key, rows: rows.map(\.row))
        }
    }

    private var selectedRow: DashboardRow? {
        model.rows.first { $0.id == selection }
    }

    private var listSelection: Binding<DashboardRow.ID?> {
        Binding(
            get: { showingHistory ? nil : selection },
            set: { id in
                if id != nil { showingHistory = false }
                if !showingHistory { selection = id }
            }
        )
    }

    private func reconcileSelection(_ ids: [DashboardRow.ID], firstID: DashboardRow.ID?) {
        if !ids.contains(where: { $0 == selection }) {
            selection = firstID
        }
    }

    private func groupTitle(_ priority: ProjectGroup.Priority) -> String {
        switch priority {
        case .pinned: return tr("Pinned", "置顶")
        case .recent: return tr("Recent", "最近")
        case .older: return tr("Older", "较早")
        }
    }

    private func projectName(_ path: String) -> String {
        guard !path.isEmpty else { return tr("No Project", "无项目") }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func sessionTitle(_ row: DashboardRow) -> String {
        row.title.isEmpty ? tr("Untitled Session", "未命名会话") : row.title
    }

    private func statusTitle(_ row: DashboardRow) -> String {
        if row.ignored && !row.busy { return tr("Ignored", "已忽略") }
        if !row.status.isEmpty { return row.status }
        if row.busy { return tr("Busy", "忙碌") }
        if row.needsAttention { return tr("Needs Attention", "需关注") }
        if row.completed { return tr("Completed", "已完成") }
        return tr("Ready", "就绪")
    }

    private func statusIcon(_ row: DashboardRow) -> String {
        if row.busy { return "clock.fill" }
        if row.ignored { return "eye.slash" }
        if row.needsAttention { return "exclamationmark.circle.fill" }
        if row.completed { return "checkmark.circle.fill" }
        return "circle"
    }

    private func statusColor(_ row: DashboardRow) -> Color {
        if row.busy { return .accentColor }
        if row.ignored { return .secondary }
        if row.needsAttention { return .orange }
        if row.completed { return .green }
        return .secondary
    }

    private func tr(_ english: String, _ chinese: String) -> String {
        model.english ? english : chinese
    }

    private struct ProjectGroup: Identifiable {
        enum Priority: Int {
            case pinned, recent, older
        }

        struct Key: Hashable {
            let path: String
            let priority: Priority
        }

        let id: Key
        let rows: [DashboardRow]
    }

    private enum Trend {
        case context, total
    }

    private enum SessionFilter: String, CaseIterable, Identifiable {
        case all, favorites, pinned, attention, completed, ignored

        var id: Self { self }

        var icon: String {
            switch self {
            case .all: return "tray"
            case .favorites: return "star"
            case .pinned: return "pin"
            case .attention: return "exclamationmark.circle"
            case .completed: return "checkmark.circle"
            case .ignored: return "eye.slash"
            }
        }

        func title(english: Bool) -> String {
            switch self {
            case .all: return english ? "All Sessions" : "全部会话"
            case .favorites: return english ? "Favorites" : "收藏"
            case .pinned: return english ? "Pinned" : "置顶"
            case .attention: return english ? "Needs Attention" : "需关注"
            case .completed: return english ? "Completed" : "已完成"
            case .ignored: return english ? "Ignored" : "已忽略"
            }
        }

        func includes(_ row: DashboardRow) -> Bool {
            switch self {
            case .all: return true
            case .favorites: return row.favorite
            case .pinned: return row.pinned
            case .attention: return row.needsAttention
            case .completed: return row.completed && !row.ignored
            case .ignored: return row.ignored
            }
        }
    }
}
