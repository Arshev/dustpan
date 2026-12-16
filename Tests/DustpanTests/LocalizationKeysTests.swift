import Foundation
import Testing

/// The String Catalog and the code agree: every localized literal in the app has a key, every key is used, Russian
/// is complete with the right plural forms, and translations keep the format specifiers of their key.
@Suite struct LocalizationKeysTests {
    private static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let sources = root.appending(path: "Sources/Dustpan", directoryHint: .isDirectory)
    private static let catalogURL = root.appending(path: "Sources/Dustpan/Resources/Localizable.xcstrings")

    // MARK: The code

    /// A localized literal in the code: its text split at the interpolations.
    struct SourceKey: Hashable, CustomStringConvertible {
        var segments: [String]
        /// The source text of each interpolation, in order.
        var arguments: [String] = []
        var location: String
        var description: String { "\(segments.joined(separator: "\\(…)")) at \(location)" }
    }

    /// Calls whose first argument is a localized literal (the set `scripts/check-localization.sh` checks).
    private static let callPattern = try! NSRegularExpression(
        pattern:
            #"(?:(?<![A-Za-z0-9_])(?:Text|Label|Button|Toggle|Stepper|Section|Picker|Window|LocalizedStringKey)\(|\.(?:help|navigationTitle)\(|String\(localized:)\s*""#
    )

    static func sourceKeys() throws -> [SourceKey] {
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        var keys: [SourceKey] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let ns = text as NSString
            for match in callPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let quote = text.utf16.index(text.utf16.startIndex, offsetBy: match.range.upperBound)
                let line = text[..<quote].count(where: \.isNewline) + 1
                let location = "\(file.lastPathComponent):\(line)"
                guard let literal = parseLiteral(text[quote...]) else {
                    Issue.record("cannot read the literal at \(location)")
                    continue
                }
                keys.append(SourceKey(segments: literal.segments, arguments: literal.arguments, location: location))
            }
        }
        return keys
    }

    /// Reads a Swift string literal that starts right after its opening quote: its text split at each `\(…)`
    /// interpolation, the source text of each interpolation, and where it ends. nil for a multi-line or unterminated
    /// literal.
    static func parseLiteral(_ text: Substring) -> (segments: [String], arguments: [String], end: Substring.Index)? {
        var segments = [""]
        var arguments: [String] = []
        var index = text.startIndex
        func next() -> Character? {
            guard index < text.endIndex else { return nil }
            defer { index = text.index(after: index) }
            return text[index]
        }
        /// Moves past the parenthesis closing an interpolation, over nested parentheses and string literals.
        func skipInterpolation() -> Bool {
            var depth = 1
            while let char = next() {
                switch char {
                case "(": depth += 1
                case ")":
                    depth -= 1
                    if depth == 0 { return true }
                case "\"":
                    guard let inner = parseLiteral(text[index...]) else { return false }
                    index = inner.end
                default: break
                }
            }
            return false
        }
        while let char = next() {
            switch char {
            case "\"": return (segments, arguments, index)
            case "\n": return nil
            case "\\":
                switch next() {
                case "(":
                    let start = index
                    guard skipInterpolation() else { return nil }
                    arguments.append(String(text[start..<text.index(before: index)]))
                    segments.append("")
                case "n": segments[segments.count - 1].append("\n")
                case "t": segments[segments.count - 1].append("\t")
                case let escaped?: segments[segments.count - 1].append(escaped)
                case nil: return nil
                }
            default: segments[segments.count - 1].append(char)
            }
        }
        return nil
    }

    // MARK: The catalog

    private static func catalog() throws -> [String: [String: Any]] {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any]
        return try #require(json?["strings"] as? [String: [String: Any]])
    }

    private static let specifier = try! NSRegularExpression(pattern: #"%(?:(\d+)\$)?(lld|ld|llu|lu|d|u|lf|f|@)"#)

    /// The format specifiers of `text` in argument order (`%2$@` counts as the second argument), and the text between them.
    static func format(_ text: String) -> (types: [String], segments: [String]) {
        let ns = text.replacingOccurrences(of: "%%", with: "\u{1}") as NSString
        var found: [(position: Int, type: String)] = []
        var segments: [String] = []
        var cursor = 0
        for (order, match) in specifier.matches(in: ns as String, range: NSRange(location: 0, length: ns.length))
            .enumerated()
        {
            let position = match.range(at: 1).location == NSNotFound ? order + 1 : Int(ns.substring(with: match.range(at: 1)))!
            found.append((position, ns.substring(with: match.range(at: 2))))
            segments.append(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            cursor = match.range.upperBound
        }
        segments.append(ns.substring(from: cursor))
        return (
            found.sorted { $0.position < $1.position }.map(\.type),
            segments.map { $0.replacingOccurrences(of: "\u{1}", with: "%") }
        )
    }

    /// Every value of a localization: the string unit, or each plural form.
    private static func values(_ localization: [String: Any]) -> [(form: String, value: String, state: String?)] {
        if let unit = localization["stringUnit"] as? [String: Any] {
            return [("", unit["value"] as? String ?? "", unit["state"] as? String)]
        }
        let plural = (localization["variations"] as? [String: Any])?["plural"] as? [String: [String: Any]] ?? [:]
        return plural.sorted { $0.key < $1.key }.map { form, variant in
            let unit = variant["stringUnit"] as? [String: Any]
            return (form, unit?["value"] as? String ?? "", unit?["state"] as? String)
        }
    }

    private static func pluralForms(_ localization: [String: Any]?) -> Set<String> {
        Set(((localization?["variations"] as? [String: Any])?["plural"] as? [String: Any])?.keys.map { $0 } ?? [])
    }

    // MARK: Tests

    @Test func literalParserHandlesInterpolationsAndEscapes() {
        #expect(Self.parseLiteral(#"Clean \(formattedBytes(bytes))", bundle"#[...])?.segments == ["Clean ", ""])
        #expect(
            Self.parseLiteral(#"\(a) and \(f("x)\("y")", g(1))) \"q\"" + rest"#[...])?.segments
                == ["", " and ", " \"q\""])
        #expect(
            Self.parseLiteral(#"\(formattedBytes(n)) of \(count)""#[...])?.arguments == ["formattedBytes(n)", "count"])
        #expect(Self.parseLiteral("multi\nline\""[...]) == nil)
        #expect(Self.parseLiteral("unterminated"[...]) == nil)
        #expect(Self.format("Could not remove %@: %@").types == ["@", "@"])
        #expect(Self.format("%2$@ после %1$lld").types == ["lld", "@"])
        #expect(Self.format("100%% of %@").segments == ["100% of ", ""])
    }

    @Test func everyLiteralInTheCodeHasAKeyAndEveryKeyIsUsed() throws {
        let used = try Self.sourceKeys()
        let keys = try Self.catalog().keys
        #expect(used.count >= 60, "only \(used.count) localized literals found: is the parser still matching?")

        var matched = Set<String>()
        for literal in used {
            let candidates = Self.disambiguated(keys.filter { Self.format($0).segments == literal.segments }, literal)
            #expect(candidates.count == 1, "\(literal): \(candidates.isEmpty ? "not in the catalog" : "ambiguous: \(candidates)")")
            matched.formUnion(candidates)
        }
        let unused = Set(keys).subtracting(matched).sorted()
        #expect(unused.isEmpty, "keys no code uses: \(unused)")
    }

    /// Keys that read the same and differ only in their specifiers ("%lld selected", "%@ selected"): SwiftUI picks one
    /// by the argument's type, which the source text does not tell in general. A size is always text, through
    /// `formattedBytes(…)`, so such a key is told by where its `%@` stand. Unambiguous candidates pass unchanged.
    static func disambiguated(_ candidates: [String], _ literal: SourceKey) -> [String] {
        guard candidates.count > 1 else { return candidates }
        let text = literal.arguments.map { $0.hasPrefix("formattedBytes(") }
        return candidates.filter { key in
            let types = format(key).types
            return types.count == text.count && zip(types, text).allSatisfy { ($0 == "@") == $1 }
        }
    }

    @Test func keysThatDifferOnlyBySpecifierAreToldBySizes() {
        let keys = ["%lld selected", "%@ selected"]
        func literal(_ argument: String) -> SourceKey {
            SourceKey(segments: ["", " selected"], arguments: [argument], location: "here")
        }
        #expect(Self.disambiguated(keys, literal("formattedBytes(bytes)")) == ["%@ selected"])
        #expect(Self.disambiguated(keys, literal("model.selection.count")) == ["%lld selected"])
        #expect(Self.disambiguated(["%@ not found"], literal("tool")) == ["%@ not found"])
    }

    @Test func everyLineWithTheModuleBundleIsSeenByTheParser() throws {
        let seen = Set(try Self.sourceKeys().map(\.location))
        let files = FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() where line.contains("bundle: .module") {
                #expect(seen.contains("\(file.lastPathComponent):\(index + 1)"), "unparsed localized call: \(line)")
            }
        }
    }

    @Test func russianIsCompleteWithPluralForms() throws {
        for (key, entry) in try Self.catalog().sorted(by: { $0.key < $1.key }) {
            let localizations = entry["localizations"] as? [String: [String: Any]] ?? [:]
            guard let ru = localizations["ru"] else {
                Issue.record("no ru for \(key)")
                continue
            }
            for (form, value, state) in Self.values(ru) {
                #expect(state == "translated", "ru \(form) of \(key) is \(state ?? "missing")")
                #expect(!value.isEmpty, "ru \(form) of \(key) is empty")
            }
            if key.contains("%lld") {
                #expect(
                    Self.pluralForms(ru).isSuperset(of: ["one", "few", "many", "other"]),
                    "ru plural forms of \(key): \(Self.pluralForms(ru).sorted())")
                #expect(
                    Self.pluralForms(localizations["en"]).isSuperset(of: ["one", "other"]),
                    "en plural forms of \(key): \(Self.pluralForms(localizations["en"]).sorted())")
            }
        }
    }

    @Test func translationsKeepTheFormatSpecifiersOfTheirKey() throws {
        for (key, entry) in try Self.catalog().sorted(by: { $0.key < $1.key }) {
            let expected = Self.format(key).types
            let localizations = entry["localizations"] as? [String: [String: Any]] ?? [:]
            for (language, localization) in localizations.sorted(by: { $0.key < $1.key }) {
                for (form, value, _) in Self.values(localization) {
                    #expect(
                        Self.format(value).types == expected,
                        "\(language) \(form) of \(key): \(Self.format(value).types) instead of \(expected)")
                }
            }
        }
    }
}
