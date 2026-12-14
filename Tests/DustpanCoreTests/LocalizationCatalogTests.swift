import Foundation
import Testing

@Suite struct LocalizationCatalogTests {
    @Test func everyKeyHasRussianTranslation() throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Dustpan/Resources/Localizable.xcstrings")
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let strings = catalog["strings"] as! [String: [String: Any]]
        #expect(!strings.isEmpty)
        for (key, value) in strings {
            let ru = (value["localizations"] as? [String: Any])?["ru"] as? [String: Any]
            #expect(ru != nil, "no ru for \(key)")
            if key.contains("%lld") {
                #expect(
                    ((ru?["variations"] as? [String: Any])?["plural"] as? [String: Any])?.keys.contains("few")
                        == true,
                    "ru plural forms for \(key)")
            }
        }
    }
}
