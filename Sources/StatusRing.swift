import AppKit

enum StatusRing {
    private enum State: String {
        case paused, unavailable, normal, warning, critical

        var progressColor: NSColor {
            switch self {
            case .normal: return NSColor(srgbRed: 0.18, green: 0.62, blue: 1, alpha: 1)
            case .warning: return NSColor(srgbRed: 1, green: 0.66, blue: 0.25, alpha: 1)
            case .critical: return NSColor(srgbRed: 1, green: 0.34, blue: 0.39, alpha: 1)
            case .paused, .unavailable: return StatusRing.trackColor
            }
        }
    }

    private static let size = NSSize(width: 20, height: 20)
    private static let center = NSPoint(x: 10, y: 10)
    private static let radius: CGFloat = 8.25
    private static let steps = 200
    private static let outlineColor = NSColor(srgbRed: 0.13, green: 0.15, blue: 0.18, alpha: 1)
    private static let trackColor = NSColor(srgbRed: 0.63, green: 0.66, blue: 0.70, alpha: 1)
    private static let passIcon: NSImage = {
        let iconSize = NSSize(width: 12, height: 12)
        let configuration = NSImage.SymbolConfiguration(pointSize: 9, weight: .medium)
            .applying(.init(paletteColors: [.white]))
        let symbol = NSImage(systemSymbolName: "paperplane.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        return NSImage(size: iconSize, flipped: false) { rect in
            outlineColor.setFill()
            NSBezierPath(ovalIn: rect).fill()
            if let symbol {
                let frame = NSRect(x: rect.midX - symbol.size.width / 2,
                                   y: rect.midY - symbol.size.height / 2,
                                   width: symbol.size.width, height: symbol.size.height)
                symbol.draw(in: frame)
            }
            return true
        }
    }()
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    static func image(provider: String?, used: Int, window: Int, paused: Bool) -> NSImage {
        let provider = provider?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let state: State
        let progress: Int
        let description: String

        if paused {
            state = .paused
            progress = 0
            description = "自动交接已暂停"
        } else if window <= 0 || used < 0 {
            state = .unavailable
            progress = 0
            description = "进度不可用"
        } else {
            // Half-percent buckets keep cache keys stable. Full-width division preserves
            // the exact threshold for every Int input without overflowing.
            progress = window.dividingFullWidth(min(used, window).multipliedFullWidth(by: steps)).quotient
            state = progress >= 190 ? .critical : progress >= 160 ? .warning : .normal
            description = "累计用量达到阈值的  \(progress / 2)%"
        }

        let key = "\(state.rawValue):\(progress):\(provider)" as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let icon = provider.isEmpty ? passIcon : ProviderIcon.image(for: provider)
        let result = NSImage(size: size)
        result.accessibilityDescription = provider.isEmpty ? description : "\(provider)，\(description)"
        for scale in [1, 2] {
            if let representation = bitmap(scale: scale, state: state, progress: progress, icon: icon) {
                result.addRepresentation(representation)
            }
        }
        cache.setObject(result, forKey: key)
        return result
    }

    private static func bitmap(scale: Int, state: State, progress: Int, icon: NSImage) -> NSBitmapImageRep? {
        let pixels = Int(size.width) * scale
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixels, height: pixels,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        drawRing(state: state, progress: progress)
        let iconFrame = NSRect(x: 4, y: 4, width: 12, height: 12)
        icon.draw(in: iconFrame, from: .zero, operation: .sourceOver, fraction: 1,
                  respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        NSGraphicsContext.restoreGraphicsState()

        guard let rendered = context.makeImage() else { return nil }
        let representation = NSBitmapImageRep(cgImage: rendered)
        representation.size = size
        return representation
    }

    private static func drawRing(state: State, progress: Int) {
        let track = NSBezierPath()
        track.lineCapStyle = .round
        switch state {
        case .paused:
            appendArc(to: track, from: -59, to: 239)
            for x: CGFloat in [8.5, 11.5] {
                track.move(to: NSPoint(x: x, y: 1.35))
                track.line(to: NSPoint(x: x, y: 3.05))
            }
        case .unavailable:
            for start in stride(from: 0, to: 360, by: 60) {
                appendArc(to: track, from: CGFloat(start + 16), to: CGFloat(start + 44))
            }
        case .normal, .warning, .critical:
            track.appendOval(in: NSRect(x: center.x - radius, y: center.y - radius,
                                       width: radius * 2, height: radius * 2))
        }

        stroke(track, width: 2.45, color: outlineColor.withAlphaComponent(0.5))
        stroke(track, width: 1.55, color: trackColor)

        guard progress > 0 else { return }
        let fill = NSBezierPath()
        if progress == steps {
            fill.appendOval(in: track.bounds)
        } else {
            fill.lineCapStyle = progress < 190 ? .round : .butt
            let angle = 360 * CGFloat(progress) / CGFloat(steps)
            appendArc(to: fill, from: 90 - angle, to: 90)
        }
        stroke(fill, width: 2.0, color: state.progressColor)
    }

    private static func appendArc(to path: NSBezierPath, from start: CGFloat, to end: CGFloat) {
        let radians = start * .pi / 180
        path.move(to: NSPoint(x: center.x + radius * cos(radians), y: center.y + radius * sin(radians)))
        path.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
    }

    private static func stroke(_ path: NSBezierPath, width: CGFloat, color: NSColor) {
        path.lineWidth = width
        color.setStroke()
        path.stroke()
    }
}
