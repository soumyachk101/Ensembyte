/**
 * [INPUT]: Foundation Bundle, URL, CharacterSet, and URLComponents.
 * [OUTPUT]: AppContact constants, LicenseContactAction, LicenseContactRouter, TrademarkNoticeDocument, TrademarkNoticeParser, and LicenseNoticeStore.
 * [POS]: Parses TRADEMARK contact metadata safely without actor-isolation coupling inside Core/Models.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

/// Authoritative contact and public web destinations shared by About settings, releases, and trademark notices.
enum AppContact {
    static let trademarkEmail = "contact@soumyachakraborty.dev"
    static let websiteURLString = "https://ensembyte.vercel.app"
    static let websiteURL = URL(string: websiteURLString)!
    static let allowedWebsiteHosts: Set<String> = ["ensembyte.vercel.app"]
    static let githubProfileURL = URL(string: "https://github.com/soumyachk101")!
    static let githubRepoURL = URL(string: "https://github.com/soumyachk101/Ensembyte")!
    static let releasesURL = URL(string: "https://github.com/soumyachk101/Ensembyte/releases")!
}

enum LicenseContactActionKind: String, Equatable, Hashable, Sendable, CaseIterable {
    case email
    case website

    var title: String {
        switch self {
        case .email: "Email"
        case .website: "Website"
        }
    }

    var systemImage: String {
        switch self {
        case .email: "envelope"
        case .website: "globe"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .email: "Contact via email"
        case .website: "Open Ensembyte website"
        }
    }

    var copyMenuTitle: String {
        switch self {
        case .email: "Copy Email Address"
        case .website: "Copy Website URL"
        }
    }
}

struct LicenseContactAction: Equatable, Hashable, Identifiable, Sendable {
    let kind: LicenseContactActionKind
    let url: URL
    let tooltip: String

    var id: String { kind.rawValue }
    var title: String { kind.title }
    var systemImage: String { kind.systemImage }
    var accessibilityLabel: String { kind.accessibilityLabel }
}

struct TrademarkNoticeDocument: Equatable, Sendable {
    let markdownBody: String
    let contactActions: [LicenseContactAction]
}

/// Validates and canonicalizes external contact targets before creating or opening UI button URLs.
enum LicenseContactRouter {
    private static let maximumURLLength = 512

    static func validatedOpenURL(
        _ url: URL,
        allowedHosts: Set<String>? = AppContact.allowedWebsiteHosts
    ) -> URL? {
        let raw = url.absoluteString
        guard !raw.isEmpty,
              raw.utf8.count <= maximumURLLength,
              !containsDisallowedControlCharacters(raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased()
        else {
            return nil
        }

        switch scheme {
        case "mailto":
            guard components.host == nil,
                  components.port == nil,
                  components.user == nil,
                  components.password == nil,
                  components.fragment == nil,
                  components.query == nil,
                  components.queryItems == nil,
                  !raw.contains("?"),
                  !raw.contains("#"),
                  isValidEmailAddress(components.path)
            else {
                return nil
            }
            var canonical = URLComponents()
            canonical.scheme = "mailto"
            canonical.path = components.path
            return canonical.url
        case "https":
            guard components.user == nil,
                  components.password == nil,
                  components.port == nil,
                  let rawHost = components.host,
                  isValidHTTPSHost(rawHost)
            else {
                return nil
            }
            let normalizedHost = rawHost.lowercased()
            if let allowedHosts {
                guard allowedHosts.contains(normalizedHost),
                      components.query == nil,
                      components.queryItems == nil,
                      components.fragment == nil,
                      !raw.contains("?"),
                      !raw.contains("#")
                else {
                    return nil
                }
            }
            var canonical = URLComponents()
            canonical.scheme = "https"
            canonical.host = normalizedHost
            if !components.percentEncodedPath.isEmpty {
                canonical.percentEncodedPath = components.percentEncodedPath
            }
            if allowedHosts == nil {
                canonical.percentEncodedQuery = components.percentEncodedQuery
                canonical.percentEncodedFragment = components.percentEncodedFragment
            }
            return canonical.url
        default:
            return nil
        }
    }

    fileprivate static func validatedEmailURL(_ candidate: String) -> (email: String, url: URL)? {
        let trimmed = strippedDestination(candidate)
        let withoutScheme: String
        if trimmed.lowercased().hasPrefix("mailto:") {
            withoutScheme = String(trimmed.dropFirst("mailto:".count))
        } else {
            withoutScheme = trimmed
        }
        guard isValidEmailAddress(withoutScheme) else { return nil }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = withoutScheme
        guard let rawURL = components.url, let safeURL = validatedOpenURL(rawURL) else { return nil }
        return (withoutScheme, safeURL)
    }

    fileprivate static func validatedWebsiteURL(
        _ candidate: String,
        allowedHosts: Set<String>? = AppContact.allowedWebsiteHosts
    ) -> URL? {
        let trimmed = strippedDestination(candidate)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maximumURLLength,
              !containsDisallowedControlCharacters(trimmed),
              !trimmed.contains(where: { $0.isWhitespace }),
              let url = URL(string: trimmed)
        else {
            return nil
        }
        return validatedOpenURL(url, allowedHosts: allowedHosts)
    }

    private static func strippedDestination(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("<"), value.hasSuffix(">"), value.count >= 2 {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }

    private static func containsDisallowedControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            CharacterSet.controlCharacters.contains(scalar) || scalar.value == 0x7F
        }
    }

    private static func isValidEmailAddress(_ email: String) -> Bool {
        guard !email.isEmpty,
              email.utf8.count <= 254,
              !containsDisallowedControlCharacters(email),
              !email.contains(where: { $0.isWhitespace }),
              !email.contains("?"),
              !email.contains("#"),
              !email.contains("%"),
              !email.contains("\\"),
              !email.contains("/"),
              !email.contains(":")
        else {
            return false
        }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = parts[0]
        let domain = parts[1]
        guard !local.isEmpty, local.count <= 64, isValidASCIIIdentifier(local, allowPlusUnderscore: true) else {
            return false
        }
        return isValidHTTPSHost(String(domain))
    }

    private static func isValidHTTPSHost(_ host: String) -> Bool {
        guard !host.isEmpty,
              host.utf8.count <= 253,
              !host.hasPrefix("."),
              !host.hasSuffix("."),
              !host.contains(".."),
              host.contains(".")
        else {
            return false
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
              let tld = labels.last,
              tld.count >= 2,
              tld.unicodeScalars.contains(where: { $0.isASCII && $0.properties.isAlphabetic })
        else {
            return false
        }
        for label in labels {
            guard !label.isEmpty,
                  label.count <= 63,
                  !label.hasPrefix("-"),
                  !label.hasSuffix("-"),
                  label.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || CharacterSet.decimalDigits.contains($0) || $0 == "-") })
            else {
                return false
            }
        }
        return true
    }

    private static func isValidASCIIIdentifier(_ segment: Substring, allowPlusUnderscore: Bool) -> Bool {
        guard !segment.hasPrefix("."), !segment.hasSuffix("."), !segment.contains("..") else { return false }
        for scalar in segment.unicodeScalars {
            guard scalar.isASCII else { return false }
            if scalar.properties.isAlphabetic || CharacterSet.decimalDigits.contains(scalar) { continue }
            if scalar == "." || scalar == "-" { continue }
            if allowPlusUnderscore && (scalar == "+" || scalar == "_") { continue }
            return false
        }
        return true
    }
}

/// Zero-copy single-pass parser extracting validated Contact bullets from TRADEMARK.md for UI buttons.
enum TrademarkNoticeParser {
    private static let maximumDocumentScalars = 131_072

    private struct FenceState {
        let character: Character
        let length: Int
    }

    static func parse(
        _ markdown: String,
        allowedWebsiteHosts: Set<String>? = AppContact.allowedWebsiteHosts
    ) -> TrademarkNoticeDocument {
        let boundedEnd: String.Index
        if markdown.unicodeScalars.count > maximumDocumentScalars {
            boundedEnd = markdown.unicodeScalars.index(markdown.unicodeScalars.startIndex, offsetBy: maximumDocumentScalars)
        } else {
            boundedEnd = markdown.endIndex
        }
        let bounded = markdown[..<boundedEnd]

        var bodyResult = ""
        bodyResult.reserveCapacity(min(bounded.utf8.count, 16_384))
        var pendingBlankLines = 0
        var hasEmittedBodyLine = false
        var inContactSection = false
        var activeFence: FenceState?
        var seenKinds = Set<LicenseContactActionKind>()
        var actions: [LicenseContactAction] = []

        forEachLine(in: bounded) { rawLine in
            let trimmedLine = trimHorizontalWhitespace(rawLine)

            if let fence = activeFence {
                if isClosingFence(trimmedLine, matching: fence) {
                    activeFence = nil
                }
                appendBodyLine(rawLine, to: &bodyResult, hasEmitted: &hasEmittedBodyLine, pendingBlankLines: &pendingBlankLines)
                return
            }

            if let openingFence = parseOpeningFence(trimmedLine) {
                activeFence = openingFence
                appendBodyLine(rawLine, to: &bodyResult, hasEmitted: &hasEmittedBodyLine, pendingBlankLines: &pendingBlankLines)
                return
            }

            if let heading = parseMarkdownHeading(trimmedLine) {
                if heading.level <= 2 {
                    inContactSection = heading.title.caseInsensitiveCompare("Contact") == .orderedSame
                }
                appendBodyLine(rawLine, to: &bodyResult, hasEmitted: &hasEmittedBodyLine, pendingBlankLines: &pendingBlankLines)
                return
            }

            if inContactSection, let parsedBullet = parseContactBullet(trimmedLine) {
                if !seenKinds.contains(parsedBullet.kind),
                   let action = validatedAction(
                       for: parsedBullet.kind,
                       destination: parsedBullet.destination,
                       allowedWebsiteHosts: allowedWebsiteHosts
                   ) {
                    seenKinds.insert(parsedBullet.kind)
                    actions.append(action)
                }
                return
            }

            if trimmedLine.isEmpty {
                if hasEmittedBodyLine {
                    pendingBlankLines += 1
                }
            } else {
                appendBodyLine(rawLine, to: &bodyResult, hasEmitted: &hasEmittedBodyLine, pendingBlankLines: &pendingBlankLines)
            }
        }

        return TrademarkNoticeDocument(
            markdownBody: bodyResult,
            contactActions: actions
        )
    }

    private static func appendBodyLine(
        _ rawLine: Substring,
        to result: inout String,
        hasEmitted: inout Bool,
        pendingBlankLines: inout Int
    ) {
        if hasEmitted {
            result.append("\n")
            if pendingBlankLines > 0 {
                result.append(String(repeating: "\n", count: pendingBlankLines))
                pendingBlankLines = 0
            }
        }
        result.append(contentsOf: rawLine)
        hasEmitted = true
    }

    private static func forEachLine(in text: Substring, _ body: (Substring) -> Void) {
        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        let end = scalars.endIndex
        var lineStart = index

        while index < end {
            let scalar = scalars[index]
            if scalar == "\r" || scalar == "\n" {
                body(text[lineStart..<index])
                index = scalars.index(after: index)
                if scalar == "\r", index < end, scalars[index] == "\n" {
                    index = scalars.index(after: index)
                }
                lineStart = index
            } else {
                index = scalars.index(after: index)
            }
        }
        if lineStart < end {
            body(text[lineStart..<end])
        }
    }

    private static func trimHorizontalWhitespace(_ s: Substring) -> Substring {
        var start = s.startIndex
        var end = s.endIndex
        while start < end, s[start] == " " || s[start] == "\t" {
            start = s.index(after: start)
        }
        while end > start {
            let prev = s.index(before: end)
            if s[prev] == " " || s[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return s[start..<end]
    }

    private static func parseOpeningFence(_ trimmedLine: Substring) -> FenceState? {
        guard let marker = trimmedLine.first, marker == "`" || marker == "~" else { return nil }
        var count = 0
        var idx = trimmedLine.startIndex
        while idx < trimmedLine.endIndex, trimmedLine[idx] == marker {
            count += 1
            idx = trimmedLine.index(after: idx)
        }
        guard count >= 3 else { return nil }
        if marker == "`", trimmedLine[idx...].contains("`") { return nil }
        return FenceState(character: marker, length: count)
    }

    private static func isClosingFence(_ trimmedLine: Substring, matching fence: FenceState) -> Bool {
        var count = 0
        var idx = trimmedLine.startIndex
        while idx < trimmedLine.endIndex, trimmedLine[idx] == fence.character {
            count += 1
            idx = trimmedLine.index(after: idx)
        }
        guard count >= fence.length else { return false }
        return trimHorizontalWhitespace(trimmedLine[idx...]).isEmpty
    }

    private static func parseMarkdownHeading(_ trimmedLine: Substring) -> (level: Int, title: String)? {
        var count = 0
        var idx = trimmedLine.startIndex
        while idx < trimmedLine.endIndex, trimmedLine[idx] == "#" {
            count += 1
            idx = trimmedLine.index(after: idx)
        }
        guard (1...6).contains(count),
              idx < trimmedLine.endIndex,
              trimmedLine[idx] == " " || trimmedLine[idx] == "\t"
        else {
            return nil
        }

        var rawTitle = trimHorizontalWhitespace(trimmedLine[idx...])
        // Strip optional ATX closing hash sequences separated by whitespace (e.g., "## Contact ##").
        if let lastNonHash = rawTitle.lastIndex(where: { $0 != "#" }) {
            let suffix = rawTitle[rawTitle.index(after: lastNonHash)...]
            if !suffix.isEmpty, rawTitle[lastNonHash] == " " || rawTitle[lastNonHash] == "\t" {
                rawTitle = trimHorizontalWhitespace(rawTitle[...lastNonHash])
            }
        } else {
            return (count, "")
        }

        return (count, String(rawTitle))
    }

    private static func parseContactBullet(_ trimmedLine: Substring) -> (kind: LicenseContactActionKind, destination: String)? {
        guard trimmedLine.hasPrefix("- ") || trimmedLine.hasPrefix("* ") else { return nil }
        let afterMarker = trimHorizontalWhitespace(trimmedLine.dropFirst(2))
        guard let colonIndex = afterMarker.firstIndex(of: ":") else { return nil }

        let rawLabel = String(afterMarker[..<colonIndex])
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "_", with: "")
            .trimmingCharacters(in: .whitespaces)
            .lowercased()

        let kind: LicenseContactActionKind
        switch rawLabel {
        case "email": kind = .email
        case "website": kind = .website
        default: return nil
        }

        let rawValue = trimHorizontalWhitespace(afterMarker[afterMarker.index(after: colonIndex)...])
        let destination = extractDestination(fromMarkdownValue: rawValue)
        return (kind, destination)
    }

    private static func extractDestination(fromMarkdownValue value: Substring) -> String {
        guard value.hasPrefix("["),
              let closeBracket = value.firstIndex(of: "]")
        else {
            return String(value)
        }
        let openParenIdx = value.index(after: closeBracket)
        guard openParenIdx < value.endIndex, value[openParenIdx] == "(" else {
            return String(value)
        }

        var cursor = value.index(after: openParenIdx)
        var depth = 1
        var urlEnd: String.Index?
        while cursor < value.endIndex {
            let ch = value[cursor]
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 {
                    urlEnd = cursor
                    break
                }
            }
            cursor = value.index(after: cursor)
        }
        guard let urlEnd else { return String(value) }

        var inner = trimHorizontalWhitespace(value[value.index(after: openParenIdx)..<urlEnd])
        if inner.hasPrefix("<"), let angleClose = inner.firstIndex(of: ">") {
            return String(trimHorizontalWhitespace(inner[inner.index(after: inner.startIndex)..<angleClose]))
        }
        if let quoteStart = inner.firstIndex(where: { $0 == "\"" || $0 == "'" }) {
            inner = trimHorizontalWhitespace(inner[..<quoteStart])
        }
        return String(inner)
    }

    private static func validatedAction(
        for kind: LicenseContactActionKind,
        destination: String,
        allowedWebsiteHosts: Set<String>?
    ) -> LicenseContactAction? {
        switch kind {
        case .email:
            guard let (email, url) = LicenseContactRouter.validatedEmailURL(destination) else { return nil }
            return LicenseContactAction(kind: .email, url: url, tooltip: email)
        case .website:
            guard let url = LicenseContactRouter.validatedWebsiteURL(destination, allowedHosts: allowedWebsiteHosts) else { return nil }
            return LicenseContactAction(kind: .website, url: url, tooltip: url.absoluteString)
        }
    }
}

/// Nonisolated immutable bundle store for About -> Licenses documents and validated contact buttons.
enum LicenseNoticeStore {
    static let files: [(title: String, resource: String)] = [
        ("Ensembyte", "LICENSE"),
        ("Third-party notices", "THIRD_PARTY_NOTICES"),
        ("Trademarks", "TRADEMARK"),
    ]

    private static let cachedMainDocuments: [String: TrademarkNoticeDocument] = Dictionary(
        uniqueKeysWithValues: files.map { file in
            (file.resource, loadDocument(for: file.resource, in: .main))
        }
    )

    static func document(for resource: String, in bundle: Bundle = .main) -> TrademarkNoticeDocument {
        if bundle === Bundle.main, let cached = cachedMainDocuments[resource] {
            return cached
        }
        return loadDocument(for: resource, in: bundle)
    }

    private static func loadDocument(for resource: String, in bundle: Bundle) -> TrademarkNoticeDocument {
        let ext = resource == "LICENSE" ? nil : "md"
        guard let url = bundle.url(forResource: resource, withExtension: ext),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else {
            return TrademarkNoticeDocument(
                markdownBody: "The \(resource) file is missing from this copy of the app.",
                contactActions: []
            )
        }
        guard resource == "TRADEMARK" else {
            return TrademarkNoticeDocument(markdownBody: text, contactActions: [])
        }
        return TrademarkNoticeParser.parse(text)
    }
}
