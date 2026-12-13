/**
 * [INPUT]: ProviderRegistry, ChatThread, EffortScale আর মডেলভিত্তিক AppSettings।
 * [OUTPUT]: মডেল অনুসন্ধান করে। effort, Fast Mode আর Reset-এর পছন্দ চ্যাট ও সেটিংসে লেখে।
 * [POS]: Composer-এর পুরোনো ইভেন্ট বর্তমান মডেলে পৌঁছানোর আগে মডেল ও স্কেল যাচাই করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

/// Composer আর Settings একই মডেলের নাম ও অনুসন্ধান ব্যবহার করে।
@MainActor
enum ModelCatalog {
    struct Entry: Identifiable, Hashable {
        let provider: ProviderKind
        let option: ModelOption

        var id: String { "\(provider.rawValue)/\(option.id)" }
    }

    static func title(_ option: ModelOption, provider: ProviderKind) -> String {
        guard provider == .codex, option.name.lowercased().hasPrefix("gpt-") else { return option.shortName }
        return "GPT-" + option.shortName
    }

    /// CLI-এর মডেল আইডি ও প্রদর্শিত নামে হাইফেন আর স্পেস একইভাবে মেলে।
    static func matches(_ option: ModelOption?, id: String, provider: ProviderKind, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let fields = [option?.shortName, option?.name, option?.detail, id, provider.displayName]
        if fields.contains(where: { $0?.localizedCaseInsensitiveContains(query) == true }) { return true }
        let spaced = query.replacingOccurrences(of: "-", with: " ")
        return id.replacingOccurrences(of: "-", with: " ").localizedCaseInsensitiveContains(spaced)
    }

}

extension AppModel {
    func effortOption(for thread: ChatThread) -> ModelOption? {
        if let id = thread.model { return providers.model(id, for: thread.provider) }
        return providers.defaultModel(for: thread.provider)
    }

    func providerEffort(for thread: ChatThread) -> String? {
        // ক্যাটালগ লোড না হলে আগের চ্যাটের আসল মান অক্ষুণ্ণ রাখুন।
        guard let option = effortOption(for: thread) else {
            return thread.effortGuidance == nil ? thread.effort : nil
        }
        return EffortScale(option).providerEffort(thread.effort)
    }

    func chooseModel(_ entry: ModelCatalog.Entry, for id: UUID) {
        guard let current = thread(id) else { return }
        let provider = entry.provider
        let option = providers.model(entry.option.id, for: provider) ?? entry.option
        let switchesProvider = provider != current.provider
        let preference = settings.preference(for: provider, model: option.id)
        let effort = preference.effort.flatMap { option.efforts.contains($0) ? $0 : nil }
        updateThread(id) { thread in
            if switchesProvider {
                thread.provider = provider
                thread.providerSessionID = nil
                thread.providerResumeAt = nil
            }
            thread.model = option.id
            thread.effort = effort
            thread.effortGuidance = EffortScale(option).isGuided ? preference.effortGuidance : nil
            thread.fastMode = option.supportsFast && preference.fastMode
            thread.speedTier = nil
        }
        leaveHydraPair(for: id)
        if switchesProvider { existingRuntime(for: id)?.stopSession() }
        settings.remember(model: option.id, effort: effort, for: provider)
        settings.defaultProvider = provider
    }

    func setEffort(_ choice: EffortChoice, for snapshot: ChatThread) {
        let option = effortOption(for: snapshot)
        guard EffortScale(option).choices.contains(choice) else { return }
        editPreference(for: snapshot, option: option) { thread in
            switch choice {
            case .native(let level):
                thread.effort = level
                thread.effortGuidance = nil
            case .guided(let guidance):
                thread.effort = nil
                thread.effortGuidance = guidance
            }
        }
    }

    func setFastMode(_ enabled: Bool, for snapshot: ChatThread) {
        guard let option = effortOption(for: snapshot), option.supportsFast else { return }
        editPreference(for: snapshot, option: option) {
            $0.fastMode = enabled
            $0.speedTier = nil
        }
    }

    func resetEffort(for snapshot: ChatThread) {
        let option = effortOption(for: snapshot)
        let pair = hydraIsOn(snapshot) ? hydraPair(for: snapshot) : nil
        let leadEffort = pair?.orchestratorEffort.flatMap { option?.efforts.contains($0) == true ? $0 : nil }
        let leadSpeed = pair.flatMap { hydraLeadSpeed(of: $0, option: option) }
        editPreference(for: snapshot, option: option) {
            $0.effort = leadEffort
            $0.effortGuidance = nil
            $0.fastMode = leadSpeed?.fastMode ?? false
            $0.speedTier = leadSpeed?.tier
        }
    }

    private func editPreference(for snapshot: ChatThread, option: ModelOption?, change: (inout ChatThread) -> Void) {
        guard let current = thread(snapshot.id), current.provider == snapshot.provider,
              current.model == snapshot.model, current.hydraPairID == snapshot.hydraPairID else { return }
        updateThread(snapshot.id) {
            if $0.model == nil { $0.model = option?.id }
            change(&$0)
        }
        guard let saved = thread(snapshot.id), let id = saved.model else { return }
        let preference = ModelPreference(effort: saved.effort, fastMode: saved.fastMode, effortGuidance: saved.effortGuidance)
        settings.setPreference(preference, for: saved.provider, model: id)
        settings.remember(model: id, effort: saved.effort, for: saved.provider)
    }
}
