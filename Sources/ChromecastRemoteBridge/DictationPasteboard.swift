import AppKit

enum DictationPasteboard {
    // A pasteboard item can lose its lazy representations as soon as another owner takes over.
    @discardableResult static func copy(_ text: String, to board: NSPasteboard) -> Bool {
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny { return false }
        board.prepareForNewContents(with: .currentHostOnly)
        return board.setString(text, forType: .string)
    }

}
