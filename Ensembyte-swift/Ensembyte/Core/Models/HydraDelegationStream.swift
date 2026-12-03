/**
 * [INPUT]: Uses Foundation, JSONValue, TextCleanup, and HydraDelegation.
 * [OUTPUT]: Decodes individual delegation entries and exposes incremental previews.
 * [POS]: Supplies the entry decoder to HydraPrompts and previews to reply consumers.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation

extension HydraPrompts {
    /// Previews of closed entries in declaration order. `isComplete` marks the boundary
    /// observed by the scanner. Neither the previews nor that boundary authorize spawning.
    /// Admission requires `HydraPrompts.delegations(in:)` on the full reply.
    struct StreamedDelegations: Hashable, Sendable {
        var delegations: [HydraDelegation] = []
        var isComplete = false
    }

    /// The delegation block of a reply as far as it has streamed: nil until its opening
    /// fence is there. See `streamedDelegations(inBody:)`.
    static func streamedDelegations(in text: String) -> StreamedDelegations? {
        guard let opener = text.firstMatch(of: #/```[ \t]*(?:json:)?hydra(?:-(?:sent|leaving))?(?::json)?[ \t]*(?:json)?[ \t]*\r?\n/#.ignoresCase())?.range else { return nil }
        return streamedDelegations(inBody: text[opener.upperBound...])
    }

    /// The entries closed so far in a block body (what follows the opening fence), read
    /// without waiting for the JSON to be whole. The walk is over bytes: JSON's structure
    /// is ASCII, and a multi-byte character never holds an ASCII byte, so strings (with
    /// their escapes) and braces are tracked exactly, and a fence quoted inside a prompt is
    /// text like any other. Each closed object is decoded on its own for display.
    /// Invalid entries are skipped in the preview, and dependency references are resolved
    /// only during whole-block admission.
    static func streamedDelegations(inBody body: Substring) -> StreamedDelegations {
        var result = StreamedDelegations()
        let bytes = body.utf8
        var index = bytes.startIndex
        while index < bytes.endIndex, isJSONWhitespace(bytes[index]) { index = bytes.index(after: index) }
        guard index < bytes.endIndex else { return result }
        // The body opens an array, or is one bare entry; anything else is not readable yet.
        let isArray: Bool
        switch bytes[index] {
        case UInt8(ascii: "["):
            isArray = true
            index = bytes.index(after: index)
        case UInt8(ascii: "{"):
            isArray = false
        default:
            return result
        }
        var depth = 0
        var inString = false
        var escaped = false
        var entryStart = index
        // The body starts right after the opener's newline, so its first byte opens a line.
        var atLineStart = true
        while index < bytes.endIndex {
            let byte = bytes[index]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
            } else {
                switch byte {
                case UInt8(ascii: "\""):
                    inString = true
                case UInt8(ascii: "{"):
                    if depth == 0 { entryStart = index }
                    depth += 1
                case UInt8(ascii: "}"):
                    depth -= 1
                    if depth == 0 {
                        // Braces are ASCII, so both ends sit on character boundaries.
                        if let json = JSONValue.parse(String(body[entryStart...index])), let delegation = delegation(fromEntry: json) {
                            result.delegations.append(delegation)
                        }
                        if !isArray {
                            result.isComplete = true
                            return result
                        }
                    } else if depth < 0 {
                        // A closer with nothing open: the block is broken past here, and
                        // nothing after it will read.
                        result.isComplete = true
                        return result
                    }
                case UInt8(ascii: "]") where depth == 0:
                    result.isComplete = true
                    return result
                case UInt8(ascii: "`") where depth == 0 && atLineStart:
                    // A fence opening a line outside any entry is the block's closer.
                    result.isComplete = true
                    return result
                default:
                    break
                }
            }
            atLineStart = byte == UInt8(ascii: "\n")
            index = bytes.index(after: index)
        }
        return result
    }

    private static func firstNonEmptyString(in entry: [String: JSONValue], keys: [String]) -> String? {
        for key in keys {
            if let str = entry[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
                return str
            }
        }
        return nil
    }

    /// Decodes one entry with legacy aliases and validates its graph fields locally.
    static func delegation(fromEntry value: JSONValue) -> HydraDelegation? {
        guard let entry = value.object else { return nil }
        let taskCandidate = firstNonEmptyString(in: entry, keys: ["task", "title", "summary", "task_name"]) ?? ""
        let promptCandidate = firstNonEmptyString(in: entry, keys: ["prompt", "instructions", "instruction", "brief", "description", "details", "task_description"]) ?? ""
        let prompt = !promptCandidate.isEmpty ? promptCandidate : taskCandidate
        guard !prompt.isEmpty else { return nil }
        let task = !taskCandidate.isEmpty ? taskCandidate : TextCleanup.singleLine(prompt, limit: 60)
        let announced = firstNonEmptyString(in: entry, keys: ["name", "head", "agent"])
        let project = firstNonEmptyString(in: entry, keys: ["project", "repo"])
        let profile = firstNonEmptyString(in: entry, keys: ["profile", "role"])

        let id = entry["id"]?.string
        if ["id", "dependsOn", "cpuUnits", "memoryUnits", "maxRetries"].contains(where: { entry[$0] != nil }) {
            guard let id, isValidDelegationID(id) else { return nil }
        }
        guard case .array(let dependencies) = entry["dependsOn"] ?? .array([]),
              case .int(let cpuUnits) = entry["cpuUnits"] ?? .int(1), (1...32).contains(cpuUnits),
              case .int(let memoryUnits) = entry["memoryUnits"] ?? .int(1), (1...64).contains(memoryUnits),
              case .int(let maxRetries) = entry["maxRetries"] ?? .int(0), (0...2).contains(maxRetries)
        else { return nil }
        let dependsOn = dependencies.compactMap(\.string)
        guard dependsOn.count == dependencies.count,
              dependsOn.allSatisfy(isValidDelegationID),
              Set(dependsOn).count == dependsOn.count
        else { return nil }

        return HydraDelegation(
            task: task, prompt: prompt, name: announced, project: project, profile: profile,
            id: id, dependsOn: dependsOn, cpuUnits: cpuUnits, memoryUnits: memoryUnits, maxRetries: maxRetries
        )
    }

    private static func isValidDelegationID(_ id: String) -> Bool {
        func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "a")...UInt8(ascii: "z"):
                return true
            default:
                return false
            }
        }

        let bytes = id.utf8
        guard bytes.count <= 64, let first = bytes.first, isASCIIAlphanumeric(first) else { return false }
        return bytes.dropFirst().allSatisfy {
            isASCIIAlphanumeric($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_")
        }
    }

    fileprivate static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") || byte == UInt8(ascii: "\t")
    }
}

/// Reads newly appended UTF-8 bytes for previews. A closed entry or block grants no
/// authority to spawn. Use `HydraPrompts.delegations(in:)` for whole-block admission.
final class HydraDelegationStreamParser {
    let turnID: UUID
    let entryID: String
    private(set) var delegations: [HydraDelegation] = []
    private(set) var isComplete = false
    private var opener = 0
    private var inBody = false
    private var shapeKnown = false
    private var isArray = false
    private var depth = 0
    private var inString = false
    private var escaped = false
    private var atLineStart = true
    private var entry: [UInt8] = []

    init(turnID: UUID, entryID: String) {
        self.turnID = turnID
        self.entryID = entryID
    }

    func ingest(_ text: String) {
        guard !isComplete else { return }
        for byte in text.utf8 {
            if inBody { readBody(byte) } else { readOpener(byte) }
            if isComplete { break }
        }
    }

    private func readOpener(_ byte: UInt8) {
        let lower = byte >= 65 && byte <= 90 ? byte + 32 : byte
        switch opener {
        case 0...2:
            opener = byte == 96 ? opener + 1 : 0
        case 3:
            if byte == 32 || byte == 9 || byte == 96 { return }
            if lower == 104 { opener = 4; return }
            opener = 0
        case 4...7:
            let expected: UInt8 = switch opener { case 4: 121; case 5: 100; case 6: 114; default: 97 }
            opener = lower == expected ? opener + 1 : (byte == 96 ? 1 : 0)
        case 8:
            if byte == 45 { opener = 9 } else { readOpenerEnd(byte) }
        case 9...12:
            let expected: UInt8 = switch opener { case 9: 115; case 10: 101; case 11: 110; default: 116 }
            opener = lower == expected ? opener + 1 : (byte == 96 ? 1 : 0)
        case 13, 14:
            readOpenerEnd(byte)
        case 15:
            if byte == 10 { inBody = true } else { opener = byte == 96 ? 1 : 0 }
        default: break
        }
    }

    private func readOpenerEnd(_ byte: UInt8) {
        switch byte {
        case 10: inBody = true
        case 13: opener = 15
        default: opener = 14
        }
    }

    private func readBody(_ byte: UInt8) {
        if !shapeKnown {
            if byte == 32 || byte == 9 || byte == 13 || byte == 10 { return }
            shapeKnown = true
            isArray = byte == 91
            if isArray { return }
        }
        if depth > 0 { entry.append(byte) }
        if inString {
            if escaped { escaped = false }
            else if byte == 92 { escaped = true }
            else if byte == 34 { inString = false }
        } else {
            switch byte {
            case 34: inString = true
            case 123:
                if depth == 0 { entry = [byte] }
                depth += 1
            case 125:
                depth -= 1
                if depth == 0 {
                    if let json = JSONValue.parse(String(decoding: entry, as: UTF8.self)),
                       let delegation = HydraPrompts.delegation(fromEntry: json) {
                        delegations.append(delegation)
                    }
                    entry.removeAll(keepingCapacity: true)
                    if !isArray { isComplete = true }
                } else if depth < 0 { isComplete = true }
            case 93 where depth == 0: isComplete = true
            case 96 where depth == 0 && atLineStart: isComplete = true
            default: break
            }
        }
        atLineStart = byte == 10
    }
}
