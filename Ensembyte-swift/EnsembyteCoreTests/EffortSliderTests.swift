/**
 * [INPUT]: EffortScale, EffortSliderCard এবং SwiftUI ImageRenderer।
 * [OUTPUT]: মডেলের স্তর, AppKit প্যানেলে ধাপে ধাপে ড্র্যাগ, কিবোর্ড, অ্যানিমেশন আর কার্ডের রেন্ডার যাচাই করে।
 * [POS]: প্রোভাইডার চালু না করে Composer ও Settings-এর একই নিয়ন্ত্রণ পরীক্ষা করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI
import XCTest
@testable import Ensembyte

final class EffortSliderTests: XCTestCase {
    func testNativeLevelsUseOnlyTheModelsValuesAndPreserveWireSpelling() {
        XCTAssertEqual(EffortScale.orderedLevels(["persistent", "ultra", "high", "max", "low", "xhigh", "medium"]),
                       ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"])
        let scale = EffortScale(efforts: ["MAX", "high", "low", "extra-high", "low", "", "  ", "medium"],
                                defaultEffort: "high")
        XCTAssertFalse(scale.isGuided)
        XCTAssertEqual(scale.choices, [.native("low"), .native("medium"), .native("high"), .native("extra-high"), .native("MAX")])
        XCTAssertEqual(scale.choice(at: 3)?.title, "Extra High")
        XCTAssertEqual(scale.defaultIndex, 2)
        XCTAssertEqual(scale.index(effort: "low", guidance: .thorough), 0)
        XCTAssertEqual(scale.index(effort: "removed-level", guidance: nil), 2)
        XCTAssertEqual(scale.providerEffort("removed-level"), "high")
        XCTAssertEqual(scale.providerEffort("extra-high"), "extra-high")
        XCTAssertEqual(scale.prompt("Hello", guidance: .thorough), "Hello")
        XCTAssertNil(scale.choice(at: -1))
        XCTAssertNil(scale.choice(at: Int.max))
    }

    func testCustomLevelsStayInPlaceAndInvalidDefaultsNeverReachAProvider() {
        let custom = EffortScale(efforts: ["high", "bespoke", "off", "low"], defaultEffort: "unavailable")
        XCTAssertEqual(custom.choices, [.native("off"), .native("bespoke"), .native("low"), .native("high")])
        XCTAssertNil(custom.defaultIndex)
        XCTAssertNil(custom.providerEffort("unavailable"))
        XCTAssertEqual(custom.providerEffort("bespoke"), "bespoke")
        XCTAssertEqual(custom.index(effort: "bespoke", guidance: nil), 1)
        let two = EffortScale(efforts: ["high", "max"], defaultEffort: "max")
        XCTAssertEqual(two.index(effort: nil, guidance: nil), 1)
        XCTAssertEqual(two.providerEffort(nil), "max")
        let unspecified = EffortScale(efforts: ["low", "medium", "high"], defaultEffort: nil)
        XCTAssertEqual(unspecified.index(effort: nil, guidance: nil), 1)
        XCTAssertNil(unspecified.providerEffort(nil))
    }

    func testGuidanceHasNeutralCenterAndNeverPretendsToBeAProviderFlag() {
        for levels in [[], ["medium"], ["medium", "medium", ""]] {
            let scale = EffortScale(efforts: levels, defaultEffort: levels.first)
            XCTAssertTrue(scale.isGuided)
            XCTAssertEqual(scale.choices, [.guided(.quick), .guided(nil), .guided(.thorough)])
            XCTAssertEqual(scale.choices.map(\.title), ["Quick", "Balanced", "Thorough"])
            XCTAssertEqual(scale.defaultIndex, 1)
            XCTAssertEqual(scale.index(effort: "max", guidance: nil), 1)
            XCTAssertEqual(scale.index(effort: nil, guidance: .quick), 0)
            XCTAssertEqual(scale.index(effort: nil, guidance: .thorough), 2)
            XCTAssertEqual(scale.providerEffort("max"), levels.first)
            XCTAssertEqual(scale.providerEffort("thorough"), levels.first)
            let text = "পরীক্ষা কর"
            XCTAssertEqual(scale.prompt(text, guidance: nil), text)
            let quick = scale.prompt(text, guidance: .quick)
            let deep = scale.prompt(text, guidance: .thorough)
            XCTAssertNotEqual(quick, deep)
            for guided in [quick, deep] {
                XCTAssertTrue(guided.hasSuffix(text))
                XCTAssertNotEqual(guided, text)
            }
            for unchanged in ["/review first", "$plan next", "  /compact", "", "   "] {
                XCTAssertEqual(scale.prompt(unchanged, guidance: .quick), unchanged)
            }
        }
    }

    func testAnUndeclaredDefaultDoesNotHighlightANativeLevelOrSendOne() {
        let scale = EffortScale(efforts: ["low", "medium", "high"], defaultEffort: nil)
        for value in [nil, "retired"] as [String?] {
            XCTAssertNil(scale.selectedIndex(effort: value, guidance: nil))
            XCTAssertNil(scale.providerEffort(value))
            XCTAssertEqual(scale.displayTitle(effort: value, guidance: nil), "Default")
        }
        XCTAssertEqual(scale.selectedIndex(effort: "medium", guidance: nil), 1)
        let declared = EffortScale(efforts: ["low", "high"], defaultEffort: "high")
        XCTAssertEqual(declared.selectedIndex(effort: nil, guidance: nil), 1)
        XCTAssertEqual(EffortScale(nil).selectedIndex(effort: nil, guidance: nil), 1)
        XCTAssertEqual(EffortScale(nil).selectedIndex(effort: nil, guidance: .quick), 0)
    }

    func testGeometryHandlesDifferentScalesBoundsAndPointerOffset() {
        for count in [2, 3, 4, 5, 6, 7, 12] {
            let geometry = EffortSliderGeometry(width: 298, count: count)
            XCTAssertEqual(geometry.index(at: -100), 0)
            XCTAssertEqual(geometry.index(at: 450), count - 1)
            XCTAssertEqual(geometry.x(for: 0) + geometry.x(for: count - 1), 298, accuracy: 0.001)
            for index in 0..<count {
                let x = geometry.x(for: index)
                XCTAssertEqual(geometry.index(at: x), index)
                XCTAssertEqual(geometry.dragX(start: x + 4, location: x + 4, selected: index), x, accuracy: 0.001)
            }
            XCTAssertEqual(geometry.adjusted(0, by: -1), 0)
            XCTAssertEqual(geometry.adjusted(0, by: 1), 1)
            XCTAssertEqual(geometry.adjusted(count - 1, by: 1), count - 1)
            XCTAssertEqual(geometry.adjusted(count - 1, by: -1), count - 2)
        }
        let geometry = EffortSliderGeometry(width: 298, count: 5)
        XCTAssertEqual(geometry.dragX(start: 153, location: 186, selected: 2), 182, accuracy: 0.001)
        XCTAssertEqual(geometry.dragX(start: 145, location: 112, selected: 2, rightToLeft: true), 182, accuracy: 0.001)
        XCTAssertEqual(geometry.dragX(start: 3, location: 3, selected: 2, rightToLeft: true), geometry.x(for: 4))
        XCTAssertEqual(geometry.dragX(start: 293, location: 293, selected: 2, rightToLeft: true), geometry.x(for: 0))
        XCTAssertEqual(geometry.dragX(start: 200, location: 210, selected: 0), 210, accuracy: 0.001)
        XCTAssertEqual(geometry.index(at: .nan), 0)
        XCTAssertEqual(geometry.index(at: .greatestFiniteMagnitude), 4)
        for width: CGFloat in [0, 4, -10, .infinity, .nan] {
            for count in [-1, 0, 1, 7] {
                let tiny = EffortSliderGeometry(width: width, count: count)
                XCTAssertTrue(tiny.x(for: 0).isFinite)
                XCTAssertEqual(tiny.index(at: 100), 0)
            }
        }
    }

    func testSevenCaptionsLeaveRoomForPersistentAndKeepStableTapTargets() {
        let geometry = EffortSliderGeometry(width: 298, count: 7)
        let minima: [CGFloat] = [24, 45, 27, 39, 25, 29, 54]
        let widths = geometry.captionWidths(fitting: minima)
        XCTAssertEqual(widths.count, 7)
        XCTAssertEqual(widths.reduce(0, +), 298, accuracy: 0.001)
        for (width, required) in zip(widths, minima) { XCTAssertGreaterThanOrEqual(width, required - 0.001) }
        XCTAssertTrue(geometry.captionWidths(fitting: []).isEmpty)
        XCTAssertEqual(geometry.captionWidths(fitting: [42]), [298])
        let long = geometry.captionWidths(fitting: [900, 900])
        XCTAssertEqual(long, [149, 149])
    }

    func testAmbientAndInteractiveMotionStopWhenHiddenReducedOrInPerformanceMode() {
        for reduce in [true, false] {
            for performance in [true, false] {
                for visible in [true, false] {
                    for active in [true, false] {
                        let interval = EffortMotion.frameInterval(reduceMotion: reduce, performanceMode: performance,
                                                                  isVisible: visible, isActive: active)
                        if reduce || performance || !visible {
                            XCTAssertNil(interval)
                        } else {
                            XCTAssertEqual(interval, 1.0 / (active ? 60 : 30))
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testAllProvidersHaveWorkingNativeAndGuidedBindings() {
        for provider in ProviderKind.allCases {
            for levels in [[], ["medium"], ["low", "high"], ["off", "minimal", "low", "medium", "high", "xhigh", "max"]] {
                var effort: String?
                var guidance: EffortGuidance?
                var fast = true
                let card = EffortSliderCard(
                    modelName: provider.displayName, provider: provider,
                    efforts: levels, defaultEffort: levels.first, supportsFast: false,
                    effort: Binding(get: { effort }, set: { effort = $0 }),
                    guidance: Binding(get: { guidance }, set: { guidance = $0 }),
                    fastMode: Binding(get: { fast }, set: { fast = $0 }), onReset: {}
                )
                let scale = EffortScale(efforts: levels, defaultEffort: levels.first)
                for index in scale.choices.indices {
                    card.select(index)
                    XCTAssertEqual(scale.index(effort: effort, guidance: guidance), index, provider.displayName)
                    if scale.isGuided { XCTAssertNil(effort) } else { XCTAssertNil(guidance) }
                }
                card.select(-1)
                card.select(Int.max)
                XCTAssertEqual(scale.index(effort: effort, guidance: guidance), scale.choices.count - 1)
                XCTAssertTrue(fast)
            }
        }
    }

    @MainActor
    func testHostedCardCommitsOnceOnReleaseAndRespondsToArrowKeys() async throws {
        for guided in [false, true] {
            for rtl in [false, true] {
                let selection = Selection()
                let card = hostedCard(guided: guided, selection: selection)
                    .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
                let window = panel()
                defer { window.orderOut(nil) }
                let host = SliderHost(rootView: card)
                window.contentView = host
                // ট্র্যাকের স্থান প্যানেলের চূড়ান্ত মাপ থেকে নিই। SwiftUI-কে আগে জেসচার বসাতে দিই।
                window.setContentSize(host.fittingSize)
                window.center()
                window.alphaValue = 0.05
                window.orderBack(nil)
                try await Task.sleep(for: .milliseconds(100))
                window.displayIfNeeded()
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(host.fittingSize.height, 150)
                let railY = 10 + 23 + EffortSliderGeometry.height / 2
                let x0 = host.bounds.midX
                func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ number: Int) async throws {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(
                        with: type, location: CGPoint(x: x, y: railY), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: number, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
                    ))
                    window.sendEvent(event)
                    try await Task.sleep(for: .milliseconds(25))
                }
                let end: CGFloat = rtl ? 34 : host.bounds.width - 34
                // AppKit-এর tracking loop-এ ধারাবাহিক ইভেন্ট দিন। প্রথম drag-এই শেষ বিন্দুতে যাবেন না।
                try await mouse(.leftMouseDown, x0, 1)
                for step in 1...5 {
                    try await mouse(.leftMouseDragged, x0 + (end - x0) * CGFloat(step) / 5, step + 1)
                    XCTAssertEqual(selection.writes, 0)
                }
                try await mouse(.leftMouseUp, end, 7)
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while selection.writes == 0 && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertEqual(selection.writes, 1)
                if guided { XCTAssertEqual(selection.guidance, .thorough) }
                else { XCTAssertEqual(selection.effort, "high") }
                window.recalculateKeyViewLoop()
                window.selectNextKeyView(nil)
                let key = rtl ? "\u{F703}" : "\u{F702}"
                let event = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: key, charactersIgnoringModifiers: key,
                    isARepeat: false, keyCode: rtl ? 124 : 123
                ))
                window.sendEvent(event)
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(selection.writes, 2)
                if guided { XCTAssertNil(selection.guidance) }
                else { XCTAssertEqual(selection.effort, "medium") }
            }
        }
    }

    @MainActor @Observable
    fileprivate final class Selection {
        var writes = 0
        var effort: String? = "medium" { didSet { writes += 1 } }
        var guidance: EffortGuidance? { didSet { writes += 1 } }
    }

    @MainActor
    private final class SliderHost<Content: View>: NSHostingView<Content> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    @MainActor
    private func panel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: -10000, y: -10000, width: 330, height: 144),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        return panel
    }

    @MainActor
    private func hostedCard(guided: Bool, selection: Selection) -> some View {
        EffortSliderCard(
            modelName: "Example", provider: .copilot,
            efforts: guided ? ["medium"] : ["low", "medium", "high"],
            defaultEffort: "medium", supportsFast: false,
            effort: Binding(get: { selection.effort }, set: { selection.effort = $0 }),
            guidance: Binding(get: { selection.guidance }, set: { selection.guidance = $0 }),
            fastMode: .constant(false), onReset: {}
        ).frame(width: 330)
    }

    @MainActor
    func testMountedCardExposesOneAdjustableControlAndNoThinkingSwitch() async throws {
        try XCTSkipUnless(AXIsProcessTrusted(), "The isolated test host has no macOS Accessibility permission.")
        func descendants(_ view: NSAccessibilityProtocol, depth: Int = 0) -> [NSAccessibilityProtocol] {
            guard depth < 8 else { return [] }
            let children = (view.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityProtocol }
            return children + children.flatMap { descendants($0, depth: depth + 1) }
        }
        for guided in [false, true] {
            let selection = Selection()
            let card = hostedCard(guided: guided, selection: selection)
            let window = panel()
            defer { window.orderOut(nil) }
            let host = NSHostingView(rootView: card)
            window.contentView = host
            window.orderBack(nil)
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            var tree: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &tree)
            XCTAssertEqual(result, .success)
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while (host.accessibilityChildren() ?? []).isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            let elements = descendants(host)
            let labels = elements.compactMap { $0.accessibilityLabel() ?? $0.accessibilityTitle() }
            XCTAssertFalse(labels.contains { $0.localizedCaseInsensitiveContains("thinking") })
            let name = guided ? "Guided effort" : "Reasoning effort"
            let sliders = elements.filter { $0.accessibilityLabel() == name || $0.accessibilityTitle() == name }
            XCTAssertEqual(sliders.count, 1, labels.description)
            let slider = try XCTUnwrap(sliders.first)
            XCTAssertTrue(slider.accessibilityPerformIncrement())
            if guided {
                XCTAssertEqual(selection.guidance, .thorough)
            } else {
                XCTAssertEqual(selection.effort, "high")
            }
        }
    }

    @MainActor
    func testEveryProviderAnimatesWithFastModeOffAndPairsKeepTheirOwnColors() throws {
        func frame(_ provider: ProviderKind, pair: EffortPairBrand? = nil, fast: Bool = false,
                   progress: CGFloat, time: TimeInterval) throws -> Data {
            let art = EffortTrackArtwork(brand: EffortBrand(provider: provider), pair: pair, fastMode: fast,
                                         progress: progress, time: time, active: true)
                .frame(width: 294, height: 34)
            let image = try XCTUnwrap(ImageRenderer(content: art).cgImage)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for provider in ProviderKind.allCases {
            for progress: CGFloat in [0, 0.5, 1] {
                let still = try frame(provider, progress: progress, time: 0)
                let moving = try frame(provider, progress: progress, time: 0.4)
                XCTAssertNotEqual(still, moving, provider.displayName)
            }
        }
        var pair = HydraPair(provider: .claude)
        pair.workerProvider = .deepseek
        let lead = try frame(.claude, progress: 1, time: 0.4)
        XCTAssertNotEqual(lead, try frame(.claude, pair: EffortPairBrand(pair), progress: 1, time: 0.4))
        XCTAssertNotEqual(lead, try frame(.claude, fast: true, progress: 1, time: 0.4))
    }

    @MainActor
    func testCardRendersInBothAppearancesAtPopoverWidth() throws {
        let examples: [(ProviderKind, String, [String], String?, EffortGuidance?, Bool)] = [
            (.codex, "GPT-6.3 Astra", ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"], "ultra", nil, true),
            (.claude, "Opus", ["low", "medium", "high", "xhigh", "max"], "max", nil, false),
            (.deepseek, "V4.1 Flash", ["low", "high", "max"], "high", nil, false),
            (.antigravity, "Gemini 3.1 Pro", ["low", "high"], "high", nil, false),
            (.pi, "A long model name with a very long version and context size", ["off", "minimal", "low", "medium", "high", "xhigh", "max"], "minimal", nil, false),
            (.copilot, "Auto", [], nil, .thorough, false),
            (.zai, "GLM-5.3", ["low", "high", "max"], "low", nil, false),
        ]
        for scheme in [ColorScheme.dark, .light] {
            let stack = VStack(spacing: 12) {
                ForEach(examples.indices, id: \.self) { i in
                    let (provider, name, levels, value, guidance, fast) = examples[i]
                    EffortSliderCard(
                        modelName: name, provider: provider, efforts: levels,
                        defaultEffort: levels.contains("high") ? "high" : nil,
                        supportsFast: provider == .claude || provider == .codex,
                        effort: .constant(value), guidance: .constant(guidance),
                        fastMode: .constant(fast), onTitleTap: {}, onReset: {}
                    )
                    .frame(width: 330)
                    .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .padding(12)
            .background(scheme == .dark ? Color.black : Color(white: 0.86))
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: stack)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.nsImage)
            XCTAssertEqual(image.size.width, 354, accuracy: 1)
            XCTAssertLessThan(image.size.height, 7 * 178)
            let attachment = XCTAttachment(image: image)
            attachment.name = "Effort-\(scheme)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
