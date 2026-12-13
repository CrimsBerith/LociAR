import Foundation

/// Mirror of the createPost text filter and link ban (functions/src/moderation.ts) so the composer
/// can warn before the editor closes. UX only: the server still decides. The term list must stay
/// equal to the server's and the link check may only report what the server also refuses
/// (functions/test/client-text-policy.test.mjs, LociARTests/PostTextPolicyTests).
/// The l10n scanners skip this file: the term list is data, not UI text.
enum PostTextPolicy {
    /// Same list and order as BLOCKED_TERMS in functions/src/moderation.ts.
    nonisolated static let blockedTerms: [String] = [
        "amk", "aq", "orospu", "orospuçocuğu", "piç", "yarrak", "yarak", "sikerim", "siktir", "sikik", "amcık",
        "göt", "götveren", "ibne", "kahpe", "pezevenk", "gavat", "fuck", "fucking", "motherfucker", "cunt", "bitch",
        "nigger", "nigga", "faggot", "whore", "slut", "gilipollas", "joder", "mierda", "puta", "coño", "connard",
        "connasse", "putain", "merde", "enculé", "encule", "salope", "caralho", "porra", "foda", "foder", "fodase",
        "merda", "arschloch", "scheiße", "scheisse", "hurensohn", "wichser", "fotze", "блядь", "блять", "сука",
        "пизда", "пиздец", "хуй", "хуйня", "ебать", "ебаный", "चूतिया", "चूतिये", "भोसड़ीके", "मादरचोद", "बहनचोद",
        "মাদারচোদ", "চোদনা", "খানকি", "বোকাচোদা", "চুতিয়া", "كسمك", "كسامك", "شرموطة", "شرموط", "قحبة"
    ]

    nonisolated private static let terms: Set<String> = Set(blockedTerms.map(normalize))
    /// Terms long enough to be matched inside a run of single letters ("f u c k").
    nonisolated private static let runTerms: [String] = terms.filter { $0.unicodeScalars.count >= 4 }.sorted()
    // JS `\b`, `\w` and `\d` are ASCII; ICU's are Unicode, so they are spelled out here.
    nonisolated private static let cjkPhrases = regex("操你妈|傻逼|狗日的|クソ野郎|糞野郎|(?:死ね|くたばれ)(?![ぁ-ゖァ-ヺー])")
    nonisolated private static let directedRetard = regex("(?<![A-Za-z0-9_])(?:you(?: are)?(?: a)?|fucking)\\s+retard(?![A-Za-z0-9_])")
    nonisolated private static let obfuscatedDot = regex("[\\[(]\\s*(?:\\.|dot|nokta)\\s*[\\])]", caseInsensitive: true)
    nonisolated private static let schemeOrWWW = regex("www\\.|(?:mailto|javascript|data|tel):", caseInsensitive: true)
    nonisolated private static let ipv4 = regex("(?<![0-9.])(?:[0-9]{1,3}\\.){3}[0-9]{1,3}(?![0-9.])")
    nonisolated private static let dottedName = regex(
        "(?<![\\p{L}\\p{N}.-])((?:[\\p{L}\\p{N}](?:[\\p{L}\\p{N}-]{0,61}[\\p{L}\\p{N}])?\\.)+)([\\p{L}\\p{N}-]{2,63})(?![\\p{L}\\p{N}])(:[0-9]{2,5}|/\\S*|[?#][A-Za-z0-9_]\\S*)?"
    )
    /// The generic TLDs the server always treats as links (LINK_TLDS). Country codes and other TLDs
    /// depend on the server's public-suffix check, so the composer leaves them to the server.
    nonisolated private static let linkTLDs: Set<String> = [
        "com", "net", "org", "info", "biz", "edu", "gov", "mil", "int", "name", "pro", "mobi",
        "io", "co", "app", "dev", "ai", "xyz", "ly", "gg", "tv", "online", "site", "tech", "рф",
    ]

    /// Why the composer should stop before publishing, or nil when the text may be sent.
    nonisolated static func refusal(for text: String) -> String? {
        if containsBlockedTerm(text) { return String(localized: "Metin uygunsuz ifadeler içeriyor. Düzenleyip tekrar dene.") }
        if containsLink(text) { return String(localized: "Notlarda bağlantı paylaşılamıyor. Bağlantıyı kaldırıp tekrar dene.") }
        return nil
    }

    nonisolated static func containsBlockedTerm(_ text: String) -> Bool {
        // Both readings are checked, because a leading "|" or "!" can still stand for "i".
        matchesBlocked(normalize(text)) || matchesBlocked(normalize(strippingEdgePunctuation(text)))
    }

    /// Trailing or leading "!" and "|" are punctuation, not the leet "i": "fuck!" must not read as "fucki".
    /// A run stays only between two word characters (letters, marks, numbers, `$`, `@`).
    nonisolated private static func strippingEdgePunctuation(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var result = String.UnicodeScalarView(), index = 0
        while index < scalars.count {
            guard scalars[index] == "!" || scalars[index] == "|" else { result.append(scalars[index]); index += 1; continue }
            var end = index
            while end < scalars.count, scalars[end] == "!" || scalars[end] == "|" { end += 1 }
            let inside = index > 0 && isWordScalar(scalars[index - 1]) && end < scalars.count && isWordScalar(scalars[end])
            if inside { result.append(contentsOf: scalars[index..<end]) } else { result.append(" ") }
            index = end
        }
        return String(result)
    }

    nonisolated private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "$" || scalar == "@" { return true }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    nonisolated private static func matchesBlocked(_ clean: String) -> Bool {
        let words = splitWords(clean)
        if words.contains(where: terms.contains) { return true }
        if matches(cjkPhrases, clean) || matches(directedRetard, clean) { return true }
        // Only contiguous single-letter runs: unrelated initials must not form a new insult.
        var run = ""
        for word in words + ["end"] {
            if word.unicodeScalars.count == 1 {
                run += word
            } else {
                if run.unicodeScalars.count >= 4, runTerms.contains(where: { run.range(of: $0, options: .literal) != nil }) { return true }
                run = ""
            }
        }
        return false
    }

    /// True only for text the server's link ban also refuses: a scheme, `www.`, an IPv4 address,
    /// a dotted name with a path, or a dotted name ending in a generic link TLD.
    nonisolated static func containsLink(_ text: String) -> Bool {
        let formatFree = String(String.UnicodeScalarView(
            text.precomposedStringWithCompatibilityMapping.unicodeScalars.filter { $0.properties.generalCategory != .format }
        ))
        let clean = joinObfuscatedDots(formatFree)
        if clean.contains("://") || matches(schemeOrWWW, clean) || matches(ipv4, clean) { return true }
        let ns = clean as NSString
        for match in dottedName.matches(in: clean, range: NSRange(location: 0, length: ns.length)) {
            if match.range(at: 3).location != NSNotFound { return true }
            let tld = ns.substring(with: match.range(at: 2)).lowercased()
            let labels = ns.substring(with: match.range(at: 1)).filter { $0 == "." }.count
            if ["de", "ve", "ne", "ki", "mu", "da", "az", "in", "it", "to", "us", "es", "no", "at", "be", "is", "so", "do", "my",
                "by", "am", "as", "la", "el", "le", "se", "me"].contains(tld) && labels < 2 { continue }
            if linkTLDs.contains(tld) { return true }
        }
        return false
    }

    nonisolated private static func normalize(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars {
            if scalar.properties.generalCategory == .format || scalar.value == 0x0307 { continue }
            if (0x064B...0x065F).contains(scalar.value) || scalar.value == 0x0670 || scalar.value == 0x0640 { continue }
            switch scalar {
            case "\u{0131}", "1", "!", "|": scalars.append("i")
            case "0", "@": scalars.append("o")
            case "3": scalars.append("e")
            case "4": scalars.append("a")
            case "$", "5": scalars.append("s")
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    /// Splits on everything that is not a letter, mark or number (`/[^\p{L}\p{M}\p{N}]+/u`).
    nonisolated private static func splitWords(_ text: String) -> [String] {
        var words: [String] = [], current = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .letterNumber, .otherNumber:
                current.append(scalar)
            default:
                if !current.isEmpty { words.append(String(current)); current = String.UnicodeScalarView() }
            }
        }
        if !current.isEmpty { words.append(String(current)) }
        return words
    }

    /// "name[.]com", "name(dot)com", "name (nokta) com" are the same link.
    nonisolated private static func joinObfuscatedDots(_ text: String) -> String {
        let ns = text as NSString
        var parts: [String] = [], start = 0
        for match in obfuscatedDot.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            parts.append(ns.substring(with: NSRange(location: start, length: match.range.location - start)))
            start = match.range.location + match.range.length
        }
        parts.append(ns.substring(from: start))
        return parts.enumerated().map { index, part in
            var value = index > 0 ? String(part.drop(while: \.isWhitespace)) : part
            if index < parts.count - 1 { while value.last?.isWhitespace == true { value.removeLast() } }
            return value
        }.joined(separator: ".")
    }

    nonisolated private static func regex(_ pattern: String, caseInsensitive: Bool = false) -> NSRegularExpression {
        // Literal patterns: a failure is a programming error caught by PostTextPolicyTests.
        try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    }

    nonisolated private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }
}
