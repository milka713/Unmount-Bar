import Foundation
import Testing
@testable import UnmountBar
@testable import UnmountBarCore

/// The repository's Resources folder, holding en.lproj and ru.lproj.
let testResources: Bundle = {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return Bundle(path: root.appendingPathComponent("Resources").path)!
}()

@MainActor
@Suite("Language")
struct LanguageTests {
    var sources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
    }

    /// Every string the code shows, as a strings-file key: an interpolation
    /// becomes %@ (%lld for numbers, none of which are shown yet).
    func keys() throws -> Set<String> {
        var keys = Set<String>()
        let pattern = try NSRegularExpression(pattern: #"String\(localized: "((?:[^"\\]|\\.)*)", bundle: \.app\)"#)
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let raw = String(text[Range(match.range(at: 1), in: text)!])
                keys.insert(Self.key(raw))
            }
        }
        return keys
    }

    /// The literal with each interpolation, nested parentheses and all,
    /// replaced by %@.
    static func key(_ literal: String) -> String {
        var out = "", depth = 0
        var chars = literal.makeIterator()
        var previous: Character?
        while let c = chars.next() {
            if depth > 0 {
                if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
            } else if previous == "\\", c == "(" {
                out.removeLast()
                out += "%@"
                depth = 1
            } else {
                out.append(c)
            }
            previous = depth > 0 ? nil : c
        }
        return out
    }

    @Test func keysFromLiterals() {
        #expect(Self.key(#"Eject “\(drive.displayName)”"#) == "Eject “%@”")
        #expect(Self.key(#"\(bytes.string(fromByteCount: a)) free of \(f(b))"#) == "%@ free of %@")
        #expect(Self.key("plain") == "plain")
    }

    func strings(_ language: String) throws -> [String: String] {
        let url = testResources.bundleURL.appendingPathComponent("\(language).lproj/Localizable.strings")
        return try #require(NSDictionary(contentsOf: url) as? [String: String])
    }

    @Test func everyStringHasARussianTranslation() throws {
        let keys = try keys()
        #expect(keys.count > 60)
        let russian = try strings("ru")
        let missing = keys.subtracting(russian.keys).sorted()
        #expect(missing.isEmpty, "not translated: \(missing)")
        let unused = Set(russian.keys).subtracting(keys).sorted()
        #expect(unused.isEmpty, "translated but never shown: \(unused)")
        for (key, value) in russian {
            // The same arguments in the translation, in any order.
            let count = { (s: String) in s.components(separatedBy: "%").count - 1 }
            #expect(count(key) == count(value.replacingOccurrences(of: #"%\d\$"#, with: "%", options: .regularExpression)),
                    "arguments differ: \(key)")
        }
    }

    @Test func choiceAndBundles() {
        let defaults = UserDefaults(suiteName: "UnmountBarTests-\(UUID())")!
        Language.use(defaults: defaults, resources: testResources)
        defer { Language.use(defaults: .standard, resources: testResources) }
        #expect(Language.current == .english, "English unless chosen")
        defaults.set("xx", forKey: Language.defaultsKey)
        #expect(Language.current == .english)
        #expect(Language.allCases.map(\.name) == ["English", "Русский"])
        #expect(String(localized: "Eject All", bundle: Language.russian.bundle) == "Извлечь все")
        #expect(String(localized: "Eject All", bundle: Language.english.bundle) == "Eject All")
        let name = "Photos"
        #expect(String(localized: "Eject “\(name)”", bundle: Language.russian.bundle) == "Извлечь «Photos»")
        // A language the app has no folder for: the English keys.
        Language.use(defaults: defaults, resources: Bundle(path: NSTemporaryDirectory())!)
        #expect(Language.russian.bundle.bundlePath == Bundle(path: NSTemporaryDirectory())!.bundlePath)
    }
}
