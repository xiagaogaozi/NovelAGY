import SwiftUI

// MARK: - 统一卡片与输入框样式修饰器（消除全仓 100+ 次重复圆角/描边/阴影样板）

extension View {
    func surfaceCard(_ p: AntigravityPalette, radius: CGFloat = 14, padding: CGFloat = 14) -> some View {
        self
            .padding(padding)
            .background(p.bgSurface)
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(p.borderSubtle, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    func elevatedField(_ p: AntigravityPalette, radius: CGFloat = 10) -> some View {
        self
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(p.bgElevated)
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(p.borderSubtle, lineWidth: 0.8))
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

// MARK: - 通用分段胶囊选择器（替代 5 处重复实现）

struct SegmentedPillBar<Item: Identifiable & Hashable>: View {
    let items: [Item]
    @Binding var selection: Item
    let title: (Item) -> String
    let palette: AntigravityPalette

    var body: some View {
        HStack(spacing: 6) {
            ForEach(items) { item in
                let active = selection == item
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { selection = item }
                } label: {
                    Text(title(item))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundColor(active ? .white : palette.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .padding(.horizontal, 6)
                        .background(active ? palette.accent : palette.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - 通用搜索输入框（替代 4 处重复实现）

struct SearchFieldBar: View {
    @Binding var text: String
    let placeholder: String
    let palette: AntigravityPalette
    var onSubmit: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundColor(palette.textSecondary)
            TextField(placeholder, text: $text)
                .font(.subheadline)
                .foregroundColor(palette.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { onSubmit?() }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(palette.textSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .elevatedField(palette)
    }
}

// MARK: - 状态徽章与指标芯片

struct StatusBadgePill: View {
    let title: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title).font(.caption2.weight(.semibold))
        }
        .foregroundColor(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.14))
        .clipShape(Capsule())
    }
}

struct MetricChip: View {
    let label: String
    let value: String
    let palette: AntigravityPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundColor(palette.textSecondary)
            Text(value).font(.caption.weight(.semibold)).foregroundColor(palette.textPrimary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.bgElevated)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - 共享 Colab GPU 控制状态与统一控制卡片（消除 ReaderSheets 与 AudiobookColabConsoleView 双份重复）

@MainActor
final class ColabControlModel: ObservableObject {
    @Published var status: ColabStatusResponse?
    @Published var isBusy = false
    @Published var isCheckingQuota = false
    @Published var notice: String?
    @Published var isError = false

    func refresh(using connection: ConnectionManager) async {
        do {
            status = try await connection.fetchColabStatus()
        } catch {
            setNotice("状态刷新失败：\(error.localizedDescription)", error: true)
        }
    }

    func start(using connection: ConnectionManager) async {
        isBusy = true; defer { isBusy = false }
        do {
            status = try await connection.startColabRemote()
            setNotice(status?.powerMessage.isEmpty == false ? status!.powerMessage : "已发送开机指令", error: false)
        } catch {
            setNotice("开机失败：\(error.localizedDescription)", error: true)
        }
    }

    func shutdown(using connection: ConnectionManager) async {
        isBusy = true; defer { isBusy = false }
        do {
            status = try await connection.shutdownColabRemote()
            setNotice(status?.powerMessage.isEmpty == false ? status!.powerMessage : "已释放 Colab GPU", error: false)
        } catch {
            setNotice("关机失败：\(error.localizedDescription)", error: true)
        }
    }

    func checkQuota(using connection: ConnectionManager) async {
        isCheckingQuota = true; defer { isCheckingQuota = false }
        do {
            let res = try await connection.refreshColabQuotaRemote()
            if let s = res.status { status = s }
            setNotice(res.message ?? (res.ok ? "额度已刷新" : "查额度失败"), error: !res.ok)
        } catch {
            setNotice("查额度失败：\(error.localizedDescription)", error: true)
        }
    }

    func setNotice(_ msg: String, error: Bool) {
        notice = msg; isError = error
    }
}

struct ColabStatusCardView: View {
    @ObservedObject var model: ColabControlModel
    let connection: ConnectionManager
    let palette: AntigravityPalette
    var compact: Bool = false
    var onOpenConsole: (() -> Void)? = nil

    private var badgeInfo: (String, Color) {
        guard let st = model.status else { return ("未检测", palette.textSecondary) }
        if st.online { return ("GPU 在线", .green) }
        switch st.powerState {
        case "starting": return ("开机中", .orange)
        case "stopping": return ("关机中", .orange)
        case "needs_login": return ("需登录", .red)
        case "error": return ("异常", .red)
        default: return ("已关机", palette.textSecondary)
        }
    }

    var body: some View {
        let info = badgeInfo
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Colab 云端 GPU", systemImage: "cpu.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(palette.textPrimary)
                Spacer()
                StatusBadgePill(title: info.0, color: info.1)
                Button { Task { await model.refresh(using: connection) } } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(palette.textSecondary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
            }

            if let st = model.status {
                HStack(spacing: 8) {
                    MetricChip(label: "显卡", value: st.gpuName.isEmpty ? (st.online ? "GPU" : "未开机") : st.gpuName, palette: palette)
                    MetricChip(
                        label: "显存",
                        value: st.vramTotalMb > 0 ? "\(st.vramUsedMb)/\(st.vramTotalMb)MB" : "-",
                        palette: palette
                    )
                    MetricChip(
                        label: "计算单元",
                        value: st.estimatedRemainingCu.map { String(format: "%.1f CU", $0) }
                            ?? st.cuBalance.map { String(format: "%.1f CU", $0) }
                            ?? "-",
                        palette: palette
                    )
                }
                if !st.powerMessage.isEmpty {
                    Text(st.powerMessage)
                        .font(.caption)
                        .foregroundColor(palette.textSecondary)
                        .lineLimit(compact ? 2 : 3)
                }
            }

            HStack(spacing: 8) {
                Button { Task { await model.start(using: connection) } } label: {
                    Label("开机", systemImage: "power")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color.green.opacity(0.16))
                        .foregroundColor(.green)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(model.isBusy)

                Button { Task { await model.shutdown(using: connection) } } label: {
                    Label("关机", systemImage: "stop.circle")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(palette.danger.opacity(0.14))
                        .foregroundColor(palette.danger)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(model.isBusy)

                Button { Task { await model.checkQuota(using: connection) } } label: {
                    HStack(spacing: 4) {
                        if model.isCheckingQuota { ProgressView().scaleEffect(0.7) }
                        Text("查额度")
                    }
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(palette.bgElevated)
                    .foregroundColor(palette.textPrimary)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(model.isCheckingQuota)
            }

            if let onOpenConsole {
                Button(action: onOpenConsole) {
                    HStack {
                        Label("离线配音工坊与音色工坊", systemImage: "waveform.and.mic")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(palette.textPrimary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(palette.textSecondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(palette.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if let notice = model.notice {
                Text(notice)
                    .font(.caption2)
                    .foregroundColor(model.isError ? palette.danger : .green)
                    .lineLimit(2)
            }
        }
        .surfaceCard(palette)
    }
}
