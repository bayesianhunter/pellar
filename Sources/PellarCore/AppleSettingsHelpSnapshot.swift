import Foundation

public struct AppleSettingsHelpSnapshot: Codable, Equatable, Sendable {
    public struct Setting: Codable, Equatable, Sendable {
        public let id: String
        public let scope: String
        public let definitionSHA256: String
    }
    public static let officialURL = "https://developer.apple.com/help/app-store-connect/reference/app-information/required-localizable-and-editable-properties"
    public let schemaVersion: String
    public let sourceURL: String
    public let contentSHA256: String
    public let settings: [Setting]

    public static func decode(_ data: Data) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.schemaVersion == PellarSchemaVersion.v1, value.sourceURL == officialURL,
              validHash(value.contentSHA256), !value.settings.isEmpty,
              Set(value.settings.map(\.id)).count == value.settings.count,
              value.settings.allSatisfy({ $0.id.hasPrefix("help.") && !$0.scope.isEmpty && validHash($0.definitionSHA256) }) else {
            throw invalid("Invalid official-help settings snapshot.")
        }
        return value
    }

    public static func parseHTML(_ data: Data) throws -> Self {
        guard data.count <= 4 * 1024 * 1024, let html = String(data: data, encoding: .utf8),
              let main = matches(#"(?is)<main\b[^>]*>(.*?)</main>"#, html).first?[1] else {
            throw invalid("Official help needs a bounded UTF-8 HTML main element.")
        }
        var settings: [Setting] = []
        let tables = matches(#"(?is)<table\b[^>]*aria-label="([^"]+)"[^>]*>(.*?)</table>"#, main)
        guard tables.count == matches(#"(?is)<table\b"#, main).count else { throw invalid("Official help has unrecognized tables; review the parser.") }
        for table in tables {
            let scope = slug(table[1].components(separatedBy: " - ").last ?? table[1])
            var count = 0
            for row in matches(#"(?is)<tr\b[^>]*>(.*?)</tr>"#, table[2]) {
                let cells = matches(#"(?is)<td\b[^>]*>(.*?)</td>"#, row[1])
                guard let first = cells.first else { continue }
                let title = text(first[1].replacingOccurrences(of: #"(?is)<sup\b[^>]*>.*?</sup>"#, with: "", options: .regularExpression))
                guard !title.isEmpty, (2...4).contains(cells.count) else { throw invalid("Official help table shape changed; review the parser.") }
                settings.append(.init(id: "help." + scope + "." + slug(title), scope: scope,
                    definitionSHA256: hash(Data(cells.map { text($0[1]) }.joined(separator: "|").utf8))))
                count += 1
            }
            guard count > 0 else { throw invalid("Official help contains an unreadable settings table.") }
        }
        let snapshot = Self(schemaVersion: PellarSchemaVersion.v1, sourceURL: officialURL,
            contentSHA256: hash(Data(main.utf8)), settings: settings.sorted { $0.id < $1.id })
        return try decode(CanonicalJSON.data(for: snapshot))
    }

    private static func matches(_ pattern: String, _ text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            (0..<match.numberOfRanges).map { source.substring(with: match.range(at: $0)) }
        }
    }
    private static func text(_ html: String) -> String {
        html.replacingOccurrences(of: #"(?is)<[^>]+\b(?:alt|aria-label|title)="([^"]*)"[^>]*>"#, with: " $1 ", options: .regularExpression)
            .replacingOccurrences(of: #"(?is)<[^>]+>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func slug(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
    private static func hash(_ data: Data) -> String { OfficialAPISpecificationSource.sha256(data) }
    private static func validHash(_ value: String) -> Bool { value.count == 64 && value.allSatisfy { "0123456789abcdef".contains($0) } }
    private static func invalid(_ message: String) -> OpsError { .init(code: .configurationError, message: message) }
}
