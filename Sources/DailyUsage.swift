import Foundation

// Owned by the dashboard on the main thread.
final class DailyUsage {
    private struct Baseline: Codable, Equatable {
        let total: Int
        let updatedAt: Date
    }

    private struct History: Codable, Equatable {
        var baselines: [String: Baseline] = [:]
        var days: [DateComponents: Int] = [:]
    }

    private static let storageKey = "dailyUsage.history"
    private static let baselineLimit = 512
    private let defaults: UserDefaults
    private var history: History

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode(History.self, from: data) {
            history = saved
        } else {
            history = History()
        }
    }

    func observe(_ threads: [ThreadState], now: Date = Date()) {
        let calendar = localCalendar
        let days = recentDays(now: now, calendar: calendar).map { dayKey($0, calendar: calendar) }
        let today = dayKey(now, calendar: calendar)
        var next = history
        next.days = next.days.filter { days.contains($0.key) }

        var samples: [String: (total: Int, activity: Date)] = [:]
        for thread in threads where thread.provider != .antigravity
            && !thread.threadId.isEmpty && thread.totalTokens >= 0 {
            let token = thread.provider.rawValue + ":" + HandoffCoordinator.token("\(thread.provider.rawValue):\(thread.threadId)")
            let previous = samples[token]
            samples[token] = (max(previous?.total ?? 0, thread.totalTokens),
                              max(previous?.activity ?? .distantPast, thread.lastActivity))
        }
        if samples.count > Self.baselineLimit {
            let newest = samples.sorted {
                $0.value.activity == $1.value.activity ? $0.key < $1.key : $0.value.activity > $1.value.activity
            }
            for (token, _) in newest.dropFirst(Self.baselineLimit) {
                samples.removeValue(forKey: token)
            }
        }

        for (token, sample) in samples {
            if let baseline = history.baselines[token] {
                // A replayed or truncated transcript can report an earlier cumulative count.
                guard sample.total > baseline.total else { continue }
                let delta = sample.total - baseline.total
                let (total, overflow) = next.days[today, default: 0].addingReportingOverflow(delta)
                next.days[today] = overflow ? Int.max : total
            }
            next.baselines[token] = Baseline(total: sample.total, updatedAt: now)
        }

        if next.baselines.count > Self.baselineLimit {
            // Keep current sessions first, then retain the most recently updated absent sessions.
            let absent = next.baselines.filter { samples[$0.key] == nil }.sorted {
                $0.value.updatedAt == $1.value.updatedAt ? $0.key < $1.key : $0.value.updatedAt > $1.value.updatedAt
            }
            for (token, _) in absent.dropFirst(Self.baselineLimit - samples.count) {
                next.baselines.removeValue(forKey: token)
            }
        }

        guard next != history, let data = try? JSONEncoder().encode(next) else { return }
        defaults.set(data, forKey: Self.storageKey)
        history = next
    }

    func stopMonitoring(_ providers: Set<String>) {
        guard !providers.isEmpty else { return }
        var next = history
        next.baselines = next.baselines.filter { key, _ in
            !providers.contains { key.hasPrefix($0 + ":") }
        }
        guard next != history, let data = try? JSONEncoder().encode(next) else { return }
        defaults.set(data, forKey: Self.storageKey)
        history = next
    }

    func totals(now: Date = Date()) -> [(day: Date, tokens: Int)] {
        let calendar = localCalendar
        return recentDays(now: now, calendar: calendar).map { day in
            (day, history.days[dayKey(day, calendar: calendar), default: 0])
        }
    }

    func clearHistory() {
        history = History()
        if defaults.object(forKey: Self.storageKey) != nil {
            defaults.removeObject(forKey: Self.storageKey)
        }
    }

    private var localCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    private func dayKey(_ date: Date, calendar: Calendar) -> DateComponents {
        calendar.dateComponents([.era, .year, .month, .day], from: date)
    }

    private func recentDays(now: Date, calendar: Calendar) -> [Date] {
        // Walk day boundaries to handle daylight saving and changes at midnight.
        var day = calendar.startOfDay(for: now)
        var days = [day]
        for _ in 1..<7 {
            day = calendar.startOfDay(for: day.addingTimeInterval(-1))
            days.append(day)
        }
        return days.reversed()
    }
}
