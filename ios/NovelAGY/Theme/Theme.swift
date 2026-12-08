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
    let textPrimary: Color
    let textSecondary: Color
    let accent: Color
    let borderSubtle: Color
    let userBubble: Color
    let danger: Color

    let uiBgCanvas: UIColor
    let uiTextPrimary: UIColor
    let uiTextSecondary: UIColor

    static let dark = AntigravityPalette(
        bgCanvas: Color(hex: 0x131316),
        bgSurface: Color(hex: 0x1C1C21),
        bgElevated: Color(hex: 0x26262D),
        textPrimary: Color(hex: 0xE8EAED),
        textSecondary: Color(hex: 0x9AA0A6),
        accent: Color(hex: 0x8AB4F8),
        borderSubtle: Color(hex: 0x2E2F36),
        userBubble: Color(hex: 0x232834),
        danger: Color(hex: 0xF28B82),
        uiBgCanvas: UIColor(hex: 0x131316),
        uiTextPrimary: UIColor(hex: 0xE8EAED),
        uiTextSecondary: UIColor(hex: 0x9AA0A6)
    )

    static let light = AntigravityPalette(
        bgCanvas: Color(hex: 0xFAFAFB),
        bgSurface: Color(hex: 0xFFFFFF),
        bgElevated: Color(hex: 0xF2F3F5),
        textPrimary: Color(hex: 0x1A1C1E),
        textSecondary: Color(hex: 0x5F6368),
        accent: Color(hex: 0x1A73E8),
        borderSubtle: Color(hex: 0xE3E5E8),
        userBubble: Color(hex: 0xE8F0FE),
        danger: Color(hex: 0xD93025),
        uiBgCanvas: UIColor(hex: 0xFAFAFB),
        uiTextPrimary: UIColor(hex: 0x1A1C1E),
        uiTextSecondary: UIColor(hex: 0x5F6368)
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
