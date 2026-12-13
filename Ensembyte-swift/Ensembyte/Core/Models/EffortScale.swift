/**
 * [INPUT]: ModelOption-এর ঘোষিত স্তর, ডিফল্ট আর সংরক্ষিত পছন্দ।
 * [OUTPUT]: EffortScale স্লাইডারের স্টপ, প্রোভাইডারের মান আর ঐচ্ছিক নির্দেশনা আলাদা রাখে।
 * [POS]: Composer, Settings, ACP আর ThreadRuntime একই স্কেল ব্যবহার করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

/// Balanced-এর জন্য কোনো নির্দেশনা পাঠানো হয় না।
enum EffortGuidance: String, Codable, Sendable {
    case quick, thorough

    var instruction: String {
        switch self {
        case .quick:
            "For this request, favor a direct approach and avoid unnecessary exploration. Keep all requested work and required checks."
        case .thorough:
            "For this request, examine assumptions and edge cases carefully and verify the result before answering. Stay within the requested scope."
        }
    }
}

enum EffortChoice: Hashable, Sendable {
    case native(String)
    case guided(EffortGuidance?)

    var title: String {
        switch self {
        case .native(let value): ModelOption.effortTitle(value)
        case .guided(.quick): "Quick"
        case .guided(nil): "Balanced"
        case .guided(.thorough): "Thorough"
        }
    }
}

struct EffortScale: Hashable, Sendable {
    let choices: [EffortChoice]
    let defaultIndex: Int?
    private let levels: [String]
    private let nativeDefault: String?

    var isGuided: Bool { levels.count < 2 }

    init(_ option: ModelOption?) {
        self.init(efforts: option?.efforts ?? [], defaultEffort: option?.defaultEffort)
    }

    init(efforts: [String], defaultEffort: String?) {
        let levels = Self.orderedLevels(efforts)
        self.levels = levels
        let declared = defaultEffort.flatMap { levels.firstIndex(of: $0) }
        nativeDefault = declared.map { levels[$0] }
        if levels.count < 2 {
            choices = [.guided(.quick), .guided(nil), .guided(.thorough)]
            defaultIndex = 1
        } else {
            choices = levels.map(EffortChoice.native)
            defaultIndex = declared
        }
    }

    func choice(at index: Int) -> EffortChoice? {
        choices.indices.contains(index) ? choices[index] : nil
    }

    func selectedIndex(effort: String?, guidance: EffortGuidance?) -> Int? {
        if isGuided { return choices.firstIndex(of: .guided(guidance)) ?? 1 }
        return effort.flatMap { levels.firstIndex(of: $0) } ?? defaultIndex
    }

    /// ডিফল্ট অজানা হলে হাতলটি মাঝখানে রাখুন। কোনো স্তর নির্বাচন করবেন না।
    func index(effort: String?, guidance: EffortGuidance?) -> Int {
        selectedIndex(effort: effort, guidance: guidance) ?? levels.firstIndex(of: "medium") ?? (choices.count - 1) / 2
    }

    func displayTitle(effort: String?, guidance: EffortGuidance?) -> String {
        selectedIndex(effort: effort, guidance: guidance).map { choices[$0].title } ?? "Default"
    }

    /// কেবল মডেলের ঘোষিত মানই CLI বা API-তে যায়।
    func providerEffort(_ requested: String?) -> String? {
        if let requested, levels.contains(requested) { return requested }
        return nativeDefault
    }

    func prompt(_ text: String, guidance: EffortGuidance?) -> String {
        guard isGuided, let guidance else { return text }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, SlashCommand.name(in: trimmed) == nil else { return text }
        return "[Ensembyte effort preference for this turn]\n" + guidance.instruction + "\n\n" + text
    }

    // MARK: - Catalog order

    /// প্রোভাইডারের নিজস্ব নাম একই স্থানে থাকে। পরিচিত স্তরগুলো হালকা থেকে গভীর ক্রমে সাজে।
    static func orderedLevels(_ values: [String]) -> [String] {
        var seen = Set<String>()
        let distinct = values.filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seen.insert($0).inserted
        }
        let ranked = distinct.compactMap { value in rank(value).map { (value, $0) } }
        var sorted = ranked.sorted { $0.1 < $1.1 }.makeIterator()
        return distinct.map { rank($0) == nil ? $0 : sorted.next()?.0 ?? $0 }
    }

    static func rank(_ value: String) -> Int? {
        switch value.lowercased() {
        case "off", "none": 0
        case "minimal": 1
        case "low": 2
        case "medium": 3
        case "high": 4
        case "xhigh", "extra-high", "extra_high", "extra high": 5
        case "max": 6
        case "ultra": 7
        case "persistent": 8
        default: nil
        }
    }
}
