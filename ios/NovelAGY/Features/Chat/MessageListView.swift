import SwiftUI
import UIKit

struct MessageListView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    let onJumpToReader: (String) -> Void
    let onTapCanvas: () -> Void

    @State private var textSelectionTarget: SelectableTextPayload?
    @State private var autoScrollToBottom = true
    @State private var isBottomVisible = true
    @State private var lastStreamScrollAt: Date = .distantPast
    @State private var scrollScheduleToken = UUID()

    private let bottomAnchorId = "NOVELAGY_CHAT_BOTTOM_ANCHOR"

    var body: some View {
        let p = theme.palette
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    // 使用 VStack 而非 LazyVStack，避免流式长文本估算高度失真导致滚动条跳进底部空白虚空
                    VStack(alignment: .leading, spacing: 18) {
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
                        Color.clear
                            .frame(height: 1)
                            .id(bottomAnchorId)
                            .onAppear {
                                isBottomVisible = true
                            }
                            .onDisappear {
                                isBottomVisible = false
                            }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
                    .padding(.bottom, 14)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onTapCanvas()
                    }
                }
                .background(p.bgCanvas)
                .scrollDismissesKeyboard(.interactively)
                // 用户手动向上翻看历史记录时立刻解除自动置底，绝不强行拉回；滑到底部或点回底按钮后再恢复
                .simultaneousGesture(
                    DragGesture(minimumDistance: 10)
                        .onChanged { value in
                            if value.translation.height > 14 && abs(value.translation.height) > abs(value.translation.width) {
                                autoScrollToBottom = false
                            }
                        }
                        .onEnded { value in
                            if value.translation.height < -14 && isBottomVisible {
                                autoScrollToBottom = true
                            }
                        }
                )
                .onAppear {
                    autoScrollToBottom = true
                    scheduleStableScrollToBottom(proxy: proxy)
                }
                .onChange(of: connection.activeConversationId) { _ in
                    autoScrollToBottom = true
                    scheduleStableScrollToBottom(proxy: proxy)
                }
                .onChange(of: connection.messages.count) { _ in
                    if autoScrollToBottom {
                        scheduleStableScrollToBottom(proxy: proxy)
                    }
                }
                .onChange(of: connection.messages.last?.text.count ?? 0) { _ in
                    if autoScrollToBottom {
                        throttledStreamScrollToBottom(proxy: proxy)
                    }
                }
                .onChange(of: connection.messages.last?.thought.count ?? 0) { _ in
                    if autoScrollToBottom {
                        throttledStreamScrollToBottom(proxy: proxy)
                    }
                }
                .onChange(of: connection.messages.last?.toolCalls.count ?? 0) { _ in
                    if autoScrollToBottom {
                        throttledStreamScrollToBottom(proxy: proxy)
                    }
                }

                if !isBottomVisible && !connection.messages.isEmpty {
                    Button {
                        autoScrollToBottom = true
                        scrollToBottom(proxy: proxy, animated: true)
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.caption.weight(.bold))
                            .foregroundColor(p.textPrimary)
                            .frame(width: 34, height: 34)
                            .background(p.bgElevated.opacity(0.95))
                            .overlay(Circle().stroke(p.borderSubtle, lineWidth: 1))
                            .clipShape(Circle())
                            .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                    }
                    .padding(.trailing, 14)
                    .padding(.bottom, 12)
                    .transition(.opacity)
                }
            }
            .sheet(item: $textSelectionTarget) { payload in
                TextSelectionSheet(text: payload.text)
            }
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo(bottomAnchorId, anchor: .bottom)
            }
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                proxy.scrollTo(bottomAnchorId, anchor: .bottom)
            }
        }
    }

    /// 切回 AGY 页面或切换会话时，等待 VStack 排版完成后稳稳滚回底部
    private func scheduleStableScrollToBottom(proxy: ScrollViewProxy) {
        let token = UUID()
        scrollScheduleToken = token
        for delay in [0.02, 0.12, 0.28] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard scrollScheduleToken == token, autoScrollToBottom else { return }
                scrollToBottom(proxy: proxy, animated: false)
            }
        }
    }

    /// 流式生成期间节流置底，等本帧布局测量完成后滚动，防止动画冲突或跳入空白
    private func throttledStreamScrollToBottom(proxy: ScrollViewProxy) {
        let now = Date()
        guard now.timeIntervalSince(lastStreamScrollAt) >= 0.12 else { return }
        lastStreamScrollAt = now
        DispatchQueue.main.async {
            guard autoScrollToBottom else { return }
            scrollToBottom(proxy: proxy, animated: false)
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
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager
    let message: ChatMessageItem
    let onJumpToReader: (String) -> Void
    let onOpenTextSelector: (String) -> Void
    let onRecall: () -> Void

    @State private var isThoughtExpanded = false
    @State private var isPushingToIGS = false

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
                    ToolCallsCapsuleView(toolCalls: message.toolCalls, palette: p)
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

                if !message.isStreaming, connection.appMode == .igs, !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        guard let sid = connection.selectedIGSSessionId else {
                            onJumpToReader("")
                            return
                        }
                        isPushingToIGS = true
                        // 若紧邻上一条是用户消息，一并带入本回合落盘，再左滑进入右侧 IGS 全屏舞台
                        var prevUser = ""
                        if let idx = connection.messages.firstIndex(where: { $0.id == message.id }), idx > 0 {
                            let prev = connection.messages[idx - 1]
                            if prev.role == "user" { prevUser = prev.text }
                        }
                        Task {
                            defer { isPushingToIGS = false }
                            try? await connection.appendIGSTurn(sessionId: sid, userText: prevUser, assistantText: message.text)
                            onJumpToReader("")
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if isPushingToIGS { ProgressView().scaleEffect(0.7) }
                            Label(isPushingToIGS ? "正在同步到 IGS..." : "在 IGS 舞台演出此楼", systemImage: "sparkles.tv")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundColor(p.accent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(p.bgElevated)
                        .clipShape(Capsule())
                    }
                    .disabled(isPushingToIGS)
                    .padding(.top, 2)
                } else if !message.isStreaming, let modifiedChapter = detectModifiedChapter(from: message.toolCalls) {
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
            if tc.argsSummary.lowercased().contains(".txt") || tc.name.lowercased().contains(".txt") {
                return tc.argsSummary.lowercased().contains(".txt") ? tc.argsSummary : tc.name
            }
        }
        return nil
    }
}

private struct ToolCallsCapsuleView: View {
    let toolCalls: [ToolCallItem]
    let palette: AntigravityPalette

    @State private var isExpanded = false

    private var completedCount: Int {
        toolCalls.filter(\.isCompleted).count
    }

    private var isAnyRunning: Bool {
        toolCalls.contains { !$0.isCompleted }
    }

    private var summaryTitle: String {
        if isAnyRunning, let active = toolCalls.last(where: { !$0.isCompleted }) {
            let shortName = active.name.split(separator: "\n").first.map(String.init) ?? active.name
            return "正在执行：\(shortName.prefix(24)) (\(completedCount)/\(toolCalls.count))"
        }
        return "已调用 \(toolCalls.count) 项工具"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isAnyRunning ? "gearshape.2" : "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(isAnyRunning ? palette.accent : .green)
                    Text(summaryTitle)
                        .font(.caption.weight(.medium))
                        .foregroundColor(palette.textSecondary)
                        .lineLimit(1)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundColor(palette.textSecondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(palette.bgElevated)
                .overlay(Capsule().stroke(palette.borderSubtle, lineWidth: 0.8))
                .clipShape(Capsule())
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(toolCalls) { tc in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: tc.isCompleted ? (tc.isSuccess ? "checkmark.circle.fill" : "xmark.circle.fill") : "gearshape.2")
                                .font(.caption)
                                .foregroundColor(tc.isCompleted ? (tc.isSuccess ? .green : palette.danger) : palette.accent)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tc.name)
                                    .font(.caption.monospaced().weight(.medium))
                                    .foregroundColor(palette.textPrimary)
                                    .lineLimit(2)
                                if !tc.argsSummary.isEmpty {
                                    Text(tc.argsSummary)
                                        .font(.caption2)
                                        .foregroundColor(palette.textSecondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(palette.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(palette.borderSubtle, lineWidth: 0.8)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
                .transition(.opacity)
            }
        }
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
