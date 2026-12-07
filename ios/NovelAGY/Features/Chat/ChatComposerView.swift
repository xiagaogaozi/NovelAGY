import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ChatComposerView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var selectedModel: String
    @Binding var selectedEffort: String
    @Binding var pendingRewrite: RewriteDraft?

    @State private var inputText = ""
    @State private var pendingAttachments: [UploadedAttachment] = []
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isFileImporterPresented = false
    @State private var isUploading = false

    private let models = [
        ("flash", "Gemini Flash"),
        ("pro", "Gemini Pro"),
        ("flash_lite", "Flash Lite"),
    ]
    private let efforts = ["low", "medium", "high"]

    var body: some View {
        let p = theme.palette
        VStack(spacing: 8) {
            if let draft = pendingRewrite {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("引用《\(draft.excerpt.chapterTitle)》")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(p.accent)
                        Text(draft.excerpt.selectedText)
                            .font(.caption)
                            .foregroundColor(p.textSecondary)
                            .lineLimit(2)
                        if !draft.excerpt.instruction.isEmpty {
                            Text("意见：\(draft.excerpt.instruction)")
                                .font(.caption2)
                                .foregroundColor(p.textPrimary)
                        }
                    }
                    Spacer()
                    Button {
                        pendingRewrite = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(p.textSecondary)
                    }
                }
                .padding(10)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            if !pendingAttachments.isEmpty || isUploading {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if isUploading {
                            HStack(spacing: 6) {
                                ProgressView().scaleEffect(0.75)
                                Text("上传中...")
                                    .font(.caption)
                                    .foregroundColor(p.textSecondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(p.bgElevated)
                            .clipShape(Capsule())
                        }
                        ForEach(pendingAttachments) { att in
                            HStack(spacing: 6) {
                                Image(systemName: "doc.fill")
                                    .font(.caption)
                                    .foregroundColor(p.accent)
                                Text(att.originalName)
                                    .font(.caption)
                                    .foregroundColor(p.textPrimary)
                                    .lineLimit(1)
                                Button {
                                    pendingAttachments.removeAll { $0.id == att.id }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2)
                                        .foregroundColor(p.textSecondary)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(p.bgElevated)
                            .clipShape(Capsule())
                        }
                    }
                }
            }

            VStack(spacing: 8) {
                TextField("向 Antigravity 下达创作或改稿指令...", text: $inputText, axis: .vertical)
                    .lineLimit(1...6)
                    .font(.body)
                    .foregroundColor(p.textPrimary)
                    .padding(.horizontal, 4)

                HStack(spacing: 10) {
                    Menu {
                        PhotosPicker(selection: $selectedPhotoItems, maxSelectionCount: 4, matching: .images) {
                            Label("选择图片", systemImage: "photo")
                        }
                        Button {
                            isFileImporterPresented = true
                        } label: {
                            Label("选择文件 (TXT/MD/JSON/PDF)", systemImage: "folder")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundColor(p.textSecondary)
                    }

                    Menu {
                        Section("模型") {
                            ForEach(models, id: \.0) { id, label in
                                Button {
                                    selectedModel = id
                                } label: {
                                    if selectedModel == id {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        }
                        Section("思考深度") {
                            ForEach(efforts, id: \.self) { ef in
                                Button {
                                    selectedEffort = ef
                                } label: {
                                    if selectedEffort == ef {
                                        Label(ef, systemImage: "checkmark")
                                    } else {
                                        Text(ef)
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "cpu")
                            Text("\(selectedModel) · \(selectedEffort)")
                        }
                        .font(.caption.weight(.medium))
                        .foregroundColor(p.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(p.bgCanvas)
                        .clipShape(Capsule())
                    }

                    Spacer()

                    if connection.isStreaming {
                        Button {
                            Task { await connection.cancelStreaming() }
                        } label: {
                            Image(systemName: "stop.circle.fill")
                                .font(.title2)
                                .foregroundColor(p.danger)
                        }
                    } else {
                        Button {
                            sendCurrent()
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title2)
                                .foregroundColor(canSend ? p.accent : p.textSecondary.opacity(0.4))
                        }
                        .disabled(!canSend)
                    }
                }
            }
            .padding(12)
            .background(p.bgElevated)
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(p.borderSubtle, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(p.bgSurface)
        .onChange(of: selectedPhotoItems) { items in
            Task { await handlePickedPhotos(items) }
        }
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.plainText, .json, .pdf, .image],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                Task { await handlePickedFiles(urls) }
            }
        }
    }

    private var canSend: Bool {
        guard connection.selectedProjectId != nil else { return false }
        return !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pendingRewrite != nil || !pendingAttachments.isEmpty
    }

    private func sendCurrent() {
        guard let pid = connection.selectedProjectId else { return }
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        let draft = pendingRewrite
        let atts = pendingAttachments

        inputText = ""
        pendingRewrite = nil
        pendingAttachments = []

        let finalText = trimmed.isEmpty ? (draft?.excerpt.instruction ?? "请参考附件") : trimmed

        Task {
            await connection.sendChatMessage(
                projectId: pid,
                text: finalText,
                model: selectedModel,
                effort: selectedEffort,
                excerptContext: draft?.excerpt,
                attachments: atts
            )
        }
    }

    private func handlePickedPhotos(_ items: [PhotosPickerItem]) async {
        guard let pid = connection.selectedProjectId, !items.isEmpty else { return }
        isUploading = true
        defer {
            isUploading = false
            selectedPhotoItems = []
        }
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self) {
                let name = "image_\(Int(Date().timeIntervalSince1970)).jpg"
                if let uploaded = try? await connection.uploadAttachment(projectId: pid, fileName: name, data: data) {
                    pendingAttachments.append(uploaded)
                }
            }
        }
    }

    private func handlePickedFiles(_ urls: [URL]) async {
        guard let pid = connection.selectedProjectId else { return }
        isUploading = true
        defer { isUploading = false }
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                if let uploaded = try? await connection.uploadAttachment(projectId: pid, fileName: url.lastPathComponent, data: data) {
                    pendingAttachments.append(uploaded)
                }
            }
        }
    }
}
