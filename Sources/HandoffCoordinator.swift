import Foundation
import CryptoKit

enum Reminder: Int, CaseIterable {
    case growth, five, fifteen, nextTurn, ignore
    var title: String {
        switch self {
        case .growth: return "用量再增长 5%"
        case .five: return "5 分钟后"
        case .fifteen: return "15 分钟后"
        case .nextTurn: return "下一轮完成时"
        case .ignore: return "忽略此会话"
        }
    }
}

extension DeliveryPhase {
    var label: String {
        switch self {
        case .waiting: return "等待投递回执"
        case .received: return "已收到，等待启动"
        case .started: return "任务已启动"
        case .failed: return "任务启动失败"
        case .uncertain: return "结果未确认，请检查客户端"
        }
    }
}

// AppKit owns this object on the main thread. Never persist conversation content.
final class HandoffCoordinator {
    private struct Delay: Codable {
        let kind: Int
        let until: Date
        let turns: Int
        let total: Int
        let used: Int
        let window: Int
    }
    private let defaults: UserDefaults
    private var delays: [String: Delay]
    private(set) var history: [String]
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        history = defaults.stringArray(forKey: "deliveryHistory") ?? []
        delays = (try? JSONDecoder().decode([String: Delay].self, from: defaults.data(forKey: "reminders") ?? Data())) ?? [:]
    }

    private static let hex = Array("0123456789abcdef".utf8)

    static func token(_ key: String) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(24)
        for byte in SHA256.hash(data: Data(key.utf8)).prefix(12) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func save() { defaults.set(try? JSONEncoder().encode(delays), forKey: "reminders") }

    func clear(_ key: String) {
        delays.removeValue(forKey: Self.token(key))
        save()
    }

    func reminder(_ key: String) -> Reminder? {
        guard !delays.isEmpty else { return nil }
        return delays[Self.token(key)].flatMap { Reminder(rawValue: $0.kind) }
    }

    func postpone(_ key: String, session t: ThreadState, choice: Reminder, now: Date = Date()) {
        let seconds: TimeInterval = choice == .five ? 300 : 900
        delays[Self.token(key)] = Delay(kind: choice.rawValue, until: now.addingTimeInterval(seconds),
                                        turns: t.completedTurns, total: t.totalTokens, used: t.used, window: t.window)
        save()
    }

    func canPrompt(_ key: String, session t: ThreadState, now: Date = Date()) -> Bool {
        guard t.lastEvent == "task_complete", !t.handoffDone, !t.createdThread, !t.triggering else { return false }
        let age = now.timeIntervalSince(t.lastActivity)
        guard age >= 4 else { return false }
        guard !delays.isEmpty, let delay = delays[Self.token(key)], let choice = Reminder(rawValue: delay.kind) else { return age < 900 }
        switch choice {
        case .ignore: return false
        case .five, .fifteen:
            return now >= delay.until && (age < 900 || now.timeIntervalSince(delay.until) < 120)
        case .nextTurn: return age < 900 && t.completedTurns > delay.turns
        case .growth:
            guard age < 900 else { return false }
            let windowGrowth = delay.window > 0 && t.window > 0 &&
                Double(t.used) / Double(t.window) - Double(delay.used) / Double(delay.window) >= 0.049999
            let totalGrowth = delay.total > 0 && Double(t.totalTokens) >= Double(delay.total) * 1.05
            return windowGrowth || totalGrowth
        }
    }

    func record(_ key: String, _ status: String, now: Date = Date()) {
        let provider = ProviderKind(rawValue: String(key.prefix(while: { $0 != ":" })))?.displayName ?? "Pass"
        let stamp = DateFormatter.localizedString(from: now, dateStyle: .short, timeStyle: .short)
        history.insert("\(stamp) · \(provider) · \(Self.token(key).prefix(6)) · \(status)", at: 0)
        history = Array(history.prefix(50))
        defaults.set(history, forKey: "deliveryHistory")
    }

    func clearHistory() {
        history = []
        defaults.removeObject(forKey: "deliveryHistory")
    }
}
