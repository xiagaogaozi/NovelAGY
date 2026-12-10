import Combine
import SwiftUI
import WebKit

/// IGS 沉浸式 Galgame 全屏舞台（三层抽屉的最右侧层）：
/// 直接在原生 WKWebView 中运行作者官方 `app/dist/igs.bundle.js`，与中间 AGY 对话页双向实时同步，
/// 并在屏幕最左边缘保留 22pt 边缘右滑返回手势。
struct IGSRuntimesView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    let isVisible: Bool
    let onDragEdgeBack: (CGFloat) -> Void
    let onEndDragEdgeBack: (CGFloat, CGFloat) -> Void
    let onReturnToChat: () -> Void

    @State private var webReloadToken = 0
    @State private var isLoadingPage = false
    @State private var loadError: String?
    @State private var isEdgeDragging = false
    @State private var syncRequestToken = 0

    var body: some View {
        let p = theme.palette
        ZStack(alignment: .leading) {
            if let url = connection.buildIGSHostURL(sessionId: connection.selectedIGSSessionId) {
                IGSWebViewContainer(
                    url: url, sessionId: connection.selectedIGSSessionId ?? "", selectedModel: connection.selectedModel,
                    reloadToken: webReloadToken, syncToken: syncRequestToken, isLoading: $isLoadingPage, loadError: $loadError
                ).ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "sparkles.tv").font(.system(size: 38)).foregroundColor(p.accent)
                    Text("尚未连接主机或未选择 IGS 剧本").font(.headline).foregroundColor(p.textPrimary)
                    Button("返回 AGY 对话", action: onReturnToChat).buttonStyle(.borderedProminent)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).background(p.bgCanvas.ignoresSafeArea())
            }

            if isLoadingPage {
                ProgressView("加载 IGS 舞台...").padding(.horizontal, 16).padding(.vertical, 10)
                    .background(p.bgSurface.opacity(0.92)).clipShape(Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
            }

            if let loadError {
                VStack(spacing: 12) {
                    Text("加载 IGS 舞台失败").font(.headline).foregroundColor(p.textPrimary)
                    Text(loadError).font(.caption).foregroundColor(p.textSecondary).multilineTextAlignment(.center).padding(.horizontal, 24)
                    HStack(spacing: 12) {
                        Button("重试") { self.loadError = nil; webReloadToken &+= 1 }.buttonStyle(.borderedProminent)
                        Button("返回对话", action: onReturnToChat).buttonStyle(.bordered)
                    }
                }.surfaceCard(p, radius: 16, padding: 20).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Color.clear.frame(width: 22).frame(maxHeight: .infinity).ignoresSafeArea().contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 10, coordinateSpace: .global)
                        .onChanged { val in
                            let dx = val.translation.width, dy = val.translation.height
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
        .onReceive(connection.igsUpdatedSubject) { _ in syncRequestToken &+= 1 }
        .onChange(of: isVisible) { if $0 { syncRequestToken &+= 1 } }
        .onChange(of: connection.igsVersionStatus?.version) { _ in webReloadToken &+= 1 }
    }
}

private struct IGSWebViewContainer: UIViewRepresentable {
    let url: URL
    let sessionId, selectedModel: String
    let reloadToken, syncToken: Int
    @Binding var isLoading: Bool
    @Binding var loadError: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.userContentController.add(context.coordinator, name: "novelagyIgs")

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator; wv.uiDelegate = context.coordinator
        wv.isOpaque = false; wv.backgroundColor = .clear; wv.scrollView.backgroundColor = .clear
        wv.scrollView.contentInsetAdjustmentBehavior = .never; wv.scrollView.bounces = false
        wv.allowsBackForwardNavigationGestures = false

        let c = context.coordinator
        c.lastLoadedURL = url; c.lastSessionId = sessionId; c.lastModel = selectedModel
        c.lastReloadToken = reloadToken; c.lastSyncToken = syncToken
        wv.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        return wv
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let c = context.coordinator; c.parent = self
        if c.lastReloadToken != reloadToken || c.lastLoadedURL?.host != url.host {
            c.lastReloadToken = reloadToken; c.lastLoadedURL = url; c.lastSessionId = sessionId
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)); return
        }
        if c.lastModel != selectedModel {
            c.lastModel = selectedModel
            evalBridge(webView, method: "setModel", arg: selectedModel)
        }
        if c.lastSessionId != sessionId || c.lastSyncToken != syncToken {
            c.lastSessionId = sessionId; c.lastSyncToken = syncToken
            evalBridge(webView, method: "reloadSession", arg: sessionId)
        }
    }

    private func evalBridge(_ wv: WKWebView, method: String, arg: String) {
        let escaped = arg.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        wv.evaluateJavaScript("window.__NOVELAGY_IGS_BRIDGE__ && window.__NOVELAGY_IGS_BRIDGE__.\(method)('\(escaped)');")
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "novelagyIgs")
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        var parent: IGSWebViewContainer
        var lastLoadedURL: URL?
        var lastSessionId = "", lastModel = ""
        var lastReloadToken = 0, lastSyncToken = 0

        init(_ parent: IGSWebViewContainer) { self.parent = parent }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async { self.parent.isLoading = true; self.parent.loadError = nil }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async { self.parent.isLoading = false }
        }
        private func handleFail(_ error: Error) {
            if (error as NSError).code == NSURLErrorCancelled { return }
            DispatchQueue.main.async { self.parent.isLoading = false; self.parent.loadError = error.localizedDescription }
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { handleFail(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { handleFail(error) }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any], (body["type"] as? String) == "igs_ready" {
                DispatchQueue.main.async { self.parent.isLoading = false }
            }
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            presentAlert(title: "IGS", message: message, confirm: false) { _ in completionHandler() }
        }
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            presentAlert(title: "IGS 确认", message: message, confirm: true, done: completionHandler)
        }

        private func presentAlert(title: String, message: String, confirm: Bool, done: @escaping (Bool) -> Void) {
            guard let topVC = Self.topViewController() else { done(false); return }
            let ac = UIAlertController(title: title, message: message, preferredStyle: .alert)
            if confirm { ac.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in done(false) }) }
            ac.addAction(UIAlertAction(title: confirm ? "确定" : "好", style: .default) { _ in done(true) })
            topVC.present(ac, animated: true)
        }

        private static func topViewController() -> UIViewController? {
            let win = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow)
            var vc = win?.rootViewController
            while let p = vc?.presentedViewController { vc = p }
            return vc
        }
    }
}
