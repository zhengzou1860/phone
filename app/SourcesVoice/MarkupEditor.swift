import SwiftUI
import UIKit

/// 支持光标/选区绑定的多行输入框，替代 TextEditor 以便节奏/情绪按钮把标记插到光标处。
struct MarkupTextEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    var isFocused: Bool
    var isEditable: Bool = true
    var onFocusChange: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.font = UIFont.preferredFont(forTextStyle: .body)
        tv.backgroundColor = .clear
        tv.textColor = .label
        tv.isEditable = isEditable
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = false
        tv.keyboardDismissMode = .immediately
        tv.textContainerInset = UIEdgeInsets(top: 8, left: 4, bottom: 8, right: 4)
        tv.textContainer.lineFragmentPadding = 0
        tv.autocorrectionType = .no
        tv.autocapitalizationType = .none
        tv.text = text
        tv.selectedRange = clampMarkupRange(selection, length: (text as NSString).length)
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        if uiView.text != text {
            context.coordinator.isUpdating = true
            uiView.text = text
            uiView.selectedRange = clampMarkupRange(selection, length: (text as NSString).length)
            context.coordinator.isUpdating = false
        }
        if uiView.isEditable != isEditable {
            uiView.isEditable = isEditable
        }
        if isFocused && !uiView.isFirstResponder {
            DispatchQueue.main.async {
                if uiView.window != nil && !uiView.isFirstResponder && isEditable {
                    uiView.becomeFirstResponder()
                }
            }
        } else if (!isFocused || !isEditable) && uiView.isFirstResponder {
            DispatchQueue.main.async {
                if uiView.isFirstResponder { uiView.resignFirstResponder() }
            }
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MarkupTextEditor
        var isUpdating = false

        init(_ parent: MarkupTextEditor) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isUpdating else { return }
            let t = textView.text ?? ""
            let ns = t as NSString
            let r = clampMarkupRange(textView.selectedRange, length: ns.length)
            parent.text = t
            parent.selection = r
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isUpdating else { return }
            let ns = (textView.text ?? "") as NSString
            let r = clampMarkupRange(textView.selectedRange, length: ns.length)
            if r != parent.selection {
                parent.selection = r
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.onFocusChange(true)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            parent.onFocusChange(false)
        }
    }
}

func clampMarkupRange(_ r: NSRange, length: Int) -> NSRange {
    if r.location == NSNotFound || r.location < 0 || r.location > length {
        return NSRange(location: length, length: 0)
    }
    let maxLen = length - r.location
    let len = max(0, min(r.length, maxLen))
    return NSRange(location: r.location, length: len)
}

/// 输入框下方的折叠标记面板：输入时自动展开，点按钮把标记插到光标处。
struct MarkupToolbar: View {
    @Binding var text: String
    @Binding var selection: NSRange
    let isFocused: Bool
    var disabled: Bool = false
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: 8) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 58), spacing: 6)],
                          alignment: .leading, spacing: 6) {
                    ForEach(SpeechMarkup.emotionPresets, id: \.tag) { p in
                        Button("[\(p.tag)]") { insertPrefix("[\(p.tag)]") }
                            .disabled(disabled)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(.caption)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Button("拉长 ~") { insertSuffix("~") }
                        Button("重读 *字*") { wrap("*", "*") }
                        Button("轻读 (字)") { wrap("(", ")") }
                        Button("停 0.5s") { insertSuffix("[停 0.5s]") }
                        Button("停 1s") { insertSuffix("[停 1s]") }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .font(.caption)
                    .disabled(disabled)
                }

                Text("点按钮插在光标处；选中文字后点「重读/轻读」会包住选中的字，点情绪会放在选中的字前面。也可直接手打：晚安~、*真的*、(小声)、[停 0.8s]、[温柔]…[恢复]。情绪管到句号/问号/感叹号结束。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 6)
        } label: {
            Text("节奏 / 情绪标记（点按钮插在文字间）")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .tint(.secondary)
        .onAppear { open = isFocused }
        .onChange(of: isFocused) { _, focused in
            withAnimation(.easeInOut(duration: 0.15)) { open = focused }
        }
    }

    private func insertPrefix(_ token: String) {
        guard !disabled else { return }
        let ns = text as NSString
        let r = clampMarkupRange(selection, length: ns.length)
        let selected = ns.substring(with: r)
        text = ns.replacingCharacters(in: r, with: token + selected)
        selection = NSRange(location: r.location + (token as NSString).length, length: r.length)
    }

    private func insertSuffix(_ token: String) {
        guard !disabled else { return }
        let ns = text as NSString
        let r = clampMarkupRange(selection, length: ns.length)
        let selected = ns.substring(with: r)
        text = ns.replacingCharacters(in: r, with: selected + token)
        selection = NSRange(location: r.location + (selected as NSString).length + (token as NSString).length,
                            length: 0)
    }

    private func wrap(_ left: String, _ right: String) {
        guard !disabled else { return }
        let ns = text as NSString
        let r = clampMarkupRange(selection, length: ns.length)
        let selected = ns.substring(with: r)
        text = ns.replacingCharacters(in: r, with: left + selected + right)
        if r.length == 0 {
            selection = NSRange(location: r.location + (left as NSString).length, length: 0)
        } else {
            selection = NSRange(location: r.location + (left as NSString).length,
                                length: (selected as NSString).length)
        }
    }
}
