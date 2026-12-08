import SwiftUI

struct ManualEditSheet: View {
    @EnvironmentObject var theme: ThemeManager
    @Environment(\.dismiss) private var dismiss

    let chapterTitle: String
    let originalText: String
    let onSave: (String) async throws -> Void

    @State private var editedText: String
    @State private var isSaving = false
    @State private var errorMsg: String?

    init(chapterTitle: String, originalText: String, onSave: @escaping (String) async throws -> Void) {
        self.chapterTitle = chapterTitle
        self.originalText = originalText
        self.onSave = onSave
        self._editedText = State(initialValue: originalText)
    }

    var body: some View {
        let p = theme.palette
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("正在编辑《\(chapterTitle)》选中段落，保存后将直接写回电脑本地 TXT。")
                    .font(.caption)
                    .foregroundColor(p.textSecondary)

                TextEditor(text: $editedText)
                    .font(.body)
                    .padding(10)
                    .background(p.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(p.borderSubtle, lineWidth: 1))

                if let errorMsg {
                    Text(errorMsg)
                        .font(.caption)
                        .foregroundColor(p.danger)
                }
            }
            .padding()
            .background(p.bgCanvas)
            .navigationTitle("手动修改正文")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中..." : "保存回写") {
                        isSaving = true
                        errorMsg = nil
                        Task {
                            do {
                                try await onSave(editedText)
                                dismiss()
                            } catch {
                                errorMsg = error.localizedDescription
                                isSaving = false
                            }
                        }
                    }
                    .disabled(isSaving || editedText == originalText)
                }
            }
        }
    }
}

struct AGYRewriteSheet: View {
    @EnvironmentObject var theme: ThemeManager
    @Environment(\.dismiss) private var dismiss

    let chapterTitle: String
    let selectedText: String
    let onSubmit: (String) -> Void

    @State private var instruction = ""

    private let quickTags = [
        "增强画面感与细节描写",
        "精简节奏，删除冗余",
        "加强人物对话张力",
        "贴合参考文风重写",
        "扩写心理活动",
    ]

    var body: some View {
        let p = theme.palette
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("选中原文（《\(chapterTitle)》）")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(p.accent)
                    Text(selectedText)
                        .font(.caption)
                        .foregroundColor(p.textSecondary)
                        .lineLimit(4)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 12))

                Text("快捷修改指令")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(p.textSecondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(quickTags, id: \.self) { tag in
                            Button {
                                if instruction.isEmpty {
                                    instruction = tag
                                } else {
                                    instruction += "；\(tag)"
                                }
                            } label: {
                                Text(tag)
                                    .font(.caption)
                                    .foregroundColor(p.accent)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(p.bgElevated)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }

                Text("你的具体修改意见")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(p.textSecondary)

                TextEditor(text: $instruction)
                    .font(.body)
                    .frame(minHeight: 110)
                    .padding(10)
                    .background(p.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(p.borderSubtle, lineWidth: 1))

                Spacer()
            }
            .padding()
            .background(p.bgCanvas)
            .navigationTitle("发给 AGY 重写")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送给 AGY") {
                        onSubmit(instruction.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .disabled(instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

struct ReaderSettingsSheet: View {
    @EnvironmentObject var theme: ThemeManager

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("阅读排版设置")
                    .font(.headline)
                    .foregroundColor(p.textPrimary)
                Spacer()
                Picker("模式", selection: $theme.mode) {
                    ForEach(AppColorSchemeMode.allCases) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 140)
            }

            HStack {
                Text("字号 \(Int(theme.fontSize))")
                    .font(.subheadline)
                    .foregroundColor(p.textSecondary)
                    .frame(width: 72, alignment: .leading)
                Slider(value: $theme.fontSize, in: 14...28, step: 1)
                    .tint(p.accent)
            }

            HStack {
                Text("行距 \(Int(theme.lineSpacing))")
                    .font(.subheadline)
                    .foregroundColor(p.textSecondary)
                    .frame(width: 72, alignment: .leading)
                Slider(value: $theme.lineSpacing, in: 4...24, step: 1)
                    .tint(p.accent)
            }

            HStack {
                Text("段距 \(Int(theme.paragraphSpacing))")
                    .font(.subheadline)
                    .foregroundColor(p.textSecondary)
                    .frame(width: 72, alignment: .leading)
                Slider(value: $theme.paragraphSpacing, in: 0...36, step: 2)
                    .tint(p.accent)
            }

            HStack {
                Text("边距 \(Int(theme.horizontalPadding))")
                    .font(.subheadline)
                    .foregroundColor(p.textSecondary)
                    .frame(width: 72, alignment: .leading)
                Slider(value: $theme.horizontalPadding, in: 12...36, step: 2)
                    .tint(p.accent)
            }

            Toggle(isOn: $theme.firstLineIndent) {
                Text("首行缩进（两字符）")
                    .font(.subheadline)
                    .foregroundColor(p.textPrimary)
            }
            .tint(p.accent)

            VStack(alignment: .leading, spacing: 8) {
                Text("翻页方式")
                    .font(.subheadline)
                    .foregroundColor(p.textSecondary)
                Picker("翻页方式", selection: $theme.pageTransition) {
                    ForEach(PageTransitionMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
        .padding(20)
        .background(p.bgSurface)
        .presentationDetents([.height(430)])
    }
}

struct ChapterSidebarDrawer: View {
    @EnvironmentObject var theme: ThemeManager

    @Binding var isOpen: Bool
    let projectName: String
    let chapters: [ChapterSummary]
    let currentChapterId: String?
    let onSelect: (ChapterSummary) -> Void

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("章节目录")
                        .font(.headline)
                        .foregroundColor(p.textPrimary)
                    Text("《\(projectName)》· 共 \(chapters.count) 章")
                        .font(.caption)
                        .foregroundColor(p.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        isOpen = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline)
                        .foregroundColor(p.textSecondary)
                }
            }
            .padding(16)
            .background(p.bgSurface)

            Divider().background(p.borderSubtle)

            if chapters.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text("暂无 TXT 章节")
                        .font(.subheadline)
                        .foregroundColor(p.textSecondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(chapters) { ch in
                            let isCurrent = ch.id == currentChapterId
                            Button {
                                onSelect(ch)
                                withAnimation(.easeOut(duration: 0.2)) {
                                    isOpen = false
                                }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(ch.title)
                                            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                            .foregroundColor(isCurrent ? p.accent : p.textPrimary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Text("\(ch.charCount) 字")
                                            .font(.caption2)
                                            .foregroundColor(p.textSecondary)
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.bold))
                                            .foregroundColor(p.accent)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(isCurrent ? p.bgElevated : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .padding(.horizontal, 8)
                        }
                    }
                    .padding(.vertical, 10)
                }
            }
        }
        .background(p.bgCanvas)
    }
}
