import Foundation

/// Caption fallback and platform-provided tag names share the same matching rules.
enum DYHashtag {
    struct Match {
        let name: String
        let range: Range<String.Index>
    }

    private static let pattern = try? NSRegularExpression(pattern: #"[#＃]([\p{L}\p{M}\p{N}_\p{So}\x{200D}\x{FE0F}]+)"#)
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// 快速判断 UTF-8 文本是否包含 '#' (0x23) 或全角 '＃' (0xEF 0xBC 0x83)
    private static func hashPrefixes(in text: String) -> (ascii: Bool, fullwidth: Bool) {
        text.utf8.withContiguousStorageIfAvailable { bytes -> (Bool, Bool) in
            let n = bytes.count
            var hasASCII = false, hasFull = false
            var i = 0
            while i < n {
                let b = bytes[i]
                if b == 0x23 {
                    hasASCII = true
                    if hasFull { return (true, true) }
                } else if b == 0xEF && i + 2 < n && bytes[i + 1] == 0xBC && bytes[i + 2] == 0x83 {
                    hasFull = true
                    if hasASCII { return (true, true) }
                    i &+= 2
                }
                i &+= 1
            }
            return (hasASCII, hasFull)
        } ?? (text.contains("#"), text.contains("＃"))
    }

    static func matches(in text: String, knownNames: [String] = []) -> [Match] {
        guard !text.isEmpty else { return [] }
        let prefixes = hashPrefixes(in: text)
        guard prefixes.ascii || prefixes.fullwidth else { return [] }
        var result: [Match] = []
        // Platform names can contain spaces/punctuation that a caption alone cannot disambiguate.
        let orderedKnown = knownNames.count <= 1 ? knownNames : knownNames.sorted { $0.count > $1.count }
        for name in orderedKnown where !name.isEmpty {
            if prefixes.ascii {
                let hashTarget = "#" + name
                var start = text.startIndex
                while start < text.endIndex,
                      let range = text.range(of: hashTarget, range: start..<text.endIndex) {
                    if !result.contains(where: { $0.range.overlaps(range) }) {
                        result.append(Match(name: name, range: range))
                    }
                    start = range.upperBound
                }
            }
            if prefixes.fullwidth {
                let fullTarget = "＃" + name
                var start = text.startIndex
                while start < text.endIndex,
                      let range = text.range(of: fullTarget, range: start..<text.endIndex) {
                    if !result.contains(where: { $0.range.overlaps(range) }) {
                        result.append(Match(name: name, range: range))
                    }
                    start = range.upperBound
                }
            }
        }
        for match in pattern?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
            guard let range = Range(match.range, in: text),
                  let nameRange = Range(match.range(at: 1), in: text),
                  !result.contains(where: { $0.range.overlaps(range) }) else { continue }
            result.append(Match(name: String(text[nameRange]), range: range))
        }
        if result.count > 1 {
            result.sort { $0.range.lowerBound < $1.range.lowerBound }
        }
        return result
    }

    static func key(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .widthInsensitive], locale: posixLocale)
            .precomposedStringWithCanonicalMapping
    }

    static func name(from input: String) -> String? {
        var name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("#") || name.hasPrefix("＃") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("#"), !name.contains("＃"),
              name.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) || $0.properties.generalCategory == .otherSymbol }),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0.value != 0x200D }) else { return nil }
        return name
    }

    static func names(in text: String, knownNames: [String] = []) -> [String] {
        var seen = Set<String>()
        return (knownNames + matches(in: text, knownNames: knownNames).map(\.name))
            .compactMap { name(from: $0) }
            .filter { seen.insert(key($0)).inserted }
    }

    static func searchURL(for name: String) -> URL? {
        var components = URLComponents()
        components.scheme = "douduo"
        components.host = "hashtag"
        components.queryItems = [URLQueryItem(name: "tag", value: name)]
        return components.url
    }

    static func searchName(from url: URL) -> String? {
        guard url.scheme == "douduo", url.host == "hashtag" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "tag" })?.value.flatMap { name(from: $0) }
    }
}
