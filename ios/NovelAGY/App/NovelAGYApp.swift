import SwiftUI

@main
struct NovelAGYApp: App {
    @StateObject private var connection = ConnectionManager()
    @StateObject private var theme = ThemeManager()

    var body: some Scene {
        WindowGroup {
            RootContainerView()
                .environmentObject(connection)
                .environmentObject(theme)
                .preferredColorScheme(theme.preferredColorScheme)
        }
    }
}

private struct RootContainerView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @State private var activeTab: MainTab = .chat
    @State private var pendingRewrite: RewriteDraft?
    @State private var targetChapterHint: String?

    enum MainTab {
        case chat
        case reader
    }

    var body: some View {
        if connection.pairing == nil {
            QRScannerView()
        } else {
            TabView(selection: $activeTab) {
                AGYChatRootView(pendingRewrite: $pendingRewrite) { chapterHint in
                    targetChapterHint = chapterHint
                    activeTab = .reader
                }
                .tabItem {
                    Label("AGY 对话", systemImage: "sparkles")
                }
                .tag(MainTab.chat)

                NovelReaderView(
                    targetChapterHint: $targetChapterHint,
                    onSendRewriteToAGY: { draft in
                        pendingRewrite = draft
                        activeTab = .chat
                    },
                    onSwitchToChat: {
                        activeTab = .chat
                    }
                )
                .tabItem {
                    Label("小说阅读", systemImage: "book.pages")
                }
                .tag(MainTab.reader)
            }
            .tint(theme.palette.accent)
        }
    }
}
