import SwiftUI

struct DictationVocabularySettings: View {
    @AppStorage(DictationVocabulary.key) private var vocabulary = DictationVocabulary.initial
    @AppStorage(DictationVocabulary.firstPassKey) private var useOnFirstPass = false
    @AppStorage(DictationTextStyle.key) private var style = DictationTextStyle.chat
    @AppStorage(DictationShortcut.key) private var shortcuts = Data()
    @State private var editing = false
    @State private var editingShortcuts = false

    var body: some View {
        let words = DictationVocabulary(vocabulary)
        HStack(spacing: 8) {
            Picker("听写格式", selection: $style) {
                ForEach(DictationTextStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .fixedSize()
            .help("整理成文按句分段，并清理句首的“呃，”")
            Button("听写常用词…") { editing = true }
            Button("长回复口令…") { editingShortcuts = true }
            Group {
                if let error = words.validationError { Text(error) }
                else if words.terms.isEmpty { Text("尚未设置常用词") }
                else { Text(words.firstPassTerms(enabled: useOnFirstPass).isEmpty ? "首遍优先识别已关闭" : "首遍优先识别已开启") }
            }.font(.caption).foregroundStyle(.secondary)
        }
        .controlSize(.small)
        .sheet(isPresented: $editing) {
            DictationVocabularyEditor(draft: vocabulary, useOnFirstPass: useOnFirstPass) { list, enabled in
                vocabulary = list
                useOnFirstPass = enabled
            }
        }
        .sheet(isPresented: $editingShortcuts) {
            DictationShortcutEditor(entries: DictationShortcut.saved(shortcuts)) { shortcuts = $0 }
        }
    }
}

private struct DictationShortcutEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var entries: [DictationShortcut]
    @State private var selected: UUID?
    let save: (Data) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("长回复口令").font(.headline)
            Text("单独说「插入」加口令名称，就会在光标处输入对应正文。").font(.callout)
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading) {
                    List(selection: $selected) {
                        ForEach(entries) { item in Text(item.name.isEmpty ? "新口令" : item.name).tag(item.id) }
                    }.frame(width: 130).accessibilityLabel("口令列表")
                    HStack {
                        Button("新增") { let item = DictationShortcut(); entries.append(item); selected = item.id }
                            .disabled(entries.count >= 32)
                        Button("删除") {
                            entries.removeAll { $0.id == selected }
                            selected = entries.first?.id
                        }.disabled(selected == nil)
                    }
                }
                if let index = entries.firstIndex(where: { $0.id == selected }) {
                    VStack(alignment: .leading) {
                        TextField("口令名称，例如「交付说明」", text: $entries[index].name)
                            .accessibilityLabel("口令名称")
                        Text("输入正文").font(.caption)
                        TextEditor(text: $entries[index].text).accessibilityLabel("输入正文")
                            .border(.secondary.opacity(0.35))
                    }.id(entries[index].id)
                } else {
                    Text("新增口令后，在这里填写正文。").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(height: 175)
            HStack {
                if let error = DictationShortcut.validationError(entries) { Text(error).font(.caption).foregroundStyle(.red) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    guard DictationShortcut.validationError(entries) == nil,
                          let data = try? JSONEncoder().encode(entries) else { return }
                    save(data)
                    dismiss()
                }.disabled(DictationShortcut.validationError(entries) != nil).keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 540).onAppear { selected = entries.first?.id }
    }
}

final class DictationCorrectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    init(text: String, beforeCorrection: String?, hasInsertion: Bool, apply: @escaping (String) -> Void, copy: @escaping (String) -> Void, cancel: @escaping () -> Void) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 440, height: 230),
                   styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "修改上一句听写"
        isReleasedWhenClosed = false
        isRestorable = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        contentView = NSHostingView(rootView: DictationCorrectionView(text: text, beforeCorrection: beforeCorrection, hasInsertion: hasInsertion, apply: apply, copy: copy, cancel: cancel))
        center()
    }

    override func close() {
        contentView = nil
        super.close()
    }
}

private struct DictationCorrectionView: View {
    @State var text: String
    let beforeCorrection: String?
    let hasInsertion: Bool
    let apply: (String) -> Void
    let copy: (String) -> Void
    let cancel: () -> Void
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextEditor(text: $text).focused($editing).autocorrectionDisabled()
                .accessibilityLabel("听写文字")
            HStack {
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                if let beforeCorrection {
                    Button("还原上次修订") { text = beforeCorrection }.disabled(text == beforeCorrection)
                }
                Spacer()
                Button("复制修订", action: { copy(text) })
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(hasInsertion ? "写回原处" : "保留待取回", action: { apply(text) })
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .onAppear { editing = true }
    }
}

struct DictationVocabularyEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: String
    @State var useOnFirstPass: Bool
    let save: (String, Bool) -> Void

    var body: some View {
        let words = DictationVocabulary(draft)
        let hasWords = !words.firstPassTerms(enabled: true).isEmpty
        VStack(alignment: .leading, spacing: 12) {
            Text("听写常用词").font(.headline)
            Text("填入常说的软件名、人名或术语，用换行、逗号或顿号分隔。")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $draft)
                .font(.body).padding(5)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(nsColor: .separatorColor)))
                .accessibilityLabel("听写常用词")
            Toggle("首遍听写优先识别这些词", isOn: Binding(get: { hasWords && useOnFirstPass }, set: { useOnFirstPass = $0 }))
                .disabled(!hasWords)
            HStack {
                Text(words.validationError ?? "已设置 \(words.terms.count) 个词")
                    .font(.caption).foregroundStyle(words.validationError == nil ? Color.secondary : .red)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    save(words.terms.joined(separator: "，"), hasWords && useOnFirstPass)
                    dismiss()
                }
                    .keyboardShortcut(.defaultAction).disabled(words.validationError != nil)
            }
        }
        .padding(20).frame(width: 400, height: 270)
    }
}

struct DictationReviewView: View {
    let original: String
    let candidate: String
    let canReplace: Bool
    let note: String?
    let keep: () -> Void
    let copy: () -> Void
    let replace: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("常用词重识别").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text("原句").font(.caption).foregroundStyle(.secondary)
                    Text(original).foregroundStyle(.secondary)
                    Text("新结果").font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                    Text(candidate)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("保留原句", action: keep)
                Spacer()
                if canReplace {
                    Button("复制新结果", action: copy)
                    Button("替换原句", action: replace).buttonStyle(.borderedProminent)
                } else {
                    Button("复制新结果", action: copy).buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(nsColor: .separatorColor)))
    }
}
