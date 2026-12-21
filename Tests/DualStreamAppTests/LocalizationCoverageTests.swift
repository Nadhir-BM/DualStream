import XCTest
import DualStreamKit

/// Every French text that can reach the screen has an English translation, and each translation
/// keeps the same `%@` / `%d` placeholders. Reads the sources and `en.lproj` from disk.
final class LocalizationCoverageTests: XCTestCase {

    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func englishTable() throws -> [String: String] {
        let url = root.appendingPathComponent("App/Resources/en.lproj/Localizable.strings")
        let table = NSDictionary(contentsOf: url) as? [String: String]
        return try XCTUnwrap(table, "en.lproj/Localizable.strings does not parse")
    }

    private static func swiftFiles(in folder: String) -> [URL] {
        let base = root.appendingPathComponent(folder)
        let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)
        return (walker?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }
    }

    /// French text: an accented letter, a guillemet or a common French word.
    private static func looksFrench(_ text: String) -> Bool {
        text.range(of: #"[éèêàùçôîâûœÉÈÀÇ«»]|\b(le|la|les|de|du|des|un|une|et|pour|avec|sur|votre|vos|est|pas|aucun|impossible|connexion)\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The literal texts handed to a translation call, a SwiftUI control or an error shown to the user.
    private static func translatedLiterals(in source: String, isKit: Bool) -> [String] {
        let literal = #""((?:[^"\\\n]|\\.)*)""#
        var patterns = [
            #"\b(?:L|DSL|DSLf|Text|Button|Label|Toggle|Section|Picker|TextField|SecureField|GroupBox|DisclosureGroup|Menu|LabeledContent|Stepper|navigationTitle|help)\(\s*"# + literal
        ]
        if isKit {
            patterns += [
                #"DualStreamError\.\w+\(\s*"# + literal,
                #"return \.\w+\(\s*"# + literal,
                #"onChannelClosed\?\(\s*"# + literal,
                #"closeReason = "# + literal,
                #"\bwhat: "# + literal,
                #"ConsoleBusyError\(message: "# + literal
            ]
        }
        // A message split over several lines with `+` is one key.
        let joined = source.replacingOccurrences(of: #""\s*\n\s*\+\s*""#, with: "", options: .regularExpression)
        var found: [String] = []
        for line in joined.components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
            for pattern in patterns {
                let regex = try! NSRegularExpression(pattern: pattern)
                let range = NSRange(line.startIndex..., in: line)
                for match in regex.matches(in: line, range: range) {
                    guard let r = Range(match.range(at: 1), in: line) else { continue }
                    let text = String(line[r])
                    if text.contains("\\(") || !looksFrench(text) { continue }
                    // The source file escapes what the .strings table stores as real characters.
                    found.append(text.replacingOccurrences(of: "\\n", with: "\n")
                        .replacingOccurrences(of: "\\\"", with: "\"")
                        .replacingOccurrences(of: "\\\\", with: "\\"))
                }
            }
        }
        return found
    }

    func testEveryFrenchTextHasAnEnglishTranslation() throws {
        let table = try Self.englishTable()
        var missing: [String] = []
        for (folder, isKit) in [("App", false), ("Sources/DualStreamKit", true)] {
            for file in Self.swiftFiles(in: folder) {
                let source = try String(contentsOf: file, encoding: .utf8)
                for text in Self.translatedLiterals(in: source, isKit: isKit) where table[text] == nil {
                    missing.append("\(file.lastPathComponent): \(text)")
                }
            }
        }
        XCTAssertTrue(missing.isEmpty, "Missing from en.lproj:\n" + Set(missing).sorted().joined(separator: "\n"))
    }

    func testTranslationsKeepTheirPlaceholders() throws {
        let regex = try NSRegularExpression(pattern: #"%(?:\d+\$)?(?:l{0,2}|h{0,2})[@dDuUxXoOfFeEgGcCsSpaA%]"#)
        func placeholders(_ s: String) -> [String] {
            regex.matches(in: s, range: NSRange(s.startIndex..., in: s))
                .compactMap { Range($0.range, in: s).map { String(s[$0]) } }
                .filter { $0 != "%%" }
                .sorted()
        }
        var wrong: [String] = []
        for (key, value) in try Self.englishTable() where placeholders(key) != placeholders(value) {
            wrong.append("\(key) → \(value)")
        }
        XCTAssertTrue(wrong.isEmpty, "Placeholders differ:\n" + wrong.sorted().joined(separator: "\n"))
    }

    func testSonySignInPageFollowsTheChosenLanguage() throws {
        func locale(_ url: URL) -> String? {
            URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "request_locale" }?.value
        }
        XCTAssertEqual(locale(DSPSNCloudService.buildLoginURL(locale: "en_US")), "en_US")
        XCTAssertEqual(locale(DSPSNCloudService.buildLoginURL()), "fr_FR")
    }
}
