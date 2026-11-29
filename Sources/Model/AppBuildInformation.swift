import Foundation

enum AppBuildInformation {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    static let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String

    #if DEBUG || MERGETETHER_BUILD_TIME
    static let dateFormat = Date.FormatStyle.dateTime.year().month().day().hour().minute().second()
    static let builtAt: Date? = {
        guard let path = Bundle.main.path(forResource: "MergeTetherBuildInformation", ofType: "plist"),
              let data = FileManager.default.contents(atPath: path),
              let metadata = try? PropertyListDecoder().decode([String: Date].self, from: data) else { return nil }
        return metadata["builtAt"]
    }()
    #endif
}
