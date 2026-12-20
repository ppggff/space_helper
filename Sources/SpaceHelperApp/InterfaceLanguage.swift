import Foundation
import SwiftUI

enum AppResources {
    // SwiftPM places the bundle beside the executable in development. The app
    // package embeds it in Contents/Resources so it also works on its own.
    static let bundle = Bundle.main.url(forResource: "SpaceHelper_SpaceHelperApp", withExtension: "bundle")
        .flatMap(Bundle.init(url:)) ?? Bundle.module
}

enum InterfaceLanguage: String, CaseIterable, Sendable {
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    var name: String {
        switch self {
        case .simplifiedChinese: "简体中文"
        case .english: "English"
        }
    }

    var locale: Locale {
        self == .english ? Self.englishLocale : Self.chineseLocale
    }

    private static let englishLocale = Locale(identifier: "en_US")
    private static let chineseLocale = Locale(identifier: "zh_CN")
    private static let englishBundle = AppResources.bundle.url(forResource: "en", withExtension: "lproj")
        .flatMap(Bundle.init(url:))

    func text(_ value: String.LocalizationValue) -> String {
        let bundle = self == .english ? Self.englishBundle ?? .main : Bundle.main
        return String(localized: value, bundle: bundle, locale: locale)
    }

    static func message(for error: Error) -> String.LocalizationValue {
        (error as? MonitorLocationError)?.message ?? String.LocalizationValue(error.localizedDescription)
    }
}

private struct InterfaceLanguageKey: EnvironmentKey {
    static let defaultValue = InterfaceLanguage.simplifiedChinese
}

extension EnvironmentValues {
    var interfaceLanguage: InterfaceLanguage {
        get { self[InterfaceLanguageKey.self] }
        set { self[InterfaceLanguageKey.self] = newValue }
    }
}
