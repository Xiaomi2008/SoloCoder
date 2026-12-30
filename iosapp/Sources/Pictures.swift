import PhotosUI
import SwiftUI

enum Picture {
    /// A photo as sent: at most `side` pixels a side, or it is megabytes on the way.
    static func shrink(_ data: Data, side: CGFloat = 1280) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let scale = min(1, side / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

/// Chooses from the photo library, which asks for no permission.
struct PictureButton: View {
    let chosen: ([Data]) -> Void
    @State private var picks: [PhotosPickerItem] = []

    var body: some View {
        PhotosPicker(selection: $picks, maxSelectionCount: 4, matching: .images) {
            Image(systemName: "photo").font(.title3).frame(width: 32, height: 36)
        }
        .accessibilityLabel("Add a picture")
        .onChange(of: picks) { _, new in
            guard !new.isEmpty else { return }
            picks = []
            Task {
                for pick in new {
                    if let data = try? await pick.loadTransferable(type: Data.self) { chosen([data]) }
                }
            }
        }
    }
}

/// The pictures waiting to be sent.
struct PictureStrip: View {
    @Binding var images: [Data]

    var body: some View {
        if !images.isEmpty {
            ScrollView(.horizontal) {
                HStack {
                    ForEach(Array(images.enumerated()), id: \.offset) { i, data in
                        Image(uiImage: UIImage(data: data) ?? UIImage()).resizable().scaledToFill().frame(width: 60, height: 60)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(alignment: .topTrailing) {
                                Button("Remove picture", systemImage: "xmark.circle.fill") { images.remove(at: i) }
                                    .labelStyle(.iconOnly).foregroundStyle(.white, .black.opacity(0.6)).padding(2)
                            }
                    }
                }
            }
        }
    }
}
