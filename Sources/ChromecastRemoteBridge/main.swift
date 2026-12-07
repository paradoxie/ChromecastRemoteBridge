import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import CoreBluetooth
import CoreGraphics
import Foundation
import IOKit.hid
import Speech
import SwiftUI

// MARK: - Paths & Logger

enum AppPaths {
    static let dataDir: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".local/share/chromecast-remote-mac", isDirectory: true)
    }()

    static var keymapURL: URL {
        dataDir.appendingPathComponent("keymap.json")
    }

    static var logURL: URL {
        dataDir.appendingPathComponent("bridge.log")
    }

    static var launchAgentURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("com.marzer.chromecast-remote-bridge.plist")
    }

    static func acquireForwardingLock(at file: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ChromecastRemoteBridge/forward.lock")) throws -> FileHandle {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = Darwin.open(file.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EWOULDBLOCK) }
        return handle
    }

    static func hasLoginItem(at url: URL = launchAgentURL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileWriteFileExists) }
        return true
    }

    static func loginExecutable(in bundle: Bundle = .main) throws -> URL {
        let location = bundle.bundleURL.resolvingSymlinksInPath()
        guard location.pathExtension == "app", let executable = bundle.executableURL,
              !location.pathComponents.contains("AppTranslocation"),
              try location.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly != true else {
            throw CocoaError(.fileWriteVolumeReadOnly)
        }
        return executable.resolvingSymlinksInPath()
    }
}

final class BridgeLogger {
    static let shared = BridgeLogger()
    static let maximumBytes = 1_048_576
    private let queue = DispatchQueue(label: "com.marzer.chromecast-remote-bridge.logger")
    private let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private init() {
        try? FileManager.default.createDirectory(at: AppPaths.dataDir, withIntermediateDirectories: true)
    }

    func log(_ message: String) {
        let at = Date()
        queue.async {
            try? FileManager.default.createDirectory(at: AppPaths.dataDir, withIntermediateDirectories: true)
            let line = "[\(self.formatter.string(from: at))] \(message)\n"
            try? Self.append(Data(line.utf8), to: AppPaths.logURL)
        }
    }

    static func append(_ data: Data, to url: URL) throws {
        guard data.count <= maximumBytes else { return }
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard flock(handle.fileDescriptor, LOCK_EX) == 0 else { return }
        if try handle.seekToEnd() > UInt64(maximumBytes - data.count) {
            try handle.truncate(atOffset: 0)
            try handle.seek(toOffset: 0)
        }
        try handle.write(contentsOf: data)
    }
}

// MARK: - Keymap Configuration & Presets

struct KeyMapping: Codable, Equatable {
    var label: String
    let type: String // "key" | "media" | "mode_toggle" | "none"
    let keyCode: UInt16?
    let modifiers: [String]?
    let mediaKey: String?
    let repeatable: Bool?

    var shortcutTitle: String? {
        switch type.lowercased() {
        case "double_modifier": return modifiers?.first.map(KeymapStore.formatDoubleModifier)
        case "key": return keyCode.map { KeymapStore.formatShortcut(keyCode: $0, modifiers: modifiers ?? []) }
        default: return nil
        }
    }
}

struct ActionPreset: Identifiable {
    let id: Int
    let mapping: KeyMapping
    var title: String { mapping.label }

    init(_ id: Int, _ title: String, _ type: String, key: UInt16? = nil, modifiers: [String]? = nil,
         media: String? = nil, repeats: Bool = false) {
        self.id = id
        mapping = KeyMapping(label: title, type: type, keyCode: key, modifiers: modifiers ?? (type == "key" ? [] : nil),
                             mediaKey: media, repeatable: repeats)
    }

    func matches(_ other: KeyMapping) -> Bool {
        guard other.type.lowercased() == mapping.type else { return false }
        switch mapping.type {
        case "key", "double_modifier":
            let normalized = { (names: [String]?) in Set((names ?? []).map { $0.lowercased() }) }
            return (mapping.type != "key" || other.keyCode == mapping.keyCode)
                && normalized(other.modifiers) == normalized(mapping.modifiers)
        case "media": return other.mediaKey?.lowercased() == mapping.mediaKey
        case "mode_toggle", "remote_dictation", "none": return true
        default: return false
        }
    }

    func makeMapping(label: String) -> KeyMapping {
        var result = mapping
        result.label = label
        return result
    }
}

struct RemoteKeySection: Identifiable {
    typealias Key = (code: String, title: String, symbol: String, preset: Int, label: String)
    let id: String
    let title: String
    let keys: [Key]
}

enum KeymapStore {
    static let sections = [
        RemoteKeySection(id: "nav", title: "方向与导航", keys: [
            ("0x0042", "上方向键", "arrow.up", 0, "上方向键"),
            ("0x0043", "下方向键", "arrow.down", 1, "下方向键"),
            ("0x0044", "左方向键", "arrow.left", 2, "左方向键"),
            ("0x0045", "右方向键", "arrow.right", 3, "右方向键"),
            ("0x0041", "确认键 (OK)", "checkmark.circle", 4, "确认 OK"),
            ("0x0224", "返回键", "arrow.uturn.backward", 5, "返回 Back"),
            ("0x0223", "主页键", "house", 6, "主页 Home")
        ]),
        RemoteKeySection(id: "media", title: "音量与媒体", keys: [
            ("0x00E9", "音量加", "speaker.wave.3", 7, "音量 +"),
            ("0x00EA", "音量减", "speaker.wave.1", 8, "音量 -"),
            ("0x00E2", "静音键", "speaker.slash", 9, "静音"),
            ("0x0077", "YouTube 键", "play.rectangle", 10, "YouTube (播放/暂停)"),
            ("0x0078", "Netflix 键", "forward.end", 11, "Netflix (下一曲)")
        ]),
        RemoteKeySection(id: "system", title: "系统与语音", keys: [
            ("0x0189", "信号源键", "computermouse", 17, "信号源 Input 键"),
            ("0x019E", "电源键", "power", 15, "开关机键"),
            ("voice", "语音控制键", "mic.fill", 23, "语音键 (遥控器听写)")
        ])
    ]
    private static let keys = sections.flatMap(\.keys)
    static func keyLabel(for code: String) -> String { keys.first { $0.code == code }?.title ?? code }

    static let presets: [ActionPreset] = [
        .init(0, "上方向键", "key", key: 126, repeats: true),
        .init(1, "下方向键", "key", key: 125, repeats: true),
        .init(2, "左方向键", "key", key: 123, repeats: true),
        .init(3, "右方向键", "key", key: 124, repeats: true),
        .init(4, "回车确认 (Return)", "key", key: 36),
        .init(5, "返回 / 退出 (Esc)", "key", key: 53),
        .init(6, "空格键 (Space)", "key", key: 49),
        .init(7, "调高系统音量", "media", media: "volume_up", repeats: true),
        .init(8, "调低系统音量", "media", media: "volume_down", repeats: true),
        .init(9, "系统静音", "media", media: "mute"),
        .init(10, "播放 / 暂停", "media", media: "play_pause"),
        .init(11, "下一曲", "media", media: "next"),
        .init(12, "上一曲", "media", media: "previous"),
        .init(13, "聚焦搜索 (⌘ Space)", "key", key: 49, modifiers: ["command"]),
        .init(14, "调度中心 (⌃ ↑)", "key", key: 126, modifiers: ["control"]),
        .init(15, "锁定屏幕 (⌃ ⌘ Q)", "key", key: 12, modifiers: ["control", "command"]),
        .init(18, "双击 ⌥ Option（输入法语音）", "double_modifier", modifiers: ["option"]),
        .init(19, "双击 ⌘ Command", "double_modifier", modifiers: ["command"]),
        .init(20, "双击 ⌃ Control", "double_modifier", modifiers: ["control"]),
        .init(21, "双击 ⇧ Shift", "double_modifier", modifiers: ["shift"]),
        .init(22, "双击 fn", "double_modifier", modifiers: ["function"]),
        .init(23, "遥控器麦克风语音输入", "remote_dictation"),
        .init(17, "切换飞鼠模式", "mode_toggle", media: "mouse_mode"),
        .init(16, "不响应此按键", "none")
    ]

    static let defaultMappings: [String: KeyMapping] = {
        let byID = Dictionary(uniqueKeysWithValues: presets.map { ($0.id, $0) })
        return Dictionary(uniqueKeysWithValues: keys.map { ($0.code, byID[$0.preset]!.makeMapping(label: $0.label)) })
    }()

    private(set) static var loadWarning: String?

    static func loadOrCreate() -> [String: KeyMapping] {
        loadWarning = nil
        try? FileManager.default.createDirectory(at: AppPaths.dataDir, withIntermediateDirectories: true)
        let url = AppPaths.keymapURL
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                let decoded = try parse(data)
                let saved = decoded.mappings
                if !decoded.issues.isEmpty {
                    let warning = "按键配置需检查 " + decoded.issues.joined(separator: "、")
                    loadWarning = warning
                    BridgeLogger.shared.log(warning)
                }
                var normalized = defaultMappings.merging(saved) { _, custom in custom }

                // 若 0x0189 仍为旧默认「上一曲」，自动升级为「切换鼠标模式（飞鼠）」
                if let inputMapping = normalized["0x0189"],
                   inputMapping.type == "media",
                   inputMapping.mediaKey == "previous",
                   inputMapping.label.contains("信号源 Input") {
                    normalized["0x0189"] = defaultMappings["0x0189"]
                }

                if decoded.issues.isEmpty, normalized != saved {
                    do { try save(normalized) }
                    catch { loadWarning = "按键配置已载入，升级未保存 · " + error.localizedDescription }
                }
                return normalized
            } catch {
                let warning = "读取按键配置失败 · " + error.localizedDescription
                loadWarning = warning
                BridgeLogger.shared.log(warning)
                return defaultMappings
            }
        }

        do {
            try save(defaultMappings)
            BridgeLogger.shared.log("已生成默认 keymap.json: \(url.path)")
        } catch { loadWarning = "默认按键配置未保存 · " + error.localizedDescription }
        return defaultMappings
    }

    static func save(_ mappings: [String: KeyMapping], at url: URL = AppPaths.keymapURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(mappings).write(to: url, options: .atomic)
    }

    static func saveMapping(_ mapping: KeyMapping, for code: String, at url: URL = AppPaths.keymapURL) throws {
        var raw: [String: Any]
        if FileManager.default.fileExists(atPath: url.path) {
            raw = try dictionary(Data(contentsOf: url))
        } else { raw = try dictionary(JSONEncoder().encode(defaultMappings)) }
        let key = canonical(code)
        for alias in Array(raw.keys) where canonical(alias) == key { raw.removeValue(forKey: alias) }
        raw[key] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(mapping))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: raw, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
    }

    private static func dictionary(_ data: Data) throws -> [String: Any] {
        guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CocoaError(.coderReadCorrupt) }
        return raw
    }

    private static func canonical(_ raw: String) -> String {
        if raw.lowercased().hasPrefix("0x"), let value = UInt16(raw.dropFirst(2), radix: 16) { return String(format: "0x%04X", value) }
        return raw.lowercased()
    }

    static func parse(_ data: Data) throws -> (mappings: [String: KeyMapping], issues: [String]) {
        let raw = try dictionary(data)
        var result: [String: KeyMapping] = [:], issues = Set<String>()
        for spelling in raw.keys.sorted() {
            let key = canonical(spelling)
            guard let entry = raw[spelling] as? [String: Any],
                  let encoded = try? JSONSerialization.data(withJSONObject: entry),
                  let mapping = try? JSONDecoder().decode(KeyMapping.self, from: encoded) else {
                issues.insert(key)
                continue
            }
            if result[key] != nil {
                issues.insert(key)
                if spelling != key { continue }
            }
            result[key] = mapping
        }
        return (result, issues.sorted())
    }

    fileprivate typealias Modifier = (name: String, alias: String?, symbol: String, flag: NSEvent.ModifierFlags,
                                      keyCode: UInt16, deviceBits: UInt64)
    private static let modifiers: [Modifier] = [
        ("function", "fn", "fn", .function, 63, 0), ("control", "ctrl", "⌃", .control, 59, 0x01),
        ("option", "alt", "⌥", .option, 58, 0x20), ("shift", nil, "⇧", .shift, 56, 0x02),
        ("command", "cmd", "⌘", .command, 55, 0x08)
    ]

    fileprivate static func modifier(named input: String) -> Modifier? {
        let name = input.lowercased()
        return modifiers.first { $0.name == name || $0.alias == name }
    }

    fileprivate static func chordFlags(_ names: [String]) -> NSEvent.ModifierFlags {
        names.compactMap(modifier(named:)).reduce(into: NSEvent.ModifierFlags()) { $0.insert($1.flag) }.subtracting(.function)
    }

    static func formatShortcut(keyCode: UInt16, modifiers names: [String]) -> String {
        let present = Set(names.compactMap { modifier(named: $0)?.name })
        let symbols = modifiers.filter { present.contains($0.name) }.map(\.symbol)
        return (symbols + [keyName(for: keyCode)]).joined(separator: " ")
    }

    static func formatDoubleModifier(_ name: String) -> String {
        guard let mod = modifier(named: name) else { return "双击 \(name)" }
        return mod.flag == .function ? "双击 fn" : "双击 \(mod.symbol) \(mod.name.capitalized)"
    }

    static func singleModifierName(from flags: NSEvent.ModifierFlags) -> String? {
        let relevant = flags.intersection([.command, .option, .control, .shift, .function])
        return modifiers.first { $0.flag == relevant }?.name
    }

    static func modifierNames(from flags: NSEvent.ModifierFlags) -> [String] {
        modifiers.filter { $0.flag != .function && flags.contains($0.flag) }.map(\.name)
    }

    static func keyName(for keyCode: UInt16) -> String {
        let map: [UInt16: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
            8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
            16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
            23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
            30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 36: "Return",
            37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",",
            44: "/", 45: "N", 46: "M", 47: ".", 48: "Tab", 49: "Space",
            50: "`", 51: "Delete", 53: "Esc",
            96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9",
            103: "F11", 109: "F10", 111: "F12", 115: "Home", 116: "PageUp",
            117: "FwdDel", 118: "F4", 119: "End", 120: "F2", 121: "PageDown",
            122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑"
        ]
        return map[keyCode] ?? "Key(\(keyCode))"
    }
}

// MARK: - System Event Poster

enum DictationDelivery: Equatable {
    case confirmed, dispatched, unconfirmed
    case interrupted(remaining: String)
    case needsCaret
}

enum SystemEventPoster {
    private static let mediaKeyCodes: [String: Int32] = [
        "volume_up": 0,    // NX_KEYTYPE_SOUND_UP
        "volume_down": 1,  // NX_KEYTYPE_SOUND_DOWN
        "mute": 7,         // NX_KEYTYPE_MUTE
        "play_pause": 16,  // NX_KEYTYPE_PLAY
        "next": 17,        // NX_KEYTYPE_NEXT
        "previous": 18     // NX_KEYTYPE_PREVIOUS
    ]

    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted() && CGPreflightPostEventAccess()
    }

    @discardableResult static func perform(_ mapping: KeyMapping) -> Bool {
        switch mapping.type.lowercased() {
        case "key":
            guard let keyCode = mapping.keyCode else { return false }
            postKey(keyCode: keyCode, modifierNames: mapping.modifiers ?? [])
        case "double_modifier":
            guard let modName = mapping.modifiers?.first, KeymapStore.modifier(named: modName) != nil else { return false }
            postDoubleModifier(modName)
        case "media":
            guard let mediaName = mapping.mediaKey?.lowercased(),
                  let keyType = mediaKeyCodes[mediaName] else { return false }
            postMediaKey(keyType)
        default: return false
        }
        return true
    }

    static func postMuteTest() {
        postMediaKey(7)
    }

    @MainActor static func pasteText(_ text: String, to destination: DictationTarget.Destination? = nil,
                                     replacing insertion: DictationTarget.Insertion? = nil,
                                     after previous: DictationTarget.Insertion? = nil, joinClauses: Bool = false,
                                     onConfirmed: ((DictationTarget.Insertion) -> Void)? = nil,
                                     while isCurrent: () -> Bool) async -> DictationDelivery {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, isCurrent(), !Task.isCancelled,
              isAccessibilityTrusted(), !IsSecureEventInputEnabled() else { return .unconfirmed }

        guard let target = insertion?.target ?? destination?.target else { return .unconfirmed }
        if insertion == nil, destination?.isCurrent(after: previous) != true {
            return target.allowsExplicitTyping ? .needsCaret : .unconfirmed
        }
        guard let field = target.focusedField(),
              var before = DictationTarget.position(in: field, checkPlaceholder: insertion == nil) else { return .unconfirmed }
        if let insertion, !insertion.canReplace { return .unconfirmed }
        var separator = ""
        if joinClauses, insertion == nil, let previous, previous.ends(in: field, at: before) {
            separator = DictationPunctuation.separator(after: previous.original, before: text)
        }
        let input = separator + text
        // 旧版借助下面的快捷键输入，恢复剪贴板时可能覆盖其他应用刚复制的内容。
        // Cmd + V
        // 保密或尚未兑现的剪贴板内容必须原样保留。
        let atomic = !DictationTarget.isWebEditor(field) && DictationTarget.canReplaceSelection(in: field)
        let canType = input.allSatisfy { $0.utf16.count <= unicodeEventLimit } && input.unicodeScalars.allSatisfy {
            $0.properties.generalCategory != .control || ($0 == "\n" && DictationTarget.isMultiline(field))
        }
        guard atomic || (canType && DictationTarget.supportsRangeReadback(field)) else {
            return insertion == nil && canType && target.allowsExplicitTyping ? .needsCaret : .unconfirmed
        }
        var selectedOriginal = false, dispatched = false
        defer {
            if selectedOriginal, !dispatched { insertion?.restoreCaretIfSelected(in: field) }
        }
        if let insertion {
            guard await insertion.selectOriginal(in: field, while: isCurrent) else { return .unconfirmed }
            selectedOriginal = true
            guard let selection = DictationTarget.position(in: field), selection.location == insertion.location,
                  selection.length == insertion.length else { return .unconfirmed }
            before = selection
        }
        let activity = target.activity()
        func stillFocused() -> Bool {
            isCurrent() && !Task.isCancelled && target.activity() == activity && target.hasFocus(field)
        }
        guard stillFocused(), insertion != nil || destination?.isCurrent(after: previous) == true,
              let selection = DictationTarget.position(in: field),
              selection.location == before.location, selection.length == before.length, selection.count == before.count else { return .unconfirmed }

        let prior = DictationTarget.Context(field, before)
        func contentChanged() -> Bool {
            guard before.count == nil else { return false }
            guard let now = DictationTarget.position(in: field) else { return false }
            let originalRange = DictationTarget.Position(location: before.location, length: before.length, count: now.count)
            return DictationTarget.Context(field, originalRange).changed(from: prior)
        }
        // 通过真实编辑事件提交整段文字。直接设置 AXValue 可能只更新画面，遗漏网页的 input 事件。
        if atomic {
            guard stillFocused() else { return .unconfirmed }
            let status = DictationTarget.replaceSelection(in: field, with: input)
            guard status == .success || status == .cannotComplete else { return .unconfirmed }
            dispatched = true
        } else {
            var index = input.startIndex, batchBefore = before
            var batchContext = prior
            var replaced = insertion?.original.utf16.count
            while index != input.endIndex {
                let batchStart = index
                let end = unicodeBatchEnd(in: input, from: index)
                let chunk = String(input[index..<end])
                guard stillFocused(), let live = DictationTarget.position(in: field), live.location == batchBefore.location,
                      live.length == batchBefore.length, live.count == batchBefore.count,
                      DictationTarget.Context(field, live) == batchContext else { return .interrupted(remaining: String(input[index...])) }
                guard let events = unicodeEvents(forText: chunk == "\n" ? "\r" : chunk) else { return .unconfirmed }
                dispatched = true
                for event in events { event.postToPid(target.pid) }
                index = end
                if index < input.endIndex {
                    let deadline = ContinuousClock.now + .milliseconds(500)
                    var progressed = false
                    repeat {
                        guard stillFocused(), let caret = DictationTarget.position(in: field) else { break }
                        if caret.length == 0,
                           DictationTarget.containsInsertedText(chunk, in: field, from: batchBefore, changedDuringInput: contentChanged(), replacedLength: replaced),
                           let receipt = target.insertion(of: chunk, from: batchBefore, in: field) {
                            batchBefore = receipt.after
                            batchContext = receipt.context
                            replaced = nil
                            progressed = true
                            break
                        }
                        if caret.length != 0, caret != batchBefore { break }
                        try? await Task.sleep(for: .milliseconds(8))
                    } while ContinuousClock.now < deadline
                    if !progressed {
                        let applied = target.hasFocus(field) && DictationTarget.containsInsertedText(
                            chunk, in: field, from: batchBefore, changedDuringInput: contentChanged(), replacedLength: replaced)
                        return .interrupted(remaining: String(input[(applied ? index : batchStart)...]))
                    }
                }
            }
        }

        let deadline = ContinuousClock.now + .seconds(2)
        var confirmation = DictationTarget.Confirmation()
        repeat {
            guard stillFocused() else { return .unconfirmed }
            let matches = DictationTarget.containsInsertedText(input, in: field, from: before, changedDuringInput: contentChanged(), replacedLength: insertion?.original.utf16.count)
            if confirmation.observe(matches, at: .now) {
                if let receipt = target.insertion(of: text, afterPrefixOfLength: separator.utf16.count, from: before, in: field) { onConfirmed?(receipt) }
                return .confirmed
            }
            try? await Task.sleep(for: .milliseconds(35))
        } while ContinuousClock.now < deadline
        return .unconfirmed
    }

    @MainActor static func typeAtChosenCaret(_ text: String, to destination: DictationTarget.Destination?,
                                             while isCurrent: () -> Bool) async -> DictationDelivery {
        guard let destination, isCurrent(), !Task.isCancelled, isAccessibilityTrusted(), destination.target.allowsExplicitTyping else { return .unconfirmed }
        if destination.isCurrent(after: nil) {
            let result = await pasteText(text, to: destination, while: isCurrent)
            if result != .needsCaret { return result }
        }
        guard destination.canTypeWithoutReadback, text.allSatisfy({ $0.utf16.count <= unicodeEventLimit }),
              text.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control && !CharacterSet.newlines.contains($0) }) else { return .unconfirmed }
        let activity = destination.target.activity()
        var i = text.startIndex
        while i < text.endIndex {
            guard isCurrent(), !Task.isCancelled, destination.target.allowsExplicitTyping,
                  activity == destination.target.activity() else { return .interrupted(remaining: String(text[i...])) }
            let end = unicodeBatchEnd(in: text, from: i)
            guard let events = unicodeEvents(forText: String(text[i..<end])) else { return .unconfirmed }
            for event in events { event.postToPid(destination.target.pid) }
            i = end
            if i < text.endIndex { try? await Task.sleep(for: .milliseconds(12)) }
        }
        return .dispatched
    }

    private static let unicodeEventLimit = 20

    static func unicodeEvents(for character: Character) -> [CGEvent]? {
        unicodeEvents(forText: String(character))
    }

    private static func unicodeBatchEnd(in text: String, from start: String.Index) -> String.Index {
        if text[start] == "\n" { return text.index(after: start) }
        var end = start, units = 0
        while end < text.endIndex, text[end] != "\n" {
            let next = units + text[end].utf16.count
            if next > unicodeEventLimit { break }
            units = next
            text.formIndex(after: &end)
        }
        return end
    }

    private static func unicodeEvents(forText text: String) -> [CGEvent]? {
        let units = Array(text.utf16)
        guard !units.isEmpty, units.count <= unicodeEventLimit,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return nil }
        units.withUnsafeBufferPointer { buffer in
            for event in [down, up] {
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress!)
            }
        }
        return [down, up]
    }

    private static func postKey(keyCode: UInt16, modifierNames: [String]) {
        let flags = CGEventFlags(rawValue: UInt64(KeymapStore.chordFlags(modifierNames).rawValue))
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private static func postDoubleModifier(_ modifierName: String) {
        guard let spec = KeymapStore.modifier(named: modifierName) else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        func send(down: Bool) {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: spec.keyCode, keyDown: down) else { return }
            event.type = .flagsChanged
            event.flags = CGEventFlags(rawValue: down ? UInt64(spec.flag.rawValue) | spec.deviceBits | 0x100 : 0x100)
            event.post(tap: .cghidEventTap)
        }
        func sendTap(at delay: TimeInterval) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                send(down: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { send(down: false) }
            }
        }

        sendTap(at: 0)
        sendTap(at: 0.14)
    }

    private static func postMediaKey(_ keyType: Int32) {
        postSystemDefinedMediaEvent(keyType: keyType, isDown: true)
        postSystemDefinedMediaEvent(keyType: keyType, isDown: false)
    }

    private static func postSystemDefinedMediaEvent(keyType: Int32, isDown: Bool) {
        let stateFlag: Int32 = isDown ? 0xA : 0xB
        let data1 = Int((keyType << 16) | (stateFlag << 8))
        guard let event = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,
            data1: data1,
            data2: -1
        )?.cgEvent else {
            return
        }
        event.post(tap: .cghidEventTap)
    }
}

// MARK: - Mouse Mode Controller (60fps Smooth Cursor & Clicks)

final class MouseModeController {
    private var initialDelayTimer: Timer?
    private var moveTimer: Timer?
    private var directionX: CGFloat = 0
    private var directionY: CGFloat = 0
    private var moveStartedAt: Date = Date()
    private var virtualPosition: CGPoint?

    typealias Action = (label: String, perform: () -> Void)

    func action(for usage: UInt16) -> Action? {
        switch usage {
        case 0x0042: return ("光标上移", { self.startMoving(dx: 0, dy: -1) })
        case 0x0043: return ("光标下移", { self.startMoving(dx: 0, dy: 1) })
        case 0x0044: return ("光标左移", { self.startMoving(dx: -1, dy: 0) })
        case 0x0045: return ("光标右移", { self.startMoving(dx: 1, dy: 0) })
        case 0x0041: return ("鼠标左键点击", postLeftClick)
        case 0x0224: return ("鼠标右键点击", postRightClick)
        default: return nil
        }
    }

    func startMoving(dx: CGFloat, dy: CGFloat) {
        stopMoving()
        directionX = dx
        directionY = dy
        moveStartedAt = Date()
        virtualPosition = CGEvent(source: nil)?.location ?? CGPoint(x: 400, y: 400)

        // 短按立即微移 16pt，方便精确点按图标/按钮
        moveCursor(deltaX: dx * 16.0, deltaY: dy * 16.0)

        initialDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.moveStartedAt = Date()
            self.moveTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                guard let self else { return }
                let elapsed = min(max(Date().timeIntervalSince(self.moveStartedAt), 0), 0.5)
                let progress = elapsed / 0.5
                let speedPerFrame = 6.0 + (20.0 - 6.0) * CGFloat(progress)
                self.moveCursor(deltaX: self.directionX * speedPerFrame, deltaY: self.directionY * speedPerFrame)
            }
        }

    }

    func stopMoving() {
        initialDelayTimer?.invalidate()
        initialDelayTimer = nil
        moveTimer?.invalidate()
        moveTimer = nil
        directionX = 0
        directionY = 0
    }

    func postLeftClick() {
        postClick(button: .left, downType: .leftMouseDown, upType: .leftMouseUp)
    }

    func postRightClick() {
        postClick(button: .right, downType: .rightMouseDown, upType: .rightMouseUp)
    }

    private func moveCursor(deltaX: CGFloat, deltaY: CGFloat) {
        let base = virtualPosition ?? CGEvent(source: nil)?.location ?? CGPoint(x: 400, y: 400)
        let candidate = CGPoint(x: base.x + deltaX, y: base.y + deltaY)
        let target = clampedToActiveDisplays(candidate, current: base)
        virtualPosition = target

        let stepDeltaX = Int64((target.x - base.x).rounded())
        let stepDeltaY = Int64((target.y - base.y).rounded())

        if let moveEvent = CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: target,
            mouseButton: .left
        ) {
            moveEvent.setIntegerValueField(.mouseEventDeltaX, value: stepDeltaX)
            moveEvent.setIntegerValueField(.mouseEventDeltaY, value: stepDeltaY)
            moveEvent.post(tap: .cghidEventTap)
        }
    }

    private func postClick(button: CGMouseButton, downType: CGEventType, upType: CGEventType) {
        let current = CGEvent(source: nil)?.location ?? virtualPosition ?? CGPoint(x: 400, y: 400)
        if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: current, mouseButton: button),
           let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: current, mouseButton: button) {
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    private func clampedToActiveDisplays(_ candidate: CGPoint, current: CGPoint) -> CGPoint {
        var displayCount: UInt32 = 0
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &displayIDs, &displayCount) == .success, displayCount > 0 else {
            return candidate
        }

        let boundsList = (0..<Int(displayCount)).map { CGDisplayBounds(displayIDs[$0]) }
        if boundsList.contains(where: { $0.contains(candidate) }) {
            return candidate
        }

        let fallbackBounds = boundsList.first(where: { $0.contains(current) }) ?? boundsList[0]
        let clampedX = min(max(candidate.x, fallbackBounds.minX), max(fallbackBounds.minX, fallbackBounds.maxX - 1))
        let clampedY = min(max(candidate.y, fallbackBounds.minY), max(fallbackBounds.minY, fallbackBounds.maxY - 1))
        return CGPoint(x: clampedX, y: clampedY)
    }
}

// MARK: - Voice Recognition Floating Overlay (RemoteHub Style)

enum RemoteVoiceOverlayState: Equatable {
    case hidden
    case preparing
    case recording
    case finalizing
    case writing
    case completed(String)
    case failed(String)
    case modelOffer(message: String, model: QwenModel, recoveredTurn: Int?, containsPreview: Bool)
    case recoverable(turn: Int, reason: DictationRecovery.Reason)
    case retrying
    case review(original: String, candidate: String, canReplace: Bool, note: String?)
    case notice(String)

    var recoveryTurn: Int? {
        switch self {
        case .recoverable(let turn, _), .modelOffer(_, _, let turn?, _): turn
        default: nil
        }
    }

    var progressLabel: String? {
        switch self {
        case .preparing: "准备听写"
        case .finalizing: "正在识别"
        case .writing: "正在输入"
        default: nil
        }
    }
}

final class RemoteVoiceOverlayModel: ObservableObject {
    @Published var state: RemoteVoiceOverlayState = .hidden
    @Published var transcript: String = ""
    @Published var stablePrefix = ""
    @Published var levels = DictationLevelMeter().levels
    @Published var canRetry = false
    var showsPreview: Bool {
        switch state {
        case .recording, .finalizing, .writing: !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: false
        }
    }
    var onFinishAndPaste: (() -> Void)?
    var onCancel: (() -> Void)?
    var onCopy: ((Int) -> Void)?
    var onChooseCaret: ((Int) -> Void)?
    var onRetry: (() -> Void)?
    var onModelDownload: (@MainActor (QwenModel) -> Void)?
    var onKeep: (() -> Void)?
    var onCopyCandidate: (() -> Void)?
    var onReplace: (() -> Void)?
}

private enum RemoteVoiceOverlayLayout {
    static let compactScale: CGFloat = 0.5
    static let compactInset: CGFloat = 7
    static let controlsWidth: CGFloat = 54 + 70 * 2 + 8 * 2
    static let messageWidth: CGFloat = 342
    static let previewWidth: CGFloat = 596
}

final class RemoteVoiceOverlayController {
    let model = RemoteVoiceOverlayModel()
    private let modelStore: @MainActor (QwenModel) -> QwenModelStore
    private let visibleFrame: () -> NSRect?
    private var panel: RemoteVoiceFloatingPanel?
    private var hideWorkItem: DispatchWorkItem?
    private var meter = DictationLevelMeter()
    private var contentSize = NSSize.zero

    init(modelStore: @escaping @MainActor (QwenModel) -> QwenModelStore = QwenModelStore.store(for:),
         visibleFrame: @escaping () -> NSRect? = { (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame }) {
        self.modelStore = modelStore
        self.visibleFrame = visibleFrame
    }

    func present(_ state: RemoteVoiceOverlayState) {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        model.state = state
        presentPanel()
        let seconds: TimeInterval
        switch state {
        case .completed: seconds = model.canRetry ? 4.5 : 1.35
        case .failed: seconds = 5
        case .recoverable: seconds = 7
        case .notice: seconds = 3
        default: return
        }
        let item = DispatchWorkItem { [weak self] in self?.hideImmediately() }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func showPreparing() {
        model.transcript = ""
        model.stablePrefix = ""
        model.canRetry = false
        present(.preparing)
    }

    func showRecording(transcript: String = "") {
        model.transcript = transcript
        model.stablePrefix = ""
        meter = DictationLevelMeter()
        model.levels = meter.levels
        present(.recording)
    }

    func updateLevels(_ samples: [Float]) {
        if model.state == .recording, meter.append(samples) { model.levels = meter.levels }
    }

    func updateTranscript(_ text: String, stablePrefix: String) {
        guard model.state == .recording else { return }
        model.transcript = text
        model.stablePrefix = stablePrefix
        presentPanel()
    }

    func showFinalizing() {
        present(.finalizing)
    }

    func showWriting(_ text: String) {
        model.transcript = text
        model.stablePrefix = text
        present(.writing)
    }

    func showCompleted(_ text: String, canRetry: Bool = false) {
        model.transcript = text
        model.canRetry = canRetry
        present(.completed(text))
    }

    func showRecovery(turn: Int, reason: DictationRecovery.Reason, canRetry: Bool = false) {
        model.canRetry = canRetry
        present(.recoverable(turn: turn, reason: reason))
    }

    func showSpeechFailure(_ message: String, hint: SpeechFailureHint, recoveredTurn: Int? = nil,
                           containsPreview: Bool = false, hasRuntime: Bool = QwenModelStore.hasRuntime) {
        let choice = hint != .none && hasRuntime ? MainActor.assumeIsolated {
            QwenModelStore.suggestedDownload(preferred: .preferred, store: modelStore)
        } : nil
        if let choice {
            present(.modelOffer(message: message, model: choice, recoveredTurn: recoveredTurn, containsPreview: containsPreview))
        } else if let recoveredTurn {
            showRecovery(turn: recoveredTurn, reason: containsPreview ? .preview : .incomplete)
        } else {
            present(.failed(message))
        }
    }

    func dismissUnconfirmed() {
        if case .recoverable = model.state { hideImmediately() }
        if case .modelOffer(let message, let choice, _?, _) = model.state {
            present(.modelOffer(message: message, model: choice, recoveredTurn: nil, containsPreview: false))
        }
    }

    func hideImmediately() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        model.state = .hidden
        model.transcript = ""
        model.stablePrefix = ""
        model.canRetry = false
        panel?.resignKey()
        panel?.orderOut(nil)
    }

    private func presentPanel() {
        let panel = self.panel ?? makePanel()
        let preview = model.showsPreview
        let designWidth: CGFloat
        var designHeight: CGFloat = preview ? 252 : 96
        var scale = RemoteVoiceOverlayLayout.compactScale
        switch model.state {
        case .preparing, .recording, .finalizing, .writing: designWidth = preview ? 656 : 266
        case .recoverable: designWidth = model.canRetry ? 560 : 448
        case .completed: designWidth = model.canRetry ? 440 : 356
        case .retrying, .notice: designWidth = 486
        case .failed:
            designWidth = 486
            designHeight = 132
        case .modelOffer:
            designWidth = 326
            designHeight = 156
            scale = 1
        case .review:
            designWidth = 420
            designHeight = 220
            scale = 1
        default: designWidth = 356
        }
        let size = NSSize(
            width: designWidth * scale + RemoteVoiceOverlayLayout.compactInset * 2,
            height: designHeight * scale + RemoteVoiceOverlayLayout.compactInset * 2
        )
        switch model.state {
        case .recording, .recoverable, .modelOffer, .review, .retrying: panel.ignoresMouseEvents = false
        case .completed: panel.ignoresMouseEvents = !model.canRetry
        default: panel.ignoresMouseEvents = true
        }
        let resized = size != contentSize
        if resized {
            contentSize = size
            let content = AnyView(
                RemoteVoiceOverlayView(model: model, modelStore: modelStore)
                    .frame(
                        width: designWidth,
                        height: designHeight
                    )
                    .scaleEffect(scale)
                    .frame(
                        width: designWidth * scale,
                        height: designHeight * scale
                    )
                    .padding(RemoteVoiceOverlayLayout.compactInset)
                    .frame(width: size.width, height: size.height)
            )
            panel.contentView = NSHostingView(rootView: content)
        }

        if let visibleFrame = visibleFrame() {
            let frame = NSRect(x: (visibleFrame.midX - size.width / 2).rounded(),
                               y: (visibleFrame.minY + 24 - RemoteVoiceOverlayLayout.compactInset).rounded(),
                               width: size.width, height: size.height)
            if panel.frame != frame { panel.setFrame(frame, display: true) }
        }
        panel.orderFrontRegardless()
    }

    private func makePanel() -> RemoteVoiceFloatingPanel {
        let panel = RemoteVoiceFloatingPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isRestorable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .transient, .ignoresCycle]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        self.panel = panel
        return panel
    }
}

private final class RemoteVoiceFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct RemoteVoiceOverlayView: View {
    @ObservedObject var model: RemoteVoiceOverlayModel
    let modelStore: @MainActor (QwenModel) -> QwenModelStore
    @State private var isCapsuleHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isAnimating: Bool {
        switch model.state {
        case .recording, .finalizing: return true
        default: return false
        }
    }

    var body: some View {
        Group {
            switch model.state {
            case .hidden:
                EmptyView()
            case .completed:
                RemoteVoiceSurface(tone: .accent) {
                    HStack(spacing: 18) {
                        Label(model.canRetry ? "已输入" : "已输入 · 遥控器语音", systemImage: "checkmark")
                        if model.canRetry { retryButton }
                    }.font(.system(size: 24, weight: .semibold)).foregroundStyle(.white)
                }
            case .modelOffer(let message, let choice, let turn, let containsPreview):
                RemoteVoiceSurface(form: .preview) {
                    DictationModelOfferView(message: message, model: choice, store: modelStore(choice),
                                            containsPreview: containsPreview,
                                            download: { model.onModelDownload?(choice) },
                                            copyPartial: turn.map { id in { model.onCopy?(id) } },
                                            dismiss: { model.onKeep?() })
                }
            case .failed(let message):
                RemoteVoiceSurface {
                    Text(message)
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(Color.red)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: RemoteVoiceOverlayLayout.messageWidth)
                }
            case .recoverable(let turn, let reason):
                RemoteVoiceSurface {
                    HStack(spacing: 16) {
                        Text(reason.rawValue)
                        if reason == .chooseCaret {
                            Button("在此输入") { model.onChooseCaret?(turn) }
                                .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                        }
                        Button(reason == .preview ? "复制预览" : reason == .incomplete ? "复制已识别部分" : "复制听写") { model.onCopy?(turn) }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accentColor)
                            .accessibilityLabel(reason == .incomplete ? "复制已识别部分" : "复制这次听写")
                        if model.canRetry { retryButton }
                    }
                    .font(.system(size: 24, weight: .semibold))
                }
            case .retrying:
                RemoteVoiceSurface {
                    HStack(spacing: 18) {
                        Text("正在用常用词重识别")
                        Button("取消") { model.onKeep?() }.buttonStyle(.plain)
                    }.font(.system(size: 24, weight: .medium))
                }
            case .notice(let message):
                RemoteVoiceSurface { Text(message).font(.system(size: 24, weight: .medium)) }
            case .review(let original, let candidate, let canReplace, let note):
                DictationReviewView(original: original, candidate: candidate, canReplace: canReplace, note: note,
                                    keep: { model.onKeep?() }, copy: { model.onCopyCandidate?() }, replace: { model.onReplace?() })
            default:
                VStack(spacing: 8) {
                    if model.showsPreview {
                        transcriptPreview
                    }
                    unifiedCapsule
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private var retryButton: some View {
        Button("常用词重识别") { model.onRetry?() }.buttonStyle(.plain).underline()
    }

    private var transcriptPreview: some View {
        let tail = model.transcript.suffix(66)
        let stableCount = max(0, model.stablePrefix.count - (model.transcript.count - tail.count))
        let stable = Text(String(tail.prefix(stableCount))).foregroundColor(.primary)
        let tentative = Text(String(tail.dropFirst(stableCount))).foregroundColor(.secondary)
        return RemoteVoiceSurface(form: .preview) {
            Text("\(stable)\(tentative)")
                .font(.system(size: 26, weight: .medium))
                .multilineTextAlignment(.leading)
                .lineLimit(3)
                .truncationMode(.head)
                .accessibilityLabel(model.transcript)
                .frame(width: RemoteVoiceOverlayLayout.previewWidth, alignment: .leading)
                .padding(.vertical, 4)
        }
    }

    private var unifiedCapsule: some View {
        RemoteVoiceSurface {
            Group {
                if model.state == .recording && isCapsuleHovered {
                    HStack(spacing: 20) {
                        Text("正在听")
                        Button("取消") { model.onCancel?() }
                        Button("完成") { model.onFinishAndPaste?() }
                            .foregroundStyle(Color.accentColor)
                    }
                    .font(.system(size: 24, weight: .semibold))
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                } else if let label = model.state.progressLabel {
                    HStack(spacing: 14) {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text(label).font(.system(size: 24, weight: .medium))
                    }
                } else {
                    recordingIndicators
                }
            }
            .frame(
                width: RemoteVoiceOverlayLayout.controlsWidth,
                height: 54
            )
        }
        .onHover { isCapsuleHovered = $0 }
    }

    private var recordingIndicators: some View {
        HStack(spacing: 8) {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isAnimating || reduceMotion)) { context in
                let phase = isAnimating && !reduceMotion
                    ? context.date.timeIntervalSinceReferenceDate * .pi * 2 / 1.4 : 0
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Color.accentColor, Color.accentColor.opacity(0.78)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Image(systemName: model.state == .finalizing ? "hourglass" : "mic.fill")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.white)
                }
                .frame(width: 52, height: 52)
                .scaleEffect(1 + sin(phase) * 0.035)
            }
            .frame(width: 54, height: 54)
            Text("正在听").font(.system(size: 24, weight: .semibold)).fixedSize()
            RemoteVoiceWaveformDecoration(levels: model.levels)
                .frame(width: 60, height: 44)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在聆听，遥控器返回键取消")
    }
}

private struct RemoteVoiceSurface<Content: View>: View {
    enum Tone { case standard, accent }
    enum Form { case capsule, preview }
    var tone: Tone = .standard
    var form: Form = .capsule
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(16)
            .padding(.bottom, form == .preview ? 12 : 0)
            .background {
                shape
                    .fill(
                        tone == .accent
                            ? AnyShapeStyle(LinearGradient(colors: [Color.accentColor, Color.accentColor.opacity(0.85)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            : AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                    )
                    .overlay {
                        if tone == .standard {
                            shape.fill(Color.accentColor.opacity(0.06))
                        }
                    }
            }
            .overlay {
                shape.stroke(Color.accentColor.opacity(0.24), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.18), radius: 18, x: 0, y: 8)
    }

    private var shape: RemoteVoiceSurfaceShape {
        RemoteVoiceSurfaceShape(isPreview: form == .preview)
    }
}

private struct RemoteVoiceSurfaceShape: Shape {
    let isPreview: Bool
    func path(in rect: CGRect) -> Path {
        guard isPreview else { return Capsule().path(in: rect) }
        let pointerHeight: CGFloat = 12
        let bottom = rect.maxY - pointerHeight
        let radius = min(16, rect.width / 2, (bottom - rect.minY) / 2)
        let halfPointer = min(12, max(0, rect.width / 2 - radius))
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + radius, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + radius),
                          control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: bottom - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: bottom),
                          control: CGPoint(x: rect.maxX, y: bottom))
        path.addLine(to: CGPoint(x: rect.midX + halfPointer, y: bottom))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX - halfPointer, y: bottom))
        path.addLine(to: CGPoint(x: rect.minX + radius, y: bottom))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: bottom - radius),
                          control: CGPoint(x: rect.minX, y: bottom))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addQuadCurve(to: CGPoint(x: rect.minX + radius, y: rect.minY),
                          control: CGPoint(x: rect.minX, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

private struct RemoteVoiceWaveformDecoration: View {
    let levels: [Float]

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let middle = size.height / 2
            let step = size.width / CGFloat(levels.count)

            Path { path in
                for (index, level) in levels.enumerated() {
                    let x = (CGFloat(index) + 0.5) * step
                    let halfHeight = 2 + CGFloat(level) * (middle - 3)
                    path.move(to: CGPoint(x: x, y: middle - halfHeight))
                    path.addLine(to: CGPoint(x: x, y: middle + halfHeight))
                }
            }
            .stroke(
                LinearGradient(
                    stops: [
                        .init(color: Color.accentColor.opacity(0.60), location: 0),
                        .init(color: Color.accentColor, location: 0.24),
                        .init(color: Color.accentColor, location: 0.50),
                        .init(color: Color.accentColor, location: 0.76),
                        .init(color: Color.accentColor.opacity(0.60), location: 1)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                style: StrokeStyle(lineWidth: 3, lineCap: .round)
            )
        }
        .mask {
            LinearGradient(
                colors: [.clear, .white, .white, .clear],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Mode Switch HUD Overlay

final class ModeHUDPanel {
    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")
    private var hideWorkItem: DispatchWorkItem?

    func show(message: String) {
        ensurePanel()
        guard let panel else { return }

        label.stringValue = message
        label.sizeToFit()
        let width = max(240, min(520, label.frame.width + 36))
        let height: CGFloat = 44

        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let originX = screenFrame.midX - width / 2.0
        let originY = screenFrame.minY + 72.0

        panel.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
        if let container = panel.contentView {
            label.frame = NSRect(x: 18, y: (height - label.frame.height) / 2.0, width: width - 36, height: label.frame.height)
            container.layer?.cornerRadius = height / 2.0
        }

        panel.alphaValue = 1.0
        panel.orderFrontRegardless()

        hideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                self?.panel?.animator().alphaValue = 0
            }, completionHandler: {
                self?.panel?.orderOut(nil)
            })
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    private func ensurePanel() {
        if panel != nil { return }

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]

        let container = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 320, height: 44))
        container.material = .hudWindow
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = 22
        container.layer?.masksToBounds = true
        container.autoresizingMask = [.width, .height]

        label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        container.addSubview(label)

        p.contentView = container
        panel = p
    }
}

// MARK: - Log Stream Monitor

enum ChromecastRemote {
    static let vendorID = 0x18D1
    static let productID = 0x9450
    static let hidMatches: [[String: Any]] = [kIOHIDTransportBluetoothValue, kIOHIDTransportBluetoothLowEnergyValue].map {
        [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID, kIOHIDTransportKey: $0]
    }

    static func matchesPnP(_ data: Data) -> Bool {
        let bytes = Array(data)
        guard bytes.count == 7, bytes[0] == 1 || bytes[0] == 2 else { return false }
        let vendor = Int(bytes[1]) | Int(bytes[2]) << 8
        let product = Int(bytes[3]) | Int(bytes[4]) << 8
        return vendor == vendorID && product == productID
    }

    static func matchesName(_ name: String?) -> Bool {
        guard let name else { return false }
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["chromecast remote", "chromecast voice remote", "chromecast with google tv remote"].contains(normalized)
    }

    static func keyMatchesMicrophone(source: String?, microphone: UUID?, paired: [String: UUID],
                                     keyCount: Int, voiceCount: Int) -> Bool {
        if let source, let linked = paired[source] { return linked == microphone }
        guard keyCount > 1 || voiceCount > 1 else { return true }
        guard let source, let microphone else { return false }
        return UUID(uuidString: source) == microphone
    }

    static func nextCandidate(_ live: [(id: UUID, name: String?)], excluding skipped: Set<UUID>) -> UUID? {
        live.filter { !skipped.contains($0.id) }.min {
            let lhs = matchesName($0.name), rhs = matchesName($1.name)
            return lhs == rhs ? $0.id.uuidString < $1.id.uuidString : lhs
        }?.id
    }
}

enum RemoteKeyState {
    case disconnected, ready, needsPermission, unavailable
}

final class RemoteKeyMonitor {
    private var manager: IOHIDManager?
    private var devices: [UInt: IOReturn] = [:]
    private var identities: [UInt: String] = [:]
    var sourceIdentity: String? { owner.flatMap { identities[$0] } }
    var readyIdentities: Set<String> { Set(devices.compactMap { $0.value == kIOReturnSuccess ? identities[$0.key] : nil }) }
    private var owner: UInt?
    private var managerDenied = false
    private var lastAccessGranted = false
    private var activeUsage: UInt16?
    private var repeatTimers: [Timer] = []
    private var releaseDeadline: Timer?
    private var lastHIDActivity: ContinuousClock.Instant?

    var onUsageReceived: ((UInt16, Bool) -> Void)?
    var onUsageReleased: ((UInt16) -> Void)?
    var onStatusChanged: ((RemoteKeyState) -> Void)?
    var onRemoteWake: (() -> Void)?

    var state: RemoteKeyState {
        if devices.values.contains(kIOReturnSuccess) { return .ready }
        if managerDenied || devices.values.contains(where: Self.permissionDenied) { return .needsPermission }
        return devices.isEmpty ? .disconnected : .unavailable
    }

    private static func permissionDenied(_ result: IOReturn) -> Bool {
        result == kIOReturnNotPermitted || result == kIOReturnNotPrivileged
    }

    func start() {
        guard manager == nil else { return }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        self.manager = manager
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerSetDeviceMatchingMultiple(manager, ChromecastRemote.hidMatches as CFArray)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, device in
            guard let context else { return }
            let monitor = Unmanaged<RemoteKeyMonitor>.fromOpaque(context).takeUnretainedValue()
            let physical = IOHIDDeviceGetProperty(device, kIOHIDPhysicalDeviceUniqueIDKey as CFString) as? String
            monitor.deviceAdded(UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque()), result: result, identity: physical)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            let monitor = Unmanaged<RemoteKeyMonitor>.fromOpaque(context).takeUnretainedValue()
            monitor.deviceRemoved(UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque()))
        }, context)
        IOHIDManagerRegisterInputReportCallback(manager, { context, result, sender, type, reportID, report, length in
            guard let context, let sender, result == kIOReturnSuccess, type == kIOHIDReportTypeInput,
                  reportID == 2, length == 2 || length == 3 else { return }
            let monitor = Unmanaged<RemoteKeyMonitor>.fromOpaque(context).takeUnretainedValue()
            monitor.receive(Data(bytes: report, count: length), reportID: reportID, from: UInt(bitPattern: sender))
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        managerDenied = Self.permissionDenied(IOHIDManagerOpen(manager, 0))
        lastAccessGranted = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        onStatusChanged?(state)
    }

    func stop() {
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, 0)
            self.manager = nil
        }
        resetPressedState()
        devices.removeAll()
        identities.removeAll()
        managerDenied = false
        onStatusChanged?(state)
    }

    func retryAfterPermissionChange() {
        guard state == .needsPermission else { return }
        let granted = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        if granted && !lastAccessGranted { stop(); start() }
        lastAccessGranted = granted
    }

    func deviceAdded(_ id: UInt, result: IOReturn, identity: String? = nil) {
        let wasReady = state == .ready
        devices[id] = result
        identities[id] = identity?.isEmpty == false ? identity : "hid-" + String(id)
        onStatusChanged?(state)
        if !wasReady, state == .ready {
            lastHIDActivity = .now
            onRemoteWake?()
        }
    }

    func deviceRemoved(_ id: UInt) {
        devices.removeValue(forKey: id)
        identities.removeValue(forKey: id)
        if owner == id { resetPressedState() }
        onStatusChanged?(state)
    }

    func receive(_ data: Data, reportID: UInt32, from id: UInt) {
        guard devices[id] == kIOReturnSuccess, reportID == 2, owner == nil || owner == id else { return }
        let bytes = Array(data)
        guard bytes.count == 2 || (bytes.count == 3 && bytes[0] == 2) else { return }
        let usage = UInt16(bytes[bytes.count - 2]) | UInt16(bytes[bytes.count - 1]) << 8
        if usage != 0 {
            let now = ContinuousClock.now
            if let lastHIDActivity, now - lastHIDActivity >= .seconds(4) { onRemoteWake?() }
            lastHIDActivity = now
        }
        owner = usage == 0 ? nil : id
        handleUsagePacket(usage)
        if usage != 0 { releaseDeadline?.fireDate = Date(timeIntervalSinceNow: 8) }
    }

    func resetPressedState() {
        owner = nil
        releaseActiveUsage()
    }

    private func releaseActiveUsage() {
        releaseDeadline?.invalidate()
        releaseDeadline = nil
        repeatTimers.forEach { $0.invalidate() }
        repeatTimers.removeAll(keepingCapacity: true)
        if let previous = activeUsage {
            activeUsage = nil
            onUsageReleased?(previous)
        }
    }

    private func handleUsagePacket(_ usage: UInt16) {
        guard activeUsage != usage else { return }
        releaseActiveUsage()
        guard usage != 0 else { return }
        activeUsage = usage
        onUsageReceived?(usage, false)
        schedule(for: usage, after: 0.38) { monitor in
            monitor.onUsageReceived?(usage, true)
            monitor.schedule(for: usage, after: 0.09, repeats: true) { $0.onUsageReceived?(usage, true) }
        }
        let deadline = Timer(timeInterval: 8, repeats: false) { [weak self] _ in self?.resetPressedState() }
        releaseDeadline = deadline
        RunLoop.main.add(deadline, forMode: .common)
    }

    private func schedule(for usage: UInt16, after seconds: TimeInterval, repeats: Bool = false,
                          _ fire: @escaping (RemoteKeyMonitor) -> Void) {
        repeatTimers.append(.scheduledTimer(withTimeInterval: seconds, repeats: repeats) { [weak self] _ in
            guard let self, self.activeUsage == usage else { return }
            fire(self)
        })
    }
}

// MARK: - IMA-ADPCM Decoder & Speech Dictation

final class IMAADPCMDecoder {
    enum Codec: UInt8 {
        case narrowband = 1, wideband = 2
    }

    private static let indexTable: [Int] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8
    ]
    private static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
        2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
        5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]

    private var predictor = 0
    private var stepIndex = 0
    private var codec: Codec = .wideband
    private var legacyFrameLength: Int?
    private var pendingFrame = Data()
    // 8 kHz 升采样用对称半带滤波器抑制镜像频率，七个采样的前瞻跨蓝牙包保留。
    private static let midpoint: [Float] = [-0.0006311783, 0.0035354382, -0.010417469, 0.023978124,
                                             -0.048502174, 0.09317811, -0.18999003, 0.62884917]
    private var history = [Float](repeating: 0, count: 16)
    private var head = 0, pendingNarrow = 0

    func reset(codec: Codec = .wideband, legacyFrameLength: Int? = nil) {
        self.codec = codec
        self.legacyFrameLength = legacyFrameLength
        pendingFrame.removeAll(keepingCapacity: true)
        history = [Float](repeating: 0, count: 16)
        head = 0
        pendingNarrow = 0
        predictor = 0
        stepIndex = 0
    }

    @discardableResult func synchronize(_ bytes: [UInt8]) -> [Float] {
        if legacyFrameLength != nil, bytes.count == 3, bytes[0] == 0x0A {
            pendingFrame.removeAll(keepingCapacity: true)
            return []
        }
        guard bytes.count >= 7, bytes[0] == 0x0A, let codec = Codec(rawValue: bytes[1]),
              bytes[6] < Self.stepTable.count else { return [] }
        let tail = codec != self.codec ? finishAudio() : []
        self.codec = codec
        restorePredictor(high: bytes[4], low: bytes[5], index: bytes[6])
        return tail
    }

    private func restorePredictor(high: UInt8, low: UInt8, index: UInt8) {
        predictor = Int(Int16(bitPattern: UInt16(high) << 8 | UInt16(low)))
        stepIndex = Int(index)
    }

    func decode(_ data: Data) -> [Float] {
        var result: [Float] = []
        result.reserveCapacity(data.count * (codec == .narrowband ? 4 : 2))
        guard let length = legacyFrameLength else {
            decodePayload(data, into: &result)
            return result
        }
        guard length > 6 else { return result }
        pendingFrame.append(data)
        while pendingFrame.count >= length {
            let frame = pendingFrame.prefix(length)
            let header = Array(frame.prefix(6))
            if header[5] < Self.stepTable.count {
                restorePredictor(high: header[3], low: header[4], index: header[5])
                decodePayload(frame.dropFirst(6), into: &result)
            }
            pendingFrame.removeFirst(length)
        }
        return result
    }

    private func decodePayload(_ data: Data, into result: inout [Float]) {
        func stepSample(_ nibble: UInt8) {
            let step = Self.stepTable[stepIndex]
            var diff = step >> 3
            if (nibble & 4) != 0 { diff += step }
            if (nibble & 2) != 0 { diff += step >> 1 }
            if (nibble & 1) != 0 { diff += step >> 2 }
            if (nibble & 8) != 0 {
                predictor -= diff
            } else {
                predictor += diff
            }
            predictor = max(-32768, min(32767, predictor))
            stepIndex += Self.indexTable[Int(nibble & 0x0F)]
            stepIndex = max(0, min(88, stepIndex))
            // Speech 接收固定 16 kHz，8 kHz 切换时也要保持语速和跨包连续性。
            let sample = Float(predictor) / 32768
            if codec == .narrowband { interpolate(sample, into: &result) }
            else { result.append(sample) }
        }

        for byte in data {
            stepSample(byte >> 4)
            stepSample(byte & 0x0F)
        }
    }

    private func interpolate(_ sample: Float, into result: inout [Float]) {
        history[head] = sample
        head = (head + 1) & 15
        guard pendingNarrow == 7 else { pendingNarrow += 1; return }
        var mid: Float = 0
        for i in Self.midpoint.indices {
            mid += Self.midpoint[i] * (history[(head + i) & 15] + history[(head + 15 - i) & 15])
        }
        result.append(max(-1, min(32767.0 / 32768, mid)))
        result.append(history[(head + 8) & 15])
    }

    func finishAudio() -> [Float] {
        guard pendingNarrow > 0 else { return [] }
        var tail: [Float] = []
        for _ in 0..<7 { interpolate(0, into: &tail) }
        history = [Float](repeating: 0, count: 16)
        head = 0
        pendingNarrow = 0
        return tail
    }
}

final class RemoteVoiceDictationManager {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let audioFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private lazy var qwen = QwenModelStore.libraryURL.map { QwenSpeech(libraryURL: $0) }
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var finishTimer: Timer?
    private var applePartial: String?
    private var appleCompletion: ((SpeechOutput) -> Void)?
    private var generation = 0

    var enhanced: Bool {
        QwenModelStore.hasRuntime && QwenModel.preferred.available() != nil
    }

    func prepare(onReady: @escaping (String?, SpeechFailureHint) -> Void) {
        if enhanced { onReady(nil, .none); return }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            if canUseApple { onReady(nil, .none) }
            else { onReady("系统普通话听写暂不可用", .offerLocalModel) }
        case .notDetermined:
            SFSpeechRecognizer.requestAuthorization { status in
                DispatchQueue.main.async {
                    if status == .authorized { onReady("语音权限已开启，请再按语音键", .none) }
                    else { onReady("系统语音识别未获授权", .setupRequired) }
                }
            }
        default: onReady("系统语音识别未获授权", .setupRequired)
        }
    }

    static func makeOnDeviceRequest(terms: [String] = []) -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.contextualStrings = terms
        return request
    }

    func recognize(_ samples: [Float], terms: [String], preview: Progress?, completion: @escaping (SpeechOutput) -> Void) {
        if let model = QwenModel.preferred.available(), let qwen {
            let epoch = generation
            qwen.transcribe(samples, model: model, terms: terms, preview: preview) { [weak self] output in
                guard let self, self.generation == epoch, preview?.isCancelled != true else { completion(.failed("听写已取消")); return }
                if case .failed(let message, let partial, let tentative, _) = output {
                    if self.canUseApple {
                        self.recognizeWithApple(samples, terms: terms, preview: preview, completion: completion)
                        return
                    }
                    if !self.enhanced {
                        completion(.failed(message, recovered: partial, containsPreview: tentative, hint: .setupRequired))
                        return
                    }
                }
                completion(output)
            }
        } else { recognizeWithApple(samples, terms: terms, preview: preview, completion: completion) }
    }

    func warmUp() {
        if let model = QwenModel.preferred.available() { qwen?.warmUp(model) }
    }

    func retry(_ samples: [Float], prompt: String) async -> SpeechOutput {
        guard let model = QwenModel.preferred.available(), let qwen else { return .failed("重识别需要本地模型", hint: .setupRequired) }
        return await qwen.retry(samples, model: model, prompt: prompt)
    }

    private var canUseApple: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized && recognizer?.isAvailable == true && recognizer?.supportsOnDeviceRecognition == true
    }

    static func appleFailure(_ error: NSError, partial: String? = nil) -> SpeechOutput {
        func failure(_ message: String, _ hint: SpeechFailureHint) -> SpeechOutput {
            .failed(message, recovered: partial, containsPreview: partial != nil, hint: hint)
        }
        var cause: NSError? = error
        for _ in 0..<8 {
            guard let current = cause else { break }
            switch (current.domain, current.code) {
            case ("kLSRErrorDomain", 201): return failure("系统听写未开启", .setupRequired)
            case ("kLSRErrorDomain", 102): return failure("系统听写缺少语言资源", .setupRequired)
            case ("kAFAssistantErrorDomain", 1700): return failure("系统语音识别未获授权", .setupRequired)
            case ("kAFAssistantErrorDomain", 1110): return failure("未识别到语音，请再说一次", .none)
            case ("kLSRErrorDomain", 301): return failure("听写已取消", .none)
            default: cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
            }
        }
        return failure("系统听写暂时中断", .offerLocalModel)
    }

    private func recognizeWithApple(_ samples: [Float], terms: [String], preview: Progress?, completion: @escaping (SpeechOutput) -> Void) {
        guard preview?.isCancelled != true else { completion(.failed("听写已取消")); return }
        guard canUseApple, let recognizer else { completion(.failed("系统普通话听写暂不可用", hint: .offerLocalModel)); return }
        guard !samples.isEmpty else { completion(.text("")); return }
        let count = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: count),
              let channel = buffer.floatChannelData?[0] else { completion(.failed("无法准备音频")); return }
        buffer.frameLength = count
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        let req = Self.makeOnDeviceRequest(terms: terms)
        request = req
        applePartial = nil
        appleCompletion = completion
        preview?.cancellationHandler = { [weak self, weak req] in
            DispatchQueue.main.async {
                guard let self, let req, self.request === req else { return }
                self.finishApple(.failed("听写已取消"), cancelTask: true)
            }
        }
        task = recognizer.recognitionTask(with: req) { [weak self, weak req] result, error in
            DispatchQueue.main.async {
                guard let self, let req, self.request === req else { return }
                if let result, !result.bestTranscription.formattedString.isEmpty {
                    self.applePartial = result.bestTranscription.formattedString
                }
                if let error { self.finishApple(Self.appleFailure(error as NSError, partial: self.applePartial)) }
                else if let result, result.isFinal { self.finishApple(.text(result.bestTranscription.formattedString)) }
            }
        }
        req.append(buffer)
        req.endAudio()
        // 中文句尾和同音词可能在最终回调中才校正，超时仅用于识别服务失去响应。
        finishTimer = Timer(timeInterval: max(5, Double(count) / 16000 + 3), repeats: false) { [weak self, weak req] _ in
            guard let self, let req, self.request === req else { return }
            self.finishApple(.failed("系统听写未响应", recovered: self.applePartial, containsPreview: self.applePartial != nil, hint: .offerLocalModel), cancelTask: true)
        }
        if let finishTimer { RunLoop.main.add(finishTimer, forMode: .common) }
    }

    func cancel() {
        generation += 1
        finishApple(.failed("听写已取消"), cancelTask: true)
        qwen?.discardContext()
    }

    private func finishApple(_ result: SpeechOutput, cancelTask: Bool = false) {
        finishTimer?.invalidate()
        finishTimer = nil
        request = nil
        let previous = task
        task = nil
        applePartial = nil
        let completion = appleCompletion
        appleCompletion = nil
        if cancelTask { previous?.cancel() }
        completion?(result)
    }
}

// MARK: - CoreBluetooth Voice Button Monitor

struct VoiceDevice: Identifiable, Equatable {
    let id: UUID
    let name: String
    var label: String { name + " · " + id.uuidString.suffix(4) }
}

final class VoiceButtonMonitor: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let deviceInfoUUID = CBUUID(string: "180A")
    private let pnpUUID = CBUUID(string: "2A50")
    private let voiceServiceUUID = CBUUID(string: "AB5E0001-5A21-4F05-BC7D-AF01F617B664")
    private let voiceTXCharUUID = CBUUID(string: "AB5E0002-5A21-4F05-BC7D-AF01F617B664")
    private let voiceRXCharUUID = CBUUID(string: "AB5E0003-5A21-4F05-BC7D-AF01F617B664")
    private let voiceControlCharUUID = CBUUID(string: "AB5E0004-5A21-4F05-BC7D-AF01F617B664")

    private var preferredDevice: UUID?
    private(set) var availableDevices: [VoiceDevice] = [] {
        didSet { if oldValue != availableDevices { onDevicesChanged?(availableDevices) } }
    }
    var activeDevice: UUID? { voiceReady ? peripheral?.identifier : nil }
    var onDevicesChanged: (([VoiceDevice]) -> Void)?
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var txChar: CBCharacteristic?
    private var isVoicePressed = false
    private var reconnectWorkItem: DispatchWorkItem?
    private var connectionDeadline: DispatchWorkItem?
    private var audioDeadline: DispatchWorkItem?
    private var writeDeadline: DispatchWorkItem?
    private var writes: [[UInt8]] = []
    private var waitingForWrite = false
    private(set) var hasReceivedAudio = false
    private var attempted = Set<UUID>()
    private var incompatible = Set<UUID>()
    private var running = false
    private var voiceReady = false {
        didSet { if voiceReady != oldValue { onConnectionChanged?(voiceReady) } }
    }
    private let decoder = IMAADPCMDecoder()
    private var capabilitiesRequested = false
    private var capabilityQuerySent = false
    private var usesVersionOne = false
    private var legacyCodec = IMAADPCMDecoder.Codec.narrowband
    private var requestedLegacyCodec: IMAADPCMDecoder.Codec?
    private var legacyFrameLength: Int?
    private var usesStartSearch = true
    private var activeStreamID: UInt8?
    private var openingMicrophone = false
    private var extendTimer: Timer?
    private var drainTimeout: DispatchWorkItem?
    private var onDrained: (() -> Void)?

    var onVoicePressed: (() -> Void)?
    var onVoiceReleased: (() -> Void)?
    var onFirstAudio: (() -> Void)?
    var onAudioSamples: (([Float]) -> Void)?
    var onStreamEnded: ((String?) -> Void)?
    var onConnectionChanged: ((Bool) -> Void)?

    func start() {
        running = true
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        } else { connectIfAvailable() }
    }

    func stop() {
        running = false
        clearConnection()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard running else { return }
        if central.state == .poweredOn {
            connectIfAvailable()
        } else {
            clearConnection()
            availableDevices = []
            attempted.removeAll()
            incompatible.removeAll()
            if central.state == .unauthorized { BridgeLogger.shared.log("蓝牙权限未授权：语音键暂不可用（不影响其它 14 个按键）") }
        }
    }

    func remoteDidWake() {
        guard reconnectWorkItem != nil else { return }
        connectIfAvailable(retryAfter: 0.3)
    }

    func selectDevice(_ id: UUID) {
        guard availableDevices.contains(where: { $0.id == id }) else { return }
        preferredDevice = id
        attempted.remove(id)
        if peripheral?.identifier != id { clearConnection(); connectIfAvailable() }
    }

    @discardableResult func refreshDevices() -> [CBPeripheral] {
        guard let central, central.state == .poweredOn else { availableDevices = []; return [] }
        // 仅尝试系统当前已连接的设备，配对历史中的离线遥控器不会阻塞替换设备。
        var candidates = central.retrieveConnectedPeripherals(withServices: [voiceServiceUUID])
        let hidRemotes = central.retrieveConnectedPeripherals(withServices: [CBUUID(string: "1812")])
        for remote in hidRemotes where ChromecastRemote.matchesName(remote.name) && !candidates.contains(remote) {
            candidates.append(remote)
        }
        availableDevices = candidates.filter { !incompatible.contains($0.identifier) }.map {
            VoiceDevice(id: $0.identifier, name: $0.name ?? "遥控器")
        }.sorted { $0.label < $1.label }
        return candidates
    }

    private func connectIfAvailable(retryAfter delay: TimeInterval = 4) {
        guard running, peripheral == nil, let central, central.state == .poweredOn else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        let candidates = refreshDevices()
        let live = Set(candidates.map(\.identifier))
        incompatible.formIntersection(live)
        attempted.formIntersection(live)
        let chosen = preferredDevice.flatMap { id in candidates.first { $0.identifier == id && !incompatible.contains(id) } }
        let next = chosen.flatMap { attempted.contains($0.identifier) ? nil : $0.identifier }
            ?? ChromecastRemote.nextCandidate(candidates.map { ($0.identifier, $0.name) }, excluding: incompatible.union(attempted))
        guard let remote = candidates.first(where: { $0.identifier == next }) else {
            attempted.removeAll()
            scheduleReconnect(after: delay)
            return
        }
        attempted.insert(remote.identifier)
        peripheral = remote
        remote.delegate = self
        let deadline = DispatchWorkItem { [weak self, weak remote] in
            guard let self, let remote, self.peripheral === remote else { return }
            self.tryNext(remote)
        }
        connectionDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: deadline)
        central.connect(remote, options: nil)
    }

    private func scheduleReconnect(after delay: TimeInterval) {
        guard running, central?.state == .poweredOn else { return }
        reconnectWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.connectIfAvailable() }
        reconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func clearConnection() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        connectionDeadline?.cancel()
        connectionDeadline = nil
        let previous = peripheral
        peripheral = nil
        previous?.delegate = nil
        if let previous, central?.state == .poweredOn, previous.state != .disconnected {
            central?.cancelPeripheralConnection(previous)
        }
        voiceReady = false
        resetAudioConnection()
    }

    private func tryNext(_ remote: CBPeripheral, incompatibleDevice: Bool = false) {
        guard remote === peripheral else { return }
        if incompatibleDevice { incompatible.insert(remote.identifier) }
        clearConnection()
        scheduleReconnect(after: 0.2)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        peripheral.discoverServices([voiceServiceUUID, deviceInfoUUID])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        tryNext(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        tryNext(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral else { return }
        guard error == nil, let services = peripheral.services else { tryNext(peripheral); return }
        guard services.contains(where: { $0.uuid == voiceServiceUUID }) else {
            tryNext(peripheral, incompatibleDevice: true)
            return
        }
        if let info = services.first(where: { $0.uuid == deviceInfoUUID }) {
            peripheral.discoverCharacteristics([pnpUUID], for: info)
        } else { verifyIdentity(of: peripheral, pnp: nil) }
    }

    private func verifyIdentity(of remote: CBPeripheral, pnp: Data?) {
        let matches = pnp.map(ChromecastRemote.matchesPnP) ?? ChromecastRemote.matchesName(remote.name)
        guard matches, let service = remote.services?.first(where: { $0.uuid == voiceServiceUUID }) else {
            tryNext(remote, incompatibleDevice: true)
            return
        }
        remote.discoverCharacteristics([voiceTXCharUUID, voiceRXCharUUID, voiceControlCharUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === self.peripheral else { return }
        guard error == nil, let chars = service.characteristics else { tryNext(peripheral); return }
        if service.uuid == deviceInfoUUID {
            if let pnp = chars.first(where: { $0.uuid == pnpUUID }) { peripheral.readValue(for: pnp) }
            else { verifyIdentity(of: peripheral, pnp: nil) }
            return
        }
        guard service.uuid == voiceServiceUUID,
              let tx = chars.first(where: { $0.uuid == voiceTXCharUUID }),
              tx.properties.contains(.write) || tx.properties.contains(.writeWithoutResponse),
              let rx = chars.first(where: { $0.uuid == voiceRXCharUUID }),
              let control = chars.first(where: { $0.uuid == voiceControlCharUUID }) else {
            tryNext(peripheral, incompatibleDevice: true)
            return
        }
        txChar = tx
        for char in [rx, control] where !char.isNotifying { peripheral.setNotifyValue(true, for: char) }
        requestCapabilities(for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral else { return }
        guard error == nil, characteristic.isNotifying, let service = characteristic.service else { tryNext(peripheral); return }
        requestCapabilities(for: service)
    }

    private func requestCapabilities(for service: CBService) {
        guard !capabilitiesRequested, txChar != nil, let chars = service.characteristics,
              chars.contains(where: { $0.uuid == voiceRXCharUUID && $0.isNotifying }),
              chars.contains(where: { $0.uuid == voiceControlCharUUID && $0.isNotifying }) else { return }
        capabilitiesRequested = true
        sendCommand([0x0A, 0x01, 0x00, 0x00, 0x03, 0x03])
    }

    private func acknowledgeVoiceChannel() {
        connectionDeadline?.cancel()
        connectionDeadline = nil
        voiceReady = true
    }

    private func sendCommand(_ bytes: [UInt8]) {
        if bytes.first == 0x0E && writes.contains(bytes) { return }
        writes.append(bytes)
        flushWrites()
    }

    private func flushWrites() {
        guard let peripheral, let txChar, !waitingForWrite else { return }
        while let bytes = writes.first {
            if txChar.properties.contains(.write) {
                waitingForWrite = true
                let deadline = DispatchWorkItem { [weak self, weak peripheral] in
                    if let self, let peripheral, self.waitingForWrite { self.tryNext(peripheral) }
                }
                writeDeadline = deadline
                DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: deadline)
                peripheral.writeValue(Data(bytes), for: txChar, type: .withResponse)
                return
            }
            guard peripheral.canSendWriteWithoutResponse else { return }
            writes.removeFirst()
            peripheral.writeValue(Data(bytes), for: txChar, type: .withoutResponse)
            if bytes.first == 0x0A {
                capabilityQuerySent = true
                if availableDevices.count == 1 { connectionDeadline?.cancel(); connectionDeadline = nil }
            }
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        if peripheral === self.peripheral { flushWrites() }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral, characteristic === txChar, waitingForWrite, !writes.isEmpty else { return }
        writeDeadline?.cancel()
        writeDeadline = nil
        let command = writes.removeFirst()
        waitingForWrite = false
        if error != nil { tryNext(peripheral); return }
        // Legacy firmware can acknowledge the GATT write without a capabilities packet.
        if command.first == 0x0A {
            capabilityQuerySent = true
            connectionDeadline?.cancel()
            connectionDeadline = nil
        }
        flushWrites()
    }

    func startMicrophone() -> Bool {
        guard voiceReady || capabilityQuerySent, peripheral?.state == .connected, txChar != nil else { return false }
        if activeStreamID == nil && !openingMicrophone {
            openingMicrophone = true
            requestedLegacyCodec = usesVersionOne ? nil : legacyCodec
            decoder.reset(codec: usesVersionOne ? .wideband : legacyCodec, legacyFrameLength: legacyFrameLength)
            sendCommand(usesVersionOne ? [0x0C, 0x01] : [0x0C, 0x00, legacyCodec.rawValue])
        }
        if !hasReceivedAudio, audioDeadline == nil {
            let deadline = DispatchWorkItem { [weak self] in
                guard let self, !self.hasReceivedAudio else { return }
                self.onStreamEnded?("遥控器未返回麦克风音频，请重试")
            }
            audioDeadline = deadline
            DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: deadline)
        }
        if extendTimer == nil {
            extendTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                guard let self, self.usesVersionOne, let id = self.activeStreamID else { return }
                self.sendCommand([0x0E, id])
            }
        }
        return true
    }

    func stopMicrophone(completion: @escaping () -> Void) {
        audioDeadline?.cancel()
        audioDeadline = nil
        extendTimer?.invalidate()
        extendTimer = nil
        drainTimeout?.cancel()
        drainTimeout = nil
        onDrained = completion
        let pending = waitingForWrite ? 1 : 0
        if writes.count > pending {
            writes.removeSubrange(pending...)
        }
        guard activeStreamID != nil || openingMicrophone else {
            finishDraining()
            return
        }
        sendCommand(usesVersionOne ? [0x0D, activeStreamID ?? 0] : [0x0D])
        // 等遥控器送完尾包再结束识别。部分兼容固件不会确认关闭。
        let timeout = DispatchWorkItem { [weak self] in self?.finishDraining() }
        drainTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: timeout)
    }

    private func finishDraining() {
        drainTimeout?.cancel()
        drainTimeout = nil
        openingMicrophone = false
        activeStreamID = nil
        hasReceivedAudio = false
        deliverDecoderTail()
        onAudioSamples = nil
        let completion = onDrained
        onDrained = nil
        completion?()
    }

    private func deliver(_ samples: [Float]) {
        guard !samples.isEmpty, let onAudioSamples else { return }
        if !hasReceivedAudio {
            acknowledgeVoiceChannel()
            hasReceivedAudio = true
            audioDeadline?.cancel()
            audioDeadline = nil
            onFirstAudio?()
        }
        onAudioSamples(samples)
    }

    private func deliverDecoderTail() {
        let tail = decoder.finishAudio()
        if !tail.isEmpty { onAudioSamples?(tail) }
    }

    private func resetAudioConnection() {
        writeDeadline?.cancel()
        writeDeadline = nil
        audioDeadline?.cancel()
        audioDeadline = nil
        hasReceivedAudio = false
        writes.removeAll()
        waitingForWrite = false
        extendTimer?.invalidate()
        extendTimer = nil
        txChar = nil
        capabilitiesRequested = false
        capabilityQuerySent = false
        usesVersionOne = false
        legacyCodec = .narrowband
        requestedLegacyCodec = nil
        usesStartSearch = true
        legacyFrameLength = nil
        isVoicePressed = false
        activeStreamID = nil
        openingMicrophone = false
        if onAudioSamples != nil {
            deliverDecoderTail()
            onAudioSamples = nil
            onStreamEnded?("遥控器连接中断")
        }
        if onDrained != nil { finishDraining() }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if characteristic.uuid == pnpUUID {
            guard error == nil, let data = characteristic.value else { tryNext(peripheral); return }
            verifyIdentity(of: peripheral, pnp: data)
            return
        }
        guard capabilitiesRequested else { return }
        if error != nil { tryNext(peripheral); return }
        guard let data = characteristic.value else { return }
        receive(data, from: characteristic.uuid)
    }

    func receive(_ data: Data, from characteristic: CBUUID) {
        if characteristic == voiceRXCharUUID {
            deliver(decoder.decode(data))
            return
        }
        guard characteristic == voiceControlCharUUID else { return }
        let bytes = [UInt8](data)
        switch bytes.first {
        case 0x0B where bytes.count >= 9 && (bytes[1] == 1 || bytes[1] == 0 && bytes[2] == 4):
            acknowledgeVoiceChannel()
            usesVersionOne = bytes[1] == 1
            usesStartSearch = usesVersionOne && bytes[4] == 0
            if !usesVersionOne, bytes[1] == 0, bytes[2] == 4 {
                usesStartSearch = true
                legacyCodec = bytes[4] & 2 == 0 ? .narrowband : .wideband
                let length = Int(bytes[5]) << 8 | Int(bytes[6])
                legacyFrameLength = length > 6 ? length : nil
            }
        case 0x04:
            guard bytes.count == 1 || (bytes.count >= 3 && IMAADPCMDecoder.Codec(rawValue: bytes[2]) != nil) else { return }
            acknowledgeVoiceChannel()
            openingMicrophone = false
            if bytes.count >= 3, let codec = IMAADPCMDecoder.Codec(rawValue: bytes[2]) {
                let id: UInt8 = bytes.count >= 4 ? bytes[3] : (bytes[1] == 0 ? 0 : 0xFF)
                if bytes[1] == 3 && isVoicePressed && activeStreamID == id { return }
                if onDrained != nil && bytes[1] != 0 { finishDraining() }
                usesVersionOne = true
                legacyFrameLength = nil
                activeStreamID = id
                decoder.reset(codec: codec)
                if bytes[1] == 3 {
                    isVoicePressed = true
                    onVoicePressed?()
                } else if bytes[1] == 1 {
                    onVoicePressed?()
                }
            } else if bytes.count == 1 {
                activeStreamID = 0
                decoder.reset(codec: requestedLegacyCodec ?? legacyCodec, legacyFrameLength: legacyFrameLength)
            }
        case 0x0A:
            deliver(decoder.synchronize(bytes))
        case 0x08 where usesStartSearch:
            acknowledgeVoiceChannel()
            onVoicePressed?()
        case 0x00:
            deliverDecoderTail()
            activeStreamID = nil
            openingMicrophone = false
            let released = bytes.count >= 2 && bytes[1] == 2 && isVoicePressed
            isVoicePressed = false
            if onDrained != nil {
                finishDraining()
            } else if released {
                onVoiceReleased?()
            } else if bytes.count < 2 || bytes[1] != 4 {
                onStreamEnded?(nil)
            }
        case 0x0C where openingMicrophone:
            openingMicrophone = false
            onStreamEnded?("遥控器麦克风未能开启")
        default:
            break
        }
    }
}

// MARK: - SwiftUI Settings View & ViewModel

final class BridgeViewModel: ObservableObject {
    @Published var downloadToShow: QwenModel?
    @Published var isAccessibilityTrusted = false
    @Published var isForwardingEnabled = true
    @Published var keyState = RemoteKeyState.disconnected
    @Published var voiceConnected = false
    @Published var keyDeviceCount = 0
    @Published var voiceDevices: [VoiceDevice] = []
    @Published var activeVoice: UUID?
    @Published var awaitingKeyBinding = false
    var connectionText: String {
        if keyDeviceCount > 1 || voiceDevices.count > 1 {
            let microphone = voiceDevices.first(where: { $0.id == activeVoice })?.label ?? "未连接"
            return "按键设备 \(keyDeviceCount) 只 · 语音 \(microphone)"
        }
        switch keyState {
        case .ready: return voiceConnected ? "遥控器已连接" : "按键已连接"
        case .needsPermission: return voiceConnected ? "语音已连接 · 按键需输入监控权限" : "按键需输入监控权限"
        case .unavailable: return voiceConnected ? "语音已连接 · 按键不可用" : "遥控器按键不可用"
        case .disconnected: return voiceConnected ? "语音已连接" : "遥控器未连接"
        }
    }
    @Published var isMouseMode = true
    @Published var lastSignalSummary = "按下遥控器任意键即可实时查看响应"
    @Published var keymap: [String: KeyMapping] = [:]

    weak var controller: AppDelegate?
}

enum RecordedShortcut {
    case keyCombo(keyCode: UInt16, modifiers: [String])
    case doubleModifier(String)
}

final class ShortcutRecorderSession: ObservableObject {
    @Published var recordingCode: String?
    private var monitor: Any?
    private var activeSoloModifier: String?
    private var lastTappedModifier: String?
    private var lastModifierTapDate: Date?

    func toggleRecording(for code: String, onCaptured: @escaping (RecordedShortcut) -> Void) {
        if recordingCode == code {
            stop()
            return
        }
        start(for: code, onCaptured: onCaptured)
    }

    func start(for code: String, onCaptured: @escaping (RecordedShortcut) -> Void) {
        stop()
        recordingCode = code
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, self.recordingCode == code else { return event }

            if event.type == .flagsChanged {
                let relevantFlags = event.modifierFlags.intersection([.command, .option, .control, .shift, .function])
                if let solo = KeymapStore.singleModifierName(from: relevantFlags) {
                    self.activeSoloModifier = solo
                } else if relevantFlags.isEmpty, let releasedSolo = self.activeSoloModifier {
                    self.activeSoloModifier = nil
                    let now = Date()
                    if self.lastTappedModifier == releasedSolo,
                       let lastDate = self.lastModifierTapDate,
                       now.timeIntervalSince(lastDate) <= 0.45 {
                        self.stop()
                        onCaptured(.doubleModifier(releasedSolo))
                        return nil
                    }
                    self.lastTappedModifier = releasedSolo
                    self.lastModifierTapDate = now
                } else {
                    self.activeSoloModifier = nil
                    self.lastTappedModifier = nil
                    self.lastModifierTapDate = nil
                }
                return nil
            }

            self.activeSoloModifier = nil
            self.lastTappedModifier = nil
            self.lastModifierTapDate = nil

            let relevantFlags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && relevantFlags.isEmpty {
                self.stop()
                return nil
            }
            let modifiers = KeymapStore.modifierNames(from: relevantFlags)
            let keyCode = event.keyCode
            self.stop()
            onCaptured(.keyCombo(keyCode: keyCode, modifiers: modifiers))
            return nil
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        activeSoloModifier = nil
        lastTappedModifier = nil
        lastModifierTapDate = nil
        recordingCode = nil
    }

    deinit {
        stop()
    }
}

struct DictationModelOfferView: View {
    let message: String
    let model: QwenModel
    @ObservedObject var store: QwenModelStore
    let containsPreview: Bool
    let download: () -> Void
    var copyPartial: (() -> Void)?
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(store.installed ? "本地模型已就绪，按语音键重试" : message).font(.headline)
            Text("离线听写 · Qwen \(model.title) · \(ByteCountFormatter.string(fromByteCount: Int64(store.total), countStyle: .decimal))")
                .font(.subheadline).foregroundStyle(.secondary)
            HStack {
                Button(store.dictationActionTitle, action: download)
                    .buttonStyle(.borderedProminent).tint(.accentColor)
                if let copyPartial { Button(containsPreview ? "复制预览" : "复制已识别部分", action: copyPartial) }
                Spacer()
                Button("关闭", action: dismiss)
            }
        }
        .frame(width: 282, alignment: .leading)
    }
}

struct QwenModelSettings: View {
    @AppStorage(QwenModel.preferenceKey) private var preferred = QwenModel.recommended
    @ObservedObject private var fast = QwenModelStore.fast
    @ObservedObject private var accurate = QwenModelStore.accurate
    @Binding var downloadToShow: QwenModel?
    var configureVoiceKey: (() -> Void)?

    var body: some View {
        let selection = Binding(get: { downloadToShow ?? preferred }, set: { preferred = $0; downloadToShow = nil })
        let active = preferred.available { $0 == .accurate ? accurate.installed && !accurate.needsRepair : fast.installed && !fast.needsRepair }
        VStack(alignment: .leading, spacing: 6) {
            Picker("听写模型", selection: selection) {
                Text(QwenModel.accurate.title).tag(QwenModel.accurate)
                Text(QwenModel.fast.title).tag(QwenModel.fast)
            }
            .pickerStyle(.segmented)
            QwenDownloadView(store: selection.wrappedValue == .accurate ? accurate : fast, activeModel: active, configureVoiceKey: configureVoiceKey)
                .id(selection.wrappedValue)
        }
        .task {
            while !Task.isCancelled {
                fast.refreshAvailability()
                accurate.refreshAvailability()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }
}

struct QwenDownloadView: View {
    @ObservedObject var store: QwenModelStore
    var activeModel: QwenModel?
    var configureVoiceKey: (() -> Void)?
    @State private var confirmDiscard = false

    private func bytes(_ value: Int) -> String {
        value == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .decimal)
    }

    private var status: String {
        switch store.phase {
        case .idle: return ""
        case .preparing: return "正在检查本机文件"
        case .transferring(let source): return "正在下载 · \(source)"
        case .waiting(let message), .failed(let message): return message
        case .verifying(let name): return name == "model.safetensors" ? "正在校验模型权重" : "正在校验 \(name)"
        case .installing: return "正在启用模型"
        case .pausing: return "正在保存进度"
        case .paused: return "已暂停，进度已保存"
        }
    }

    private var details: String {
        var text = "\(store.received * 100 / store.total)% · \(bytes(store.received)) / \(bytes(store.total))"
        if let rate = store.bytesPerSecond, rate >= 1, store.received < store.total {
            let seconds = Int(ceil(Double(store.total - store.received) / rate))
            let time = seconds < 60 ? "\(seconds) 秒" : "\((seconds + 59) / 60) 分钟"
            text += " · \(bytes(Int(rate)))/s · 约 \(time)"
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(store.needsRepair ? "所选模型需要修复" : activeModel.map { "本地听写已就绪 · \($0.title)" } ?? "下载完成后即可离线听写")
                if let configureVoiceKey { Button("将语音键用于听写", action: configureVoiceKey) }
                Spacer()
                if store.active {
                    Button("暂停") { store.pause() }
                        .disabled(store.phase == .pausing || store.phase == .installing)
                } else {
                    if store.hasSavedDownload {
                        Button("清除下载…") { confirmDiscard = true }
                    }
                    Button(store.hasSavedDownload ? "继续下载" : (store.installed || store.needsRepair ? "校验并修复" : "下载本地模型（\(bytes(store.total))）")) {
                        store.install()
                    }
                }
            }
            if store.phase != .idle {
                ProgressView(value: Double(store.received), total: Double(store.total))
                    .accessibilityLabel("模型下载进度")
                HStack(alignment: .firstTextBaseline) {
                    Text(status).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Text(details).monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
        .alert("清除未完成的模型下载？", isPresented: $confirmDiscard) {
            Button("保留进度", role: .cancel) {}
            Button("清除下载", role: .destructive) { store.discard() }
        } message: { Text("下次需要重新下载已清除的部分。") }
    }
}

private extension View {
    func settingsCard(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(Color(nsColor: .controlBackgroundColor))
            .clipShape(shape)
            .overlay(shape.stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1))
    }
}

struct SettingsRootView: View {
    @ObservedObject var model: BridgeViewModel
    @StateObject private var recorder = ShortcutRecorderSession()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerCard

            HStack(alignment: .firstTextBaseline) {
                Text("按键功能设置")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text("点击右侧「录制」即可绑定自定义快捷键，按 Esc 取消")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(KeymapStore.sections) { section in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(section.title)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)

                            VStack(spacing: 0) {
                                ForEach(section.keys, id: \.code) { key in
                                    keyRow(key)
                                    if key.code != section.keys.last?.code {
                                        Divider()
                                            .opacity(0.42)
                                            .padding(.leading, 48)
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .settingsCard(radius: 12)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)

            HStack(spacing: 10) {
                footerButton("试一下静音效果", icon: "speaker.slash") { model.controller?.runMuteTest() }
                Spacer()
                footerButton("恢复默认设置", icon: "arrow.counterclockwise") {
                    recorder.stop()
                    model.controller?.resetDefaultKeymap()
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 18)
        .frame(width: 640, height: 730)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDisappear {
            recorder.stop()
            model.downloadToShow = nil
        }
    }

    private func footerButton(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.system(size: 12, weight: .medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .focusEffectDisabled()
    }

    private var headerCard: some View {
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.accentColor, Color.accentColor.opacity(0.75)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Image(systemName: model.isMouseMode ? "computermouse.fill" : "av.remote.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Chromecast 遥控器")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)

                    HStack(spacing: 8) {
                        statusPill(
                            color: model.keyState == .ready || model.voiceConnected ? .green : .orange,
                            text: model.connectionText
                        )
                        statusPill(
                            color: model.isAccessibilityTrusted ? .blue : .orange,
                            text: model.isAccessibilityTrusted ? "系统控制已就绪" : "需要辅助功能权限"
                        )
                    }
                }

                Spacer()

                if model.voiceDevices.count > 1 {
                    Menu("选择语音遥控器") {
                        ForEach(model.voiceDevices) { device in
                            Button(device.label) { model.controller?.chooseMicrophone(device.id) }
                        }
                    }
                }
                if model.keyDeviceCount > 1 || model.voiceDevices.count > 1 {
                    Button(model.awaitingKeyBinding ? "请在同一遥控器上按确认键" : "关联当前语音遥控器的按键") {
                        model.controller?.beginKeyBinding()
                    }.disabled(model.activeVoice == nil)
                }
                if model.keyState == .needsPermission {
                    Button("授权输入监控") { model.controller?.requestInputMonitoring() }
                        .controlSize(.small)
                }
                if !model.isAccessibilityTrusted {
                    Button("前往授权") {
                        model.controller?.requestAccessibility()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .focusEffectDisabled()
                }
            }

            Divider().opacity(0.42)
            VStack(alignment: .leading, spacing: 6) {
                if QwenModelStore.hasRuntime {
                    let preset = KeymapStore.presets.first { $0.mapping.type == "remote_dictation" && model.keymap["voice"]?.type.lowercased() != "remote_dictation" }
                    QwenModelSettings(downloadToShow: $model.downloadToShow, configureVoiceKey: preset.map { item in { model.controller?.updateKeyMapping(code: "voice", preset: item) } })
                }
                DictationVocabularySettings()
            }
            Divider().opacity(0.42)

            HStack(spacing: 18) {
                modeToggle("飞鼠模式", detail: "方向键控制指针，OK 左键、返回右键", icon: "computermouse",
                           color: .accentColor, value: \.isMouseMode) { model.controller?.toggleMouseModeAction() }
                Divider()
                    .frame(height: 26)
                    .opacity(0.45)
                modeToggle("启用遥控器控制", detail: model.isForwardingEnabled ? "按键会实时控制你的 Mac" : "已暂停响应遥控器按键",
                           icon: "bolt.circle", color: .green, value: \.isForwardingEnabled) { model.controller?.toggleEnabled() }
            }

            HStack(spacing: 8) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor.opacity(0.85))
                Text(model.lastSignalSummary)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.035))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(14)
        .settingsCard(radius: 14)
    }

    private func modeToggle(_ title: String, detail: String, icon: String, color: Color,
                            value: KeyPath<BridgeViewModel, Bool>, toggle: @escaping () -> Void) -> some View {
        let binding = Binding(get: { model[keyPath: value] }, set: { if $0 != model[keyPath: value] { toggle() } })
        return HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(binding.wrappedValue ? color : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5, weight: .medium))
                Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Toggle("", isOn: binding)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .focusEffectDisabled()
        }
        .frame(maxWidth: .infinity)
    }

    private func statusPill(color: Color, text: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.10))
        .clipShape(Capsule())
    }

    private func keyRow(_ key: RemoteKeySection.Key) -> some View {
        let code = key.code
        let mapping = model.keymap[code]
        let matchedPresetID = mapping.flatMap { current in
            KeymapStore.presets.first(where: { $0.matches(current) })?.id
        }
        let selectedTag = matchedPresetID ?? -1
        let isRecording = recorder.recordingCode == code
        let customShortcutSummary = selectedTag == -1 ? mapping?.shortcutTitle : nil

        let binding = Binding<Int>(
            get: { selectedTag },
            set: { newTag in
                recorder.stop()
                guard newTag >= 0,
                      let preset = KeymapStore.presets.first(where: { $0.id == newTag }) else {
                    return
                }
                model.controller?.updateKeyMapping(code: code, preset: preset)
            }
        )

        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(code == "voice" ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.055))
                Image(systemName: key.symbol)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(code == "voice" ? Color.accentColor : Color.secondary)
            }
            .frame(width: 28, height: 28)

            Text(key.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 118, alignment: .leading)
                .help("硬件键码：\(code)")

            Picker("", selection: binding) {
                if selectedTag == -1 {
                    if let customShortcutSummary {
                        Text("自定义：\(customShortcutSummary)").tag(-1)
                    } else {
                        Text("自定义动作").tag(-1)
                    }
                }
                ForEach(KeymapStore.presets) { preset in
                    Text(preset.title).tag(preset.id)
                }
            }
            .labelsHidden()
            .focusEffectDisabled()
            .frame(maxWidth: .infinity)

            Button {
                recorder.toggleRecording(for: code) { recorded in
                    model.controller?.updateShortcut(code: code, recorded: recorded)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isRecording ? "record.circle.fill" : "keyboard")
                        .font(.system(size: 11, weight: .medium))
                    Text(isRecording ? "请按快捷键…" : (customShortcutSummary != nil ? "重录" : "录制"))
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(isRecording ? Color.white : (customShortcutSummary != nil ? Color.accentColor : Color.secondary))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    isRecording
                        ? Color.accentColor
                        : (customShortcutSummary != nil ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.055))
                )
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .frame(minWidth: 88, alignment: .trailing)
        }
        .padding(.vertical, 7)
    }

}

final class SettingsWindowController: NSWindowController {
    init(viewModel: BridgeViewModel) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 730),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Chromecast 遥控器助手"
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsRootView(model: viewModel))
        window.setContentSize(NSSize(width: 640, height: 730))
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

// MARK: - AppDelegate & Menu Bar UI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private lazy var statusMenuItem = menuItem("正在连接遥控器...", icon: "dot.radiowaves.left.and.right")
    private lazy var lastKeyMenuItem = menuItem("最近操作：暂无", icon: "clock")
    private lazy var recoverDictationItem = menuItem("复制待取回的听写", #selector(copyUnconfirmedDictation))
    private lazy var correctDictationItem = menuItem("修改上一句听写…", #selector(editLastDictation))
    private lazy var retryDictationItem = menuItem("常用词重识别上一句…", #selector(retryLastDictation))
    private lazy var enabledMenuItem = menuItem("启用遥控器控制", #selector(toggleEnabled), icon: "bolt.circle")
    private lazy var mouseModeMenuItem = menuItem("飞鼠鼠标模式", #selector(toggleMouseModeAction), icon: "computermouse", key: "m")
    private lazy var accessibilityMenuItem = menuItem("授予辅助功能权限...", #selector(requestAccessibility), icon: "lock.shield")
    private lazy var launchAtLoginMenuItem = menuItem("开机自动启动", #selector(toggleLaunchAtLogin), icon: "sunrise")

    private let viewModel = BridgeViewModel()
    private lazy var settingsWindowController = SettingsWindowController(viewModel: viewModel)
    private let mouseController = MouseModeController()
    private let modeHUD = ModeHUDPanel()
    private let voiceOverlay = RemoteVoiceOverlayController()

    private var lastTrustedState: Bool?
    private let keyMonitor = RemoteKeyMonitor()
    private let voiceMonitor = VoiceButtonMonitor()
    private let dictationManager = RemoteVoiceDictationManager()
    private lazy var dictation = DictationPipeline(decode: dictationManager.recognize)
    private enum DictationPhase { case idle, authorizing, recording, draining }
    private var dictationPhase = DictationPhase.idle
    private var dictationStartDate: Date?
    private var lastDictationStop: Date?
    private var queuedDictationPress: (date: Date, code: String)?
    private var dictationPressCode: String?
    private var consumingDictationBack = false
    private var consumingBindingKey = false
    private var lastAudioAt = Date()
    private var dictationGeneration = 0
    private var inputGeneration = 0
    private var pendingInput: Task<Void, Never>?
    private var destinations: [Int: DictationTarget.Destination] = [:]
    private struct RecentDictation {
        let turn: Int
        let segments: [DictationSegment]
        let style: DictationTextStyle
        let expires = ContinuousClock.now + DictationRecovery.lifetime
        var original: String
        var insertion: DictationTarget.Insertion?
        var beforeCorrection: String?
        var lastPrompt: String?
        var candidate: String?
    }
    private var recent: RecentDictation?
    private var retryTask: Task<Void, Never>?
    private var deliveringTurn: Int?
    private var dictationBusy: Bool { dictationPhase != .idle || dictation.isProcessing || deliveringTurn != nil }
    private var vocabulary: DictationVocabulary {
        DictationVocabulary(UserDefaults.standard.string(forKey: DictationVocabulary.key) ?? DictationVocabulary.initial)
    }
    private var canRetryLastDictation: Bool { recent?.segments.isEmpty == false && vocabulary.prompt != nil }
    private var recovery = DictationRecovery()
    private var correctionPanel: NSPanel?
    private var dictationTimeoutTimer: Timer? { willSet { dictationTimeoutTimer?.invalidate() } }
    private var accessibilityPollTimer: Timer?

    private static let duplicateLaunch = Notification.Name("com.marzer.chromecast-remote-bridge.duplicateLaunch")
    private var forwardingLock: FileHandle?

    @objc private func duplicateDidLaunch(_ notification: Notification) {
        if !dictationBusy && voiceOverlay.model.state == .hidden { voiceOverlay.present(.notice("遥控器控制已在运行")) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        do { forwardingLock = try AppPaths.acquireForwardingLock() }
        catch {
            if let error = error as? POSIXError, error.code == .EWOULDBLOCK {
                DistributedNotificationCenter.default().post(name: Self.duplicateLaunch, object: nil)
            }
            NSApp.terminate(nil)
            return
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(duplicateDidLaunch(_:)), name: Self.duplicateLaunch, object: nil)
        _ = QwenModelStore.fast
        _ = QwenModelStore.accurate
        viewModel.keymap = KeymapStore.loadOrCreate()
        if let warning = KeymapStore.loadWarning { viewModel.lastSignalSummary = warning }

        setupMenuBar()
        viewModel.controller = self
        setupMonitors()
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sessionBecameInactive), name: name, object: nil)
        }

        let trusted = SystemEventPoster.isAccessibilityTrusted(prompt: true)
        lastTrustedState = trusted
        BridgeLogger.shared.log("ChromecastRemoteBridge 启动完成（默认鼠标模式），辅助功能权限: \(trusted ? "已授权" : "未授权")")
        refreshStatusUI()
        modeHUD.show(message: "🖱 鼠标模式已开启（方向键移光标 · OK 左键 · 返回右键 · 按右下角信号源键切普通模式）")

        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.keyMonitor.retryAfterPermissionChange()
            self?.refreshStatusUI()
        }
        accessibilityPollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard forwardingLock != nil else { return }
        DistributedNotificationCenter.default().removeObserver(self, name: Self.duplicateLaunch, object: nil)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        accessibilityPollTimer?.invalidate()
        cancelDictation()
        mouseController.stopMoving()
        keyMonitor.stop()
        voiceMonitor.stop()
        BridgeLogger.shared.log("ChromecastRemoteBridge 已退出")
    }

    private func menuItem(_ title: String, _ action: Selector? = nil, icon: String? = nil, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if action != nil { item.target = self }
        if let icon { item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
        return item
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusBarIcon()

        for item in [correctDictationItem, retryDictationItem, recoverDictationItem] { item.isHidden = true }
        statusMenuItem.isEnabled = false
        lastKeyMenuItem.isEnabled = false
        enabledMenuItem.state = viewModel.isForwardingEnabled ? .on : .off
        mouseModeMenuItem.state = viewModel.isMouseMode ? .on : .off
        launchAtLoginMenuItem.state = (try? AppPaths.hasLoginItem()) == true ? .on : .off

        let advanced = menuItem("高级", icon: "gearshape.2")
        let submenu = NSMenu()
        submenu.items = [
            menuItem("编辑按键配置文件", #selector(openKeymapFile), icon: "doc.text"),
            menuItem("重新载入配置", #selector(reloadKeymap), icon: "arrow.clockwise"),
            menuItem("查看运行日志", #selector(openLogFile), icon: "terminal")
        ]
        advanced.submenu = submenu
        let menu = NSMenu()
        menu.items = [
            statusMenuItem, lastKeyMenuItem, correctDictationItem, retryDictationItem, recoverDictationItem, .separator(),
            menuItem("偏好设置与按键映射...", #selector(openSettingsWindow), icon: "slider.horizontal.3", key: ","),
            mouseModeMenuItem, enabledMenuItem, accessibilityMenuItem, .separator(),
            launchAtLoginMenuItem, advanced, .separator(), menuItem("退出遥控器助手", #selector(quitApp), icon: "power", key: "q")
        ]
        statusItem.menu = menu
    }

    private var pairedKeys: [String: UUID] = [:]

    fileprivate func chooseMicrophone(_ id: UUID) {
        viewModel.awaitingKeyBinding = false
        voiceMonitor.selectDevice(id)
    }

    fileprivate func beginKeyBinding() { viewModel.awaitingKeyBinding.toggle() }

    private func keyMatchesMicrophone() -> Bool {
        ChromecastRemote.keyMatchesMicrophone(source: keyMonitor.sourceIdentity, microphone: voiceMonitor.activeDevice,
                                             paired: pairedKeys, keyCount: keyMonitor.readyIdentities.count,
                                             voiceCount: voiceMonitor.availableDevices.count)
    }

    private func setupMonitors() {
        voiceMonitor.onDevicesChanged = { [weak self] devices in self?.viewModel.voiceDevices = devices }
        keyMonitor.onRemoteWake = { [weak self] in self?.voiceMonitor.remoteDidWake() }
        keyMonitor.onStatusChanged = { [weak self] state in
            guard let self else { return }
            self.viewModel.keyState = state
            self.viewModel.keyDeviceCount = self.keyMonitor.readyIdentities.count
            self.pairedKeys = self.pairedKeys.filter { self.keyMonitor.readyIdentities.contains($0.key) }
            self.voiceMonitor.refreshDevices()
            self.refreshStatusUI()
        }

        keyMonitor.onUsageReceived = { [weak self] usage, isRepeat in
            self?.handleHIDUsage(usage, isRepeat: isRepeat)
        }

        keyMonitor.onUsageReleased = { [weak self] usage in
            self?.handleHIDUsageRelease(usage)
        }

        voiceMonitor.onConnectionChanged = { [weak self] ready in
            self?.viewModel.voiceConnected = ready
            self?.viewModel.activeVoice = self?.voiceMonitor.activeDevice
            if !ready { self?.viewModel.awaitingKeyBinding = false }
            self?.refreshStatusUI()
        }
        voiceMonitor.onFirstAudio = { [weak self] in
            guard let self, self.dictationPhase == .recording else { return }
            self.voiceOverlay.showRecording()
            self.viewModel.lastSignalSummary = "遥控器麦克风 → 正在聆听..."
        }
        voiceMonitor.onVoicePressed = { [weak self] in
            self?.handleVoiceButton()
        }

        voiceMonitor.onVoiceReleased = { [weak self] in
            self?.handleVoiceButtonRelease()
        }

        voiceMonitor.onStreamEnded = { [weak self] interruption in
            self?.stopRemoteDictation(interruption: interruption)
        }

        dictation.onCapacityReached = { [weak self] in self?.stopRemoteDictation(interruption: "待识别录音已满") }
        dictation.onSetupRequired = { [weak self] in self?.stopRemoteDictation(interruption: $0) }
        dictation.onPreview = { [weak self] text in
            guard let self, self.dictationPhase == .recording else { return }
            self.voiceOverlay.updateTranscript(text, stablePrefix: self.dictation.stablePrefix)
        }

        voiceOverlay.model.onFinishAndPaste = { [weak self] in
            self?.stopRemoteDictation()
        }
        voiceOverlay.model.onCancel = { [weak self] in self?.cancelCurrentRecording() }
        voiceOverlay.model.onRetry = { [weak self] in self?.retryLastDictation() }
        voiceOverlay.model.onModelDownload = { [weak self] proposed in
            guard let self else { return }
            guard let model = QwenModelStore.suggestedDownload(preferred: proposed, store: QwenModelStore.store(for:)) else {
                self.voiceOverlay.present(.notice("本地模型已就绪，按语音键重试"))
                return
            }
            self.viewModel.downloadToShow = model
            QwenModelStore.store(for: model).downloadForDictation()
            self.voiceOverlay.hideImmediately()
            self.openSettingsWindow()
        }
        voiceOverlay.model.onKeep = { [weak self] in
            self?.cancelRetry()
            self?.voiceOverlay.hideImmediately()
        }
        voiceOverlay.model.onReplace = { [weak self] in self?.replaceWithCandidate() }
        voiceOverlay.model.onCopyCandidate = { [weak self] in
            guard let self else { return }
            self.expireDictation()
            guard let text = self.recent?.candidate else { return }
            if self.copyDictation(text) { self.voiceOverlay.present(.notice("已复制新结果")) }
            else { self.showCandidate(note: "复制失败，请重试") }
        }
        voiceOverlay.model.onChooseCaret = { [weak self] turn in
            guard let self else { return }
            self.expireDictation()
            guard let entry = self.recovery.entries.first(where: { $0.turn == turn }) else { return }
            let destination = DictationTarget.Destination.capture()
            self.voiceOverlay.showWriting(entry.text)
            self.queueDictationResult(turn) { bridge, epoch in
                let delivery = await SystemEventPoster.typeAtChosenCaret(entry.text, to: destination) { bridge.inputGeneration == epoch }
                guard bridge.inputGeneration == epoch else { return }
                if delivery == .confirmed {
                    bridge.recovery.remove(turn: turn)
                    bridge.voiceOverlay.showCompleted(entry.text, canRetry: false)
                } else {
                    if case .interrupted(let rest) = delivery { bridge.recovery.save(rest, turn: turn) }
                    bridge.voiceOverlay.showRecovery(turn: turn, reason: delivery == .dispatched ? .dispatched : .unconfirmed)
                }
            }
        }
        voiceOverlay.model.onCopy = { [weak self] turn in
            guard let self else { return }
            self.expireDictation()
            guard let entry = self.recovery.entries.first(where: { $0.turn == turn }), self.copyDictation(entry.text) else { return }
            self.recovery.remove(turn: turn)
            self.refreshStatusUI()
            self.voiceOverlay.dismissUnconfirmed()
        }

        keyMonitor.start()
        voiceMonitor.start()
    }

    private func handleHIDUsage(_ usage: UInt16, isRepeat: Bool) {
        if consumingBindingKey && usage == 0x0041 { return }
        if viewModel.awaitingKeyBinding {
            if usage == 0x0041, !isRepeat, let key = keyMonitor.sourceIdentity, let mic = voiceMonitor.activeDevice {
                pairedKeys = pairedKeys.filter { $0.value != mic }
                pairedKeys[key] = mic
                consumingBindingKey = true
                viewModel.awaitingKeyBinding = false
                voiceOverlay.present(.notice("已关联这只遥控器"))
            }
            return
        }
        if usage == 0x0224 {
            if consumingDictationBack { return }
            if !isRepeat, dictationPhase == .recording || dictationPhase == .authorizing {
                consumingDictationBack = true
                cancelCurrentRecording()
                return
            }
        }
        let codeKey = String(format: "0x%04X", usage)
        let defaultName = KeymapStore.keyLabel(for: codeKey)
        guard let mapping = viewModel.keymap[codeKey] else {
            let summary = "\(defaultName) (\(codeKey)) → 未配置"
            viewModel.lastSignalSummary = summary
            lastKeyMenuItem.title = "最近按键：\(summary)"
            if !isRepeat {
                BridgeLogger.shared.log("收到未知按键 \(codeKey)，跳过")
            }
            refreshStatusUI()
            return
        }

        // 任何时候按下绑定为「切换鼠标模式」的按键
        if mapping.type.lowercased() == "mode_toggle" {
            if isRepeat { return }
            guard viewModel.isForwardingEnabled else {
                viewModel.lastSignalSummary = "\(mapping.label) (\(codeKey)) → 跳过：转发已暂停"
                refreshStatusUI()
                return
            }
            toggleMouseMode(showHUD: true)
            viewModel.lastSignalSummary = "\(mapping.label) (\(codeKey)) → \(viewModel.isMouseMode ? "已进入鼠标模式" : "已切回普通模式")"
            lastKeyMenuItem.title = "最近按键：\(viewModel.lastSignalSummary)"
            refreshStatusUI()
            return
        }

        // 鼠标模式下接管方向键、OK、返回键
        if viewModel.isMouseMode, let action = mouseController.action(for: usage) {
            if isRepeat { return } // 60fps 平滑移指针由 MouseModeController 自行驱动
            forward(mapping, code: codeKey, isRepeat: false, mouseAction: action)
        } else {
            forward(mapping, code: codeKey, isRepeat: isRepeat)
        }
    }

    private func handleHIDUsageRelease(_ usage: UInt16) {
        if usage == 0x0041 && consumingBindingKey { consumingBindingKey = false; return }
        handleDictationRelease(code: String(format: "0x%04X", usage))
        if usage == 0x0224 { consumingDictationBack = false }
        if (0x0042...0x0045).contains(usage) { mouseController.stopMoving() }
    }

    private func handleVoiceButton() {
        guard let mapping = viewModel.keymap["voice"] else { return }
        if mapping.type.lowercased() == "mode_toggle" {
            if viewModel.isForwardingEnabled { toggleMouseMode(showHUD: true) }
        } else {
            forward(mapping, code: "voice", isRepeat: false)
        }
    }

    private func forward(_ mapping: KeyMapping, code: String, isRepeat: Bool,
                         mouseAction: MouseModeController.Action? = nil) {
        let name = "\(mapping.label) (\(code))"
        if mouseAction == nil, mapping.type.lowercased() == "remote_dictation" {
            if !viewModel.isForwardingEnabled {
                viewModel.lastSignalSummary = "\(name) → 跳过：转发已暂停"
                refreshStatusUI()
            } else if !isRepeat {
                guard code == "voice" || keyMatchesMicrophone() else {
                    voiceOverlay.present(.notice("请在设置中关联当前语音遥控器的按键"))
                    return
                }
                toggleRemoteDictation(code: code)
            }
            return
        }
        guard !isRepeat || mapping.repeatable == true else { return }
        let trusted = SystemEventPoster.isAccessibilityTrusted(prompt: false)
        let outcome: String
        if !viewModel.isForwardingEnabled { outcome = "跳过：转发已暂停" }
        else if mouseAction == nil && mapping.type.lowercased() == "none" { outcome = "不响应" }
        else if !trusted { outcome = "跳过：辅助功能未授权" }
        else if let mouseAction { mouseAction.perform(); outcome = mouseAction.label }
        else { outcome = SystemEventPoster.perform(mapping) ? "已转发" : "按键配置无效" }

        viewModel.lastSignalSummary = "\(name) → \(outcome)"
        lastKeyMenuItem.title = "最近按键：\(viewModel.lastSignalSummary)"
        if !isRepeat {
            let source = mouseAction != nil ? "鼠标模式 \(code)" : (code == "voice" ? "收到语音键" : "收到按键 \(code) (\(mapping.label))")
            BridgeLogger.shared.log("\(source) -> \(outcome)")
        }
        refreshStatusUI()
    }

    private func handleVoiceButtonRelease() {
        handleDictationRelease(code: "voice")
    }

    private func handleDictationRelease(code: String) {
        if let queued = queuedDictationPress, queued.code == code, Date().timeIntervalSince(queued.date) >= 0.45 {
            queuedDictationPress = nil
        }
        guard dictationPressCode == code, let start = dictationStartDate else { return }
        dictationPressCode = nil
        // 按住超过 0.45 秒后松开：自动结束录音并上屏；短按则保持持续聆听直到再次按语音键
        if Date().timeIntervalSince(start) >= 0.45 {
            stopRemoteDictation()
        } else if code == "voice", dictationPhase == .recording {
            // HTT 松键会关闭物理音频流；短按听写需要显式开启后续采集。
            if !voiceMonitor.startMicrophone() { stopRemoteDictation() }
        }
    }

    private func toggleRemoteDictation(code: String) {
        switch dictationPhase {
        case .idle: startRemoteDictation(code: code)
        case .recording: stopRemoteDictation()
        case .authorizing: cancelCurrentRecording()
        case .draining: queuedDictationPress = queuedDictationPress == nil ? (Date(), code) : nil
        }
    }

    private func startRemoteDictation(at press: Date = Date(), code: String) {
        guard viewModel.isForwardingEnabled else { return }
        guard dictation.canBegin else {
            voiceOverlay.present(.notice("正在处理前面的录音，请稍后再说"))
            return
        }
        guard SystemEventPoster.isAccessibilityTrusted() else {
            voiceOverlay.present(.failed("请先授予辅助功能权限，以便输入听写文字"))
            return
        }
        cancelRetry()
        dictationPhase = .authorizing
        dictationStartDate = press
        dictationPressCode = code
        let pause = lastDictationStop.map { press.timeIntervalSince($0) }
        dictationGeneration += 1
        let epoch = dictationGeneration
        voiceOverlay.showPreparing()
        dictationManager.prepare { [weak self] message, hint in
            guard let self, self.dictationGeneration == epoch, self.dictationPhase == .authorizing else { return }
            if let message {
                self.dictationPhase = .idle
                self.dictationStartDate = nil
                self.viewModel.lastSignalSummary = message
                if hint == .none { self.voiceOverlay.present(.notice(message)) }
                else { self.voiceOverlay.showSpeechFailure(message, hint: hint) }
                return
            }
            let vocabulary = self.vocabulary
            let terms = vocabulary.firstPassTerms(enabled: UserDefaults.standard.bool(forKey: DictationVocabulary.firstPassKey))
            let style = UserDefaults.standard.string(forKey: DictationTextStyle.key).flatMap(DictationTextStyle.init(rawValue:)) ?? .chat
            let shortcuts = UserDefaults.standard.data(forKey: DictationShortcut.key).map(DictationShortcut.saved) ?? []
            var expansion: String?
            self.dictation.begin(keepingAudio: self.dictationManager.enhanced && vocabulary.prompt != nil, terms: terms, style: style,
                                 onRawFinal: { expansion = DictationShortcut.expansion(for: $0, in: shortcuts) }) { [weak self] output, segments in
                self?.completeRemoteDictation(output, segments: segments, turn: epoch, pause: pause, style: style, expansion: expansion)
            }
            self.voiceMonitor.onAudioSamples = { [weak self] samples in
                guard let self, !samples.isEmpty else { return }
                self.lastAudioAt = Date()
                self.voiceOverlay.updateLevels(samples)
                self.dictation.append(samples)
            }
            guard self.voiceMonitor.startMicrophone() else {
                self.voiceMonitor.onAudioSamples = nil
                self.dictation.abandonUnopenedTurn()
                self.dictationPhase = .idle
                self.dictationStartDate = nil
                self.voiceOverlay.present(.failed("遥控器麦克风未连接"))
                return
            }
            self.dictationPhase = .recording
            if self.voiceMonitor.hasReceivedAudio { self.voiceOverlay.showRecording() }
            self.dictationManager.warmUp()
            self.lastAudioAt = Date()
            self.viewModel.lastSignalSummary = self.voiceMonitor.hasReceivedAudio ? "遥控器麦克风 → 正在聆听..." : "正在等待遥控器音频"
            self.lastKeyMenuItem.title = "最近按键：🎙 遥控器听写中"
            BridgeLogger.shared.log("开始遥控器麦克风听写")
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                guard let self, Date().timeIntervalSince(self.lastAudioAt) >= 8 else { return }
                self.stopRemoteDictation()
            }
            self.dictationTimeoutTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func stopRemoteDictation(interruption: String? = nil) {
        if dictationPhase == .authorizing { cancelCurrentRecording(); return }
        if let interruption {
            dictation.markInterrupted(interruption)
            destinations.removeValue(forKey: dictationGeneration)
        }
        guard dictationPhase == .recording else { return }
        dictationPhase = .draining
        lastDictationStop = Date()
        if interruption == nil { destinations[dictationGeneration] = DictationTarget.Destination.capture() }
        dictationStartDate = nil
        dictationTimeoutTimer = nil
        voiceOverlay.showFinalizing()
        dictation.prepareToFinish()
        voiceMonitor.stopMicrophone { [weak self] in self?.didDrainMicrophone(commit: true) }
    }

    private func didDrainMicrophone(commit: Bool) {
        guard dictationPhase == .draining else { return }
        dictationPhase = .idle
        if commit { dictation.finish() }
        if let press = queuedDictationPress {
            queuedDictationPress = nil
            startRemoteDictation(at: press.date, code: press.code)
        }
    }

    private func cancelCurrentRecording() {
        let recording = dictationPhase == .recording
        guard recording || dictationPhase == .authorizing else { return }
        dictationGeneration += 1
        dictationPhase = recording ? .draining : .idle
        dictationStartDate = nil
        voiceOverlay.hideImmediately()
        viewModel.lastSignalSummary = "已取消这次听写"
        if recording {
            dictationTimeoutTimer = nil
            dictation.cancelCurrent()
            voiceMonitor.onAudioSamples = nil
            voiceMonitor.stopMicrophone { [weak self] in self?.didDrainMicrophone(commit: false) }
        }
        refreshStatusUI()
    }

    private func cancelDictation() {
        let closing = dictationPhase == .recording || dictationPhase == .draining
        dictationGeneration += 1
        queuedDictationPress = nil
        inputGeneration += 1
        pendingInput?.cancel()
        pendingInput = nil
        deliveringTurn = nil
        cancelRetry()
        closeCorrection()
        recent = nil
        recovery = DictationRecovery()
        destinations.removeAll()
        recoverDictationItem.isHidden = true
        correctDictationItem.isHidden = true
        lastDictationStop = nil
        dictationStartDate = nil
        dictationTimeoutTimer = nil
        dictation.cancel()
        dictationManager.cancel()
        voiceMonitor.onAudioSamples = nil
        if closing {
            dictationPhase = .draining
            voiceMonitor.stopMicrophone { [weak self] in self?.didDrainMicrophone(commit: false) }
        } else { dictationPhase = .idle }
        voiceOverlay.hideImmediately()
    }

    private func completeRemoteDictation(_ output: SpeechOutput, segments: [DictationSegment], turn: Int, pause: TimeInterval?, style: DictationTextStyle, expansion: String? = nil) {
        let destination = destinations.removeValue(forKey: turn)
        dictation.clearIdlePreview()
        guard viewModel.isForwardingEnabled else { return }
        let showStatus = dictationPhase == .idle && dictationGeneration == turn
        switch output {
        case .failed(let message, let recovered, let containsPreview, let hint):
            if let recovered {
                recovery.save(recovered, turn: turn, incomplete: true)
                if showStatus { voiceOverlay.showSpeechFailure(message, hint: hint, recoveredTurn: turn, containsPreview: containsPreview) }
                queueDictationResult(turn) { bridge, _ in
                    bridge.recent = RecentDictation(turn: turn, segments: [], style: style, original: recovered, insertion: nil)
                    bridge.viewModel.lastSignalSummary = "\(message)，可从菜单取回已识别内容"
                }
            } else {
                if showStatus { voiceOverlay.showSpeechFailure(message, hint: hint) }
                viewModel.lastSignalSummary = message
            }
        case .text(let text) where text.isEmpty:
            if showStatus { voiceOverlay.present(.failed("未识别到语音内容")) }
            viewModel.lastSignalSummary = "遥控器麦克风 → 未识别到内容"
        case .text(let transcript):
            let text = expansion ?? transcript
            if showStatus { voiceOverlay.showWriting(text) }
            queueDictationResult(turn) { bridge, epoch in
                let previousTurn = bridge.recent
                let joinClauses = expansion == nil && style == .chat && previousTurn?.style == .chat && previousTurn.map {
                    DictationPunctuation.follows(turn: turn, previous: $0.turn, pause: pause)
                } == true
                var receipt: DictationTarget.Insertion?
                let delivery = await SystemEventPoster.pasteText(text, to: destination, after: previousTurn?.insertion, joinClauses: joinClauses,
                                                                onConfirmed: { receipt = $0 }) { bridge.inputGeneration == epoch }
                guard bridge.inputGeneration == epoch else { return }
                bridge.recent = RecentDictation(turn: turn, segments: expansion == nil ? segments : [], style: expansion == nil ? style : .original, original: text, insertion: receipt)
                let canRetry = bridge.canRetryLastDictation
                if delivery == .confirmed {
                    if bridge.dictationPhase == .idle, bridge.dictationGeneration == turn { bridge.voiceOverlay.showCompleted(text, canRetry: canRetry) }
                    bridge.viewModel.lastSignalSummary = "遥控器听写 → 已输入 \(text.count) 个字符"
                } else {
                    let remaining: String
                    if case .interrupted(let suffix) = delivery { remaining = suffix } else { remaining = text }
                    bridge.recovery.save(remaining, turn: turn)
                    if bridge.dictationPhase == .idle, bridge.dictationGeneration == turn {
                        let reason: DictationRecovery.Reason = delivery == .needsCaret ? .chooseCaret : .unconfirmed
                        bridge.voiceOverlay.showRecovery(turn: turn, reason: reason, canRetry: canRetry)
                    }
                    bridge.viewModel.lastSignalSummary = "写入未确认，可从菜单取回听写"
                }
            }
        }
        BridgeLogger.shared.log("遥控器听写结束")
        refreshStatusUI()
    }

    private func queueDictationResult(_ turn: Int, apply: @escaping @MainActor (AppDelegate, Int) async -> Void) {
        let previous = pendingInput
        let epoch = inputGeneration
        deliveringTurn = turn
        pendingInput = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.inputGeneration == epoch else { return }
            self.expireDictation()
            self.cancelRetry()
            await apply(self, epoch)
            guard self.inputGeneration == epoch else { return }
            if self.deliveringTurn == turn {
                self.deliveringTurn = nil
                self.pendingInput = nil
            }
            self.refreshStatusUI()
        }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    @objc private func sessionBecameInactive(_ note: Notification) {
        cancelDictation()
        refreshStatusUI()
    }

    private func closeCorrection() {
        correctionPanel?.close()
        correctionPanel = nil
    }

    private func expireDictation(at now: ContinuousClock.Instant = .now) {
        recovery.expire(at: now)
        if let last = recent, last.expires <= now {
            cancelRetry()
            recent = nil
            switch voiceOverlay.model.state {
            case .review, .retrying, .completed: voiceOverlay.hideImmediately()
            default: break
            }
        }
        if let turn = voiceOverlay.model.state.recoveryTurn, !recovery.entries.contains(where: { $0.turn == turn }) {
            voiceOverlay.dismissUnconfirmed()
        }
    }

    @objc private func editLastDictation() {
        if let correctionPanel, correctionPanel.contentView != nil {
            correctionPanel.makeKeyAndOrderFront(nil)
            return
        }
        expireDictation()
        guard !dictationBusy, let last = recent else { return }
        cancelRetry()
        closeCorrection()
        let turn = last.turn
        let panel = DictationCorrectionPanel(text: last.original, beforeCorrection: last.beforeCorrection, hasInsertion: last.insertion != nil, apply: { [weak self] text in
            self?.closeCorrection()
            Task { @MainActor in
                guard let self else { return }
                self.expireDictation()
                if self.recent?.turn == turn, self.retryTask == nil, !self.dictationBusy {
                    if text != self.recent?.original { self.recovery.save(text, turn: turn) }
                    self.applyCorrection(text, turn: turn)
                }
                else {
                    self.recovery.save(text, turn: turn)
                    self.voiceOverlay.showRecovery(turn: turn, reason: .unconfirmed)
                    self.refreshStatusUI()
                }
            }
        }, copy: { [weak self] text in
            guard let self else { return }
            self.expireDictation()
            guard self.copyDictation(text) else { return }
            self.recovery.remove(turn: turn)
            self.closeCorrection()
            self.voiceOverlay.present(.notice("已复制修订"))
            self.refreshStatusUI()
        }, cancel: { [weak self] in self?.closeCorrection() })
        correctionPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func retryLastDictation() {
        expireDictation()
        guard retryTask == nil, !dictationBusy, let last = recent, !last.segments.isEmpty else { return }
        let words = vocabulary
        guard let prompt = words.prompt else { voiceOverlay.present(.notice("请先设置听写常用词")); return }
        if last.lastPrompt == prompt, last.candidate != nil { showCandidate(); return }
        voiceOverlay.present(.retrying)
        retryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await DictationPipeline.retry(last.segments, vocabulary: words, style: last.style, decode: self.dictationManager.retry)
            self.expireDictation()
            guard !Task.isCancelled, self.recent?.turn == last.turn else { return }
            self.retryTask = nil
            switch result {
            case .failed(let message, _, _, let hint): self.voiceOverlay.showSpeechFailure(message, hint: hint)
            case .text(let text):
                self.recent?.candidate = text
                self.recent?.lastPrompt = prompt
                self.showCandidate()
            }
        }
    }

    private func showCandidate(note: String? = nil) {
        guard let last = recent, let candidate = last.candidate else { return }
        guard candidate != last.original else { voiceOverlay.present(.notice("重识别结果与原句一致")); return }
        let canReplace = last.insertion?.canReplace == true
        voiceOverlay.present(.review(original: last.original, candidate: candidate, canReplace: canReplace,
                                note: note ?? (canReplace ? nil : "原输入位置未确认，可复制新结果。")))
    }

    private func replaceWithCandidate() {
        guard let last = recent, let text = last.candidate else { return }
        applyCorrection(text, turn: last.turn)
    }

    private func applyCorrection(_ text: String, turn: Int) {
        expireDictation()
        guard retryTask == nil, !dictationBusy,
              let last = recent, last.turn == turn, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let insertion = last.insertion, insertion.canReplace else {
            keepCorrection(text, turn: turn)
            return
        }
        if text == last.original { voiceOverlay.present(.notice("文字未改动")); return }
        voiceOverlay.present(.notice("正在替换原句…"))
        retryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var receipt: DictationTarget.Insertion?
            let replaced = await SystemEventPoster.pasteText(text, replacing: insertion, onConfirmed: { receipt = $0 }) {
                !Task.isCancelled && self.recent?.turn == last.turn
            }
            self.expireDictation()
            guard !Task.isCancelled, self.recent?.turn == last.turn else { return }
            self.retryTask = nil
            if replaced == .confirmed {
                self.recent?.beforeCorrection = last.original
                self.recent?.original = text
                self.recent?.insertion = receipt
                self.recent?.candidate = nil
                self.recent?.lastPrompt = nil
                self.recovery.remove(turn: turn)
                self.voiceOverlay.present(.notice("已替换原句"))
            } else {
                self.keepCorrection(text, turn: turn)
            }
            self.refreshStatusUI()
        }
    }

    private func keepCorrection(_ text: String, turn: Int) {
        if let original = recent?.original, original != text { recent?.beforeCorrection = original }
        recent?.original = text
        recent?.insertion = nil
        recent?.candidate = nil
        recent?.lastPrompt = nil
        recovery.save(text, turn: turn)
        voiceOverlay.showRecovery(turn: turn, reason: .unconfirmed, canRetry: canRetryLastDictation)
        refreshStatusUI()
    }

    @objc private func copyUnconfirmedDictation() {
        expireDictation()
        guard !recovery.entries.isEmpty else { return }
        if copyDictation(recovery.entries.map(\.text).joined(separator: "\n")) {
            recovery = DictationRecovery()
            refreshStatusUI()
            voiceOverlay.dismissUnconfirmed()
        }
    }

    private func copyDictation(_ text: String) -> Bool {
        DictationPasteboard.copy(text, to: .general)
    }

    private func toggleMouseMode(showHUD: Bool) {
        viewModel.isMouseMode.toggle()
        if !viewModel.isMouseMode {
            mouseController.stopMoving()
        }
        mouseModeMenuItem.state = viewModel.isMouseMode ? .on : .off
        updateStatusBarIcon()
        BridgeLogger.shared.log("模式切换: \(viewModel.isMouseMode ? "鼠标模式（飞鼠）" : "普通按键模式")")
        if showHUD {
            modeHUD.show(message: viewModel.isMouseMode
                ? "🖱 鼠标模式已开启（方向键移光标 · OK 左键 · 返回右键）"
                : "⌨️ 已切回普通按键模式")
        }
        refreshStatusUI()
    }

    private func updateStatusBarIcon() {
        guard let button = statusItem.button else { return }
        let symbolName = viewModel.isMouseMode ? "computermouse.fill" : "av.remote"
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Chromecast Remote")
            ?? NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: "Chromecast Remote")
        image?.isTemplate = true
        button.image = image
        button.toolTip = viewModel.isMouseMode
            ? "Chromecast 遥控器（当前：鼠标模式）"
            : "Chromecast 遥控器（当前：普通按键模式）"
    }

    fileprivate func updateKeyMapping(code: String, preset: ActionPreset) {
        let baseName = KeymapStore.keyLabel(for: code)
        guard persistMapping(preset.makeMapping(label: baseName), for: code) else { return }
        BridgeLogger.shared.log("已修改按键映射 \(code) (\(baseName)) -> \(preset.title)")
        refreshStatusUI()
    }

    fileprivate func updateShortcut(code: String, recorded: RecordedShortcut) {
        let name = KeymapStore.keyLabel(for: code)
        var mapping: KeyMapping
        let log: String
        switch recorded {
        case .keyCombo(let key, let modifiers):
            mapping = KeyMapping(label: name, type: "key", keyCode: key, modifiers: modifiers, mediaKey: nil, repeatable: false)
            log = "已录制自定义快捷键"
        case .doubleModifier(let modifier):
            mapping = KeyMapping(label: name, type: "double_modifier", keyCode: nil, modifiers: [modifier], mediaKey: nil, repeatable: false)
            log = "已录制双击修饰键"
        }
        guard let shortcut = mapping.shortcutTitle else { return }
        mapping.label = "\(name) (\(shortcut))"
        guard persistMapping(mapping, for: code) else { return }
        BridgeLogger.shared.log("\(log) \(code) (\(name)) -> \(shortcut)")
        refreshStatusUI()
    }

    private func persistenceFailed(_ error: Error) {
        viewModel.lastSignalSummary = "设置未保存 · " + error.localizedDescription
        voiceOverlay.present(.failed(viewModel.lastSignalSummary))
        refreshStatusUI()
    }

    private func persistMapping(_ mapping: KeyMapping, for code: String) -> Bool {
        do { try KeymapStore.saveMapping(mapping, for: code) }
        catch { persistenceFailed(error); return false }
        viewModel.keymap[code] = mapping
        return true
    }

    fileprivate func resetDefaultKeymap() {
        do { try KeymapStore.save(KeymapStore.defaultMappings) }
        catch { persistenceFailed(error); return }
        viewModel.keymap = KeymapStore.defaultMappings
        BridgeLogger.shared.log("已恢复默认按键映射")
        refreshStatusUI()
    }

    fileprivate func runMuteTest() {
        let trusted = SystemEventPoster.isAccessibilityTrusted(prompt: true)
        refreshStatusUI()
        guard trusted else {
            let alert = NSAlert()
            alert.messageText = "需要先授予「辅助功能」权限"
            alert.informativeText = "请在系统设置 → 隐私与安全性 → 辅助功能 中勾选 ChromecastRemoteBridge，再点击「测试发送静音」。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "去系统设置授权")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                requestAccessibility()
            }
            return
        }
        SystemEventPoster.postMuteTest()
        viewModel.lastSignalSummary = "手动测试 → 已发送系统静音"
        BridgeLogger.shared.log("已执行手动测试发送静音")
        refreshStatusUI()
    }

    private func refreshStatusUI() {
        expireDictation()
        let trusted = SystemEventPoster.isAccessibilityTrusted(prompt: false)
        if let prev = lastTrustedState, prev != trusted {
            BridgeLogger.shared.log("辅助功能权限变更: \(trusted ? "已授权" : "未授权")")
        }
        lastTrustedState = trusted

        let streamText = viewModel.connectionText
        let modeText = viewModel.isForwardingEnabled ? (viewModel.isMouseMode ? "飞鼠模式" : "按键模式") : "已暂停"
        let axText = trusted ? "" : " · 需授权"
        statusMenuItem.title = "\(streamText) · \(modeText)\(axText)"
        accessibilityMenuItem.isHidden = trusted
        correctDictationItem.isHidden = correctionPanel?.contentView == nil && (recent == nil || dictationBusy)
        recoverDictationItem.isHidden = recovery.entries.isEmpty
        recoverDictationItem.title = recovery.entries.contains(where: \.incomplete) ? "复制待取回的听写（含部分识别结果）" : "复制待取回的听写"
        retryDictationItem.isHidden = !canRetryLastDictation || dictationBusy

        if viewModel.isAccessibilityTrusted != trusted { viewModel.isAccessibilityTrusted = trusted }
    }

    @objc private func openSettingsWindow() {
        voiceMonitor.refreshDevices()
        refreshStatusUI()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindowController.showWindow(nil)
        settingsWindowController.window?.makeKeyAndOrderFront(nil)
    }

    @objc fileprivate func toggleEnabled() {
        viewModel.isForwardingEnabled.toggle()
        enabledMenuItem.state = viewModel.isForwardingEnabled ? .on : .off
        if !viewModel.isForwardingEnabled {
            cancelDictation()
            mouseController.stopMoving()
            keyMonitor.resetPressedState()
        }
        BridgeLogger.shared.log("按键转发状态变更: \(viewModel.isForwardingEnabled ? "启用" : "暂停")")
        refreshStatusUI()
    }

    @objc fileprivate func toggleMouseModeAction() {
        toggleMouseMode(showHUD: true)
    }

    @objc fileprivate func requestAccessibility() {
        _ = SystemEventPoster.isAccessibilityTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshStatusUI()
    }

    @objc fileprivate func requestInputMonitoring() {
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openKeymapFile() {
        _ = KeymapStore.loadOrCreate()
        NSWorkspace.shared.open(AppPaths.keymapURL)
    }

    @objc private func openLogFile() {
        NSWorkspace.shared.open(AppPaths.logURL)
    }

    @objc private func reloadKeymap() {
        viewModel.keymap = KeymapStore.loadOrCreate()
        viewModel.lastSignalSummary = KeymapStore.loadWarning ?? "已重新加载按键配置"
        BridgeLogger.shared.log(viewModel.lastSignalSummary)
        refreshStatusUI()
    }

    @objc private func toggleLaunchAtLogin() {
        let agentURL = AppPaths.launchAgentURL
        do {
            if try AppPaths.hasLoginItem(at: agentURL) {
                try FileManager.default.removeItem(at: agentURL)
                launchAtLoginMenuItem.state = .off
                BridgeLogger.shared.log("已关闭开机自动启动")
            } else {
                let executable = try AppPaths.loginExecutable()
                try FileManager.default.createDirectory(at: agentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let plist: [String: Any] = ["Label": "com.marzer.chromecast-remote-bridge",
                                            "ProgramArguments": [executable.path], "RunAtLoad": true, "KeepAlive": false]
                try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: agentURL, options: .atomic)
                launchAtLoginMenuItem.state = .on
                BridgeLogger.shared.log("已开启开机自动启动")
            }
        } catch {
            launchAtLoginMenuItem.state = (try? AppPaths.hasLoginItem(at: agentURL)) == true ? .on : .off
            persistenceFailed(error)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Entry Point

let terminationSources = [SIGINT, SIGTERM].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { NSApp.terminate(nil) }
    source.activate()
    return source
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
withExtendedLifetime(terminationSources) { app.run() }
