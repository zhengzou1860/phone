import SwiftUI

/// 成段的说明文字默认折起来：只占一行标题，点开再看。
struct HelpFold<Content: View>: View {
    private let title: String
    private let content: Content
    @State private var open = false

    init(_ title: String = "说明", @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: 6) {
                content
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .padding(.top, 4)
        } label: {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .tint(.secondary)
    }
}
