import AppKit

final class WordWrapSettings: NSObject, NSMenuItemValidation {
    static let shared = WordWrapSettings(defaults: .standard)
    static let didChange = Notification.Name("CyberPeek.wordWrapDidChange")
    private let defaults: UserDefaults
    private let key = "editorWordWrap"
    var isEnabled: Bool { defaults.bool(forKey: key) }

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    @objc func toggle() {
        defaults.set(!isEnabled, forKey: key)
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    func addMenuItem(to menu: NSMenu) {
        let item = menu.addItem(withTitle: tr("Word Wrap"), action: #selector(toggle), keyEquivalent: "z")
        item.target = self
        item.keyEquivalentModifierMask = .option
        item.state = isEnabled ? .on : .off
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.state = isEnabled ? .on : .off
        return true
    }
}
