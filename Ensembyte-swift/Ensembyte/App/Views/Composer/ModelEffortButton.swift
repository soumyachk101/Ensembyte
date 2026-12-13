/**
 * [INPUT]: AppModel-এর চ্যাট, প্রোভাইডার তালিকা, EffortScale আর Hydra জোড়া।
 * [OUTPUT]: ModelEffortButton ও ModelList থেকে মডেল বা জোড়া নির্বাচন করা যায়।
 * [POS]: Composer-এর চিপ থেকে EffortSliderCard খোলে। পছন্দ সেভ করে AppModel।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

// MARK: - Composer chip

/// The composer's model chip. It opens the effort slider, and the slider's title opens the model list.
struct ModelEffortButton: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread
    let hasHistory: Bool
    /// Floating panels are narrow: the chip collapses to the provider's icon so the
    /// text field keeps its room. The full name stays in the tooltip and VoiceOver.
    var compact: Bool = false

    @State private var isPresented = false

    /// The chip's content width, in points, as it lays out on its own: a short name and
    /// effort make a narrow chip, a long one a wide chip. Read only while the chip is
    /// free to size itself, so the value is always the content's own width and never the
    /// locked box's.
    @State private var naturalWidth: CGFloat?
    /// The width the chip is held at while its popover is open. The popover hangs from
    /// the chip's center, so a chip that grew or shrank under it, as the slider changes
    /// the effort's title or the list picks a model with a longer name, would drag the
    /// popover along. Held at the width the chip had when it opened; a name that no
    /// longer fits is cut with an ellipsis until the popover closes and the chip is free
    /// again.
    @State private var lockedWidth: CGFloat?

    var body: some View {
        let registry = model.providers
        let current = model.effortOption(for: thread)
        let scale = EffortScale(current)
        let level = scale.selectedIndex(effort: thread.effort, guidance: thread.effortGuidance)
        let title = scale.displayTitle(effort: thread.effort, guidance: thread.effortGuidance)
        // The pair this chat leads with, while Hydra is on: the chip wears the fused
        // mark of lead and heads, so a chat that leads a team says so without opening anything.
        let pair = model.hydraIsOn(thread) ? model.hydraPair(for: thread) : nil
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                if let pair {
                    // In a pair the chip wears the two of them as one mark: the lead's icon fused
                    // with the heads', the way the slider's track runs one colour into the other.
                    HydraFusedPairIcon(lead: pair.provider, heads: model.hydraHeadsProvider(of: pair), size: 15)
                        .id(pair.id)
                } else {
                    ProviderIcon(provider: thread.provider, size: 14)
                }
                if thread.fastMode, current?.supportsFast == true {
                    Image(systemName: "bolt.fill")
                        .font(Chrome.inlineIconFont)
                        .foregroundStyle(.yellow)
                }
                if !compact {
                    // The chip keeps the model and effort while its popover is open: they
                    // are what the popover edits, and a label that swapped for "Select
                    // effort" resized the chip under the popover's own arrow. The open
                    // state reads from the chip style's active look instead. The name is
                    // the one flexible part of the row, so inside the fixed width below it
                    // is what gets cut; the effort and the marks keep their size. A pair
                    // the user named goes by that name here, in place of the lead's model.
                    Text(verbatim: pair?.customName ?? current?.chipName ?? thread.model ?? thread.provider.displayName)
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if current != nil || thread.effortGuidance != nil {
                        let accent = EffortBrand(provider: thread.provider).titleColor
                        Text(verbatim: title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Chrome.primaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(accent.opacity(level == scale.choices.count - 1 ? 0.22 : 0.12))
                            }
                            .lineLimit(1)
                            .frame(maxWidth: 92)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                    Image(systemName: "chevron.down")
                        .font(Chrome.chevronFont)
                        .foregroundStyle(Chrome.secondaryText)
                }
            }
            // The chip takes its content's width, and holds it while the popover is open
            // so the popover hanging from its center never moves; the content stays
            // centered in the held box while the effort's title or the name changes.
            .frame(width: compact ? nil : lockedWidth)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if lockedWidth == nil { naturalWidth = width }
            }
        }
        .buttonStyle(.chip(active: isPresented))
        .onChange(of: isPresented) { _, isOpen in
            lockedWidth = isOpen ? naturalWidth : nil
        }
        .help(helpText(current: current, pair: pair, title: title, guided: scale.isGuided))
        .accessibilityLabel(Text(helpText(current: current, pair: pair, title: title, guided: scale.isGuided)))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ModelEffortPanel(threadID: thread.id, hasHistory: hasHistory)
                .presentedChrome()
        }
        .background {
            // The website captures hang the slider and the switcher from the real chip: the
            // composer's, never a panel's icon-only one, which would leave the popover with
            // nothing to hang from once the panel is gone.
            if CaptureRun.isEnabled, !compact {
                AttachmentAnchorCapture { WebsiteCaptures.modelChipAnchor = WeakView($0) }
            }
        }
        // And where the chip is, in the window, by the thread it belongs to: a popover
        // hung from that rect on the window itself outlives any remaking of the chip's view.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            if CaptureRun.isEnabled, !compact { WebsiteCaptures.modelChipFrames[thread.id] = frame }
        }
        .task(id: thread.provider) { await registry.loadCatalog(thread.provider) }
    }

    /// The full model and effort, plus the pair the chat leads with, for the tooltip and
    /// VoiceOver when the chip shows only the icon.
    private func helpText(current: ModelOption?, pair: HydraPair?, title: String, guided: Bool) -> String {
        var parts = [current.map { ModelCatalog.title($0, provider: thread.provider) } ?? thread.model ?? thread.provider.displayName]
        parts.append((guided ? "Guided effort · " : "Effort · ") + title)
        if let pair { parts.append(HydraPairSummary.title(pair, registry: model.providers)) }
        return parts.joined(separator: " · ")
    }
}

/// The popover behind the chip: the slider, or the model list when its title is tapped.
private struct ModelEffortPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let threadID: UUID
    let hasHistory: Bool

    @State private var showsModels = false

    var body: some View {
        if let thread = model.thread(threadID) {
            Group {
                if showsModels {
                    ModelList(thread: thread, hasHistory: hasHistory) { entry in
                        model.chooseModel(entry, for: thread.id)
                        showsModels = false
                    } onEnterPair: { pair in
                        // Entering a pair settles the chat's model, effort and Hydra in one
                        // go, so there is nothing left to choose here: the popover closes.
                        // A tap on the pair the chat already leads with settles them again:
                        // it is the way back onto the pair's lead model and effort after the
                        // slider or a pair edit moved the chat off them.
                        model.enterHydraPair(pair, for: thread.id)
                        showsModels = false
                        dismiss()
                    } onBack: {
                        showsModels = false
                    }
                    .transition(.opacity)
                } else {
                    slider(for: thread)
                        .transition(.opacity)
                }
            }
            .frame(width: showsModels ? 350 : 330)
            .animation(.easeOut(duration: 0.12), value: showsModels)
        }
    }

    private func slider(for thread: ChatThread) -> some View {
        let option = model.effortOption(for: thread)
        // In a pair the slider is the lead's: it wears the pair's fusion, says whose effort
        // it sets, and resets to the pair's lead effort rather than the model's default.
        let pair = model.hydraIsOn(thread) ? model.hydraPair(for: thread) : nil
        let pairLook = pair.map { EffortPairLook($0, registry: model.providers, resolvedHeadsEffort: model.hydraLaunch(for: thread)?.workerEffort) }
        return EffortSliderCard(
            modelName: option.map { ModelCatalog.title($0, provider: thread.provider) } ?? thread.model ?? thread.provider.displayName,
            provider: thread.provider,
            pair: pairLook,
            efforts: option?.efforts ?? [],
            defaultEffort: option?.defaultEffort,
            supportsFast: option?.supportsFast ?? false,
            effort: Binding(
                get: { thread.effort },
                set: { if let level = $0 { model.setEffort(.native(level), for: thread) } }
            ),
            guidance: Binding(
                get: { thread.effortGuidance },
                set: { model.setEffort(.guided($0), for: thread) }
            ),
            fastMode: Binding(
                get: { thread.fastMode },
                set: { model.setFastMode($0, for: thread) }
            ),
            onTitleTap: { showsModels = true },
            onReset: { model.resetEffort(for: thread) }
        )
        .id(ModelPin(provider: thread.provider, modelID: option?.id ?? thread.model ?? ""))
    }
}

struct ModelList: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread
    var hasHistory: Bool = false
    let onChoose: (ModelCatalog.Entry) -> Void
    /// Left out where the list is only shown, as in the website captures.
    var onEnterPair: (HydraPair) -> Void = { _ in }
    let onBack: () -> Void

    @State private var selectedProvider: ProviderKind
    @State private var searchText = ""

    private static let pairRowHeight: CGFloat = 46

    init(
        thread: ChatThread,
        hasHistory: Bool = false,
        onChoose: @escaping (ModelCatalog.Entry) -> Void,
        onEnterPair: @escaping (HydraPair) -> Void = { _ in },
        onBack: @escaping () -> Void
    ) {
        self.thread = thread
        self.hasHistory = hasHistory
        self.onChoose = onChoose
        self.onEnterPair = onEnterPair
        self.onBack = onBack
        _selectedProvider = State(initialValue: thread.provider)
    }

    private var railProviders: [ProviderKind] {
        let registry = model.providers
        let available = registry.availableProviders
        var list: [ProviderKind] = []
        for provider in ProviderKind.allCases {
            if available.contains(provider) || !registry.models(for: provider).isEmpty || provider == thread.provider {
                if !list.contains(provider) {
                    list.append(provider)
                }
            }
        }
        if list.isEmpty {
            list = [thread.provider]
        }
        return list
    }

    private var searchMatches: [ModelCatalog.Entry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        let registry = model.providers
        var result: [ModelCatalog.Entry] = []
        for provider in railProviders {
            for option in registry.models(for: provider) {
                if ModelCatalog.matches(option, id: option.id, provider: provider, query: query) {
                    result.append(ModelCatalog.Entry(provider: provider, option: option))
                }
            }
        }
        return result
    }

    var body: some View {
        let activeProvider = selectedProvider
        let activeModels = model.providers.models(for: activeProvider)
        let pairs = model.hydraIsOn(thread) ? model.hydraPickerPairs.filter { $0.provider == activeProvider } : []

        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 6) {
                Button(action: onBack) {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Select model")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(Chrome.primaryText)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Back")

                Spacer()

                HStack(spacing: 6) {
                    ProviderIcon(provider: activeProvider, size: 15)
                    Text(activeProvider.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Chrome.primaryText)
                    Text("\(activeModels.count)")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(Chrome.secondaryText)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 6)

            // Search Bar
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(Chrome.secondaryText)
                TextField("Search models...", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(Chrome.primaryText)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Chrome.secondaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(0.08))
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)

            // Split Layout
            HStack(alignment: .top, spacing: 10) {
                // Left rail of provider icons
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 6) {
                        ForEach(railProviders) { provider in
                            Button {
                                withAnimation(.easeOut(duration: 0.1)) {
                                    selectedProvider = provider
                                }
                            } label: {
                                ProviderIcon(provider: provider, size: 18)
                                    .frame(width: 34, height: 34)
                                    .background {
                                        if provider == selectedProvider {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(Color.white.opacity(0.14))
                                        }
                                    }
                                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .opacity(provider == selectedProvider ? 1.0 : 0.65)
                            .help(provider.displayName)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(width: 36)

                // Right pane of models
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if !searchText.isEmpty {
                            let matches = searchMatches
                            if matches.isEmpty {
                                Text("No models found")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Chrome.secondaryText)
                                    .padding(.vertical, 12)
                                    .padding(.horizontal, 6)
                            } else {
                                ForEach(matches) { entry in
                                    ModelPickerRow(
                                        title: ModelCatalog.title(entry.option, provider: entry.provider),
                                        subtitle: entry.provider.displayName,
                                        iconProvider: entry.provider,
                                        supportsFast: entry.option.supportsFast,
                                        isSelected: entry.provider == thread.provider && entry.option.id == thread.model
                                    ) {
                                        onChoose(entry)
                                    }
                                }
                            }
                        } else {
                            if !pairs.isEmpty {
                                PopoverSectionHeader("Pairs")
                                ForEach(pairs) { pair in
                                    HydraPairListRow(
                                        pair: pair,
                                        title: HydraPairSummary.title(pair, registry: model.providers),
                                        detail: detail(for: pair),
                                        rowHeight: Self.pairRowHeight,
                                        isSelected: model.leadsWithHydraPair(pair, thread: thread),
                                        isEnabled: true
                                    ) {
                                        onEnterPair(pair)
                                    }
                                }
                                PopoverSectionHeader("Models")
                            }

                            if activeModels.isEmpty {
                                Text("Loading models…")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Chrome.secondaryText)
                                    .padding(.vertical, 12)
                                    .padding(.horizontal, 6)
                            } else {
                                ForEach(activeModels) { option in
                                    ModelPickerRow(
                                        title: ModelCatalog.title(option, provider: selectedProvider),
                                        subtitle: nil,
                                        iconProvider: nil,
                                        supportsFast: option.supportsFast,
                                        isSelected: selectedProvider == thread.provider && option.id == thread.model
                                    ) {
                                        onChoose(ModelCatalog.Entry(provider: selectedProvider, option: option))
                                    }
                                }
                            }
                        }
                    }
                    .padding(.trailing, 6)
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 8)
            .frame(height: 260)
        }
        .padding(6)
        .task {
            for provider in railProviders {
                await model.providers.loadCatalog(provider)
            }
        }
        .task(id: selectedProvider) {
            await model.providers.loadCatalog(selectedProvider)
        }
    }

    /// The line under a pair's title: the providers, and the efforts and speeds when any is
    /// set. The title names the models, so this never repeats them, unless the user named
    /// the pair: then the title is that name and the models come first here.
    private func detail(for pair: HydraPair) -> String {
        let models = pair.customName == nil ? nil : HydraPairSummary.modelsTitle(pair, registry: model.providers)
        return [models, HydraPairSummary.providers(pair), HydraPairSummary.efforts(pair), HydraPairSummary.speeds(pair, registry: model.providers)].compactMap { $0 }.joined(separator: " · ")
    }
}

/// One Hydra pair in the model picker: the fused mark of lead and heads, who leads
/// whom, and the provider with the heads' model under it. Tapping it puts the chat in
/// the pair.
private struct HydraPairListRow: View {
    let pair: HydraPair
    let title: String
    let detail: String
    let rowHeight: CGFloat
    let isSelected: Bool
    let isEnabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                HydraFusedPairIcon(lead: pair.provider, heads: pair.headsProvider, size: 16, animates: false)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 14))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                    Text(verbatim: detail)
                        .font(.system(.callout))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 12)
                Image(systemName: "checkmark")
                    .font(.system(.body, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .opacity(isSelected ? 1 : 0)
            }
            .padding(.horizontal, 10)
            .frame(height: rowHeight)
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isHovering && isEnabled ? Chrome.overlay(0.1) : Color.clear)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { hovering in
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
    }
}

private struct ModelPickerRow: View {
    let title: String
    let subtitle: String?
    let iconProvider: ProviderKind?
    let supportsFast: Bool
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let iconProvider {
                    ProviderIcon(provider: iconProvider, size: 14)
                        .foregroundStyle(Chrome.secondaryText)
                        .frame(width: 16)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 14))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                    if let subtitle {
                        Text(verbatim: subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(Chrome.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if supportsFast {
                    Image(systemName: "bolt")
                        .font(.system(size: 11))
                        .foregroundStyle(Chrome.secondaryText)
                }
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .opacity(isSelected ? 1 : 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovering ? Chrome.overlay(0.1) : Color.clear)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
    }
}
