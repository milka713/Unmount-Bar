import Foundation

/// The language Unmount Bar speaks: English unless the user picks Russian in
/// the menu, whatever the system's language. Every string is looked up in
/// the chosen language's folder of the app's resources.
public enum Language: String, CaseIterable, Sendable {
    case english = "en"
    case russian = "ru"

    /// Where the choice is kept, in the app's defaults.
    public static let defaultsKey = "WLLanguage"

    /// Each language's name in itself, as the system's own pickers show it.
    public var name: String {
        switch self {
        case .english: "English"
        case .russian: "Русский"
        }
    }

    public static var current: Language {
        get { store.defaults.string(forKey: defaultsKey).flatMap(Language.init(rawValue:)) ?? .english }
        set { store.defaults.set(newValue.rawValue, forKey: defaultsKey) }
    }

    /// The strings of this language, or the resources themselves (whose
    /// keys are the English text) if the app has no folder for it.
    public var bundle: Bundle {
        let resources = Language.store.resources
        return resources.path(forResource: rawValue, ofType: "lproj").flatMap(Bundle.init(path:)) ?? resources
    }

    /// Where the defaults and the strings come from: the app's own, or a
    /// test's.
    public static func use(defaults: UserDefaults, resources: Bundle) {
        store.set(defaults: defaults, resources: resources)
    }

    private static let store = Store()

    private final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var _defaults = UserDefaults.standard
        private var _resources = Bundle.main

        var defaults: UserDefaults { lock.withLock { _defaults } }
        var resources: Bundle { lock.withLock { _resources } }

        func set(defaults: UserDefaults, resources: Bundle) {
            lock.withLock {
                _defaults = defaults
                _resources = resources
            }
        }
    }
}

public extension Bundle {
    /// The strings of the language the user chose.
    static var app: Bundle { Language.current.bundle }
}
