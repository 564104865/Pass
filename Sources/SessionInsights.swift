import Foundation

struct UsagePoint: Identifiable, Equatable, Codable {
    var id: Date { date }
    let date: Date
    let used: Int
    let window: Int
    let total: Int
}

// Owned by the dashboard on the main thread, like HandoffCoordinator.
final class SessionInsights {
    private struct Link: Codable, Equatable {
        let from: String
        let to: String
    }

    private enum Storage {
        static let trends = "sessionInsights.trends"
        static let favorites = "sessionInsights.favorites"
        static let pins = "sessionInsights.pins"
        static let links = "sessionInsights.links"
    }

    private static let sampleInterval: TimeInterval = 30
    private static let pointsPerThread = 60
    private static let threadLimit = 128
    private static let linkLimit = 256

    private let defaults: UserDefaults
    private var trends: [String: [UsagePoint]]
    private var favorites: Set<String>
    private var pins: Set<String>
    private var links: [Link]
    private var lastObservation: Date?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let decoder = JSONDecoder()
        trends = (try? decoder.decode([String: [UsagePoint]].self,
                                      from: defaults.data(forKey: Storage.trends) ?? Data())) ?? [:]
        favorites = Set(defaults.stringArray(forKey: Storage.favorites) ?? [])
        pins = Set(defaults.stringArray(forKey: Storage.pins) ?? [])
        links = (try? decoder.decode([Link].self, from: defaults.data(forKey: Storage.links) ?? Data())) ?? []
    }

    func observe(_ threads: [ThreadState], now: Date = Date()) {
        guard !threads.isEmpty else { return }
        if let lastObservation, now.timeIntervalSince(lastObservation) < Self.sampleInterval { return }
        lastObservation = now

        var seen = Set<String>()
        var changed = false
        for thread in threads.sorted(by: { $0.lastActivity > $1.lastActivity }) {
            if seen.count == Self.threadLimit { break }
            guard !thread.threadId.isEmpty else { continue }
            let token = HandoffCoordinator.token("\(thread.provider.rawValue):\(thread.threadId)")
            guard seen.insert(token).inserted else { continue }
            if let last = trends[token]?.last {
                guard now > last.date else { continue }
                if last.used == thread.used, last.window == thread.window, last.total == thread.totalTokens {
                    continue
                }
            }

            let point = UsagePoint(date: now, used: thread.used, window: thread.window, total: thread.totalTokens)
            trends[token, default: []].append(point)
            if let count = trends[token]?.count, count > Self.pointsPerThread {
                trends[token]?.removeFirst(count - Self.pointsPerThread)
            }
            changed = true
        }

        guard changed else { return }
        if trends.count > Self.threadLimit {
            let newest = trends.sorted { lhs, rhs in
                let leftDate = lhs.value.last?.date ?? .distantPast
                let rightDate = rhs.value.last?.date ?? .distantPast
                return leftDate == rightDate ? lhs.key < rhs.key : leftDate > rightDate
            }
            for (token, _) in newest.dropFirst(Self.threadLimit) {
                trends.removeValue(forKey: token)
            }
        }
        save(trends, forKey: Storage.trends)
    }

    func samples(for key: String) -> [UsagePoint] {
        trends[HandoffCoordinator.token(key)] ?? []
    }

    func toggleFavorite(_ key: String) {
        let token = HandoffCoordinator.token(key)
        if !favorites.insert(token).inserted { favorites.remove(token) }
        defaults.set(favorites.sorted(), forKey: Storage.favorites)
    }

    func togglePin(_ key: String) {
        let token = HandoffCoordinator.token(key)
        if !pins.insert(token).inserted { pins.remove(token) }
        defaults.set(pins.sorted(), forKey: Storage.pins)
    }

    func isFavorite(_ key: String) -> Bool {
        favorites.contains(HandoffCoordinator.token(key))
    }

    func isPinned(_ key: String) -> Bool {
        pins.contains(HandoffCoordinator.token(key))
    }

    func link(from: String, to: String) {
        guard !from.isEmpty, !to.isEmpty, from != to else { return }
        linkConfirmed(from: from, destinationToken: HandoffCoordinator.token(to))
    }

    func linkConfirmed(from: String, destinationToken: String) {
        let source = HandoffCoordinator.token(from)
        guard source != destinationToken, destinationToken.count == 24,
              destinationToken.allSatisfy({ $0.isHexDigit }) else { return }
        let link = Link(from: source, to: destinationToken)
        guard !links.contains(link) else { return }
        links.append(link)
        if links.count > Self.linkLimit { links.removeFirst(links.count - Self.linkLimit) }
        save(links, forKey: Storage.links)
    }

    func relations(among keys: [String]) -> [String: [String]] {
        guard !links.isEmpty else { return [:] }
        var lookup = [String: String]()
        for key in keys { lookup[HandoffCoordinator.token(key)] = key }
        var result = [String: [String]]()
        for edge in links {
            guard let from = lookup[edge.from], let to = lookup[edge.to],
                  result[from]?.contains(to) != true else { continue }
            result[from, default: []].append(to)
            result[to, default: []].append(from)
        }
        return result
    }

    func related(to key: String, among keys: [String]) -> [String] {
        let linked = Set(relations(among: keys + [key])[key] ?? [])
        var seen = Set<String>()
        return keys.filter { linked.contains($0) && seen.insert($0).inserted }
    }

    func clearHistory() {
        trends.removeAll()
        links.removeAll()
        lastObservation = nil
        defaults.removeObject(forKey: Storage.trends)
        defaults.removeObject(forKey: Storage.links)
    }

    private func save<Value: Encodable>(_ value: Value, forKey key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}
