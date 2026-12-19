import SwiftUI
import UIKit
import CoreImage

// MARK: - PairQRSheet (M20)

/// Shows the active connection's pair link as a QR code so another
/// phone can pair by scanning instead of typing. Encodes exactly the
/// URL the bridge prints:
/// nexai://pair?name=...&port=...&token=***&hosts=a,b
struct PairQRSheet: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @Environment(\.dismiss) private var dismiss

    private var pairURLString: String? {
        guard let connection = connectionManager.activeConnection,
              let endpoint = connection.endpoints.first,
              let token = KeychainStore.read(account: connection.id.uuidString),
              !token.isEmpty else { return nil }
        let hosts = connection.endpoints.map(\.host).joined(separator: ",")
        var components = URLComponents()
        components.scheme = "nexai"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "name", value: connection.name),
            URLQueryItem(name: "port", value: String(endpoint.port)),
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "hosts", value: hosts),
        ]
        return components.url?.absoluteString
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: Spacing.lg) {
                if let urlString = pairURLString,
                   let image = QRCode.image(for: urlString) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 240, height: 240)
                        .padding(Spacing.md)
                        .background(Color.white,
                                    in: RoundedRectangle(cornerRadius: Radii.card,
                                                         style: .continuous))
                    Text("Scan this with the phone you want to connect. Nex AI opens and pairs automatically.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else {
                    EmptyStateView(systemImage: "qrcode",
                                   title: "Nothing to share yet",
                                   message: "Connect to a laptop first — its pair link (with the token) becomes this QR code.")
                }
            }
            .padding()
            .navigationTitle("Pairing QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - QRCode

/// Minimal QR generator: Core Image's CIQRCodeGenerator, no packages
/// (TASK.md: Apple frameworks only).
enum QRCode {
    static func image(for string: String, scale: CGFloat = 8) -> UIImage? {
        guard let data = string.data(using: .utf8) else { return nil }
        let filter = CIFilter(name: "CIQRCodeGenerator")
        filter?.setValue(data, forKey: "inputMessage")
        filter?.setValue("M", forKey: "inputCorrectionLevel")
        guard let ciImage = filter?.outputImage else { return nil }
        let scaled = ciImage.transformed(
            by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = CIContext().createCGImage(scaled,
                                                      from: scaled.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}