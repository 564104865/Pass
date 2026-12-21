import AppKit

enum ProviderIcon {
    private static let cache = NSCache<NSString, NSImage>()

    static func image(for name: String) -> NSImage {
        let provider = Provider(rawValue: name) ?? .other
        let key = provider.rawValue as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let workspace = NSWorkspace.shared
        let image = applicationURL(for: provider, workspace: workspace)
            .map { workspace.icon(forFile: $0.path) } ?? fallback(for: provider)
        cache.setObject(image, forKey: key)
        return image
    }

    private static func applicationURL(for provider: Provider, workspace: NSWorkspace) -> URL? {
        if let bundleID = provider.bundleID,
           let url = workspace.urlForApplication(withBundleIdentifier: bundleID) {
            return url
        }

        let fileManager = FileManager.default
        let folders = fileManager.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask])
        for folder in folders {
            for name in provider.applicationNames {
                let url = folder.appendingPathComponent(name + ".app", isDirectory: true)
                var isDirectory: ObjCBool = false
                if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    return url
                }
            }
        }
        return nil
    }

    private static func fallback(for provider: Provider) -> NSImage {
        let (symbolName, color) = provider.fallback
        let configuration = NSImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
            .applying(.init(paletteColors: [.white]))
        let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)

        return NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            color.setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).fill()
            if let symbol {
                let size = symbol.size
                let frame = NSRect(
                    x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                    width: size.width, height: size.height
                )
                symbol.draw(in: frame)
            }
            return true
        }
    }

    private enum Provider: String {
        case codex = "Codex"
        case claude = "Claude Code"
        case workBuddy = "WorkBuddy"
        case antigravity = "Antigravity"
        case zcode = "ZCode"
        case other

        var bundleID: String? {
            switch self {
            case .codex: return "com.openai.codex"
            case .claude: return "com.anthropic.claudefordesktop"
            case .antigravity: return "com.google.antigravity"
            case .workBuddy, .zcode, .other: return nil
            }
        }

        var applicationNames: [String] {
            switch self {
            case .claude: return [rawValue, "Claude"]
            case .antigravity: return [rawValue, "Google Antigravity"]
            case .other: return []
            default: return [rawValue]
            }
        }

        var fallback: (String, NSColor) {
            switch self {
            case .codex: return ("terminal", .systemIndigo)
            case .claude: return ("sun.max.fill", .systemOrange)
            case .workBuddy: return ("briefcase.fill", .systemTeal)
            case .antigravity: return ("sparkles", .systemPurple)
            case .zcode: return ("chevron.left.forwardslash.chevron.right", .systemBlue)
            case .other: return ("app", .systemGray)
            }
        }
    }
}
