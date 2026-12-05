import AppKit

enum LanguageChoice: String, CaseIterable {
    case system, chinese, english

    func localization(preferredLanguages: [String]) -> String {
        switch self {
        case .chinese: return "zh-Hans"
        case .english: return "en"
        case .system:
            let primary = preferredLanguages.first?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first
            return ["zh", "cmn", "yue", "nan", "wuu", "hak", "gan", "hsn"].contains(primary ?? "") ? "zh-Hans" : "en"
        }
    }
}

final class LanguageSettings: NSObject {
    static let shared = LanguageSettings(defaults: .standard)
    static let didChange = Notification.Name("CyberPeek.languageDidChange")
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var strings: Bundle
    private(set) var choice: LanguageChoice

    init(defaults: UserDefaults) {
        self.defaults = defaults
        choice = LanguageChoice(rawValue: defaults.string(forKey: "interfaceLanguage") ?? "") ?? .system
        strings = Self.bundle(for: choice)
        super.init()
    }

    private static func bundle(for choice: LanguageChoice) -> Bundle {
        let code = choice.localization(preferredLanguages: Locale.preferredLanguages)
        return Bundle.main.url(forResource: code, withExtension: "lproj").flatMap(Bundle.init(url:)) ?? .main
    }

    func select(_ choice: LanguageChoice) {
        self.choice = choice
        defaults.set(choice.rawValue, forKey: "interfaceLanguage")
        updateBundle()
    }

    func systemLanguageChanged() {
        if choice == .system { updateBundle() }
    }

    private func updateBundle() {
        let next = Self.bundle(for: choice)
        lock.lock()
        let changed = next.bundleURL != strings.bundleURL
        strings = next
        lock.unlock()
        if changed { NotificationCenter.default.post(name: Self.didChange, object: self) }
    }

    func text(_ key: String) -> String {
        lock.lock()
        let bundle = strings
        lock.unlock()
        return bundle.localizedString(forKey: key, value: key, table: nil)
    }
}

func tr(_ key: String, _ arguments: CVarArg...) -> String {
    let format = LanguageSettings.shared.text(key)
    return arguments.isEmpty ? format : String(format: format, arguments: arguments)
}

// Keep a static control's text in sync for exactly as long as the control exists.
private final class LanguageBinding: NSObject {
    private static var association: UInt8 = 0
    private var token: NSObjectProtocol?

    static func bind<T: NSObject>(_ owner: T, update: @escaping (T) -> Void) {
        update(owner)
        let binding = LanguageBinding()
        binding.token = NotificationCenter.default.addObserver(forName: LanguageSettings.didChange,
            object: LanguageSettings.shared, queue: .main) { [weak owner] _ in
                if let owner { update(owner) }
            }
        objc_setAssociatedObject(owner, &association, binding, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    deinit { if let token { NotificationCenter.default.removeObserver(token) } }
}

func localize<T: NSObject>(_ control: T, _ update: @escaping (T) -> Void) {
    LanguageBinding.bind(control, update: update)
}

extension LanguageSettings: NSMenuItemValidation {
    func addMenu(to appMenu: NSMenu) {
        let title = tr("Language")
        let menu = NSMenu(title: title)
        appMenu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        for option in LanguageChoice.allCases {
            let label: String
            switch option {
            case .system: label = tr("Follow System")
            case .chinese: label = "简体中文"
            case .english: label = "English"
            }
            let item = menu.addItem(withTitle: label, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.representedObject = option.rawValue
            item.target = self
            item.state = choice == option ? .on : .off
        }
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let option = LanguageChoice(rawValue: value) else { return }
        select(option)
        sender.menu?.update()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.state = (menuItem.representedObject as? String) == choice.rawValue ? .on : .off
        return true
    }
}
