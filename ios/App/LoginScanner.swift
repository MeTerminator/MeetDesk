import AVFoundation
import SwiftUI
import VisionKit

struct LoginScanner: View {
  let account: Account
  let login: Login
  @Environment(\.dismiss) private var dismiss
  @State private var camera = false
  @State private var code = ""
  @State private var preview: Preview?
  @State private var message = ""
  @State private var busy = false

  struct Preview: Decodable {
    let name, platform: String
  }

  static func challenge(_ raw: String) -> String? {
    let prefix = "meetdesk:login:"
    guard raw.hasPrefix(prefix), raw.utf8.count == prefix.utf8.count + 43 else { return nil }
    let value = String(raw.dropFirst(prefix.count))
    guard value.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
      || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
    return value
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 20) {
        if let preview {
          Image(systemName: "desktopcomputer").font(.system(size: 52)).foregroundStyle(Color.accentMD)
          Text(preview.name + " (" + preview.platform + ")").font(.title3.bold())
          Text(login.user + " · " + login.server).font(.subheadline)
          Text("核对码  " + code.prefix(6)).font(.title2.monospaced().bold())
          Text("请核对电脑上的核对码。只授权你正在操作的电脑，切勿扫描他人发来的二维码。")
          Button("确认登录") { Task { await send("approve") } }
            .buttonStyle(.borderedProminent).controlSize(.large).disabled(busy)
          Button("拒绝", role: .destructive) { Task { await send("reject") } }.disabled(busy)
        } else if !message.isEmpty {
          Text(message)
          Button("关闭") { dismiss() }
        } else if camera && code.isEmpty {
          Text("请扫描电脑上的 MeetDesk 登录二维码")
          Camera { result in
            guard code.isEmpty else { return }
            guard let result, let value = Self.challenge(result) else {
              message = result == nil ? "相机不可用" : "请扫描 MeetDesk 电脑登录二维码"
              return
            }
            code = value
            Task { await send("preview") }
          }.clipShape(RoundedRectangle(cornerRadius: 20))
        } else {
          ProgressView()
        }
      }.padding(24).multilineTextAlignment(.center)
        .navigationTitle("扫码登录电脑").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("取消") { dismiss() }.disabled(busy) }
    }.interactiveDismissDisabled(busy).task {
      guard DataScannerViewController.isSupported else {
        message = "此设备不支持实时扫码，请在电脑上使用密码登录"
        return
      }
      guard await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable else {
        message = "无法使用相机，请检查系统设置中的相机权限"
        return
      }
      camera = true
    }
  }

  @MainActor private func send(_ action: String) async {
    guard !busy, !account.blocked else { return }
    busy = true
    defer { busy = false }
    do {
      let data = try await account.call("POST", "qr/scan", ["action": action, "code": code])
      if action == "preview" {
        preview = try JSONDecoder().decode(Preview.self, from: data)
      } else {
        preview = nil
        message = action == "approve" ? "已授权，请在电脑上确认账号" : "已拒绝登录"
      }
    } catch {
      preview = nil
      message = (error as? Account.ServiceError)?.status == 410
        ? "二维码已失效，请确认服务器一致并重新获取" : error.localizedDescription
    }
  }

  private struct Camera: UIViewControllerRepresentable {
    let receive: (String?) -> Void
    func makeCoordinator() -> Handler { Handler(receive) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
      let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
        recognizesMultipleItems: false, isHighlightingEnabled: true)
      scanner.delegate = context.coordinator
      DispatchQueue.main.async {
        do { try scanner.startScanning() } catch { receive(nil) }
      }
      return scanner
    }
    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Handler) {
      scanner.stopScanning()
    }
    final class Handler: NSObject, DataScannerViewControllerDelegate {
      let receive: (String?) -> Void
      init(_ receive: @escaping (String?) -> Void) { self.receive = receive }
      func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem],
                       allItems: [RecognizedItem]) {
        guard case .barcode(let barcode)? = items.first else { return }
        scanner.stopScanning()
        receive(barcode.payloadStringValue)
      }
      func dataScanner(_ scanner: DataScannerViewController,
                       becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
        receive(nil)
      }
    }
  }
}
