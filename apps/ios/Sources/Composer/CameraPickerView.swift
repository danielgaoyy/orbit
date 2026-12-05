import ImageIO
import SwiftUI
import UIKit

/// Native `UIImagePickerController` wrapper for capturing camera photos directly from the Composer.
struct CameraPickerView: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let parent: CameraPickerView

        init(_ parent: CameraPickerView) {
            self.parent = parent
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            let captured = info[.originalImage] as? UIImage
            parent.dismiss()
            if let image = captured {
                parent.onCapture(image)
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}

/// Off-main-actor image downscaling, EXIF orientation baking, and byte-size formatting helpers.
enum OrbitAttachmentNormalizer {
    struct NormalizedAttachment: Sendable {
        let uploadData: Data
        let previewData: Data
        let fileExtension: String
        let mimeType: String
    }

    private static let thumbnailMaxDimension: CGFloat = 160

    static func normalizeImageTyped(
        _ image: UIImage,
        maxDimension: CGFloat = 2048,
        quality: CGFloat = 0.85
    ) -> NormalizedAttachment? {
        let originalSize = image.size
        guard originalSize.width > 0, originalSize.height > 0 else { return nil }

        let pixelWidth = originalSize.width * max(1.0, image.scale)
        let pixelHeight = originalSize.height * max(1.0, image.scale)
        let maxSide = max(pixelWidth, pixelHeight)
        let scale = maxSide > maxDimension ? (maxDimension / maxSide) : 1.0
        let targetSize = CGSize(
            width: max(1, (pixelWidth * scale).rounded()),
            height: max(1, (pixelHeight * scale).rounded())
        )

        let hasAlpha = image.cgImage.map(cgImageHasAlpha) ?? false

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        format.opaque = !hasAlpha

        let normalized = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        guard let encoded = encodeImage(normalized, preferPNG: hasAlpha, quality: quality) else {
            return nil
        }

        let thumbScale = maxSide > thumbnailMaxDimension ? (thumbnailMaxDimension / maxSide) : 1.0
        let thumbSize = CGSize(
            width: max(1, (pixelWidth * thumbScale).rounded()),
            height: max(1, (pixelHeight * thumbScale).rounded())
        )
        let thumbImage = UIGraphicsImageRenderer(size: thumbSize, format: format).image { _ in
            normalized.draw(in: CGRect(origin: .zero, size: thumbSize))
        }
        let previewData = (encoded.fileExtension == "png"
            ? thumbImage.pngData()
            : thumbImage.jpegData(compressionQuality: 0.72)) ?? encoded.data

        return NormalizedAttachment(
            uploadData: encoded.data,
            previewData: previewData,
            fileExtension: encoded.fileExtension,
            mimeType: encoded.mimeType
        )
    }

    static func normalizeImageDataTyped(
        _ rawData: Data,
        maxDimension: CGFloat = 2048,
        quality: CGFloat = 0.85
    ) -> NormalizedAttachment? {
        guard !rawData.isEmpty else { return nil }
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        if let source = CGImageSourceCreateWithData(rawData as CFData, sourceOptions as CFDictionary) {
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let pixelWidth = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
            let pixelHeight = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            let sourceMaxSide = max(pixelWidth, pixelHeight)

            let uploadPixelSize: Int = sourceMaxSide > 0
                ? max(1, Int(min(Double(maxDimension), sourceMaxSide).rounded()))
                : max(1, Int(maxDimension.rounded()))

            if let uploadCG = createDownsampledCGImage(from: source, maxPixelSize: uploadPixelSize) {
                let declaredAlpha = props?[kCGImagePropertyHasAlpha] as? Bool
                let hasAlpha = declaredAlpha ?? cgImageHasAlpha(uploadCG)
                let uploadImage = UIImage(cgImage: uploadCG, scale: 1.0, orientation: .up)
                guard let encoded = encodeImage(uploadImage, preferPNG: hasAlpha, quality: quality) else {
                    return nil
                }

                let thumbPixelSize: Int = sourceMaxSide > 0
                    ? max(1, Int(min(Double(thumbnailMaxDimension), sourceMaxSide).rounded()))
                    : Int(thumbnailMaxDimension)
                let previewData: Data
                if let thumbCG = createDownsampledCGImage(from: source, maxPixelSize: thumbPixelSize) {
                    let thumbImage = UIImage(cgImage: thumbCG, scale: 1.0, orientation: .up)
                    previewData = (encoded.fileExtension == "png"
                        ? thumbImage.pngData()
                        : thumbImage.jpegData(compressionQuality: 0.72)) ?? encoded.data
                } else {
                    previewData = encoded.data
                }

                return NormalizedAttachment(
                    uploadData: encoded.data,
                    previewData: previewData,
                    fileExtension: encoded.fileExtension,
                    mimeType: encoded.mimeType
                )
            }
        }

        guard let image = UIImage(data: rawData) else { return nil }
        return normalizeImageTyped(image, maxDimension: maxDimension, quality: quality)
    }

    static func normalizeImage(
        _ image: UIImage,
        maxDimension: CGFloat = 2048,
        quality: CGFloat = 0.85
    ) -> (uploadData: Data, previewData: Data)? {
        guard let result = normalizeImageTyped(image, maxDimension: maxDimension, quality: quality) else {
            return nil
        }
        return (uploadData: result.uploadData, previewData: result.previewData)
    }

    static func normalizeImageData(
        _ rawData: Data,
        maxDimension: CGFloat = 2048,
        quality: CGFloat = 0.85
    ) -> (uploadData: Data, previewData: Data)? {
        guard let result = normalizeImageDataTyped(rawData, maxDimension: maxDimension, quality: quality) else {
            return nil
        }
        return (uploadData: result.uploadData, previewData: result.previewData)
    }

    private static func createDownsampledCGImage(
        from source: CGImageSource,
        maxPixelSize: Int
    ) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func cgImageHasAlpha(_ cgImage: CGImage) -> Bool {
        switch cgImage.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
            return true
        default:
            return false
        }
    }

    private static func encodeImage(
        _ image: UIImage,
        preferPNG: Bool,
        quality: CGFloat
    ) -> (data: Data, fileExtension: String, mimeType: String)? {
        if preferPNG, let png = image.pngData() {
            return (data: png, fileExtension: "png", mimeType: "image/png")
        }
        if let jpeg = image.jpegData(compressionQuality: quality) {
            return (data: jpeg, fileExtension: "jpg", mimeType: "image/jpeg")
        }
        return nil
    }

    static func formatByteCount(_ bytes: Int) -> String {
        if bytes < 1024 {
            return "\(max(bytes, 1)) B"
        }
        if bytes < 1024 * 1024 {
            let kb = max(1, Int((Double(bytes) / 1024.0).rounded()))
            return "\(kb) KB"
        }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }
}
