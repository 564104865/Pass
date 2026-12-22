import PassCore
import AppKit

enum TriggerRules {
    private static let overridesKey = "triggerRuleOverrides"
    private static let defaultMode = "totalTokens"
    private static let defaultRemainingPct = 12.0
    private static let defaultRemainingTokens = 30_000
    private static let defaultTotalTokens = 9_000_000

    enum Mode: String, CaseIterable {
        case inherit, any, all

        var title: String {
            switch self {
            case .inherit: return "继承单阈值"
            case .any: return "任一条件"
            case .all: return "全部条件"
            }
        }
    }

    enum Metric: String, CaseIterable {
        case remainingPct, remainingTokens, totalTokens, compactions

        var title: String {
            switch self {
            case .remainingPct: return "剩余 % ≤"
            case .remainingTokens: return "剩余 tokens ≤"
            case .totalTokens: return "累计 tokens ≥"
            case .compactions: return "压缩次数 ≥"
            }
        }

        var inputHint: String {
            switch self {
            case .remainingPct: return "请输入大于 0 且不超过 100 的百分比。"
            case .remainingTokens, .totalTokens: return "请输入正整数 tokens，可用 900k、9m 或 1b。"
            case .compactions: return "请输入大于 0 的整数。"
            }
        }

        fileprivate func condition(from input: String) -> Condition? {
            switch self {
            case .remainingPct:
                guard let limit = Double(input), limit > 0, limit <= 100 else { return nil }
                return .remainingPct(limit)
            case .remainingTokens:
                return tokenCount(input).map(Condition.remainingTokens)
            case .totalTokens:
                return tokenCount(input).map(Condition.totalTokens)
            case .compactions:
                guard let limit = Int(input), limit > 0 else { return nil }
                return .compactions(limit)
            }
        }

        private func tokenCount(_ input: String) -> Int? {
            if let value = Int(input), value > 0 { return value }
            let input = input.lowercased()
            guard input.range(of: #"^[0-9]+(\.[0-9]+)?[kmb]$"#, options: .regularExpression) != nil,
                  let suffix = input.last,
                  let amount = Decimal(string: String(input.dropLast()), locale: Locale(identifier: "en_US_POSIX"))
            else { return nil }
            let multiplier = ["k": 1_000, "m": 1_000_000, "b": 1_000_000_000][suffix, default: 1]
            let scaled = NSDecimalNumber(decimal: amount * Decimal(multiplier))
            guard let count = Int(scaled.stringValue), count > 0 else { return nil }
            return count
        }
    }

    fileprivate enum Condition {
        case remainingPct(Double)
        case remainingTokens(Int)
        case totalTokens(Int)
        case compactions(Int)

        func matchDescription(_ t: ThreadState) -> String? {
            switch self {
            case .remainingPct(let limit):
                guard let remaining = remainingTokens(in: t) else { return nil }
                let actual = Double(remaining) * 100 / Double(t.window)
                guard actual <= limit else { return nil }
                return "剩余 \(String(format: "%g", actual))% ≤ \(String(format: "%g", limit))%"
            case .remainingTokens(let limit):
                guard let actual = remainingTokens(in: t), actual <= limit else { return nil }
                return "剩余 \(actual) tokens ≤ \(limit) tokens"
            case .totalTokens(let limit):
                guard t.totalTokens >= limit else { return nil }
                return "累计 \(t.totalTokens) tokens ≥ \(limit) tokens"
            case .compactions(let limit):
                guard t.compactions >= limit else { return nil }
                return "压缩 \(t.compactions) 次 ≥ \(limit) 次"
            }
        }

        private func remainingTokens(in t: ThreadState) -> Int? {
            ContextUsage.remaining(used: t.used, window: t.window)
        }
    }

    struct Input {
        var mode: Mode
        var thresholds: [Metric: String] = [:]

        fileprivate init?(stored: [String: String]) {
            guard let rawMode = stored["mode"], let mode = Mode(rawValue: rawMode) else { return nil }
            self.mode = mode
            for metric in Metric.allCases {
                thresholds[metric] = stored[metric.rawValue]
            }
        }

        init(mode: Mode, thresholds: [Metric: String] = [:]) {
            self.mode = mode
            self.thresholds = thresholds
        }

        fileprivate func validate() throws -> (conditions: [Condition], stored: [String: String]) {
            guard mode != .inherit else { return ([], [:]) }
            var conditions: [Condition] = []
            var stored = ["mode": mode.rawValue]
            for metric in Metric.allCases {
                let raw = (thresholds[metric] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { continue }
                guard let condition = metric.condition(from: raw) else {
                    throw ValidationError(message: "\(metric.title)　\(metric.inputHint)")
                }
                conditions.append(condition)
                stored[metric.rawValue] = raw
            }
            guard !conditions.isEmpty else { throw ValidationError(message: "请至少填写一个条件。") }
            return (conditions, stored)
        }
    }

    private struct ValidationError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func totalLimit(for provider: ProviderKind, defaults: UserDefaults = .standard) -> Int? {
        guard provider.supportsAutoHandoff else { return nil }
        if let stored = defaults.dictionary(forKey: overridesKey)?[provider.rawValue] {
            guard let fields = stored as? [String: String], let input = Input(stored: fields) else { return nil }
            if input.mode != .inherit {
                guard let conditions = try? input.validate().conditions else { return nil }
                for case let .totalTokens(limit) in conditions { return limit }
                return nil
            }
        }
        guard case let .totalTokens(limit) = inheritedCondition(defaults) else { return nil }
        return limit
    }

    static func matches(_ t: ThreadState, defaults: UserDefaults = .standard) -> Bool {
        reason(t, defaults: defaults) != ""
    }

    static func reason(_ t: ThreadState) -> String {
        reason(t, defaults: .standard)
    }

    static func reason(_ t: ThreadState, defaults: UserDefaults) -> String {
        guard t.provider.supportsAutoHandoff else { return "" }
        guard let stored = defaults.dictionary(forKey: overridesKey)?[t.provider.rawValue] else {
            return inheritedCondition(defaults)?.matchDescription(t) ?? ""
        }
        guard let fields = stored as? [String: String], let input = Input(stored: fields) else { return "" }
        if input.mode == .inherit {
            return inheritedCondition(defaults)?.matchDescription(t) ?? ""
        }
        guard let conditions = try? input.validate().conditions else { return "" }
        let matched = conditions.compactMap { $0.matchDescription(t) }
        guard !matched.isEmpty, input.mode == .any || matched.count == conditions.count else { return "" }
        return "\(input.mode.title) · \(matched.joined(separator: "、"))"
    }

    private static func inheritedCondition(_ defaults: UserDefaults) -> Condition? {
        switch defaults.string(forKey: Prefs.triggerMode) ?? defaultMode {
        case "totalTokens":
            let limit = defaults.object(forKey: Prefs.totalTokensThreshold) == nil
                ? defaultTotalTokens : defaults.integer(forKey: Prefs.totalTokensThreshold)
            return limit > 0 ? .totalTokens(limit) : nil
        case "remainingTokens":
            let limit = defaults.object(forKey: Prefs.remainingThreshold) == nil
                ? defaultRemainingTokens : defaults.integer(forKey: Prefs.remainingThreshold)
            return limit > 0 ? .remainingTokens(limit) : nil
        default:
            let limit = defaults.object(forKey: Prefs.remainingPctThreshold) == nil
                ? defaultRemainingPct : defaults.double(forKey: Prefs.remainingPctThreshold)
            return limit > 0 && limit <= 100 ? .remainingPct(limit) : nil
        }
    }

    static func save(_ inputs: [ProviderKind: Input], defaults: UserDefaults) throws {
        var overrides = defaults.dictionary(forKey: overridesKey) ?? [:]
        for (provider, input) in inputs {
            do {
                let stored = try input.validate().stored
                guard provider.supportsAutoHandoff, provider != .workbuddy || stored["compactions"] == nil else {
                    throw ValidationError(message: "该平台不支持此条件。")
                }
                overrides[provider.rawValue] = stored.isEmpty ? nil : stored
            } catch {
                throw ValidationError(message: "\(provider.displayName) · \(error.localizedDescription)")
            }
        }
        defaults.set(overrides, forKey: overridesKey)
    }

    static func reset() {
        reset(in: .standard)
    }

    static func reset(in defaults: UserDefaults) {
        defaults.set(defaultMode, forKey: Prefs.triggerMode)
        defaults.set(defaultRemainingPct, forKey: Prefs.remainingPctThreshold)
        defaults.set(defaultRemainingTokens, forKey: Prefs.remainingThreshold)
        defaults.set(defaultTotalTokens, forKey: Prefs.totalTokensThreshold)
        defaults.removeObject(forKey: overridesKey)
    }

    @MainActor
    static func edit() {
        let defaults = UserDefaults.standard
        let overrides = defaults.dictionary(forKey: overridesKey) ?? [:]
        let rows = [ProviderKind.codex, .claude, .workbuddy].map { provider in
            let stored = (overrides[provider.rawValue] as? [String: String]).flatMap(Input.init(stored:))
            return EditorRow(provider: provider, input: stored ?? Input(mode: .inherit))
        }
        let header = ["平台", "触发方式"] + Metric.allCases.map(\.title)
        let grid = NSGridView(views: [header.map { NSTextField(labelWithString: $0) }] + rows.map(\.views))
        grid.columnSpacing = 12
        grid.rowSpacing = 8
        grid.yPlacement = .center
        grid.setFrameSize(grid.fittingSize)

        let alert = NSAlert()
        alert.messageText = "按平台设置触发规则"
        alert.informativeText = "继承使用全局单阈值。组合规则只评估已填写的条件。"
        alert.accessoryView = grid
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        while alert.runModal() == .alertFirstButtonReturn {
            alert.window.makeFirstResponder(nil)
            let inputs = Dictionary(uniqueKeysWithValues: rows.map { ($0.provider, $0.input) })
            do {
                try save(inputs, defaults: defaults)
                return
            } catch {
                let warning = NSAlert()
                warning.alertStyle = .warning
                warning.messageText = "触发规则无效"
                warning.informativeText = error.localizedDescription
                warning.addButton(withTitle: "返回编辑")
                warning.runModal()
            }
        }
    }

    @MainActor
    private final class EditorRow: NSObject {
        let provider: ProviderKind
        let popup = NSPopUpButton()
        let fields: [NSTextField]

        init(provider: ProviderKind, input: Input) {
            self.provider = provider
            fields = Metric.allCases.map { metric in
                let field = NSTextField(string: input.thresholds[metric] ?? "")
                field.widthAnchor.constraint(equalToConstant: 92).isActive = true
                field.setAccessibilityLabel("\(provider.displayName) \(metric.title)")
                return field
            }
            super.init()
            popup.addItems(withTitles: Mode.allCases.map(\.title))
            popup.selectItem(at: Mode.allCases.firstIndex(of: input.mode) ?? 0)
            popup.setAccessibilityLabel("\(provider.displayName) 触发方式")
            popup.target = self
            popup.action = #selector(updateFields)
            updateFields()
        }

        private var mode: Mode { Mode.allCases[popup.indexOfSelectedItem] }

        var input: Input {
            let thresholds = Dictionary(uniqueKeysWithValues: zip(Metric.allCases, fields.map(\.stringValue)))
            return Input(mode: mode, thresholds: thresholds)
        }

        var views: [NSView] {
            [NSTextField(labelWithString: provider.displayName), popup] + fields
        }

        @objc private func updateFields() {
            for (metric, field) in zip(Metric.allCases, fields) {
                let supported = provider != .workbuddy || metric != .compactions
                field.isEnabled = supported && mode != .inherit
                if !supported { field.placeholderString = "不支持" }
            }
        }
    }
}
