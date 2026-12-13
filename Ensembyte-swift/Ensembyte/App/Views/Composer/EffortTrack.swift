/**
 * [INPUT]: প্রোভাইডার, Hydra জোড়া, Fast Mode, হাতলের অবস্থান ও দৃশ্যমানতা।
 * [OUTPUT]: EffortBrand, EffortPairBrand আর সময়ভিত্তিক EffortTrackArtwork।
 * [POS]: শুধু ট্র্যাকের Canvas পুনরায় আঁকে। EffortSlider অঙ্গভঙ্গি ও নির্বাচনের মালিক।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

// MARK: - Color

enum EffortBrand: Hashable {
    case codex, claude, deepseek, meta, antigravity, teal, ember, violet, silver

    init(provider: ProviderKind?) {
        self = switch provider {
        case .codex: .codex
        case .claude: .claude
        case .deepseek: .deepseek
        case .meta: .meta
        case .antigravity: .antigravity
        case .opencode, .opencodeGo, .pi, .omp: .teal
        case .commandcode, .devin: .ember
        case .copilot, .zai, nil: .violet
        case .cursor, .grok: .silver
        }
    }

    static let gemini = [
        Color(red: 0.17, green: 0.5, blue: 0.98),
        Color(red: 0.58, green: 0.32, blue: 0.93),
        Color(red: 1.0, green: 0.39, blue: 0.42),
    ]

    var colors: [Color] {
        switch self {
        case .codex: [Color(red: 0.12, green: 0.37, blue: 0.94), .indigo, Color(red: 0.76, green: 0.30, blue: 1)]
        case .claude: [Color(red: 0.68, green: 0.16, blue: 0.14), Color(red: 0.91, green: 0.36, blue: 0.18), .orange]
        case .deepseek: [Color(red: 0.19, green: 0.16, blue: 0.78), .blue, .cyan]
        case .meta: [Color(red: 0.02, green: 0.32, blue: 0.91), .cyan, .mint]
        case .antigravity: Self.gemini
        case .teal: [Color(red: 0, green: 0.34, blue: 0.46), .teal, .mint]
        case .ember: [Color(red: 0.59, green: 0.1, blue: 0.34), .pink, .orange]
        case .violet: [Color(red: 0.26, green: 0.15, blue: 0.77), .purple, .pink]
        case .silver: [Color(red: 0.24, green: 0.29, blue: 0.41), .gray, Color(red: 0.68, green: 0.79, blue: 0.95)]
        }
    }

    var titleColor: Color { colors[1] }
    var isLight: Bool { self == .silver }
}

struct EffortPairBrand: Hashable {
    let colors: [Color]

    init(_ pair: HydraPair) {
        if pair.sendsHeadsElsewhere {
            colors = EffortBrand(provider: pair.headsProvider).colors
        } else {
            colors = HydraRoster.personas.prefix(4).map(\.color)
        }
    }
}

// MARK: - Frame scheduling

struct EffortTrack: View {
    let brand: EffortBrand
    let pair: EffortPairBrand?
    let fastMode: Bool
    var progress: CGFloat
    let active: Bool
    let performanceMode: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var started = Date.now

    var body: some View {
        let interval = EffortMotion.frameInterval(
            reduceMotion: reduceMotion, performanceMode: performanceMode,
            isVisible: FrontMonitor.shared.isVisible, isActive: active
        )
        Group {
            if let interval {
                TimelineView(.animation(minimumInterval: interval)) { timeline in
                    art(at: timeline.date.timeIntervalSince(started), active: active)
                }
            } else {
                art(at: 0, active: false)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func art(at time: TimeInterval, active: Bool) -> some View {
        EffortTrackArtwork(brand: brand, pair: pair, fastMode: fastMode, progress: progress, time: time, active: active)
    }
}

// MARK: - Artwork

/// একই সময় ও একই অবস্থান দিলে একই ফ্রেম পাওয়া যায়। ড্র্যাগের সময় নতুন কণা তৈরি করতে হয় না।
struct EffortTrackArtwork: View, Animatable {
    let brand: EffortBrand
    let pair: EffortPairBrand?
    let fastMode: Bool
    var progress: CGFloat
    let time: TimeInterval
    let active: Bool

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private var palette: [Color] {
        let lead = brand.colors
        var colors = pair.map { [lead[0], lead[1]] + $0.colors } ?? lead
        if fastMode { colors += [.orange, Color(red: 1, green: 0.82, blue: 0.24)] }
        return colors
    }

    var body: some View {
        let level = min(1, max(0, progress))
        let colors = palette
        Canvas { context, size in
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
            let bounds = CGRect(origin: .zero, size: size)
            let inset = min(size.width, size.height) * 0.5
            let handle = inset + level * (bounds.width - 2 * inset)
            let fillWidth = handle + inset
            let base = Color(red: 0.065, green: 0.08, blue: 0.13)
            let surface = Path(bounds)
            context.fill(surface, with: .linearGradient(
                Gradient(colors: [base.mix(with: colors[0], by: 0.19), base, base.mix(with: colors[1], by: 0.19)]),
                startPoint: .zero, endPoint: CGPoint(x: bounds.maxX, y: bounds.maxY)
            ))

            var fill = context
            let area = CGRect(x: 0, y: 0, width: fillWidth, height: size.height)
            fill.clip(to: Path(roundedRect: area, cornerRadius: min(12, inset)))
            let strength = 0.62 + 0.38 * level
            fill.fill(surface, with: .linearGradient(
                Gradient(colors: colors.map { base.mix(with: $0, by: strength) }),
                startPoint: CGPoint(x: 0, y: bounds.maxY), endPoint: CGPoint(x: fillWidth, y: 0)
            ))
            fill.fill(surface, with: .linearGradient(
                Gradient(colors: [.white.opacity(0.12), .clear, .black.opacity(0.22)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: bounds.maxY)
            ))
            fill.fill(surface, with: .radialGradient(
                Gradient(colors: [.white.opacity(active ? 0.55 : 0.36), .clear]),
                center: CGPoint(x: handle, y: bounds.midY), startRadius: 1, endRadius: 46
            ))

            drawWaves(in: context, fill: fill, bounds: bounds, handle: handle, level: level)
            drawLights(in: fill, bounds: area, level: level)
        }
    }

    /// নমুনার সংখ্যা প্রস্থের সঙ্গে সীমিত থাকে। সব রেখা হাতলের কাছে এসে মেশে।
    private func drawWaves(in context: GraphicsContext, fill: GraphicsContext, bounds: CGRect, handle: CGFloat, level: CGFloat) {
        let steps = min(150, max(2, Int(bounds.width / 2)))
        let phase = time * (fastMode ? 4.4 : 2.2)
        let amplitude = bounds.height * (0.14 + level * 0.11 + (active ? 0.05 : 0))
        let tint = fastMode ? Color(red: 1, green: 0.94, blue: 0.6) : Color.white
        for strand in 0..<7 {
            let offset = Double(strand - 3)
            var path = Path()
            for sample in 0...steps {
                let x = bounds.width * Double(sample) / Double(steps)
                let distance = min(1, abs(handle - x) / 42)
                let envelope = 0.14 + 0.86 * distance * distance * (3 - 2 * distance)
                let wave = sin(x * 0.052 - phase + offset * 0.27)
                let swell = cos(x * 0.026 + phase * 0.64 - offset * 0.55)
                let height = (wave * 0.68 + swell * 0.42) * amplitude + offset * 1.25
                let point = CGPoint(x: x, y: bounds.midY + height * envelope)
                if sample == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            let center = strand == 3
            context.stroke(path, with: .color(tint.opacity(center ? 0.16 : 0.06)), lineWidth: center ? 1 : 0.6)
            fill.stroke(path, with: .color(tint.opacity(center ? 0.65 : 0.22)), lineWidth: center ? 1.25 : 0.75)
        }
    }

    private func drawLights(in context: GraphicsContext, bounds: CGRect, level: CGFloat) {
        let width = bounds.width
        let speed = fastMode ? 116.0 : 24.0
        for i in 0..<min(36, max(4, Int(width / 9))) {
            let seed = Double(i)
            let unit = (seed * 0.618034).truncatingRemainder(dividingBy: 1)
            let velocity = speed * (0.65 + 0.83 * unit)
            let x = (unit * width + time * velocity).truncatingRemainder(dividingBy: width)
            let y = bounds.midY + bounds.height * 0.35 * sin(seed * 7.7 + 0.6 * time)
            let pulse = 0.62 + 0.38 * sin(time * 3.1 + seed)
            let fade = min(1, x / 12, (width - x) / 12)
            let opacity = (0.55 + level * 0.43) * fade * pulse
            let radius = 0.45 + unit * 0.85
            if fastMode {
                let tail = CGRect(x: x - 8 - unit * 12, y: y, width: 8 + unit * 12, height: radius)
                context.fill(Path(roundedRect: tail, cornerRadius: radius / 2), with: .linearGradient(
                    Gradient(colors: [.clear, .white.opacity(opacity)]),
                    startPoint: CGPoint(x: tail.minX, y: y), endPoint: CGPoint(x: x, y: y)
                ))
            } else {
                let dot = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                context.fill(Path(ellipseIn: dot), with: .color(.white.opacity(opacity)))
            }
        }
    }
}
