import AppKit
import Charts
import SwiftUI

struct DashboardView: View {
    @ObservedObject var model: DashboardModel
    @State private var section = DashboardSection.all
    @State private var tab = DashboardTab.recent
    @State private var query = ""
    @State private var remainingFirst = false
    @State private var folded = Set<String>()
    @State private var expanded: String?
    @State private var initialSelection = true
    @State private var inspected: DashboardRow?
    @State private var trend: Trend = .context
    @AppStorage("librarySidebarHidden") private var collapsed = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var jump: String?
    @FocusState private var searching: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(Prefs.paused) private var paused = false
    private let providers = ["Codex", "Claude Code", "WorkBuddy", "Antigravity"]
    private var dark: Bool { scheme == .dark }
    private var blue: Color { dark ? Color(rgb: 0x77aaff) : Color(rgb: 0x286cf4) }
    private var muted: Color { dark ? Color(rgb: 0xa6afbf) : Color(rgb: 0x697483) }
    private var ink: Color { dark ? Color(rgb: 0xf1f3f8) : Color(rgb: 0x1a2029) }
    private var line: Color { dark ? .white.opacity(0.09) : Color(rgb: 0xe9ebee) }

    var body: some View {
        let groups = DashboardLibrary.groups(model.rows, section: section, tab: tab, query: query, remainingFirst: remainingFirst)
        let first = groups.first?.rows.first?.id
        return GeometryReader { size in
            HStack(spacing: 0) {
                if !collapsed {
                    sidebar.frame(width: min(244, max(220, size.size.width * 0.205)))
                        .overlay(alignment: .trailing) { Color.primary.opacity(0.07).frame(width: 1) }
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                VStack(spacing: 0) {
                    heading
                    if !model.notice.isEmpty || model.releasePage != nil { notice }
                    if section == .history { history }
                    else { tabs; library(groups) }
                }
                .background(dark ? Color(rgb: 0x202126) : Color.white)
            }
            .foregroundColor(ink)
            .tint(blue)
            .buttonStyle(PassButtonStyle())
        }
        .onChange(of: model.sidebarRequested) { _ in toggleSidebar() }
        .sheet(item: $inspected) { inspector($0) }
        .ignoresSafeArea()
        .frame(minWidth: 850, minHeight: 590)
        .environment(\.locale, Locale(identifier: model.english ? "en" : "zh-Hans"))
        .onAppear { selectInitial(first) }
        .onChange(of: first) { selectInitial($0) }
        .onChange(of: model.focusID) { id in
            if let id { reveal(id); model.focusID = nil }
        }
        .onChange(of: model.findRequested) { _ in
            if section == .history { navigate(.all) }
            searching = true
        }
    }

    private func selectInitial(_ id: String?) {
        if let id, initialSelection { expanded = id; initialSelection = false }
    }

    private func navigate(_ next: DashboardSection) {
        section = next
        tab = .recent
        expanded = nil
        query = ""
        initialSelection = false
    }

    private func reveal(_ id: String) {
        navigate(.all)
        if let row = model.rows.first(where: { $0.id == id }) { folded.remove(row.project) }
        expanded = id
        jump = id
    }

    private func title(_ item: DashboardSection) -> String {
        switch item {
        case .all: return tr("All Sessions", "全部会话")
        case .favorites: return tr("Favorites", "我的收藏")
        case .attention: return tr("Needs Attention", "需要关注")
        case .history: return tr("Handoff History", "交接记录")
        case .provider(let name): return name
        }
    }

    private func toggleSidebar() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { collapsed.toggle() }
    }

    private var sidebarToggle: some View {
        Button(action: toggleSidebar) {
            Image(systemName: "sidebar.left")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(.secondary)
                .frame(width: 30, height: 28)
                .contentShape(Rectangle())
        }
        .modifier(HoverWash())
        .help(tr("Toggle sidebar (⌃⌘S)", "切换侧栏 (⌃⌘S)"))
        .accessibilityLabel(tr("Toggle sidebar", "切换侧栏"))
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 38, height: 38)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pass").font(.system(size: 20, weight: .bold))
                    monitoring
                }
                Spacer()
                sidebarToggle
            }.padding(.leading, 10).padding(.trailing, 4).padding(.top, 47).padding(.bottom, 26)
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 5) {
                    navigation(.all, "tray.full", model.rows.count)
                    navigation(.favorites, "star", model.rows.filter(\.favorite).count)
                    navigation(.attention, "exclamationmark.circle", model.rows.filter(\.needsAttention).count)
                    navigation(.history, "clock.arrow.circlepath")
                    Text(tr("Platforms", "平台")).font(.system(size: 12, weight: .semibold))
                        .foregroundColor(muted).padding(.leading, 14).padding(.top, 23).padding(.bottom, 6)
                    ForEach(providers, id: \.self) { name in
                        navigation(.provider(name), "", model.rows.filter { $0.provider == name }.count)
                    }
                }
            }
            ViewThatFits(in: .vertical) {
                today
                EmptyView()
            }
            HStack {
                Button { model.send(.settings) } label: {
                    Label(tr("Settings", "设置"), systemImage: "gearshape")
                }.keyboardShortcut(",", modifiers: .command)
                Spacer()
                Menu {
                    Button(tr("Refresh", "刷新")) { model.send(.refresh) }
                    Button(model.english ? "切换至中文" : "Switch to English") { model.send(.language) }
                    Button(tr("Check for Updates", "检查更新")) { model.send(.update) }
                } label: { Image(systemName: "ellipsis") }
                    .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize().passPointer()
                    .help(tr("More", "更多"))
            }.font(.system(size: 14)).padding(.horizontal, 14).padding(.vertical, 18)
        }
        .padding(.horizontal, 13)
        .background {
            if reduceTransparency {
                dark ? Color(rgb: 0x18191e) : Color(rgb: 0xf4f6f9)
            } else {
                SidebarMaterial()
                    .overlay {
                        LinearGradient(colors: [blue.opacity(0.045), .clear, .indigo.opacity(0.055)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                            .allowsHitTesting(false)
                    }
            }
        }
    }

    private func navigation(_ item: DashboardSection, _ symbol: String, _ count: Int? = nil) -> some View {
        let active = section == item
        let name = title(item)
        return Button { navigate(item) } label: {
            HStack(spacing: 11) {
                if symbol.isEmpty {
                    providerIcon(name, size: 23).opacity(model.disabled.contains(name) ? 0.35 : 1)
                } else {
                    Image(systemName: symbol).font(.system(size: 16)).frame(width: 23)
                        .foregroundColor(active ? blue : muted)
                }
                Text(name).lineLimit(1).minimumScaleFactor(0.86).font(.system(size: 14, weight: active ? .semibold : .regular))
                Spacer(minLength: 2)
                if let count {
                    Text(model.disabled.contains(name) ? "—" : String(count))
                        .foregroundColor(active ? blue : muted).font(.system(size: 13, weight: .medium))
                }
            }
            .padding(.horizontal, 12).frame(height: 36)
            .foregroundColor(active && dark ? Color.white : ink)
            .background(active ? Color.primary.opacity(dark ? 0.12 : 0.065) : .clear,
                        in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }.modifier(HoverWash()).accessibilityAddTraits(active ? .isSelected : [])
    }

    private var today: some View {
        let tokens = model.days.last.flatMap { Calendar.current.isDateInToday($0.day) ? $0.tokens : nil } ?? 0
        let high = max(1, model.days.map(\.tokens).max() ?? 0)
        return Button { navigate(.history) } label: {
            HStack(alignment: .bottom, spacing: 6) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("Today", "今日新增")).font(.caption).foregroundColor(muted)
                    Text(tokens.formatted(.number.notation(.compactName).locale(Locale(identifier: "en_US"))))
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        + Text(" tokens").font(.caption).foregroundColor(muted)
                }
                Spacer(minLength: 0)
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(model.days.indices, id: \.self) { i in
                        Capsule().fill(blue.opacity(i == model.days.count - 1 ? 1 : 0.32))
                            .frame(width: 5, height: max(2, 30 * Double(model.days[i].tokens) / Double(high)))
                            .opacity(model.days[i].tokens == 0 ? 0.25 : 1)
                    }
                }
            }.padding(12).contentShape(Rectangle())
        }
        .modifier(HoverWash())
        .help(tr("Seven-day usage", "近七日用量") + " · " + tokens.formatted() + " tokens " + tr("today", "（今日）"))
        .overlay(alignment: .bottom) { Color.primary.opacity(0.09).frame(height: 1).padding(.horizontal, 10) }
    }

    private var heading: some View {
        HStack(spacing: 20) {
            if collapsed { sidebarToggle }
            Text(title(section)).font(.system(size: 25, weight: .bold)).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            if section == .history {
                Button(tr("Clear History", "清空历史")) { model.send(.clearHistory) }.foregroundColor(blue)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                    TextField(tr("Search sessions", "搜索会话"), text: $query)
                        .textFieldStyle(.plain).focused($searching).foregroundColor(ink)
                    if query.isEmpty {
                        Button { searching = true } label: {
                            Text("⌘F").font(.caption)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 4))
                        }
                    } else {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .accessibilityLabel(tr("Clear search", "清空搜索"))
                    }
                }
                .padding(.horizontal, 12).frame(width: 220, height: 33)
                .foregroundColor(muted).background(dark ? .white.opacity(0.07) : Color(rgb: 0xf5f6f8), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(searching ? blue.opacity(0.5) : Color.primary.opacity(0.05)))
                Menu {
                    Button(tr("Expand all projects", "展开全部项目")) { folded.removeAll() }
                    Button(tr("Collapse all projects", "折叠全部项目")) {
                        folded = Set(model.rows.map(\.project))
                        expanded = nil
                        query = ""
                    }.disabled(!query.isEmpty)
                    Divider()
                    Button(tr("Refresh", "刷新")) { model.send(.refresh) }
                    Button(tr("Platform settings", "平台设置")) { model.send(.settings) }
                } label: { Image(systemName: "slider.horizontal.3").font(.system(size: 17)) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().passPointer()
                    .tint(muted).help(tr("View options", "显示选项"))
            }
        }.padding(.horizontal, 40).padding(.top, 41).frame(height: 77)
    }

    private var tabs: some View {
        HStack(spacing: 21) {
            tabButton(.recent, tr("Recent", "最近活跃"))
            tabButton(.pinned, tr("Pinned", "已置顶"))
            tabButton(.ignored, tr("Ignored", "已忽略"))
            tabButton(.completed, tr("Completed", "已完成"))
            Spacer(minLength: 0)
            Menu {
                Picker(tr("Sort", "排序"), selection: $remainingFirst) {
                    Text(tr("Last activity", "按活跃时间")).tag(false)
                    Text(tr("Least remaining", "按剩余比例")).tag(true)
                }
            } label: {
                Label(remainingFirst ? tr("Remaining", "按剩余比例") : tr("Activity", "按活跃时间"), systemImage: "arrow.up.arrow.down")
                    .font(.system(size: 12))
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().passPointer().tint(muted)
        }.frame(height: 47).background(alignment: .bottom) { line.frame(height: 1) }
            .padding(.horizontal, 40).padding(.top, 10)
    }

    private func tabButton(_ value: DashboardTab, _ name: String) -> some View {
        Button { tab = value; expanded = nil } label: {
            Text(name).font(.system(size: 14, weight: tab == value ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.85)
                .foregroundColor(tab == value ? blue : muted)
                .frame(height: 47).overlay(alignment: .bottom) { if tab == value { blue.frame(height: 2) } }
        }
    }

    private func library(_ groups: [DashboardGroup]) -> some View {
        let occurrences = Dictionary(grouping: groups, by: { projectName($0.id) })
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 1).id("library-top")
                    ForEach(groups) { group in
                        let name = projectName(group.id)
                        let duplicate = (occurrences[name]?.count ?? 0) > 1
                        let closed = query.isEmpty && folded.contains(group.id)
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                                if closed { folded.remove(group.id) }
                                else { folded.insert(group.id) }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: closed ? "folder.fill" : "folder")
                                Text(duplicate ? group.id : name).lineLimit(1).truncationMode(.middle)
                                Text(String(group.rows.count)).font(.caption.monospacedDigit())
                                    .foregroundColor(muted.opacity(0.85))
                                if query.isEmpty {
                                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                                        .rotationEffect(.degrees(closed ? 0 : 90))
                                }
                            }.font(.system(size: 13, weight: .medium)).foregroundColor(muted)
                                .padding(.horizontal, 9).frame(height: 28).contentShape(Rectangle())
                        }.disabled(!query.isEmpty).modifier(HoverWash(radius: 7))
                            .help(group.id).padding(.leading, 7).padding(.vertical, 10)
                        if !closed {
                            ForEach(group.rows) { row in
                                session(row).id(row.id)
                            }
                        }
                    }
                }.padding(.horizontal, 26).padding(.bottom, 12)
            }
            .overlay { if groups.isEmpty { empty } }
            .onChange(of: section) { _ in
                if jump == nil { proxy.scrollTo("library-top", anchor: .top) }
            }
            .onChange(of: tab) { _ in
                if jump == nil { proxy.scrollTo("library-top", anchor: .top) }
            }
            .onChange(of: query) { _ in
                if jump == nil { proxy.scrollTo("library-top", anchor: .top) }
            }
            .onChange(of: remainingFirst) { _ in proxy.scrollTo("library-top", anchor: .top) }
            .onChange(of: jump) { target in
                guard let target else { return }
                DispatchQueue.main.async {
                    guard jump == target else { return }
                    proxy.scrollTo(target)
                    jump = nil
                }
            }
            .onAppear {
                if let target = jump { proxy.scrollTo(target); jump = nil }
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            if case .provider(let name) = section, model.disabled.contains(name) || model.missingSources.contains(name) {
                providerIcon(name, size: 44)
                Text(model.disabled.contains(name) ? tr("Monitoring disabled","监控已关闭") : tr("Data source unavailable","未找到可读的数据源"))
                Button(tr("Settings","设置")) { model.send(.settings) }.foregroundColor(blue)
            } else {
                Image(systemName: query.isEmpty ? "tray" : "magnifyingglass").font(.largeTitle)
                Text(query.isEmpty ? tr("No sessions","暂无会话") : tr("No matching sessions","没有匹配的会话"))
            }
        }.foregroundColor(muted)
    }

    private func session(_ row: DashboardRow) -> some View {
        let open = row.id == expanded
        return VStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    expanded = open ? nil : row.id
                }
                if !open { jump = row.id }
            } label: {
                HStack(spacing: 14) {
                    providerIcon(row.provider, size: 34)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(sessionTitle(row)).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                            if row.favorite { Image(systemName: "star.fill").foregroundColor(Color(rgb: 0xecaa34)) }
                            if row.pinned { Image(systemName: "pin.fill").foregroundColor(blue) }
                            if row.ignored { Image(systemName: "eye.slash").foregroundColor(muted) }
                            if row.needsAttention { Image(systemName: "exclamationmark.circle.fill").foregroundColor(.orange) }
                        }
                        HStack(spacing: 6) {
                            Text(row.provider).fixedSize()
                            if !row.model.isEmpty { Text("·  " + row.model).truncationMode(.middle) }
                            if row.activity != .distantPast {
                                Text("·")
                                Text(row.activity, format: .relative(presentation: .numeric, unitsStyle: .abbreviated)).fixedSize()
                            }
                            if row.busy || row.reviewID != nil { Text("·  " + row.status) }
                        }.font(.system(size: 12)).foregroundColor(muted).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    meter(row).layoutPriority(1)
                    Image(systemName: "chevron.down").rotationEffect(.degrees(open ? 180 : 0))
                        .font(.system(size: 11, weight: .semibold)).foregroundColor(muted)
                }
                .padding(.horizontal, 19).frame(height: 70).contentShape(Rectangle())
            }
            .accessibilityValue(open ? tr("Expanded","已展开") : tr("Collapsed","已收起"))
            .modifier(HoverWash(radius: 12, enabled: !open))
            .accessibilityHint(row.status)
            .contextMenu {
                actions(row)
                Divider()
                Button(tr("Session details","会话详情")) { inspected = row }
            }
            if open { details(row) }
        }
        .background {
            if open {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(LinearGradient(colors: [blue.opacity(dark ? 0.115 : 0.068), blue.opacity(dark ? 0.055 : 0.026)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(blue.opacity(0.14)))
            }
        }
        .overlay(alignment: .bottom) {
            if !open { line.frame(height: 1).padding(.leading, 68).padding(.trailing, 14) }
        }
        .padding(.vertical, open ? 9 : 0)
    }

    @ViewBuilder private func meter(_ row: DashboardRow) -> some View {
        if let fraction = usageFraction(row) {
            HStack(spacing: 12) {
                Capsule().fill(dark ? .white.opacity(0.12) : Color(rgb: 0xe4e9f1))
                    .frame(width: 116, height: 5)
                    .overlay(alignment: .leading) {
                        Capsule().fill(fraction >= 0.95 ? Color.red : fraction >= 0.8 ? Color(rgb: 0xf1a03c) : blue)
                            .frame(width: 116 * min(1, fraction))
                    }
                Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                    .font(.system(size: 14, weight: .medium)).frame(minWidth: 40, alignment: .leading)
            }
        } else {
            Text(isAntigravity(row) ? tr("Metadata only", "仅会话信息") : tr("No usage", "暂无用量"))
                .font(.callout).foregroundColor(muted)
        }
    }

    @ViewBuilder private func actions(_ row: DashboardRow) -> some View {
        Button(row.favorite ? tr("Remove favorite","取消收藏") : tr("Favorite","收藏")) { model.send(.favorite, row.id) }
        Button(row.pinned ? tr("Unpin","取消置顶") : tr("Pin","置顶")) { model.send(.pin, row.id) }
        if !isAntigravity(row) {
            Button(row.ignored ? tr("Restore reminders","恢复提醒") : tr("Ignore","忽略会话")) { model.send(.ignore, row.id) }
        }
    }

    private func details(_ row: DashboardRow) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            if isAntigravity(row) {
                HStack {
                    if let steps = row.stepCount { metric(tr("Steps","会话步骤"), steps) }
                    Text(tr("Paste instructions into a new Antigravity chat.", "请将交接指令粘贴到 Antigravity 新会话。"))
                        .foregroundColor(muted)
                }
            } else {
                GeometryReader { space in
                    HStack(spacing: 22) {
                        SessionTrend(row: row, english: model.english, blue: blue, muted: muted)
                            .id(row.id)
                            .frame(width: space.size.width * 0.47)
                        Rectangle().fill(line).frame(width: 1)
                        if row.window > 0 {
                            metric(tr("Remaining","剩余上下文"), max(0,row.window - row.used))
                            metric(tr("Capacity","窗口容量"), row.window)
                        } else {
                            metric(tr("Total tokens","累计 Token"), row.total)
                            metric(tr("Requests","请求次数"), row.requests)
                        }
                    }
                }.frame(height: 76)
            }
            line.frame(height: 1)
            HStack(spacing: 10) {
                Button { inspected = row } label: {
                    Label(tr("Details","会话详情"), systemImage: "chart.xyaxis.line")
                        .font(.system(size: 13, weight: .medium)).padding(.horizontal, 7).frame(height: 30)
                }.modifier(HoverWash(radius: 7)).foregroundColor(muted)
                Menu {
                    actions(row)
                    Divider()
                    Button(tr("Session details","会话详情")) { inspected = row }
                } label: { Image(systemName: "ellipsis").frame(width: 26, height: 26) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().passPointer()
                .tint(muted).help(tr("Session actions","会话操作"))
                Spacer(minLength: 0)
                if let id = row.reviewID {
                    Button { model.send(.reviewDelivery(id), row.id) } label: {
                        Label(tr("Review delivery", "核对交接"), systemImage: "checklist")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(blue)
                            .padding(.horizontal, 14).frame(height: 33)
                            .background(blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                    }.disabled(row.locked || row.busy)
                } else {
                    if row.busy { ProgressView().controlSize(.small) }
                    if !isAntigravity(row) {
                        Button { sendSessionAction(.resume, id: row.id) } label: {
                            Text(tr("Resume", "续接")).frame(width: 78, height: 33)
                                .background(dark ? .white.opacity(0.1) : Color.white, in: RoundedRectangle(cornerRadius: 9))
                                .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.primary.opacity(0.12)))
                        }.disabled(row.sendingBlocked)
                    }
                    Button { sendSessionAction(.immediate, id: row.id) } label: {
                        Label(isAntigravity(row) ? tr("Copy instructions","复制交接指令") : tr("Handoff now","立即交接"),
                              systemImage: isAntigravity(row) ? "doc.on.doc" : "arrow.right.circle")
                            .font(.system(size: 13, weight: .medium)).foregroundColor(.white)
                            .padding(.horizontal, 15).frame(height: 33)
                            .background(Color(rgb: 0x286cf4), in: RoundedRectangle(cornerRadius: 9))
                    }.disabled(row.sendingBlocked)
                }
            }
        }.padding(.horizontal, 24).padding(.top, 6).padding(.bottom, 15)
    }

    private func metric(_ name: String, _ number: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(name).font(.system(size: 13)).foregroundColor(muted)
            Text(number.formatted()).font(.system(size: 23, weight: .semibold, design: .rounded)).minimumScaleFactor(0.55)
        }.lineLimit(1).frame(minWidth: 72,maxWidth: .infinity, alignment: .leading)
    }

    private enum Trend { case context, total, daily }

    private func inspector(_ snapshot: DashboardRow) -> some View {
        let row = model.rows.first(where: { $0.id == snapshot.id }) ?? snapshot
        return VStack(alignment: .leading, spacing: 20) {
            HStack {
                providerIcon(row.provider, size: 32)
                Text(sessionTitle(row)).font(.title2.bold()).lineLimit(2)
                Spacer()
                Button(tr("Done","完成")) { inspected = nil }.keyboardShortcut(.cancelAction).passPointer()
            }
            HStack {
                if !row.project.isEmpty {
                    Label(row.project, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled).help(row.project)
                }
                Spacer()
                Text(row.provider + " · " + row.status).fixedSize()
            }.font(.callout).foregroundColor(muted)
            Divider()
            if isAntigravity(row), let steps = row.stepCount { metric(tr("Steps","步骤"),steps) }
            if !isAntigravity(row) {
                HStack {
                    metric(tr("Total tokens","累计 Token"), row.total)
                    metric(tr("Requests","请求次数"), row.requests)
                    metric(tr("Compactions","压缩次数"), row.compactions)
                }
                trendCard(row)
            }
            if !row.links.isEmpty || !row.history.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !row.links.isEmpty { linksCard(row) }
                        if !row.history.isEmpty { card(tr("Session History","会话历史")) { historyEntries(row.history) } }
                    }
                }.frame(maxHeight: 125)
            }
        }.padding(28).frame(width: 600)
    }

    private var notice: some View {
        HStack {
            Text(model.notice)
            if let url = model.releasePage { Link(tr("View release","打开发布页"), destination: url).passPointer() }
            Spacer()
            Button { model.notice = ""; model.releasePage = nil } label: { Image(systemName: "xmark") }
        }.padding(.horizontal, 40).padding(.top, 12).foregroundColor(muted)
    }

    private var history: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(tr("All sessions · 7 days","全部会话 · 近 7 天")).font(.headline)
                dailyChart
                Divider()
                historyEntries(model.history)
            }.padding(40)
        }
    }

    private var monitoring: some View {
        let offline = providers.allSatisfy { model.disabled.contains($0) || model.missingSources.contains($0) }
        return HStack(spacing: 7) {
            Circle().fill(offline ? muted : paused ? Color.orange : Color(rgb: 0x3bb980)).frame(width: 7,height: 7)
            Text(offline ? tr("No active sources","暂无可用平台") : paused ? tr("Auto handoff paused","自动交接已暂停") : tr("Monitoring","监控中"))
        }.font(.system(size: 11)).foregroundColor(muted).lineLimit(1).minimumScaleFactor(0.82)
    }

    private func providerIcon(_ name: String, size: CGFloat) -> some View {
        Image(nsImage: ProviderIcon.image(for: name))
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private func sendSessionAction(_ action: DashboardAction, id: DashboardRow.ID) {
        guard let row = model.rows.first(where: { $0.id == id }), !row.sendingBlocked else { return }
        model.send(action, id)
    }

    private func isAntigravity(_ row: DashboardRow) -> Bool {
        row.provider == "Antigravity"
    }

    private func usageFraction(_ row: DashboardRow) -> Double? {
        guard !isAntigravity(row), row.window > 0 else { return nil }
        return Double(max(0, row.used)) / Double(row.window)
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
                }.pickerStyle(.segmented).passPointer().labelsHidden().fixedSize()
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
                    .foregroundStyle(blue.gradient).cornerRadius(5)
            }.frame(height: 135)
            Text(tr("Observed increases only · ","本机观测的新增用量 · ") + model.days.map { Double($0.tokens) }.reduce(0,+).formatted() + " tokens")
                .foregroundStyle(.secondary).font(.caption)
        }
    }

    private func usageChart(_ samples: [UsagePoint]) -> some View {
        Chart(samples) { sample in
            let n = trend == .context ? sample.used : sample.total
            AreaMark(x: .value("Time", sample.date), y: .value("Tokens",n))
                .foregroundStyle(LinearGradient(colors:[blue.opacity(0.22),blue.opacity(0.01)],startPoint:.top,endPoint:.bottom))
            LineMark(x: .value("Time", sample.date), y: .value("Tokens",n))
                .foregroundStyle(blue).lineStyle(StrokeStyle(lineWidth: 2.4,lineJoin:.round))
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
                    inspected = nil
                    reveal(target.id)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                        Text(sessionTitle(target)).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(target.provider).font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PassButtonStyle())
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

    private func projectName(_ path: String) -> String {
        guard !path.isEmpty else { return tr("No Project", "无项目") }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func sessionTitle(_ row: DashboardRow) -> String {
        row.title.isEmpty ? tr("Untitled Session", "未命名会话") : row.displayTitle
    }

    private func tr(_ english: String, _ chinese: String) -> String {
        model.english ? english : chinese
    }

}

private extension Color {
    init(rgb: Int) {
        self.init(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

// Use the window server backdrop. Foreground text and controls remain fully opaque.
private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct HoverWash: ViewModifier {
    var radius: CGFloat = 9
    var enabled = true
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    func body(content: Content) -> some View {
        content
            .background(Color.primary.opacity(enabled && hovered ? 0.055 : 0), in: RoundedRectangle(cornerRadius: radius))
            .onHover { hovered = $0 }
            .animation(reduced ? nil : .easeOut(duration: 0.12), value: hovered)
    }
}
