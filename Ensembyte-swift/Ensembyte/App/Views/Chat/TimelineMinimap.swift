/**
 * [INPUT]: Uses grouped transcript rows, the cached last user marker, and live scroll tracking.
 * [OUTPUT]: Draws visible outline ticks in a single Canvas, shows hover previews, and supports tap, scrub, and adjustable VoiceOver navigation.
 * [POS]: Runs beside the transcript. Reads visible selection separately from tick content.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

/// One tick in the conversation outline. Titles come from the block's own
/// content (user prompt, reply preview, tool verb, "Worked for …"), so the
/// rail reads as a miniature table of contents for the thread.
struct TimelineMinimapEntry: Identifiable, Hashable {
    let id: String
    let title: String
    let snippet: String
    /// 0…1, drives the tick width. Long replies read wide, short notices narrow.
    let weight: Double
}

enum TimelineMinimap {
    @MainActor
    static func entries(for blocks: [DisplayBlock]) -> [TimelineMinimapEntry] {
        blocks.compactMap(entry(for:))
    }

    /// One tick per message the user sent — prompts, follow-ups, attachments.
    /// Replies, tool runs, notices and summaries never get ticks.
    @MainActor
    private static func entry(for block: DisplayBlock) -> TimelineMinimapEntry? {
        switch block {
        case .turn(let id, _, let entries, _, _):
            guard let message = entries.compactMap({ userMessage(of: $0) }).first else { return nil }
            return userEntry(id: id, message: message)
        case .group(.single(let entry), _, _):
            guard case .user(let message) = entry.item.content else { return nil }
            return userEntry(id: entry.id, message: message)
        case .group(.work, _, _), .group(.heads, _, _), .working, .merging, .headsWorking, .backgroundTasks:
            return nil
        }
    }

    /// Titles by block id. A sent message never changes, so its title and snippet are cut
    /// once per thread rather than on every pass over the outline.
    @MainActor private static var entryCache = RecentCache<String, TimelineMinimapEntry>(limit: 400)

    @MainActor
    private static func userEntry(id: String, message: UserMessage) -> TimelineMinimapEntry {
        if let cached = entryCache.value(for: id) { return cached }
        let title = userTitle(for: message)
        let snippet = preview(message.text)
        let entry = TimelineMinimapEntry(
            id: id,
            title: title,
            snippet: snippet.isEmpty || snippet == title ? "" : snippet,
            weight: weight(of: message.text)
        )
        entryCache.insert(entry, for: id)
        return entry
    }

    private static func userTitle(for message: UserMessage) -> String {
        let title = firstWords(message.text, limit: 8)
        if !title.isEmpty { return title }
        let images = message.attachments.filter(\.isImage).count
        if images == 1 { return "1 image" }
        if images > 1 { return "\(images) images" }
        return message.attachments.first?.name ?? "Message"
    }

    @MainActor
    private static func userMessage(of entry: TimelineEntry) -> UserMessage? {
        guard case .user(let message) = entry.item.content else { return nil }
        return message
    }

    private static func firstWords(_ text: String, limit: Int) -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return "" }
        let head = words.prefix(limit).joined(separator: " ")
        return words.count > limit ? head + "…" : head
    }

    private static func preview(_ text: String, limit: Int = 160) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard flat.count > limit else { return flat }
        return String(flat.prefix(limit)) + "…"
    }

    private static func weight(of text: String) -> Double {
        min(1, max(0.15, Double(text.count) / 420))
    }

    static func adjacentEntryID(from selectedID: String?, in entries: [TimelineMinimapEntry], step: Int) -> String? {
        guard !entries.isEmpty, step != 0 else { return nil }
        guard let selectedID, let index = entries.firstIndex(where: { $0.id == selectedID }) else {
            return step > 0 ? entries.first?.id : entries.last?.id
        }
        let target = index + step
        guard entries.indices.contains(target) else { return nil }
        return entries[target].id
    }
}

@MainActor
private final class MinimapEntriesMemo {
    private var lastBlocks: [DisplayBlock] = []
    private var lastEntries: [TimelineMinimapEntry] = []

    func entries(for blocks: [DisplayBlock], liveResize: Bool) -> [TimelineMinimapEntry] {
        if liveResize && !lastEntries.isEmpty { return lastEntries }
        if blocks == lastBlocks { return lastEntries }
        lastBlocks = blocks
        lastEntries = TimelineMinimap.entries(for: blocks)
        return lastEntries
    }
}

/// Builds the outline in its own body. The titles read message text, so building them in the
/// timeline's body made the whole conversation re-render on every streamed token; here only
/// the rail does. Equal blocks build an equal outline, so a timeline pass that changed no
/// block skips this entirely.
struct TimelineMinimapColumn: View, Equatable {
    let blocks: [DisplayBlock]
    let lastUserBlockID: String?
    /// Which blocks are on screen and whether the timeline follows new text. Scrolling
    /// writes here, and only the selection below reads it.
    let tracking: TimelineScrollTracking
    /// Full chat-column height. Ticks centre in this, not in the timeline, so the
    /// composer and queue tab growing never shifts them.
    var centerHeight: CGFloat
    var onNavigate: (String, Bool) -> Void

    nonisolated static func == (lhs: TimelineMinimapColumn, rhs: TimelineMinimapColumn) -> Bool {
        lhs.lastUserBlockID == rhs.lastUserBlockID && lhs.blocks == rhs.blocks
            && lhs.tracking === rhs.tracking && lhs.centerHeight == rhs.centerHeight
    }

    @Environment(WindowLiveResize.self) private var liveResize
    /// The outline as last built. Mid-resize the track scales in place and new user
    /// messages wait for the settle, so a height-only pass never rebuilds the ticks.
    @State private var memo = MinimapEntriesMemo()

    var body: some View {
        MinimapSelection(
            entries: memo.entries(for: blocks, liveResize: liveResize.isActive),
            lastUserBlockID: lastUserBlockID,
            tracking: tracking,
            centerHeight: centerHeight,
            onNavigate: onNavigate
        )
    }
}

/// Lights the tick for the block the reader is on. This is the only view that observes the
/// scroll tracking, so every visibility change while scrolling re-runs just this small body.
private struct MinimapSelection: View {
    let entries: [TimelineMinimapEntry]
    let lastUserBlockID: String?
    let tracking: TimelineScrollTracking
    let centerHeight: CGFloat
    let onNavigate: (String, Bool) -> Void

    var body: some View {
        TimelineMinimapRail(
            entries: entries,
            centerHeight: centerHeight,
            selectedID: activeID,
            onNavigate: onNavigate
        )
        .equatable()
    }

    /// The block the reader is on, resolved by the timeline from its scroll geometry.
    private var activeID: String? {
        tracking.activeBlockID ?? lastUserBlockID
    }
}

/// Slim rail on the left edge of the chat: one tick per message the user sent,
/// a preview bubble on hover, tap or drag to jump. Mounted for the whole
/// life of a thread, so it costs nothing at rest: no timers, no continuous
/// animation, plain rects only, and the bubble mounts solely while hovering.
struct TimelineMinimapRail: View, Equatable {
    let entries: [TimelineMinimapEntry]
    /// Full chat-column height. Ticks centre in this, so composer and queue
    /// growth never moves them; the container stays timeline-height, so hit
    /// testing, scrubbing and the preview card never reach into the composer.
    var centerHeight: CGFloat
    var selectedID: String?
    /// Live scrub reports `animated: false` (the timeline tracks 1:1);
    /// release reports `true` (one glide to the landing block).
    var onNavigate: (String, Bool) -> Void

    /// The same outline with the same tick lit draws the same rail, so a visibility change
    /// that moved nothing is skipped here.
    nonisolated static func == (lhs: TimelineMinimapRail, rhs: TimelineMinimapRail) -> Bool {
        lhs.entries == rhs.entries && lhs.centerHeight == rhs.centerHeight && lhs.selectedID == rhs.selectedID
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(WindowLiveResize.self) private var liveResize

    /// Tick under the pointer, nil once the pointer leaves the rail.
    @State private var hoveredID: String?
    @State private var hoveredIndex: Int?
    /// True while a press is down on the rail (tap or scrub).
    @State private var isPressing = false
    /// Whether this view owns a pushed pointing-hand cursor, so a
    /// disappear-while-hovering pops exactly once.
    @State private var ownsCursorPush = false

    private var isExpanded: Bool { hoveredID != nil || isPressing }
    private var baseOpacity: Double { isExpanded ? 0.4 : 0.25 }
    private var hoverAnimation: Animation? {
        // Held mid-resize: a hover curve restarted every frame lagged the whole rail.
        if liveResize.isActive || reduceMotion { return nil }
        return .smooth(duration: 0.22)
    }

    var body: some View {
        GeometryReader { proxy in
            let metrics = MinimapRailMetrics(centeringHeight: centerHeight, count: entries.count)
            ZStack(alignment: .leading) {
                // The pointer only counts over the tick stack itself. The rest of the column is
                // left to whatever else is there: the window buttons sit over its top with the
                // sidebar hidden, and a full-height area took their hover and their clicks.
                // Within the stack the area is solid, so a scrub never drops between ticks.
                Color.clear
                    .contentShape(RailHitArea(rect: metrics.hitRect(count: entries.count, railSize: proxy.size)))
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            if !ownsCursorPush {
                                NSCursor.pointingHand.push()
                                ownsCursorPush = true
                            }
                            // Hovering alone previews the tick under the pointer; only a press jumps.
                            if let idx = metrics.entryIndex(at: location.y, count: entries.count) {
                                let id = entries[idx].id
                                if hoveredID != id || hoveredIndex != idx {
                                    hoveredID = id
                                    hoveredIndex = idx
                                }
                            } else {
                                hoveredID = nil
                                hoveredIndex = nil
                            }
                        case .ended:
                            releaseCursor()
                            hoveredID = nil
                            hoveredIndex = nil
                        }
                    }
                    .gesture(scrubGesture(metrics: metrics))

                ticks(metrics: metrics)
                    .allowsHitTesting(false)

                if let hovered = hoveredEntry {
                    previewCard(for: hovered.entry, index: hovered.index, metrics: metrics, railHeight: proxy.size.height)
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .offset(x: reduceMotion ? 0 : -6)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .onDisappear { releaseCursor() }
        }
        .animation(hoverAnimation, value: hoveredID)
        .animation(hoverAnimation, value: isPressing)
        .animation(hoverAnimation, value: selectedID)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Conversation outline")
        .accessibilityValue(accessibilityValue)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                if let id = TimelineMinimap.adjacentEntryID(from: selectedID, in: entries, step: 1) {
                    onNavigate(id, true)
                }
            case .decrement:
                if let id = TimelineMinimap.adjacentEntryID(from: selectedID, in: entries, step: -1) {
                    onNavigate(id, true)
                }
            @unknown default:
                break
            }
        }
    }

    private func releaseCursor() {
        guard ownsCursorPush else { return }
        NSCursor.pop()
        ownsCursorPush = false
    }

    private var accessibilityValue: String {
        guard !entries.isEmpty else { return "Empty" }
        if let selectedID, let index = entries.firstIndex(where: { $0.id == selectedID }) {
            return "\(entries[index].title), \(index + 1) of \(entries.count)"
        }
        return "\(entries.count) prompts"
    }

    /// Draws only the ticks intersecting the rail viewport in a single Canvas so
    /// 5,000+ user prompts never allocate thousands of SwiftUI/NSAccessibility views.
    @ViewBuilder
    private func ticks(metrics: MinimapRailMetrics) -> some View {
        Canvas { context, size in
            let range = metrics.visibleRange(in: size.height, count: entries.count)
            guard !range.isEmpty else { return }
            let accentStyle = AnyShapeStyle(Chrome.accent)
            let hoveredStyle = AnyShapeStyle(Color.primary.opacity(0.95))
            let baseStyle = AnyShapeStyle(Color.primary.opacity(baseOpacity))
            for index in range {
                let entry = entries[index]
                let isSelected = entry.id == selectedID
                let isHovered = entry.id == hoveredID
                let width = tickWidth(for: entry, isHovered: isHovered, isSelected: isSelected)
                let y = metrics.topInset + CGFloat(index) * metrics.pitch
                let rect = CGRect(x: 8, y: y, width: width, height: MinimapRailMetrics.tickHeight)
                let path = Path(roundedRect: rect, cornerRadius: 1, style: .continuous)
                let style = isSelected && !isHovered
                    ? accentStyle
                    : (isHovered ? hoveredStyle : baseStyle)
                context.fill(path, with: .style(style))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func tickWidth(for entry: TimelineMinimapEntry, isHovered: Bool, isSelected: Bool) -> CGFloat {
        // 10 pt narrowest, 26 pt widest. Hovered and selected ticks punch
        // out to full width so the eye finds them while scrubbing.
        let base = 10 + CGFloat(entry.weight) * 12
        if isHovered || isSelected { return 26 }
        return isExpanded ? min(26, base + 2) : base
    }

    private var hoveredEntry: (entry: TimelineMinimapEntry, index: Int)? {
        guard let hoveredID else { return nil }
        if let hoveredIndex, entries.indices.contains(hoveredIndex), entries[hoveredIndex].id == hoveredID {
            return (entries[hoveredIndex], hoveredIndex)
        }
        guard let index = entries.firstIndex(where: { $0.id == hoveredID }) else { return nil }
        return (entries[index], index)
    }

    /// The card that follows the pointer: the same Liquid Glass surface, corner radius and type
    /// scale as the app's other floating cards, so the rail reads as part of Ensembyte.
    @ViewBuilder
    private func previewCard(
        for entry: TimelineMinimapEntry,
        index: Int,
        metrics: MinimapRailMetrics,
        railHeight: CGFloat
    ) -> some View {
        let tickCenterY = metrics.centerY(for: index)
        // Estimated half height keeps the card inside the chat area without a measurement
        // loop (measuring would re-lay-out on every hover change).
        let half = estimatedCardHeight(entry) / 2
        let top = half + 2
        let bottom = max(top, railHeight - half - 2)
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentTransition(.opacity)
                if !entry.snippet.isEmpty {
                    Text(entry.snippet)
                        .font(.system(size: 12))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(3)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .contentTransition(.opacity)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: Self.cardWidth, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: Chrome.cardCornerRadius, style: .continuous))
            Spacer(minLength: 0)
        }
        .padding(.leading, 34)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .offset(y: min(max(tickCenterY, top), bottom) - railHeight / 2)
    }

    /// A one-line title plus up to three snippet lines, wrapped at the card's width.
    private func estimatedCardHeight(_ entry: TimelineMinimapEntry) -> CGFloat {
        let title: CGFloat = 17
        let padding: CGFloat = 20
        guard !entry.snippet.isEmpty else { return title + padding }
        let glyphsPerLine = max(1, (Int(Self.cardWidth) - 24) / 7)
        let lines = min(3, max(1, (entry.snippet.count + glyphsPerLine - 1) / glyphsPerLine))
        return title + 3 + CGFloat(lines) * 15 + padding
    }

    private static let cardWidth: CGFloat = 300

    private func scrubGesture(metrics: MinimapRailMetrics) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                isPressing = true
                guard let idx = metrics.entryIndex(at: value.location.y, count: entries.count) else { return }
                let id = entries[idx].id
                if hoveredID != id {
                    hoveredID = id
                    hoveredIndex = idx
                    onNavigate(id, false)
                }
            }
            .onEnded { value in
                isPressing = false
                if let idx = metrics.entryIndex(at: value.location.y, count: entries.count) {
                    let id = entries[idx].id
                    hoveredID = id
                    hoveredIndex = idx
                    onNavigate(id, true)
                }
            }
    }
}

/// Pure rail geometry, shared by the gesture and the card so Y always maps
/// to the same entry. Ticks centre in the full chat-column height — the
/// composer and queue tab sit outside the rail's own frame, so their growth
/// never shifts the ticks. Hit testing and the preview card still live in
/// the rail's frame, so they never reach into the composer.
struct MinimapRailMetrics {
    static let tickHeight: CGFloat = 2
    private static let roomySpacing: CGFloat = 8
    private static let tightestSpacing: CGFloat = 2

    let spacing: CGFloat
    /// Distance from the rail's top to the first tick.
    let topInset: CGFloat

    init(centeringHeight: CGFloat, count: Int) {
        let height = centeringHeight
        guard count > 0, height > 0 else {
            spacing = Self.roomySpacing
            topInset = 0
            return
        }
        let ticks = CGFloat(count) * Self.tickHeight
        let gaps = CGFloat(max(0, count - 1))
        spacing = ticks + gaps * Self.roomySpacing <= height
            ? Self.roomySpacing
            : max(Self.tightestSpacing, (height - ticks) / max(1, gaps))
        // Always centred: a thread with more ticks than the rail can hold evenly spills
        // the same amount above and below instead of stacking up against the top.
        topInset = (height - (ticks + gaps * spacing)) / 2
    }

    var pitch: CGFloat { Self.tickHeight + spacing }

    func centerY(for index: Int) -> CGFloat {
        topInset + CGFloat(index) * pitch + Self.tickHeight / 2
    }

    func visibleRange(in railHeight: CGFloat, count: Int) -> Range<Int> {
        guard count > 0, railHeight > 0, pitch > 0 else { return 0..<0 }
        let lower = max(0, Int(floor((-topInset - Self.tickHeight) / pitch)))
        let upper = min(count, Int(floor((railHeight - topInset) / pitch)) + 1)
        guard lower < upper else { return 0..<0 }
        return lower..<upper
    }

    func entryIndex(at y: CGFloat, count: Int) -> Int? {
        guard count > 0, pitch > 0 else { return nil }
        let raw = (y - topInset - Self.tickHeight / 2 + pitch / 2) / pitch
        return min(max(Int(raw.rounded(.down)), 0), count - 1)
    }

    func entryID(at y: CGFloat, entries: [TimelineMinimapEntry]) -> String? {
        guard let index = entryIndex(at: y, count: entries.count) else { return nil }
        return entries[index].id
    }

    /// The chrome row floats over the top of the column; ticks under it are veiled and take no pointer.
    private static var chromeClearance: CGFloat { Chrome.chromeTopPadding + Chrome.capsuleHeight }

    /// Where the rail takes the pointer: the tick stack, reaching half a pitch past its first
    /// and last tick (as far as `entryID(at:)` gives them), kept out from under the chrome row
    /// and inside the rail. The column above and below stays clear for whatever is there.
    func hitRect(count: Int, railSize: CGSize) -> CGRect {
        guard count > 0 else { return .zero }
        let top = max(centerY(for: 0) - pitch / 2, Self.chromeClearance)
        let bottom = min(centerY(for: count - 1) + pitch / 2, railSize.height)
        guard bottom > top else { return .zero }
        return CGRect(x: 0, y: top, width: railSize.width, height: bottom - top)
    }
}

/// A fixed rectangle in the rail's own space, for its hit test. The rail fills its column, so
/// the shape's path is the rect as computed, not stretched to the bounds it is asked about.
private struct RailHitArea: Shape {
    let rect: CGRect

    func path(in _: CGRect) -> Path {
        Path(rect)
    }
}
