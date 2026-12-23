import SwiftUI
import UIKit

/// Pictures in questions. They lie in the folder of the chat on the laptop,
/// so every device sees them; this keeps a copy for showing them.
enum PictureStore {
    private static let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 60
        return cache
    }()

    static func file(chat: UUID, path: String) -> URL {
        let folder = (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                      ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("chat-pictures/\(chat.uuidString)", isDirectory: true)
        return folder.appendingPathComponent(path.replacingOccurrences(of: "/", with: "_"))
    }

    static func keep(_ data: Data, chat: UUID, path: String) {
        let file = file(chat: chat, path: path)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    static func thumbnail(chat: UUID, path: String, download: () async throws -> URL) async -> UIImage? {
        let file = file(chat: chat, path: path)
        let key = file.path as NSString
        if let known = memory.object(forKey: key) { return known }
        if !FileManager.default.fileExists(atPath: file.path) {
            guard let url = try? await download(), let data = try? Data(contentsOf: url) else { return nil }
            keep(data, chat: chat, path: path)
        }
        guard let image = UIImage(contentsOfFile: file.path) else { return nil }
        let scale = min(1, 700 / max(image.size.width, image.size.height, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        guard let small = await image.byPreparingThumbnail(ofSize: size) else { return nil }
        memory.setObject(small, forKey: key)
        return small
    }

    /// What the model gets: upright, at most 1600 pixels, as JPEG. Phone
    /// photos are HEIC, which model servers often can't read, and more
    /// pixels only cost time and context.
    static func prepare(_ data: Data) -> Data? {
        UIImage(data: data).flatMap(prepare)
    }

    static func prepare(_ image: UIImage) -> Data? {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        guard pixels.width >= 1, pixels.height >= 1 else { return nil }
        let scale = min(1, 1600 / max(pixels.width, pixels.height))
        let size = CGSize(width: max(1, (pixels.width * scale).rounded()),
                          height: max(1, (pixels.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.85) {
            UIColor.white.setFill()
            $0.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

struct ChatPicture: View {
    let chatID: UUID
    let path: String
    var side: CGFloat = 200
    @EnvironmentObject private var connection: ConnectionManager
    @State private var image: UIImage?
    @State private var missing = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Theme.raised
                    if missing {
                        Image(systemName: "photo").foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                    }
                }
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side > 100 ? 18 : 10, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityLabel("Picture \(path)")
        .task(id: path) {
            image = await PictureStore.thumbnail(chat: chatID, path: path) {
                try await connection.call { try await $0.downloadChatFile(chat: chatID, path: path) }
            }
            missing = image == nil
        }
    }
}

struct CameraView: UIViewControllerRepresentable {
    let onPicture: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let parent: CameraView
        init(_ parent: CameraView) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onPicture(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
