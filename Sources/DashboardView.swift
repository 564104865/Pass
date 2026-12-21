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

    @State private var platform = ""
    @FocusState private var searching: Bool
    @Environment(\.colorScheme) private var scheme
    private var ink: Color { scheme == .dark ? Color(red: 0.55, green: 0.57, blue: 1) : Color(red: 0.32, green: 0.33, blue: 0.87) }

    var body: some View {
        let rows = visibleRows
        let groups = projectGroups(rows)
        let firstID = groups.first?.rows.first?.id
        return HSplitView {
            sessions(groups)
                .frame(minWidth: 314, idealWidth: 354, maxWidth: 430)
                .background(scheme == .dark ? Color(white: 0.125) : Color(red: 0.964, green: 0.967, blue: 0.978))
            detail.frame(minWidth: 475, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 850, minHeight: 575)
        .tint(ink)
        .environment(\.locale, Locale(identifier: model.english ? "en" : "zh-Hans"))
        .onAppear { reconcileSelection(rows.map(\.id), firstID: firstID) }
        .onChange(of: rows.map(\.id)) { ids in reconcileSelection(ids, firstID: firstID) }
        .onChange(of: model.focusID) { id in
            guard let id else { return }
            query = ""
            platform = ""
            filter = .all
            showingHistory = false
            selection = id
            model.focusID = nil
        }
        .onChange(of: model.findRequested) { _ in searching = true }
        .onChange(of: model.historyRequested) { _ in showingHistory.toggle() }
    }

    private var library: some View {
        HStack(spacing: 9) {
            Menu {
                Picker(tr("Sessions", "会话"), selection: $filter) {
                    ForEach(SessionFilter.allCases) { item in
                        Label(item.title(english: model.english), systemImage: item.icon).tag(item)
                    }
                }
            } label: {
                Text(filter.title(english: model.english)).font(.system(size: 16, weight: .bold))
            }
            .menuStyle(.borderlessButton).fixedSize().onChange(of: filter) { _ in showingHistory = false }
            Spacer()
            ForEach(["Codex","Claude Code","WorkBuddy","Antigravity"], id: \.self) { name in
                let count = model.rows.filter { $0.provider == name }.count
                let disabled = model.disabled.contains(name)
                Button {
                    platform = platform == name ? "" : name
                    showingHistory = false
                } label: {
                    providerIcon(name, size: 22)
                        .opacity(disabled || (!platform.isEmpty && name != platform) ? 0.38 : 1)
                        .padding(3)
                        .background(platform == name ? ink.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain)
                .help(name + " · " + (disabled ? tr("Disabled", "已停用") : tr("\(count) sessions", "\(count) 个会话")))
                .accessibilityLabel(name)
            }
        }
        .padding(.horizontal, 17).padding(.top, 16)
    }

    private func sessions(_ groups: [ProjectGroup]) -> some View {
        VStack(spacing: 0) {
            library
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(tr("Search sessions", "搜索会话"), text: $query)
                    .textFieldStyle(.plain).focused($searching)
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
            .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 16).padding(.vertical, 12)
            if !platform.isEmpty {
                Button { platform = "" } label: {
                    Label(platform + (model.disabled.contains(platform) ? tr(" · Disabled", " · 已停用") : ""), systemImage: "xmark.circle.fill")
                }.buttonStyle(.plain).foregroundStyle(ink).padding(.bottom, 8)
            }

            if !platform.isEmpty && (model.disabled.contains(platform) || model.missingSources.contains(platform)) {
                VStack(spacing: 14) {
                    providerIcon(platform, size: 44)
                    Text(model.disabled.contains(platform) ? tr("Monitoring disabled", "监控已关闭") : tr("Data source unavailable", "未找到可读的数据源"))
                    Button(tr("Settings", "设置")) { model.send(.settings) }
                }.frame(maxHeight: .infinity)
            } else if groups.isEmpty {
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
                                    sessionRow(row).id(row.id).tag(row.id).listRowSeparator(.hidden)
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
                    .scrollContentBackground(.hidden)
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
            providerIcon(row.provider, size: 30)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(sessionTitle(row))
                        .font(.system(size: 13, weight: .medium))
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
                    Group {
                        if row.activity == .distantPast { Text("—") }
                        else if row.activity.timeIntervalSinceNow > -60 { Text(tr("Now","刚刚")) }
                        else { Text(row.activity, format: .relative(presentation: .numeric, unitsStyle: .narrow)) }
                    }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
                HStack(spacing: 5) {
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
        .padding(.vertical, 9)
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
                            Text(tr("Activity", "使用记录")).font(.title2.weight(.semibold))
                            Spacer()
                            Button(tr("Clear History", "清除历史")) { model.send(.clearHistory) }
                        }
                        Text(tr("All sessions · 7 days","全部会话 · 近 7 天")).font(.headline)
                        dailyChart
                        Text(tr("Handoff History", "交接历史")).font(.headline)
                        historyEntries(model.history)
                    }
                    .padding(20)
                    .frame(maxWidth: 900)
                    .frame(maxWidth: .infinity)
                }
            } else if let row = selectedRow {
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 26) {
                            sessionHeader(row)
                            if isAntigravity(row) {
                                HStack {
                                    if let steps = row.stepCount { metric(tr("Steps", "会话步骤"), steps) }
                                    VStack(alignment: .leading) {
                                        Text(row.activity, style: .date).font(.headline)
                                        Text(tr("Last activity", "最近活动")).foregroundStyle(.secondary)
                                    }
                                }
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
                            if !row.links.isEmpty { linksCard(row) }
                            if !row.history.isEmpty { card(tr("Session History", "会话历史")) { historyEntries(row.history) } }
                        }
                        .padding(32)
                        .frame(maxWidth: 800)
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
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func sessionHeader(_ row: DashboardRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 5) {
                Text(sessionTitle(row))
                    .font(.system(size: 23, weight: .bold))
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
        .buttonStyle(.plain).foregroundStyle(.secondary)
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
        .controlSize(.large)
        .padding(.horizontal, 26)
        .padding(.vertical, 14)
    }

    private func sendSessionAction(_ action: DashboardAction, id: DashboardRow.ID) {
        guard let row = model.rows.first(where: { $0.id == id }), !row.busy else { return }
        model.send(action, id)
    }

    private func usageCard(_ row: DashboardRow) -> some View {
        VStack(alignment: .leading, spacing: 21) {
            if let fraction = usageFraction(row) {
                HStack(spacing: 24) {
                    ZStack {
                        Circle().stroke(usageColor(fraction).opacity(0.12), lineWidth: 10)
                        Circle().trim(from: 0, to: min(1, fraction))
                            .stroke(AngularGradient(colors: [usageColor(fraction).opacity(0.55),usageColor(fraction)], center: .center),
                                    style: StrokeStyle(lineWidth: 10, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        VStack(spacing: 1) {
                            Text(usagePercentage(fraction)).font(.system(size: 22, weight: .bold, design: .rounded))
                            Text(tr("Used","已用")).font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(width: 92,height: 92).padding(6)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("Context remaining", "剩余上下文")).foregroundStyle(.secondary)
                        Text(max(0,row.window - row.used).formatted())
                            .font(.system(size: 32, weight: .semibold, design: .rounded))
                        Text(tr("\(row.used.formatted()) used of \(row.window.formatted()) tokens",
                                "已用 \(row.used.formatted()) / \(row.window.formatted()) tokens"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            } else { Text(tr("Context window unavailable", "暂无上下文窗口数据")) }
            Divider()
            HStack(spacing: 14) {
                metric(tr("Total tokens", "累计 Token"),row.total)
                metric(tr("Requests", "请求次数"),row.requests)
                metric(tr("Compactions", "压缩次数"),row.compactions)
            }
        }
        .padding(22)
        .background(LinearGradient(colors: [ink.opacity(0.095), Color.cyan.opacity(0.055)], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 18))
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
        return ink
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
            Text(value.formatted()).font(.system(size: 18, weight: .semibold, design: .rounded))
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func trendCard(_ row: DashboardRow) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(trend == .daily ? tr("All sessions · 7 days","全部会话 · 近 7 天") : tr("Usage trend","用量趋势"))
                    .font(.system(size: 15,weight: .semibold))
                Spacer()
                Picker(tr("Metric","指标"),selection: $trend) {
                    Text(tr("Context","上下文")).tag(Trend.context)
                    Text(tr("Total","累计")).tag(Trend.total)
                    Text(tr("Daily","每日")).tag(Trend.daily)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if trend == .daily {
                dailyChart
            } else if row.samples.count < 2 {
                Text(tr("The trend appears after usage changes.", "用量变化后，此处将显示趋势。")).foregroundStyle(.secondary)
            } else {
                usageChart(row.samples)
            }
        }
    }

    private var dailyChart: some View {
        VStack(alignment: .leading) {
            Chart(model.days.indices, id: \.self) { i in
                let day = model.days[i]
                BarMark(x: .value("Day",day.day,unit: .day),y: .value("Tokens",day.tokens))
                    .foregroundStyle(ink.gradient).cornerRadius(5)
            }.frame(height: 135)
            Text(tr("Observed increases only · ","本机观测的新增用量 · ") + model.days.map { Double($0.tokens) }.reduce(0,+).formatted() + " tokens")
                .foregroundStyle(.secondary).font(.caption)
        }
    }

    private func usageChart(_ samples: [UsagePoint]) -> some View {
        Chart(samples) { sample in
            let n = trend == .context ? sample.used : sample.total
            AreaMark(x: .value("Time", sample.date), y: .value("Tokens",n))
                .foregroundStyle(LinearGradient(colors:[ink.opacity(0.22),ink.opacity(0.01)],startPoint:.top,endPoint:.bottom))
            LineMark(x: .value("Time", sample.date), y: .value("Tokens",n))
                .foregroundStyle(ink).lineStyle(StrokeStyle(lineWidth: 2.4,lineJoin:.round))
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash:[3,4]))
                AxisValueLabel {
                    if let count = value.as(Double.self) {
                        Text(count.formatted(.number.notation(.compactName).locale(Locale(identifier: model.english ? "en" : "zh-Hans"))))
                    }
                }
            }
        }
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) { _ in AxisValueLabel() } }
        .frame(height: 148)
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
                        platform = ""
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
        .frame(maxWidth: .infinity, alignment: .leading)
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
            (platform.isEmpty || platform == row.provider) && filter.includes(row) && terms.allSatisfy { term in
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
        visibleRows.first { $0.id == selection }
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
        case context, total, daily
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
