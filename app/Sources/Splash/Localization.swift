import Foundation

/// The text of `key` in the user's language, or `key` itself when the app carries no translation
/// for it. Use it for text that reaches the screen as a `String`, which SwiftUI does not look up
/// on its own; text written straight into a view is looked up by the system already.
func L(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: key, table: nil)
}

/// The text of `key` in the user's language, with `{0}`, `{1}`, ... replaced by `arguments`.
func L(_ key: String, _ arguments: String...) -> String {
    var text = L(key)
    for (index, argument) in arguments.enumerated() {
        text = text.replacingOccurrences(of: "{\(index)}", with: argument)
    }
    return text
}
