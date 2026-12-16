import Foundation
import Testing
@testable import PocketScreen

struct LocalizationTests {
    @Test func appAndPermissionCopyArePackagedInBothLanguages() throws {
        #expect(Bundle.main.developmentLocalization == "en")
        #expect(Set(Bundle.main.localizations).isSuperset(of: ["en", "zh-Hans"]))
        for table in ["Localizable", "InfoPlist"] {
            let english = try catalog(table, language: "en")
            let chinese = try catalog(table, language: "zh-Hans")
            #expect(Set(english.keys) == Set(chinese.keys))
            #expect(english.values.allSatisfy {
                !$0.isEmpty && !$0.localizedCaseInsensitiveContains("5G")
                    && $0.range(of: #"\p{Han}"#, options: .regularExpression) == nil
            })
            #expect(chinese.values.allSatisfy { !$0.isEmpty })
        }
        let english = try catalog("InfoPlist", language: "en")
        let chinese = try catalog("InfoPlist", language: "zh-Hans")
        let permission = "NSLocalNetworkUsageDescription"
        #expect(english[permission]?.contains("local network") == true)
        #expect(chinese[permission]?.contains("本地网络") == true)
        #expect(english["NSFaceIDUsageDescription"]?.contains("Face ID") == true)
        #expect(chinese["NSFaceIDUsageDescription"]?.contains("面容 ID") == true)
        #expect(Bundle.main.infoDictionary?["NSFaceIDUsageDescription"] != nil)
        #expect(Bundle.main.infoDictionary?["NSMicrophoneUsageDescription"] == nil)
        #expect(Bundle.main.infoDictionary?["UIBackgroundModes"] == nil)
    }

    private func catalog(_ table: String, language: String) throws -> [String: String] {
        let url = try #require(Bundle.main.url(forResource: table, withExtension: "strings", subdirectory: nil,
                                              localization: language))
        let strings = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        return try #require(strings as? [String: String])
    }
}
