import AppKit
import ApplicationServices
import Carbon

struct DictationRecovery {
    static let lifetime: Duration = .seconds(600)
    enum Reason: String {
        case unconfirmed = "未确认写入"
        case dispatched = "写入待核对"
        case chooseCaret = "请确认光标"
        case incomplete = "听写中断"
        case preview = "含未定稿预览"
    }
    struct Entry {
        let turn: Int
        let text: String
        let incomplete: Bool
        let expires: ContinuousClock.Instant
    }
    private(set) var entries: [Entry] = []

    mutating func expire(at now: ContinuousClock.Instant = .now) {
        entries.removeAll { $0.expires <= now }
    }

    mutating func remove(turn: Int) { entries.removeAll { $0.turn == turn } }

    mutating func save(_ text: String, turn: Int, incomplete: Bool = false, at now: ContinuousClock.Instant = .now) {
        expire(at: now)
        remove(turn: turn)
        let index = entries.firstIndex { $0.turn > turn } ?? entries.endIndex
        entries.insert(Entry(turn: turn, text: text, incomplete: incomplete, expires: now + Self.lifetime), at: index)
        // 单篇长稿须完整取回，小段也不能无限挤占内存。
        while entries.count > 1 && (entries.count > 8 || entries.reduce(0, { $0 + $1.text.utf8.count }) > 256 * 1024) {
            entries.removeFirst()
        }
    }
}

struct DictationTarget {
    let pid: pid_t
    private let window: AXUIElement?
    private let responder: AXUIElement?
    private let document: String?
    private let title: String?
    private let frontmostPID: () -> pid_t?
    let activity: () -> UInt64

    static func capture(activity: @escaping () -> UInt64 = { DictationTarget.interaction }, frontmostPID: @escaping () -> pid_t?) -> Self? {
        guard !IsSecureEventInputEnabled(), let pid = frontmostPID(),
              pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        // Chromium 可能在辅助功能客户端首次请求时才创建编辑器节点。
        let focus = elementAttribute(app, kAXFocusedUIElementAttribute)
        guard allowsPaste(in: focus) else { return nil }
        let window = elementAttribute(app, kAXFocusedWindowAttribute)
        return Self(pid: pid, window: window, responder: focus,
                    document: documentID(of: window),
                    title: window.flatMap { attribute($0, kAXTitleAttribute) as? String }, frontmostPID: frontmostPID, activity: activity)
    }

    private func currentApp() -> AXUIElement? {
        guard !IsSecureEventInputEnabled(), frontmostPID() == pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard Self.same(window, Self.elementAttribute(app, kAXFocusedWindowAttribute)),
              Self.documentID(of: window) == document else { return nil }
        return app
    }

    private static func documentID(of window: AXUIElement?) -> String? {
        guard let window, let value = attribute(window, kAXDocumentAttribute) else { return nil }
        return (value as? URL)?.absoluteString ?? value as? String
    }

    private var currentTitle: String? { window.flatMap { Self.attribute($0, kAXTitleAttribute) as? String } }

    private static func same(_ lhs: AXUIElement?, _ rhs: AXUIElement?) -> Bool {
        if let lhs, let rhs { return CFEqual(lhs, rhs) }
        return lhs == nil && rhs == nil
    }

    var acceptsKeyboardInput: Bool {
        guard let app = currentApp() else { return false }
        let current = Self.elementAttribute(app, kAXFocusedUIElementAttribute)
        return Self.same(responder, current) && Self.allowsPaste(in: current)
    }

    var allowsExplicitTyping: Bool {
        guard acceptsKeyboardInput else { return false }
        guard let responder else { return window != nil }
        let role = Self.attribute(responder, kAXRoleAttribute) as? String
        return focusedField() != nil || [kAXWindowRole, kAXGroupRole, "AXWebArea"].contains(role ?? "")
    }

    struct Destination {
        let target: DictationTarget
        fileprivate let field: AXUIElement?
        fileprivate let selection: Position?
        fileprivate let context: Context?
        fileprivate let interaction: UInt64
        fileprivate let capturedAt: ContinuousClock.Instant

        static func capture(activity: @escaping () -> UInt64 = { DictationTarget.interaction },
                            frontmostPID: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }) -> Self? {
            guard let target = DictationTarget.capture(activity: activity, frontmostPID: frontmostPID), target.responder != nil || target.window != nil else { return nil }
            let field = target.focusedField()
            let selection = field.flatMap { DictationTarget.position(in: $0, checkPlaceholder: true) }
            return Self(target: target, field: field, selection: selection,
                        context: field.flatMap { f in selection.map { Context(f, $0) } },
                        interaction: target.activity(), capturedAt: .now)
        }

        var canTypeWithoutReadback: Bool {
            guard interaction == target.activity(), target.currentTitle == target.title,
                  target.allowsExplicitTyping else { return false }
            guard let selection, let field, let context else { return true }
            return (!context.isReadable(at: selection) || !DictationTarget.supportsRangeReadback(field)) && target.hasFocus(field)
                && DictationTarget.position(in: field, checkPlaceholder: selection.emptyParagraph) == selection && Context(field, selection) == context
        }

        func isCurrent(after preceding: Insertion?) -> Bool {
            guard interaction == target.activity(),
                  let field, let selection, let context, target.hasFocus(field),
                  let now = DictationTarget.position(in: field, checkPlaceholder: selection.emptyParagraph) else { return false }
            if now == selection, target.currentTitle == target.title {
                return (now.emptyParagraph || context.isReadable(at: now)) && Context(field, now) == context
            }
            // 排队期间，前一句经核实的写入也会移动光标。
            guard let preceding, preceding.confirmedAt >= capturedAt else { return false }
            return preceding.ends(in: field, at: now)
        }
    }

    // Only activity counters are retained; keyboard contents never leave the target.
    static var interaction: UInt64 {
        [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown].reduce(0) {
            $0 &+ UInt64(CGEventSource.counterForEventType(.hidSystemState, eventType: $1))
        }
    }

    struct Context: Equatable {
        let left: String?
        let right: String?
        let selected: String?

        init(_ field: AXUIElement, _ position: Position) {
            let start = position.location
            let end = start + position.length
            let leftSize = min(24, start)
            let rightSize = min(24, position.count.map { max(0, $0 - end) } ?? 24)
            func sample(_ location: Int, _ length: Int) -> String? {
                guard length > 0 else { return "" }
                return DictationTarget.text(in: field, range: CFRange(location: location, length: length))
            }
            left = sample(start - leftSize, leftSize)
            var length = rightSize
            var next = sample(end, length)
            if next == nil, DictationTarget.supportsRangeReadback(field) {
                while next == nil && length > 1 {
                    length /= 2
                    next = sample(end, length)
                }
                if next == nil, let count = position.count, count <= 16_384,
                   let value = DictationTarget.attribute(field, kAXValueAttribute) as? String, value.utf16.count == count,
                   let prefix = sample(0, end), prefix == value.replacingOccurrences(of: "\n", with: "") { next = "" }
            }
            right = next
            selected = sample(start, min(24, position.length))
        }

        func isReadable(at position: Position) -> Bool {
            left != nil && selected != nil && (right != nil || position.count == nil && position.location + position.length > 0)
        }

        func changed(from earlier: Context) -> Bool {
            [(left, earlier.left), (right, earlier.right), (selected, earlier.selected)].contains { a, b in
                if let a, let b { return a != b }
                return false
            }
        }
    }

    static func supportsRangeReadback(_ field: AXUIElement) -> Bool {
        var attributes: CFArray?
        return AXUIElementCopyParameterizedAttributeNames(field, &attributes) == .success
            && (attributes as? [String])?.contains(kAXStringForRangeParameterizedAttribute) == true
    }

    func focusedField() -> AXUIElement? {
        guard let responder, let app = currentApp(), let current = Self.elementAttribute(app, kAXFocusedUIElementAttribute),
              CFEqual(responder, current), Self.allowsPaste(in: current) else { return nil }
        let role = Self.attribute(current, kAXRoleAttribute) as? String
        if Self.attribute(current, kAXIsEditableAttribute) as? Bool == true ||
            [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role) { return current }
        // 旧版曾尝试替用户选中输入框：
        // Codex 有时把焦点留在页面本身。只接管当前页面唯一可见且明确为空的编辑器。
        // 现在只核对当前响应者及其可编辑祖先，由系统决定粘贴位置。
        guard let parent = Self.elementAttribute(current, kAXEditableAncestorAttribute),
              Self.allowsPaste(in: parent) else { return nil }
        return parent
    }

    static func isWebEditor(_ field: AXUIElement) -> Bool {
        var node: AXUIElement? = field
        for _ in 0..<32 {
            guard let current = node else { return false }
            let role = attribute(current, kAXRoleAttribute) as? String
            if role == "AXWebArea" { return true }
            if role == kAXWindowRole || role == kAXApplicationRole { return false }
            node = elementAttribute(current, kAXParentAttribute)
        }
        return false
    }

    static func canReplaceSelection(in field: AXUIElement) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &writable) == .success && writable.boolValue
    }

    static func replaceSelection(in field: AXUIElement, with text: String) -> AXError {
        AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString)
    }

    static func isMultiline(_ field: AXUIElement) -> Bool {
        attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole
    }

    func hasFocus(_ field: AXUIElement) -> Bool {
        focusedField().map { CFEqual(field, $0) } == true
    }

    private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func allowsPaste(in focus: AXUIElement?) -> Bool {
        guard let focus else { return true }
        guard attribute(focus, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              attribute(focus, kAXEnabledAttribute) as? Bool != false else { return false }
        let role = attribute(focus, kAXRoleAttribute) as? String
        if [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role), attribute(focus, kAXIsEditableAttribute) as? Bool == false { return false }
        return ![kAXButtonRole, kAXCheckBoxRole, kAXMenuRole, kAXMenuItemRole, kAXMenuBarRole, kAXRadioButtonRole, kAXTableRole, kAXOutlineRole, kAXListRole].contains(role)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    struct Position: Equatable {
        let location: Int
        let length: Int
        let count: Int?
        var emptyParagraph = false
    }

    struct Confirmation {
        private var firstMatch: ContinuousClock.Instant?

        mutating func observe(_ matches: Bool, at now: ContinuousClock.Instant) -> Bool {
            guard matches else { firstMatch = nil; return false }
            guard let firstMatch else { firstMatch = now; return false }
            return now - firstMatch >= .milliseconds(220)
        }
    }

    struct Insertion {
        let target: DictationTarget
        let original: String
        let location: Int
        let length: Int
        let after: Position
        let context: Context
        let windowTitle: String?
        let confirmedAt = ContinuousClock.now

        private var range: CFRange { CFRange(location: location, length: length) }

        private func hasOriginal(in field: AXUIElement) -> Bool {
            DictationTarget.matches(original, in: field, range: range, count: after.count)
        }

        private func select(_ range: CFRange, in field: AXUIElement) -> Bool {
            var span = range
            guard let value = AXValueCreate(.cfRange, &span) else { return false }
            return AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) == .success
        }

        var canReplace: Bool {
            guard target.currentTitle == windowTitle, let field = target.focusedField(), DictationTarget.position(in: field) == after else { return false }
            return Context(field, after) == context && hasOriginal(in: field)
        }

        func ends(in field: AXUIElement?, at position: Position?) -> Bool {
            guard target.currentTitle == windowTitle, let field, position == after, target.hasFocus(field) else { return false }
            return Context(field, after) == context && hasOriginal(in: field)
        }

        func restoreCaretIfSelected(in field: AXUIElement) {
            guard target.hasFocus(field),
                  let selection = DictationTarget.position(in: field), selection.count == after.count,
                  selection.location == location, selection.length == range.length, hasOriginal(in: field) else { return }
            _ = select(CFRange(location: after.location, length: after.length), in: field)
        }

        @MainActor func selectOriginal(in field: AXUIElement, while isCurrent: () -> Bool) async -> Bool {
            let span = range
            guard isCurrent(), !Task.isCancelled, target.hasFocus(field), canReplace, select(span, in: field) else { return false }
            // 浏览器在渲染进程应用选区后才更新辅助功能树，此前仍可能读到原光标。
            let deadline = ContinuousClock.now + .milliseconds(400)
            repeat {
                guard isCurrent(), !Task.isCancelled, target.hasFocus(field),
                      let selection = DictationTarget.position(in: field) else { break }
                if selection.location == span.location, selection.length == span.length, hasOriginal(in: field) { return true }
                guard selection == after else { break }
                try? await Task.sleep(for: .milliseconds(15))
            } while ContinuousClock.now < deadline
            restoreCaretIfSelected(in: field)
            return false
        }
    }

    func insertion(of text: String, afterPrefixOfLength prefixLength: Int = 0, from before: Position, in field: AXUIElement) -> Insertion? {
        guard let after = Self.position(in: field), after.length == 0 else { return nil }
        let length = prefixLength + text.utf16.count
        let start = (before.emptyParagraph || before.count == before.length) && after.count == length ? 0 : before.location
        let span = after.location - start - prefixLength
        let units = text.utf16.count
        guard span == units || (text.contains("\n") && span == units - text.utf16.filter({ $0 == 10 }).count) else { return nil }
        // 段间逗号属于两段的边界，重识别替换只选中本次说出的文字。
        let insertion = Insertion(target: self, original: text, location: start + prefixLength, length: span, after: after, context: Context(field, after), windowTitle: currentTitle)
        return insertion.canReplace ? insertion : nil
    }

    private static func showsPlaceholder(_ field: AXUIElement, at position: Position) -> Bool {
        // 网页占位提示也会被计入字符数。只有编辑器明确标记为空时才能整段写入。
        guard position.length == 0, let placeholder = attribute(field, kAXPlaceholderValueAttribute) as? String,
              !placeholder.isEmpty, position.count == placeholder.utf16.count else { return false }
        return attribute(field, kAXValueAttribute) as? String == placeholder
    }

    static func position(in field: AXUIElement, checkPlaceholder: Bool = false) -> Position? {
        var selection = attribute(field, kAXSelectedTextRangeAttribute)
        if selection == nil, let ranges = attribute(field, kAXSelectedTextRangesAttribute) as? [AXValue], ranges.count == 1 {
            selection = ranges[0]
        }
        guard let value = selection, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.location != NSNotFound,
              range.length >= 0, range.length < Int.max - range.location else { return nil }
        let count = (attribute(field, kAXNumberOfCharactersAttribute) as? Int).flatMap {
            $0 >= range.location + range.length && $0 != NSNotFound ? $0 : nil
        }
        var position = Position(location: range.location, length: range.length, count: count)
        if checkPlaceholder, position.count == 1, range.length == 0, range.location == 1 {
            // Chromium 的范围有时忽略占位符，此时字段中最多只有这一个字符。
            position.emptyParagraph = attribute(field, kAXValueAttribute) as? String == "\n"
        }
        if checkPlaceholder, !position.emptyParagraph {
            position.emptyParagraph = showsPlaceholder(field, at: position)
        }
        return position
    }

    private static func parameterized(_ field: AXUIElement, _ name: String, _ parameter: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(field, name as CFString, parameter, &value) == .success ? value : nil
    }

    static func text(in field: AXUIElement, range: CFRange) -> String? {
        var span = range
        guard let value = AXValueCreate(.cfRange, &span) else { return nil }
        return parameterized(field, kAXStringForRangeParameterizedAttribute, value) as? String
    }

    private static func matches(_ expected: String, in field: AXUIElement, range: CFRange, count: Int?) -> Bool {
        guard let raw = text(in: field, range: range) else { return false }
        if raw == expected { return true }
        guard expected.contains("\n"), raw == expected.replacingOccurrences(of: "\n", with: ""),
              let count, count <= 16_384, range.location <= count,
              let value = attribute(field, kAXValueAttribute) as? String, value.utf16.count == count else { return false }
        let prefix = range.location == 0 ? "" : text(in: field, range: CFRange(location: 0, length: range.location))
        guard let prefix else { return false }
        // Chromium 的富文本范围忽略块间换行；同时核对原位置的前缀与含换行的实际值。
        var rest = value.utf16[...]
        for unit in prefix.utf16 where unit != 10 {
            while rest.first == 10 { rest = rest.dropFirst() }
            guard rest.first == unit else { return false }
            rest = rest.dropFirst()
        }
        let leading = expected.utf16.prefix { $0 == 10 }.count
        let available = rest.prefix { $0 == 10 }.count
        return available >= leading && rest.dropFirst(available).starts(with: expected.utf16.dropFirst(leading))
    }

    static func containsInsertedText(_ text: String, in field: AXUIElement, from before: Position, changedDuringInput: Bool, replacedLength: Int? = nil) -> Bool {
        guard let after = position(in: field) else { return false }
        if before.emptyParagraph, showsPlaceholder(field, at: after) { return false }
        let exact = confirms(text, before: before, after: after, changedDuringInput: changedDuringInput, replacedLength: replacedLength) { range in
            let raw = Self.text(in: field, range: range)
            guard raw != text, text.contains("\n") else { return raw }
            let compactLength = text.utf16.count - text.utf16.filter { $0 == 10 }.count
            if matches(text, in: field, range: CFRange(location: range.location, length: compactLength), count: after.count) { return text }
            // Chromium 可能从范围文本中省略段落分隔符；逐行核对可以保留输入框里已有的草稿。
            var offset = range.location
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                if index > 0 {
                    let separator = Self.text(in: field, range: CFRange(location: offset, length: 1))
                    if separator != "\n" {
                        guard separator == "",
                              let a = parameterized(field, kAXLineForIndexParameterizedAttribute, NSNumber(value: offset)) as? Int,
                              let b = parameterized(field, kAXLineForIndexParameterizedAttribute, NSNumber(value: offset + 1)) as? Int,
                              b == a + 1 else { return raw }
                    }
                    offset += 1
                }
                let size = line.utf16.count
                if size > 0, Self.text(in: field, range: CFRange(location: offset, length: size)) != line { return raw }
                offset += size
            }
            return text
        }
        if exact { return true }
        if text.contains(where: { $0.isNewline }), after != before, after.count == text.utf16.count,
           before.emptyParagraph || before.count == before.length {
            return attribute(field, kAXValueAttribute) as? String == text
        }
        return false
    }

    static func confirms(_ text: String, before: Position, after: Position, changedDuringInput: Bool = false, replacedLength: Int? = nil, read: (CFRange) -> String?) -> Bool {
        guard after != before || before.emptyParagraph || changedDuringInput else { return false }
        let length = text.utf16.count
        guard before.location >= 0, before.location <= Int.max - length else { return false }
        // 空的网页段落可能有一个占位换行，第一次输入会把它替换掉。
        // Codex 也会把整段占位提示计入字符数。此时输入后整个字段应当恰好等于听写原文。
        if after.count == length, before.emptyParagraph || before.count == before.length {
            return read(CFRange(location: 0, length: length)) == text
        }
        if let count = before.count, let newCount = after.count {
            let removed = replacedLength ?? before.length
            guard removed >= 0, count >= removed, count - removed <= Int.max - length,
                  newCount == count - removed + length else { return false }
        } else if !changedDuringInput { return false }
        if let count = after.count, before.location + length > count { return false }
        return read(CFRange(location: before.location, length: length)) == text
    }
}
