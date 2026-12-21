import Foundation

enum DashboardSection: Hashable {
    case all, favorites, attention, history, provider(String)

    fileprivate func includes(_ row: DashboardRow) -> Bool {
        switch self {
        case .all: return true
        case .favorites: return row.favorite
        case .attention: return row.needsAttention
        case .history: return false
        case .provider(let provider): return row.provider == provider
        }
    }
}

enum DashboardTab: CaseIterable {
    case recent, pinned, ignored, completed

    fileprivate func includes(_ row: DashboardRow) -> Bool {
        switch self {
        case .recent: return true
        case .pinned: return row.pinned
        case .ignored: return row.ignored
        case .completed: return row.completed
        }
    }
}

struct DashboardGroup: Identifiable {
    let id: String
    let rows: [DashboardRow]
}

enum DashboardLibrary {
    static func groups(
        _ rows: [DashboardRow], section: DashboardSection, tab: DashboardTab,
        query: String, remainingFirst: Bool
    ) -> [DashboardGroup] {
        guard section != .history else { return [] }

        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let matching = rows.filter { row in
            guard section.includes(row), tab.includes(row) else { return false }
            let fields = [row.title, row.provider, row.project, row.model, row.status]
            return terms.allSatisfy { term in
                fields.contains { $0.localizedStandardContains(term) }
            }
        }
        let projects = Dictionary(grouping: matching, by: \.project)
        let precedes: (DashboardRow, DashboardRow) -> Bool = remainingFirst
            ? { remainingRatio($0) < remainingRatio($1) }
            : { $0.activity > $1.activity }

        var seen = Set<String>()
        let groups = matching.compactMap { row -> DashboardGroup? in
            guard seen.insert(row.project).inserted, let projectRows = projects[row.project] else { return nil }
            return DashboardGroup(id: row.project, rows: projectRows.sorted(by: precedes))
        }
        return groups.sorted { precedes($0.rows[0], $1.rows[0]) }
    }

    private static func remainingRatio(_ row: DashboardRow) -> Double {
        guard row.window > 0 else { return .infinity }
        let used = min(max(0, row.used), row.window)
        return Double(row.window - used) / Double(row.window)
    }
}
