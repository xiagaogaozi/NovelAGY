import SwiftUI
import UIKit

enum AppColorSchemeMode: String, CaseIterable, Identifiable {
    case dark, light
    var id: String { rawValue }
    var displayName: String { self == .dark ? "黑夜" : "白天" }
}

enum PageTransitionMode: String, CaseIterable, Identifiable {
    case curl, slide, scroll
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .curl: return "仿真翻页"
        case .slide: return "左右平移"
        case .scroll: return "上下滚动"
        }
    }
}

struct AntigravityPalette {
    let bgCanvas, bgSurface, bgElevated, composerBg, textPrimary, textSecondary, accent, borderSubtle, userBubble, danger: Color
    let isDark: Bool
    let uiBgCanvas, uiTextPrimary, uiTextSecondary: UIColor

    static let dark = AntigravityPalette(
        bgCanvas: Color(hex: 0x0F0F10), bgSurface: Color(hex: 0x161617), bgElevated: Color(hex: 0x222224),
        composerBg: Color(hex: 0x18181A), textPrimary: Color(hex: 0xEDEDEE), textSecondary: Color(hex: 0x9A9A9E),
        accent: Color(hex: 0x3B82F6), borderSubtle: Color(hex: 0x2A2A2D), userBubble: Color(hex: 0x202022),
        danger: Color(hex: 0xEF6461), isDark: true,
        uiBgCanvas: UIColor(hex: 0x0F0F10), uiTextPrimary: UIColor(hex: 0xEDEDEE), uiTextSecondary: UIColor(hex: 0x9A9A9E)
    )

    static let light = AntigravityPalette(
        bgCanvas: Color(hex: 0xFFFFFF), bgSurface: Color(hex: 0xF7F7F8), bgElevated: Color(hex: 0xEFEFF1),
        composerBg: Color(hex: 0xFFFFFF), textPrimary: Color(hex: 0x171718), textSecondary: Color(hex: 0x6E6E73),
        accent: Color(hex: 0x2F7CF6), borderSubtle: Color(hex: 0xE5E5E7), userBubble: Color(hex: 0xF2F2F4),
        danger: Color(hex: 0xD93025), isDark: false,
        uiBgCanvas: UIColor(hex: 0xFFFFFF), uiTextPrimary: UIColor(hex: 0x171718), uiTextSecondary: UIColor(hex: 0x6E6E73)
    )
}

@MainActor
final class ThemeManager: ObservableObject {
    var onThemeChanged: ((ReaderThemeSyncState) -> Void)?
    private var isApplyingRemote = false
    private(set) var updatedAt: Double = UserDefaults.standard.double(forKey: "novelagy.themeUpdatedAt")

    @Published var mode: AppColorSchemeMode { didSet { UserDefaults.standard.set(mode.rawValue, forKey: "novelagy.themeMode"); notifyMutation() } }
    @Published var fontSize: CGFloat { didSet { UserDefaults.standard.set(Double(fontSize), forKey: "novelagy.fontSize"); notifyMutation() } }
    @Published var lineSpacing: CGFloat { didSet { UserDefaults.standard.set(Double(lineSpacing), forKey: "novelagy.lineSpacing"); notifyMutation() } }
    @Published var paragraphSpacing: CGFloat { didSet { UserDefaults.standard.set(Double(paragraphSpacing), forKey: "novelagy.paragraphSpacing"); notifyMutation() } }
    @Published var firstLineIndent: Bool { didSet { UserDefaults.standard.set(firstLineIndent, forKey: "novelagy.firstLineIndent"); notifyMutation() } }
    @Published var horizontalPadding: CGFloat { didSet { UserDefaults.standard.set(Double(horizontalPadding), forKey: "novelagy.hPadding"); notifyMutation() } }
    @Published var pageTransition: PageTransitionMode { didSet { UserDefaults.standard.set(pageTransition.rawValue, forKey: "novelagy.pageTransition"); notifyMutation() } }
    @Published var autoPageTurnEnabled: Bool { didSet { UserDefaults.standard.set(autoPageTurnEnabled, forKey: "novelagy.autoPageTurnEnabled") } }
    @Published var autoPageTurnInterval: Double { didSet { UserDefaults.standard.set(autoPageTurnInterval, forKey: "novelagy.autoPageTurnInterval"); notifyMutation() } }

    init() {
        let ud = UserDefaults.standard
        mode = AppColorSchemeMode(rawValue: ud.string(forKey: "novelagy.themeMode") ?? "") ?? .dark
        let fs = ud.double(forKey: "novelagy.fontSize"); fontSize = fs > 10 ? CGFloat(fs) : 19
        let ls = ud.double(forKey: "novelagy.lineSpacing"); lineSpacing = ls > 2 ? CGFloat(ls) : 10
        paragraphSpacing = ud.object(forKey: "novelagy.paragraphSpacing") != nil ? CGFloat(ud.double(forKey: "novelagy.paragraphSpacing")) : 12
        firstLineIndent = ud.bool(forKey: "novelagy.firstLineIndent")
        let pad = ud.double(forKey: "novelagy.hPadding"); horizontalPadding = pad >= 12 ? CGFloat(pad) : 22
        pageTransition = PageTransitionMode(rawValue: ud.string(forKey: "novelagy.pageTransition") ?? "") ?? .curl
        autoPageTurnEnabled = ud.bool(forKey: "novelagy.autoPageTurnEnabled")
        let sec = ud.double(forKey: "novelagy.autoPageTurnInterval"); autoPageTurnInterval = sec >= 3 ? min(30, sec) : 8.0
    }

    var typographySignature: String { "\(mode.rawValue)-\(Int(fontSize))-\(Int(lineSpacing))-\(Int(paragraphSpacing))-\(firstLineIndent ? 1 : 0)-\(Int(horizontalPadding))" }
    var palette: AntigravityPalette { mode == .dark ? .dark : .light }
    var preferredColorScheme: ColorScheme { mode == .dark ? .dark : .light }
    func toggleMode() { mode = (mode == .dark) ? .light : .dark }

    func exportSyncState(timestamp: Double? = nil) -> ReaderThemeSyncState {
        ReaderThemeSyncState(
            mode: mode.rawValue, fontSize: Double(fontSize), lineSpacing: Double(lineSpacing),
            paragraphSpacing: Double(paragraphSpacing), firstLineIndent: firstLineIndent,
            horizontalPadding: Double(horizontalPadding), pageTransition: pageTransition.rawValue,
            autoPageTurnInterval: autoPageTurnInterval, updatedAt: timestamp ?? updatedAt
        )
    }

    func applyRemoteTheme(_ remote: ReaderThemeSyncState) {
        isApplyingRemote = true; defer { isApplyingRemote = false }
        updatedAt = remote.updatedAt
        UserDefaults.standard.set(remote.updatedAt, forKey: "novelagy.themeUpdatedAt")
        if let m = AppColorSchemeMode(rawValue: remote.mode) { mode = m }
        if (14...28).contains(remote.fontSize) { fontSize = CGFloat(remote.fontSize) }
        if (2...24).contains(remote.lineSpacing) { lineSpacing = CGFloat(remote.lineSpacing) }
        if (0...36).contains(remote.paragraphSpacing) { paragraphSpacing = CGFloat(remote.paragraphSpacing) }
        firstLineIndent = remote.firstLineIndent
        if (12...36).contains(remote.horizontalPadding) { horizontalPadding = CGFloat(remote.horizontalPadding) }
        if let pt = PageTransitionMode(rawValue: remote.pageTransition) { pageTransition = pt }
        if (3...30).contains(remote.autoPageTurnInterval) { autoPageTurnInterval = remote.autoPageTurnInterval }
    }

    private func notifyMutation() {
        guard !isApplyingRemote else { return }
        let now = Date().timeIntervalSince1970
        updatedAt = now
        UserDefaults.standard.set(now, forKey: "novelagy.themeUpdatedAt")
        onThemeChanged?(exportSyncState(timestamp: now))
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, opacity: alpha)
    }
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1.0) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
