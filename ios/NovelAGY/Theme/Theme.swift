import SwiftUI
import UIKit

enum AppColorSchemeMode: String, CaseIterable, Identifiable {
    case dark
    case light

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .dark: return "黑夜"
        case .light: return "白天"
        }
    }
}

enum PageTransitionMode: String, CaseIterable, Identifiable {
    case curl
    case slide
    case scroll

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
    let bgCanvas: Color
    let bgSurface: Color
    let bgElevated: Color
    let composerBg: Color
    let textPrimary: Color
    let textSecondary: Color
    let accent: Color
    let borderSubtle: Color
    let userBubble: Color
    let danger: Color
    let isDark: Bool

    let uiBgCanvas: UIColor
    let uiTextPrimary: UIColor
    let uiTextSecondary: UIColor

    // 图 2：Antigravity 2.0 纯中性深黑灰暗色主题（零偏蓝）
    static let dark = AntigravityPalette(
        bgCanvas: Color(hex: 0x0F0F10),
        bgSurface: Color(hex: 0x161617),
        bgElevated: Color(hex: 0x222224),
        composerBg: Color(hex: 0x18181A),
        textPrimary: Color(hex: 0xEDEDEE),
        textSecondary: Color(hex: 0x9A9A9E),
        accent: Color(hex: 0x3B82F6),
        borderSubtle: Color(hex: 0x2A2A2D),
        userBubble: Color(hex: 0x202022),
        danger: Color(hex: 0xEF6461),
        isDark: true,
        uiBgCanvas: UIColor(hex: 0x0F0F10),
        uiTextPrimary: UIColor(hex: 0xEDEDEE),
        uiTextSecondary: UIColor(hex: 0x9A9A9E)
    )

    // 图 3：Antigravity 2.0 纯白 + 极浅中性灰亮色主题
    static let light = AntigravityPalette(
        bgCanvas: Color(hex: 0xFFFFFF),
        bgSurface: Color(hex: 0xF7F7F8),
        bgElevated: Color(hex: 0xEFEFF1),
        composerBg: Color(hex: 0xFFFFFF),
        textPrimary: Color(hex: 0x171718),
        textSecondary: Color(hex: 0x6E6E73),
        accent: Color(hex: 0x2F7CF6),
        borderSubtle: Color(hex: 0xE5E5E7),
        userBubble: Color(hex: 0xF2F2F4),
        danger: Color(hex: 0xD93025),
        isDark: false,
        uiBgCanvas: UIColor(hex: 0xFFFFFF),
        uiTextPrimary: UIColor(hex: 0x171718),
        uiTextSecondary: UIColor(hex: 0x6E6E73)
    )
}

@MainActor
final class ThemeManager: ObservableObject {
    @Published var mode: AppColorSchemeMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "novelagy.themeMode") }
    }
    @Published var fontSize: CGFloat {
        didSet { UserDefaults.standard.set(Double(fontSize), forKey: "novelagy.fontSize") }
    }
    @Published var lineSpacing: CGFloat {
        didSet { UserDefaults.standard.set(Double(lineSpacing), forKey: "novelagy.lineSpacing") }
    }
    @Published var paragraphSpacing: CGFloat {
        didSet { UserDefaults.standard.set(Double(paragraphSpacing), forKey: "novelagy.paragraphSpacing") }
    }
    @Published var firstLineIndent: Bool {
        didSet { UserDefaults.standard.set(firstLineIndent, forKey: "novelagy.firstLineIndent") }
    }
    @Published var horizontalPadding: CGFloat {
        didSet { UserDefaults.standard.set(Double(horizontalPadding), forKey: "novelagy.hPadding") }
    }
    @Published var pageTransition: PageTransitionMode {
        didSet { UserDefaults.standard.set(pageTransition.rawValue, forKey: "novelagy.pageTransition") }
    }
    @Published var autoPageTurnEnabled: Bool {
        didSet { UserDefaults.standard.set(autoPageTurnEnabled, forKey: "novelagy.autoPageTurnEnabled") }
    }
    @Published var autoPageTurnInterval: Double {
        didSet { UserDefaults.standard.set(autoPageTurnInterval, forKey: "novelagy.autoPageTurnInterval") }
    }

    init() {
        let savedMode = UserDefaults.standard.string(forKey: "novelagy.themeMode") ?? AppColorSchemeMode.dark.rawValue
        self.mode = AppColorSchemeMode(rawValue: savedMode) ?? .dark

        let savedSize = UserDefaults.standard.double(forKey: "novelagy.fontSize")
        self.fontSize = savedSize > 10 ? CGFloat(savedSize) : 19

        let savedLine = UserDefaults.standard.double(forKey: "novelagy.lineSpacing")
        self.lineSpacing = savedLine > 2 ? CGFloat(savedLine) : 10

        if UserDefaults.standard.object(forKey: "novelagy.paragraphSpacing") != nil {
            self.paragraphSpacing = CGFloat(UserDefaults.standard.double(forKey: "novelagy.paragraphSpacing"))
        } else {
            self.paragraphSpacing = 12
        }

        self.firstLineIndent = UserDefaults.standard.bool(forKey: "novelagy.firstLineIndent")

        let savedPad = UserDefaults.standard.double(forKey: "novelagy.hPadding")
        self.horizontalPadding = savedPad >= 12 ? CGFloat(savedPad) : 22

        let savedTrans = UserDefaults.standard.string(forKey: "novelagy.pageTransition") ?? PageTransitionMode.curl.rawValue
        self.pageTransition = PageTransitionMode(rawValue: savedTrans) ?? .curl

        self.autoPageTurnEnabled = UserDefaults.standard.bool(forKey: "novelagy.autoPageTurnEnabled")
        let savedAutoSec = UserDefaults.standard.double(forKey: "novelagy.autoPageTurnInterval")
        self.autoPageTurnInterval = savedAutoSec >= 3 ? min(30, savedAutoSec) : 8.0
    }

    var typographySignature: String {
        "\(mode.rawValue)-\(Int(fontSize))-\(Int(lineSpacing))-\(Int(paragraphSpacing))-\(firstLineIndent ? 1 : 0)-\(Int(horizontalPadding))"
    }

    var palette: AntigravityPalette {
        mode == .dark ? .dark : .light
    }

    var preferredColorScheme: ColorScheme {
        mode == .dark ? .dark : .light
    }

    func toggleMode() {
        mode = (mode == .dark) ? .light : .dark
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1.0) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: alpha)
    }
}
