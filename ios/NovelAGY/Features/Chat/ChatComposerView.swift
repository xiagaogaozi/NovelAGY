import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ChatComposerView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var selectedEffort: String
    @Binding var pendingRewrite: RewriteDraft?
    var isInputFocused: FocusState<Bool>.Binding

    @State private var inputText = ""
    @State private var pendingAttachments: [UploadedAttachment] = []
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showAttachTray = false
    @State private var isPhotoPickerPresented = false
    @State private var isDocumentPickerPresented = false
    @State private var isUploading = false
    @State private var uploadStatusText = "上传中..."
    @State private var uploadError: String?

    private let efforts = ["low", "medium", "high"]

    var body: some View {
        let p = theme.palette
        VStack(spacing: 8) {
            if let uploadError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(p.danger)
                    Text(uploadError)
                        .font(.caption)
                        .foregroundColor(p.danger)
                        .lineLimit(3)
                    Spacer()
                    Button {
                        self.uploadError = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundColor(p.textSecondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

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
                                Text(uploadStatusText)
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
                                Image(systemName: att.originalName.lowercased().hasSuffix(".zip") ? "doc.zipper" : "doc.fill")
                                    .font(.caption)
                                    .foregroundColor(p.accent)
                                Text(att.originalName)
                                    .font(.caption)
                                    .foregroundColor(p.textPrimary)
                                    .lineLimit(1)
                                if let count = att.extractedPaths?.count, count > 0 {
                                    Text("(\(count)文件)")
                                        .font(.caption2)
                                        .foregroundColor(p.textSecondary)
                                }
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

            if showAttachTray {
                HStack(spacing: 10) {
                    Button {
                        showAttachTray = false
                        isPhotoPickerPresented = true
                    } label: {
                        Label("相册图片", systemImage: "photo")
                            .font(.caption.weight(.medium))
                            .foregroundColor(p.textPrimary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(p.bgElevated)
                            .clipShape(Capsule())
                    }

                    Button {
                        showAttachTray = false
                        isDocumentPickerPresented = true
                    } label: {
                        Label("文件 / ZIP", systemImage: "folder")
                            .font(.caption.weight(.medium))
                            .foregroundColor(p.textPrimary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(p.bgElevated)
                            .clipShape(Capsule())
                    }

                    Spacer()
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            VStack(spacing: 8) {
                TextField("向 Antigravity 下达创作或改稿指令...", text: $inputText, axis: .vertical)
                    .focused(isInputFocused)
                    .lineLimit(1...6)
                    .font(.body)
                    .foregroundColor(p.textPrimary)
                    .padding(.horizontal, 4)

                HStack(spacing: 10) {
                    Button {
                        uploadError = nil
                        withAnimation(.easeOut(duration: 0.18)) {
                            showAttachTray.toggle()
                        }
                    } label: {
                        Image(systemName: showAttachTray ? "xmark.circle.fill" : "plus.circle.fill")
                            .font(.title3)
                            .foregroundColor(showAttachTray ? p.accent : p.textSecondary)
                    }

                    Menu {
                        Section("电脑端 AGY 可用模型") {
                            ForEach(connection.availableModels) { m in
                                Button {
                                    connection.selectedModel = m.id
                                } label: {
                                    if connection.selectedModel == m.id {
                                        Label(m.name, systemImage: "checkmark")
                                    } else {
                                        Text(m.name)
                                    }
                                }
                            }
                            Button {
                                Task { await connection.refreshModels(force: true) }
                            } label: {
                                Label("刷新模型列表", systemImage: "arrow.clockwise")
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
                            Text("\(currentModelLabel) · \(selectedEffort)")
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .font(.caption.weight(.medium))
                        .foregroundColor(p.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .frame(maxWidth: 210)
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
        // 挂载在不同子视图层上，彻底避免 SwiftUI presentation 槽位冲突
        .background(
            Color.clear
                .photosPicker(
                    isPresented: $isPhotoPickerPresented,
                    selection: $selectedPhotoItems,
                    maxSelectionCount: 4,
                    matching: .images
                )
        )
        .onChange(of: selectedPhotoItems) { items in
            Task { await handlePickedPhotos(items) }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("收起键盘") {
                    isInputFocused.wrappedValue = false
                }
            }
        }
        .sheet(isPresented: $isDocumentPickerPresented) {
            DocumentPickerRepresentable(
                onPicked: { copiedURLs in
                    isDocumentPickerPresented = false
                    Task { await handleCopiedFiles(copiedURLs) }
                },
                onCancelled: {
                    isDocumentPickerPresented = false
                }
            )
            .ignoresSafeArea()
        }
    }

    private var currentModelLabel: String {
        connection.availableModels.first(where: { $0.id == connection.selectedModel })?.name ?? connection.selectedModel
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
        isInputFocused.wrappedValue = false

        let finalText = trimmed.isEmpty ? (draft?.excerpt.instruction ?? "请参考附件") : trimmed

        Task {
            await connection.sendChatMessage(
                projectId: pid,
                text: finalText,
                model: connection.selectedModel,
                effort: selectedEffort,
                excerptContext: draft?.excerpt,
                attachments: atts
            )
        }
    }

    private func handlePickedPhotos(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        guard let pid = connection.selectedProjectId else {
            uploadError = "请先选择一个小说项目"
            selectedPhotoItems = []
            return
        }
        isUploading = true
        uploadStatusText = "上传图片..."
        uploadError = nil
        defer {
            isUploading = false
            selectedPhotoItems = []
        }
        for item in items {
            do {
                if let data = try await item.loadTransferable(type: Data.self) {
                    let name = "image_\(Int(Date().timeIntervalSince1970)).jpg"
                    let uploaded = try await connection.uploadAttachment(projectId: pid, fileName: name, data: data)
                    pendingAttachments.append(uploaded)
                }
            } catch {
                uploadError = "图片上传失败：\(error.localizedDescription)"
            }
        }
    }

    private func handleCopiedFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        guard let pid = connection.selectedProjectId else {
            uploadError = "请先选择一个小说项目"
            return
        }
        isUploading = true
        uploadError = nil
        defer { isUploading = false }
        for url in urls {
            let name = url.lastPathComponent
            uploadStatusText = "正在上传 \(name)..."
            do {
                let data = try Data(contentsOf: url)
                let uploaded = try await connection.uploadAttachment(projectId: pid, fileName: name, data: data)
                pendingAttachments.append(uploaded)
            } catch {
                uploadError = "\(name) 上传失败：\(error.localizedDescription)"
            }
            try? FileManager.default.removeItem(at: url)
        }
    }
}

private struct DocumentPickerRepresentable: UIViewControllerRepresentable {
    let onPicked: ([URL]) -> Void
    let onCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPicked: onPicked, onCancelled: onCancelled)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // asCopy: true 让系统自动将任意文件/ZIP 复制进沙盒，避开 security-scoped 权限卡顿与回调丢失
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPicked: ([URL]) -> Void
        let onCancelled: () -> Void

        init(onPicked: @escaping ([URL]) -> Void, onCancelled: @escaping () -> Void) {
            self.onPicked = onPicked
            self.onCancelled = onCancelled
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            // 再拷贝一份到受控临时目录，防止 picker 销毁后清理原临时路径
            var safeCopies: [URL] = []
            let fm = FileManager.default
            for url in urls {
                let dst = fm.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)_\(url.lastPathComponent)")
                do {
                    if fm.fileExists(atPath: dst.path) {
                        try fm.removeItem(at: dst)
                    }
                    try fm.copyItem(at: url, to: dst)
                    safeCopies.append(dst)
                } catch {
                    safeCopies.append(url)
                }
            }
            onPicked(safeCopies)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancelled()
        }
    }
}
