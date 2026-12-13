/**
 * [INPUT]: EffortScale, বর্তমান পছন্দ, মডেল ও Hydra জোড়ার রং।
 * [OUTPUT]: EffortSliderCard, ড্র্যাগ, কিবোর্ড ও VoiceOver-এর জন্য একটিই স্লাইডার।
 * [POS]: Composer, Models Settings ও ক্যাপচার একই কার্ড ব্যবহার করে। অঙ্কন করে EffortTrackArtwork।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

struct EffortPairLook: Hashable {
    /// "Fable + Opus (1M context)".
    var title: String
    var brand: EffortPairBrand
    /// The heads' effort by name, when the pair sets one.
    var headsEffort: String?

    @MainActor
    init(_ pair: HydraPair, registry: ProviderRegistry, resolvedHeadsEffort: String?) {
        title = HydraPairSummary.title(pair, registry: registry)
        brand = EffortPairBrand(pair)
        headsEffort = (pair.workerEffort ?? resolvedHeadsEffort).map { ModelOption.effortTitle($0).lowercased() }
    }

    /// Whose effort the slider sets, and what the heads run at.
    var caption: String {
        if let headsEffort { return "The lead's effort · heads run at \(headsEffort) effort" }
        return "The lead's effort · heads keep their own"
    }
}

struct EffortSliderCard: View {
    let modelName: String
    let provider: ProviderKind?
    var pair: EffortPairLook? = nil
    let efforts: [String]
    let defaultEffort: String?
    let supportsFast: Bool
    @Binding var effort: String?
    var guidance: Binding<EffortGuidance?> = .constant(nil)
    @Binding var fastMode: Bool
    var onTitleTap: (() -> Void)?
    let onReset: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("performanceMode", store: CaptureRun.defaults ?? .standard) private var performanceMode = false
    @State private var isTitleHovering = false

    private var scale: EffortScale { EffortScale(efforts: efforts, defaultEffort: defaultEffort) }
    private var name: String { pair?.title ?? modelName }

    var body: some View {
        let levels = scale
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let onTitleTap {
                    Button(action: onTitleTap) {
                        modelLabel
                            .padding(.horizontal, 5)
                            .background(Chrome.overlay(isTitleHovering ? 0.08 : 0), in: .rect(cornerRadius: 7))
                            .contentShape(.rect)
                    }
                    .padding(.leading, -5)
                    .buttonStyle(.plain)
                    .onHover { hover in
                        withAnimation(reduceMotion || performanceMode ? nil : Chrome.hover) { isTitleHovering = hover }
                    }
                    .help("Choose a model")
                    .accessibilityLabel("Choose a model")
                    .accessibilityValue(Text(verbatim: name))
                } else {
                    modelLabel
                }
                Spacer(minLength: 3)
                if supportsFast {
                    EffortAction(symbol: fastMode ? "bolt.fill" : "bolt", label: "Fast mode", active: fastMode) {
                        fastMode.toggle()
                    }
                    .accessibilityValue(fastMode ? "On" : "Off")
                }
                EffortAction(symbol: "arrow.counterclockwise", label: "Reset to default", action: onReset)
            }
            EffortSlider(
                scale: levels,
                selection: levels.index(effort: effort, guidance: guidance.wrappedValue),
                automatic: levels.selectedIndex(effort: effort, guidance: guidance.wrappedValue) == nil,
                brand: EffortBrand(provider: provider),
                pair: pair?.brand,
                fastMode: supportsFast && fastMode,
                performanceMode: performanceMode,
                onSelect: select
            )
            .id(levels)
            if let pair {
                Text(verbatim: pair.caption)
                    .font(.system(size: 11))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var modelLabel: some View {
        HStack(spacing: 6) {
            if pair != nil {
                HydraMarkImage().frame(width: 16, height: 16)
            } else if let provider {
                ProviderIcon(provider: provider, size: 16)
            }
            Text(verbatim: name)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            if onTitleTap != nil {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
            }
        }
        .foregroundStyle(Chrome.primaryText)
        .frame(height: 28)
        .help(name)
    }

    func select(_ index: Int) {
        switch scale.choice(at: index) {
        case .native(let value):
            if effort != value { effort = value }
        case .guided(let value):
            if guidance.wrappedValue != value { guidance.wrappedValue = value }
        case nil:
            break
        }
    }
}

private struct EffortAction: View {
    let symbol: String
    let label: String
    var active = false
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(active ? Color(nsColor: .systemOrange) : Chrome.secondaryText)
                .frame(width: 28, height: 28)
                .background {
                    Circle().fill(active ? Color.orange.opacity(0.16) : Chrome.overlay(hovering ? 0.12 : 0.055))
                }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .onHover { hover in withAnimation(reduceMotion ? nil : Chrome.hover) { hovering = hover } }
        .help(label)
        .accessibilityLabel(Text(label))
    }
}

// MARK: - Pointer and keyboard

struct EffortSliderGeometry {
    let width: CGFloat
    let count: Int
    static let handleSize: CGFloat = 28
    static let height: CGFloat = 36
    private var inset: CGFloat { min(width / 2, Self.height / 2) }
    private var travel: CGFloat { width - 2 * inset }
    private var last: Int { max(0, count - 1) }

    init(width: CGFloat, count: Int) {
        self.width = width.isFinite ? max(0, width) : 0
        self.count = max(0, count)
    }

    func x(for index: Int) -> CGFloat {
        guard last > 0 else { return width / 2 }
        return inset + CGFloat(min(last, max(0, index))) / CGFloat(last) * travel
    }

    func index(at x: CGFloat) -> Int {
        guard x.isFinite, travel > 0, last > 0 else { return 0 }
        if x >= width - inset { return last }
        if x <= inset { return 0 }
        return min(last, Int(((x - inset) / travel * CGFloat(last)).rounded()))
    }

    /// হাতলের যে বিন্দুতে চেপেছেন, ড্র্যাগের সময় সেই বিন্দুই কার্সরের নিচে থাকে।
    func dragX(start: CGFloat, location: CGFloat, selected: Int, rightToLeft: Bool = false) -> CGFloat {
        let center = x(for: selected)
        guard start.isFinite, location.isFinite else { return center }
        let origin = rightToLeft ? width - start : start
        let pointer = rightToLeft ? width - location : location
        let offset = abs(origin - center) <= Self.handleSize / 2 ? origin - center : 0
        return min(width - inset, max(inset, pointer - offset))
    }

    func adjusted(_ index: Int, by step: Int) -> Int {
        let current = min(last, max(0, index))
        return min(last, max(0, current + step.signum()))
    }

    /// প্রতিটি স্টপের মাঝখানে সীমানা রাখুন। বড় লেখার জন্য পাশের বাড়তি জায়গা নিন।
    func captionWidths(fitting minimums: [CGFloat]) -> [CGFloat] {
        guard minimums.count > 1 else { return minimums.isEmpty ? [] : [width] }
        let total = minimums.reduce(0, +)
        let scale = total > width ? width / total : 1
        let step = travel / CGFloat(minimums.count - 1)
        var remaining = total * scale
        var left: CGFloat = 0
        return minimums.enumerated().map { index, minimum in
            let needed = minimum * scale
            remaining -= needed
            let ideal = inset + (CGFloat(index) + 0.5) * step
            let right = index == minimums.count - 1 ? width : min(width - remaining, max(left + needed, ideal))
            defer { left = right }
            return max(0, right - left)
        }
    }

    func progress(at x: CGFloat) -> CGFloat {
        guard x.isFinite, travel > 0 else { return 0 }
        return min(1, max(0, (x - inset) / travel))
    }
}

enum EffortMotion {
    static func frameInterval(reduceMotion: Bool, performanceMode: Bool, isVisible: Bool, isActive: Bool) -> TimeInterval? {
        guard !reduceMotion, !performanceMode, isVisible else { return nil }
        return 1.0 / (isActive ? 60 : 30)
    }
}

// MARK: - Slider

private struct EffortSlider: View {
    let scale: EffortScale
    let selection: Int
    let automatic: Bool
    let brand: EffortBrand
    let pair: EffortPairBrand?
    let fastMode: Bool
    let performanceMode: Bool
    let onSelect: (Int) -> Void

    private struct Drag {
        let x: CGFloat
        let stop: Int
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.layoutDirection) private var direction
    @GestureState private var drag: Drag?
    @State private var hovering = false

    private var current: Int { drag?.stop ?? selection }
    private var showsDefault: Bool { automatic && drag == nil }
    private var level: String { showsDefault ? "Default" : scale.choices[current].title }
    private var staticMode: Bool { reduceMotion || performanceMode }
    private var accent: Color { fastMode ? .orange : pair?.colors.last ?? brand.titleColor }
    private var label: String { scale.isGuided ? "Guided effort" : "Effort" }
    private var description: String {
        if scale.isGuided {
            return "Quick and Thorough add a preference to your message. Balanced sends it unchanged. This model has no adjustable effort setting."
        }
        let hint = "Higher effort can take longer. Use the arrow keys to change levels."
        guard let index = scale.defaultIndex else { return hint }
        return hint + " Default is " + scale.choices[index].title + "."
    }

    var body: some View {
        VStack(spacing: 5) {
            readout
            GeometryReader { proxy in
                let geometry = EffortSliderGeometry(width: proxy.size.width, count: scale.choices.count)
                let x = drag?.x ?? geometry.x(for: selection)
                VStack(spacing: 1) {
                    rail(geometry, x: x)
                    captions(geometry)
                }
            }
            .frame(height: EffortSliderGeometry.height + 23)
        }
        .focusable(interactions: .edit)
        .onMoveCommand { command in
            switch command {
            case .left: step(direction == .rightToLeft ? 1 : -1)
            case .right: step(direction == .rightToLeft ? -1 : 1)
            case .up: step(1)
            case .down: step(-1)
            default: break
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(pair != nil ? "Lead " + label.lowercased() : scale.isGuided ? label : "Reasoning effort"))
        .accessibilityValue(Text(verbatim: showsDefault ? "Provider default" : level + ", \(current + 1) of \(scale.choices.count)"))
        .accessibilityHint(Text(description))
        .accessibilityAdjustableAction { action in
            switch action {
            case .increment: step(1)
            case .decrement: step(-1)
            @unknown default: break
            }
        }
        .onChange(of: drag?.stop) { old, new in
            if let new, new != (old ?? selection) {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
        }
    }

    private var readout: some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Chrome.secondaryText)
            Image(systemName: "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(Chrome.secondaryText)
                .help(description)
            Spacer(minLength: 8)
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<4, id: \.self) { bar in
                    let lit = !showsDefault && bar <= Int((3 * Double(current) / Double(scale.choices.count - 1)).rounded())
                    Capsule()
                        .fill(lit ? accent : Chrome.overlay(0.16))
                        .frame(width: 2.5, height: CGFloat(4 + bar * 3))
                        .scaleEffect(y: lit || staticMode ? 1 : 0.7, anchor: .bottom)
                }
            }
            .animation(staticMode ? nil : .snappy(duration: 0.2), value: current)
            Text(verbatim: level)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)
                .lineLimit(1)
                .contentTransition(.opacity)
                .animation(staticMode ? nil : Chrome.hover, value: level)
        }
        .frame(height: 18)
        .padding(.bottom, 2)
    }

    private func rail(_ geometry: EffortSliderGeometry, x: CGFloat) -> some View {
        let active = hovering || drag != nil
        let height = EffortSliderGeometry.height
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return ZStack(alignment: .topLeading) {
            EffortTrack(
                brand: brand, pair: pair, fastMode: fastMode, progress: geometry.progress(at: x),
                active: active, performanceMode: performanceMode
            )
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.32), .white.opacity(0.05), .black.opacity(0.12)],
                                   startPoint: .top, endPoint: .bottom), lineWidth: 1
                )
            }
            stops(geometry, x: x)
            handle
                .position(x: x, y: height / 2)
        }
        .frame(width: geometry.width, height: height)
        .environment(\.layoutDirection, .leftToRight)
        .scaleEffect(x: direction == .rightToLeft ? -1 : 1)
        .animation(drag == nil && !staticMode ? .spring(response: 0.3, dampingFraction: 0.8) : nil, value: x)
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .gesture(dragGesture(geometry))
        .overlay {
            if contrast == .increased {
                shape.inset(by: -2).stroke(Chrome.primaryText, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
    }

    private func stops(_ geometry: EffortSliderGeometry, x: CGFloat) -> some View {
        Canvas { context, size in
            let step = max(1, Int(ceil(CGFloat(geometry.count) * 7 / max(1, geometry.width))))
            for stop in stride(from: 0, to: geometry.count, by: step) {
                let point = geometry.x(for: stop)
                let isDefault = scale.defaultIndex == stop
                let radius = isDefault ? 3.5 : 2.5
                let rect = CGRect(x: point - radius, y: size.height / 2 - radius, width: radius * 2, height: radius * 2)
                let dot = Path(ellipseIn: rect)
                context.fill(dot, with: .color(.black.opacity(0.25)))
                let opacity = contrast == .increased || point <= x ? 0.96 : 0.66
                if isDefault {
                    context.stroke(dot, with: .color(.white.opacity(opacity)), lineWidth: 1.5)
                } else {
                    context.fill(dot, with: .color(.white.opacity(opacity)))
                }
            }
        }
        .allowsHitTesting(false)
    }

    private var handle: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return shape
            .fill(LinearGradient(colors: [.white, Color(white: 0.9)], startPoint: .top, endPoint: .bottom))
            .overlay { shape.strokeBorder(.white.opacity(0.85), lineWidth: 1) }
            .overlay {
                HStack(spacing: 2.5) {
                    ForEach(0..<3, id: \.self) { slot in
                        Capsule()
                            .fill(accent.mix(with: .black, by: 0.34))
                            .frame(width: 2, height: slot == 1 ? 13 : 8)
                    }
                }
            }
            .frame(width: EffortSliderGeometry.handleSize, height: EffortSliderGeometry.handleSize)
            .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
            .shadow(color: accent.opacity(drag == nil ? 0.26 : 0.65), radius: 5)
            .scaleEffect(staticMode ? 1 : drag != nil ? 1.10 : hovering ? 1.04 : 1)
            .animation(staticMode ? nil : Chrome.hover, value: hovering)
            .animation(staticMode ? nil : .snappy(duration: 0.2), value: drag != nil)
    }

    private func captions(_ geometry: EffortSliderGeometry) -> some View {
        let all = geometry.count <= 7 && geometry.width >= CGFloat(geometry.count) * 39
        let stops = all ? Array(scale.choices.indices) : [0, geometry.count - 1]
        let titles = stops.map { stop in
            let title = scale.choices[stop].title
            return title == "Extra High" && geometry.count > 4 ? "X-High" : title
        }
        let font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let widths = geometry.captionWidths(fitting: titles.map {
            ceil(($0 as NSString).size(withAttributes: [.font: font]).width) + 4
        })
        return HStack(spacing: 0) {
            ForEach(stops.indices, id: \.self) { offset in
                let stop = stops[offset]
                let first = stop == 0
                let last = stop == geometry.count - 1
                let selected = !showsDefault && stop == current
                Button { onSelect(stop) } label: {
                    Text(verbatim: titles[offset])
                        .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Chrome.primaryText : Chrome.secondaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(width: widths[offset], height: 22, alignment: first ? .leading : last ? .trailing : .center)
                        .contentShape(.rect)
                }
                .help(scale.choices[stop].title + (scale.defaultIndex == stop ? " (default)" : ""))
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
        .frame(width: geometry.width, height: 22)
    }

    private func dragGesture(_ geometry: EffortSliderGeometry) -> some Gesture {
        func position(_ value: DragGesture.Value) -> CGFloat {
            geometry.dragX(start: value.startLocation.x, location: value.location.x,
                           selected: selection, rightToLeft: direction == .rightToLeft)
        }
        return DragGesture(minimumDistance: 0)
            .updating($drag) { value, state, transaction in
                transaction.disablesAnimations = true
                let x = position(value)
                state = Drag(x: x, stop: geometry.index(at: x))
            }
            .onEnded { value in
                onSelect(geometry.index(at: position(value)))
            }
    }

    private func step(_ amount: Int) {
        let geometry = EffortSliderGeometry(width: 0, count: scale.choices.count)
        let next = geometry.adjusted(selection, by: amount)
        if automatic || next != selection { onSelect(next) }
    }
}
