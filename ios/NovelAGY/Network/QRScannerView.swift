import AVFoundation
import SwiftUI

struct QRScannerView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @State private var isManualSheetPresented = false
    @State private var manualHost = ""
    @State private var manualPort = "18765"
    @State private var manualToken = ""
    @State private var statusMessage: String?
    @State private var isConnecting = false

    var body: some View {
        let p = theme.palette
        ZStack {
            CameraPreviewRepresentable { handleScannedString($0) }.ignoresSafeArea()
            VStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("连接电脑端 Antigravity").font(.title3.bold()).foregroundColor(.white)
                    Text("打开 Antigravity 中的 NovelAGY 插件并扫描二维码").font(.footnote).foregroundColor(.white.opacity(0.8))
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding().background(.black.opacity(0.55))
                Spacer()
                RoundedRectangle(cornerRadius: 20).stroke(p.accent, lineWidth: 2.5).frame(width: 240, height: 240).background(Color.white.opacity(0.03))
                Spacer()
                VStack(spacing: 12) {
                    if let statusMessage {
                        Text(statusMessage).font(.footnote).foregroundColor(.white).padding(.horizontal, 14).padding(.vertical, 8).background(Color.black.opacity(0.7)).clipShape(Capsule())
                    }
                    Button { isManualSheetPresented = true } label: {
                        Label("手动输入 IP 与 Token", systemImage: "keyboard").font(.subheadline.weight(.medium)).foregroundColor(.white)
                            .padding(.horizontal, 20).padding(.vertical, 12).background(Color.black.opacity(0.65)).clipShape(Capsule())
                    }
                }.padding(.bottom, 40)
            }
        }
        .sheet(isPresented: $isManualSheetPresented) {
            NavigationStack {
                Form {
                    Section("服务器连接信息（支持局域网 IP 或公网 HTTPS 地址）") {
                        TextField("地址 (如 https://1.2.3.4/novelagy 或 192.168.1.10)", text: $manualHost)
                            .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                        TextField("端口 (完整 URL 可留空，默认 18765)", text: $manualPort).keyboardType(.numberPad)
                        TextField("配对 Token", text: $manualToken).autocorrectionDisabled().textInputAutocapitalization(.never)
                    }
                }
                .navigationTitle("手动连接")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { isManualSheetPresented = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("连接") {
                            let pairing = buildManualPairing(rawHost: manualHost, rawPort: manualPort, rawToken: manualToken)
                            isManualSheetPresented = false; connect(with: pairing)
                        }
                        .disabled(manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || manualToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }

    private func handleScannedString(_ raw: String) {
        guard !isConnecting, let data = raw.data(using: .utf8), let pairing = try? JSONDecoder().decode(ServerPairing.self, from: data) else { return }
        connect(with: pairing)
    }

    private func buildManualPairing(rawHost: String, rawPort: String, rawToken: String) -> ServerPairing {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines), tok = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if (host.lowercased().hasPrefix("http://") || host.lowercased().hasPrefix("https://")),
           let c = URLComponents(string: host), let h = c.host, !h.isEmpty {
            let scheme = (c.scheme ?? "http").lowercased()
            return ServerPairing(host: h, port: c.port ?? (scheme == "https" ? 443 : 80), token: tok, name: "Server", scheme: scheme, basePath: (c.path.isEmpty || c.path == "/") ? nil : c.path)
        }
        return ServerPairing(host: host, port: Int(rawPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 18765, token: tok, name: "Server", scheme: "http", basePath: nil)
    }

    private func connect(with pairing: ServerPairing) {
        isConnecting = true; statusMessage = "正在连接 \(pairing.displayAddress)..."
        Task {
            do { try await connection.savePairing(pairing) }
            catch { statusMessage = "连接失败：\(error.localizedDescription)"; isConnecting = false }
        }
    }
}

private struct CameraPreviewRepresentable: UIViewControllerRepresentable {
    let onCodeScanned: (String) -> Void
    func makeUIViewController(context: Context) -> ScannerVC { let vc = ScannerVC(); vc.onCodeScanned = onCodeScanned; return vc }
    func updateUIViewController(_ uiViewController: ScannerVC, context: Context) {}

    final class ScannerVC: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCodeScanned: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var didEmit = false

        override func viewDidLoad() {
            super.viewDidLoad(); view.backgroundColor = .black
            guard let dev = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            if session.canAddOutput(output) { session.addOutput(output); output.setMetadataObjectsDelegate(self, queue: .main); output.metadataObjectTypes = [.qr] }
            let layer = AVCaptureVideoPreviewLayer(session: session); layer.videoGravity = .resizeAspectFill; layer.frame = view.bounds
            view.layer.addSublayer(layer); previewLayer = layer
            DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
        }

        override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); previewLayer?.frame = view.bounds }
        override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); if session.isRunning { session.stopRunning() } }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !didEmit, let str = (metadataObjects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            didEmit = true; onCodeScanned?(str)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { self.didEmit = false }
        }
    }
}
