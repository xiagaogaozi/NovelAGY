import SwiftUI
import UIKit

struct MessageListView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    let onJumpToReader: (String) -> Void
    let onTapCanvas: () -> Void

    @State private var textSelectionTarget: SelectableTextPayload?

    var body: some View {
        let p = theme.palette
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if connection.messages.isEmpty {
                        emptyPlaceholder(p: p)
                    } else {
                        ForEach(connection.messages) { msg in
                            MessageBubbleView(
                                message: msg,
                                onJumpToReader: onJumpToReader,
                                onOpenTextSelector: { text in
                                    textSelectionTarget = SelectableTextPayload(text: text)
                                },
                                onRecall: {
                                    Task { await connection.recallMessage(messageId: msg.id) }
                                }
                            )
                            .id(msg.id)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 20)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, minHeight: 420, alignment: .topLeading)
                .contentShape(Rectangle())
                .onTapGesture {
                    onTapCanvas()
                }
            }
            .background(p.bgCanvas)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: connection.messages.count) { _ in
                if let lastId = connection.messages.last?.id {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }
            .onChange(of: connection.messages.last?.text) { _ in
                if let lastId = connection.messages.last?.id {
                    proxy.scrollTo(lastId, anchor: .bottom)
                }
            }
            .sheet(item: $textSelectionTarget) { payload in
                TextSelectionSheet(text: payload.text)
            }
        }
    }

    @ViewBuilder
    private func emptyPlaceholder(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Spacer().frame(height: 40)
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.title2)
                    .foregroundColor(p.accent)
                Text("Antigravity 创作助手")
                    .font(.title3.weight(.semibold))
                    .foregroundColor(p.textPrimary)
            }
            Text("当前工作区已绑定电脑本地小说目录。你可以直接让 AGY 参考《参考书籍与设定》和《参考文风》续写新章、推演剧情，或在阅读器长按段落发送改稿意见。")
                .font(.subheadline)
                .foregroundColor(p.textSecondary)
                .lineSpacing(5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
    }
}

private struct MessageBubbleView: View {
    @EnvironmentObject var theme: ThemeManager
    let message: ChatMessageItem
    let onJumpToReader: (String) -> Void
    let onOpenTextSelector: (String) -> Void
    let onRecall: () -> Void

    @State private var isThoughtExpanded = false

    var body: some View {
        let p = theme.palette
        if message.role == "user" {
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .trailing, spacing: 8) {
                    if let ex = message.excerptContext {
                        ExcerptQuoteCard(excerpt: ex, palette: p)
                    }
                    if !message.attachmentNames.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(message.attachmentNames.enumerated()), id: \.offset) { _, name in
                                    HStack(spacing: 4) {
                                        Image(systemName: name.lowercased().contains(".zip") ? "doc.zipper" : "paperclip")
                                            .font(.caption2)
                                        Text(name)
                                            .font(.caption)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    .foregroundColor(p.accent)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .frame(maxWidth: 220)
                                    .background(p.bgElevated)
                                    .clipShape(Capsule())
                                }
                            }
                        }
                        .frame(maxWidth: 280, alignment: .trailing)
                    }
                    if !message.text.isEmpty {
                        Text(message.text)
                            .font(.body)
                            .foregroundColor(p.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(p.userBubble)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .contextMenu {
                                Button {
                                    UIPasteboard.general.string = message.text
                                } label: {
                                    Label("复制消息", systemImage: "doc.on.doc")
                                }
                                Button {
                                    onOpenTextSelector(message.text)
                                } label: {
                                    Label("选择文字复制", systemImage: "selection.pin.in.out")
                                }
                                Button(role: .destructive) {
                                    onRecall()
                                } label: {
                                    Label("撤回消息", systemImage: "arrow.uturn.backward")
                                }
                            }
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkle")
                        .font(.caption.weight(.bold))
                        .foregroundColor(p.accent)
                    Text("Antigravity")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(p.textSecondary)
                    if message.isStreaming {
                        ProgressView()
                            .scaleEffect(0.7)
                    }
                    Spacer()
                }

                if !message.thought.isEmpty {
                    DisclosureGroup(
                        isExpanded: $isThoughtExpanded,
                        content: {
                            Text(message.thought)
                                .font(.caption)
                                .foregroundColor(p.textSecondary)
                                .lineSpacing(4)
                                .padding(.top, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        },
                        label: {
                            HStack(spacing: 6) {
                                Image(systemName: "brain.head.profile")
                                    .font(.caption)
                                Text(message.isStreaming && message.text.isEmpty ? "正在思考..." : "思考过程")
                                    .font(.caption.weight(.medium))
                            }
                            .foregroundColor(p.textSecondary)
                        }
                    )
                    .padding(10)
                    .background(p.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if !message.toolCalls.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(message.toolCalls) { tc in
                            HStack(spacing: 8) {
                                Image(systemName: tc.isCompleted ? (tc.isSuccess ? "checkmark.circle.fill" : "xmark.circle.fill") : "gearshape.2")
                                    .font(.caption)
                                    .foregroundColor(tc.isCompleted ? (tc.isSuccess ? .green : p.danger) : p.accent)
                                Text(tc.name)
                                    .font(.caption.monospaced().weight(.semibold))
                                    .foregroundColor(p.textPrimary)
                                if !tc.argsSummary.isEmpty {
                                    Text(tc.argsSummary)
                                        .font(.caption)
                                        .foregroundColor(p.textSecondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(p.bgSurface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(p.borderSubtle, lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                if !message.text.isEmpty {
                    Text(LocalizedStringKey(message.text))
                        .font(.body)
                        .foregroundColor(p.textPrimary)
                        .lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contextMenu {
                            Button {
                                UIPasteboard.general.string = message.text
                            } label: {
                                Label("复制全文", systemImage: "doc.on.doc")
                            }
                            Button {
                                onOpenTextSelector(message.text)
                            } label: {
                                Label("选择文字复制", systemImage: "selection.pin.in.out")
                            }
                            Button(role: .destructive) {
                                onRecall()
                            } label: {
                                Label("撤回 / 删除此回复", systemImage: "trash")
                            }
                        }
                } else if message.isStreaming && message.thought.isEmpty && message.toolCalls.isEmpty {
                    Text("正在唤醒本机 Antigravity 思考中...")
                        .font(.subheadline)
                        .foregroundColor(p.textSecondary)
                        .contextMenu {
                            Button(role: .destructive) {
                                onRecall()
                            } label: {
                                Label("取消并撤回", systemImage: "xmark.circle")
                            }
                        }
                }

                if !message.isStreaming, let modifiedChapter = detectModifiedChapter(from: message.toolCalls) {
                    Button {
                        onJumpToReader(modifiedChapter)
                    } label: {
                        Label("在阅读器中查看最新章节", systemImage: "book.pages")
                            .font(.caption.weight(.medium))
                            .foregroundColor(p.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(p.bgElevated)
                            .clipShape(Capsule())
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func detectModifiedChapter(from tools: [ToolCallItem]) -> String? {
        for tc in tools.reversed() {
            if tc.argsSummary.lowercased().contains(".txt") {
                return tc.argsSummary
            }
        }
        return nil
    }
}

private struct SelectableTextPayload: Identifiable {
    let id = UUID()
    let text: String
}

private struct TextSelectionSheet: View {
    @EnvironmentObject var theme: ThemeManager
    @Environment(\.dismiss) private var dismiss
    let text: String

    var body: some View {
        let p = theme.palette
        NavigationStack {
            SelectableTextViewRepresentable(text: text, palette: p)
                .padding()
                .background(p.bgCanvas)
                .navigationTitle("自由选择复制")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("复制全部") {
                            UIPasteboard.general.string = text
                            dismiss()
                        }
                    }
                }
        }
    }
}

private struct SelectableTextViewRepresentable: UIViewRepresentable {
    let text: String
    let palette: AntigravityPalette

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.backgroundColor = .clear
        tv.textColor = palette.uiTextPrimary
        tv.font = .systemFont(ofSize: 16)
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        uiView.text = text
        uiView.textColor = palette.uiTextPrimary
    }
}

private struct ExcerptQuoteCard: View {
    let excerpt: ExcerptContext
    let palette: AntigravityPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "text.quote")
                    .font(.caption)
                    .foregroundColor(palette.accent)
                Text(excerpt.chapterTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(palette.accent)
            }
            Text(excerpt.selectedText)
                .font(.caption)
                .foregroundColor(palette.textSecondary)
                .lineLimit(3)
            if !excerpt.instruction.isEmpty {
                Text("意见：\(excerpt.instruction)")
                    .font(.caption.weight(.medium))
                    .foregroundColor(palette.textPrimary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.bgElevated)
        .overlay(
            Rectangle()
                .fill(palette.accent)
                .frame(width: 3),
            alignment: .leading
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
