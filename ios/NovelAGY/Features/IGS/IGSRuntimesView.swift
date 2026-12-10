import Combine
import SwiftUI
import WebKit

/// IGS 沉浸式 Galgame 全屏舞台（三层抽屉的最右侧层）：
/// 直接在原生 WKWebView 中运行作者官方 `app/dist/igs.bundle.js`，与中间 AGY 对话页双向实时同步，
/// 并在屏幕最左边缘保留 22pt 边缘右滑返回手势，不与 IGS 内部卡牌/小手机/对话框手势冲突。
struct IGSRuntimesView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    let isVisible: Bool
    let onDragEdgeBack: (CGFloat) -> Void
    let onEndDragEdgeBack: (CGFloat, CGFloat) -> Void
    let onReturnToChat: () -> Void

    @State private var webReloadToken: Int = 0
    @State private var isLoadingPage: Bool = false
    @State private var loadError: String?
    @State private var isEdgeDragging: Bool = false
    @State private var syncRequestToken: Int = 0

    var body: some View {
        let p = theme.palette
        ZStack(alignment: .leading) {
            if let url = connection.buildIGSHostURL(sessionId: connection.selectedIGSSessionId) {
                IGSWebViewContainer(
                    url: url,
                    sessionId: connection.selectedIGSSessionId ?? "",
                    selectedModel: connection.selectedModel,
                    reloadToken: webReloadToken,
                    syncToken: syncRequestToken,
                    isLoading: $isLoadingPage,
                    loadError: $loadError
                )
                .ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "sparkles.tv")
                        .font(.system(size: 38))
                        .foregroundColor(p.accent)
                    Text("尚未连接主机或未选择 IGS 剧本")
                        .font(.headline)
                        .foregroundColor(p.textPrimary)
                    Button("返回 AGY 对话") {
                        onReturnToChat()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(p.bgCanvas.ignoresSafeArea())
            }

            if isLoadingPage {
                ProgressView("加载 IGS 舞台...")
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(p.bgSurface.opacity(0.92))
                    .clipShape(Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }

            if let loadError {
                VStack(spacing: 12) {
                    Text("加载 IGS 舞台失败")
                        .font(.headline)
                        .foregroundColor(p.textPrimary)
                    Text(loadError)
                        .font(.caption)
                        .foregroundColor(p.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    HStack(spacing: 12) {
                        Button("重试") {
                            self.loadError = nil
                            webReloadToken &+= 1
                        }
                        .buttonStyle(.borderedProminent)
                        Button("返回对话") {
                            onReturnToChat()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(20)
                .background(p.bgSurface)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // 屏幕最左边缘 22pt 专用返回手势区：只拦截贴边右滑，绝不干扰 IGS 舞台内部的点击、卡牌与小手机滑动
            Color.clear
                .frame(width: 22)
                .frame(maxHeight: .infinity)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 10, coordinateSpace: .global)
                        .onChanged { val in
                            let dx = val.translation.width
                            let dy = val.translation.height
                            if !isEdgeDragging {
                                guard dx > 0 && abs(dx) > abs(dy) * 1.1 else { return }
                                isEdgeDragging = true
                            }
                            onDragEdgeBack(max(0, dx))
                        }
                        .onEnded { val in
                            guard isEdgeDragging else { return }
                            isEdgeDragging = false
                            onEndDragEdgeBack(val.translation.width, val.predictedEndTranslation.width)
                        }
                )
        }
        .background(p.bgCanvas.ignoresSafeArea())
        .onReceive(connection.igsUpdatedSubject) { _ in
            syncRequestToken &+= 1
        }
        .onChange(of: isVisible) { visible in
            if visible {
                syncRequestToken &+= 1
            }
        }
        .onChange(of: connection.igsVersionStatus?.version) { _ in
            webReloadToken &+= 1
        }
    }
}

private struct IGSWebViewContainer: UIViewRepresentable {
    let url: URL
    let sessionId: String
    let selectedModel: String
    let reloadToken: Int
    let syncToken: Int
    @Binding var isLoading: Bool
    @Binding var loadError: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.userContentController.add(context.coordinator, name: "novelagyIgs")

        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.allowsBackForwardNavigationGestures = false

        context.coordinator.lastLoadedURL = url
        context.coordinator.lastSessionId = sessionId
        context.coordinator.lastModel = selectedModel
        context.coordinator.lastReloadToken = reloadToken
        context.coordinator.lastSyncToken = syncToken
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self

        if context.coordinator.lastReloadToken != reloadToken || context.coordinator.lastLoadedURL?.host != url.host {
            context.coordinator.lastReloadToken = reloadToken
            context.coordinator.lastLoadedURL = url
            context.coordinator.lastSessionId = sessionId
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
            return
        }

        if context.coordinator.lastModel != selectedModel {
            context.coordinator.lastModel = selectedModel
            let escaped = selectedModel.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
            webView.evaluateJavaScript("window.__NOVELAGY_IGS_BRIDGE__ && window.__NOVELAGY_IGS_BRIDGE__.setModel('\(escaped)');")
        }

        if context.coordinator.lastSessionId != sessionId {
            context.coordinator.lastSessionId = sessionId
            let escaped = sessionId.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
            webView.evaluateJavaScript("window.__NOVELAGY_IGS_BRIDGE__ && window.__NOVELAGY_IGS_BRIDGE__.reloadSession('\(escaped)');")
            return
        }

        if context.coordinator.lastSyncToken != syncToken {
            context.coordinator.lastSyncToken = syncToken
            let escaped = sessionId.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
            webView.evaluateJavaScript("window.__NOVELAGY_IGS_BRIDGE__ && window.__NOVELAGY_IGS_BRIDGE__.reloadSession('\(escaped)');")
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "novelagyIgs")
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        var parent: IGSWebViewContainer
        var lastLoadedURL: URL?
        var lastSessionId: String = ""
        var lastModel: String = ""
        var lastReloadToken: Int = 0
        var lastSyncToken: Int = 0

        init(_ parent: IGSWebViewContainer) {
            self.parent = parent
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.parent.isLoading = true
                self.parent.loadError = nil
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.parent.isLoading = false
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let ns = error as NSError
            if ns.code == NSURLErrorCancelled { return }
            DispatchQueue.main.async {
                self.parent.isLoading = false
                self.parent.loadError = error.localizedDescription
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let ns = error as NSError
            if ns.code == NSURLErrorCancelled { return }
            DispatchQueue.main.async {
                self.parent.isLoading = false
                self.parent.loadError = error.localizedDescription
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            // 预留原生回调（如生成状态、防杀保活联动）
            guard let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }
            if type == "igs_ready" {
                DispatchQueue.main.async {
                    self.parent.isLoading = false
                }
            }
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            guard let topVC = Self.topViewController() else {
                completionHandler()
                return
            }
            let ac = UIAlertController(title: "IGS", message: message, preferredStyle: .alert)
            ac.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
            topVC.present(ac, animated: true)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            guard let topVC = Self.topViewController() else {
                completionHandler(false)
                return
            }
            let ac = UIAlertController(title: "IGS 确认", message: message, preferredStyle: .alert)
            ac.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
            ac.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
            topVC.present(ac, animated: true)
        }

        private static func topViewController() -> UIViewController? {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let win = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            var vc = win?.rootViewController
            while let presented = vc?.presentedViewController {
                vc = presented
            }
            return vc
        }
    }
}
