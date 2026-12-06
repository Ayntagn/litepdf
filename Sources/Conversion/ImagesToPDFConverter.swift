import CoreGraphics
import Foundation
import ImageIO

public actor ImagesToPDFConverter {
    public static func convert(_ imageURLs: [URL], to destinationURL: URL,
                               progress: @escaping @Sendable (ConversionProgress) -> Void = { _ in })
        async throws -> ConversionResult {
        try await ImagesToPDFConverter().run(imageURLs, to: destinationURL, progress: progress)
    }

    private func run(_ imageURLs: [URL], to destination: URL,
                     progress: @Sendable (ConversionProgress) -> Void) throws -> ConversionResult {
        let started = DispatchTime.now().uptimeNanoseconds
        try Task.checkCancellation()
        guard !imageURLs.isEmpty else { throw ConversionError.noImages }
        let output = StagedOutput(destination)
        defer { output.discard() }
        try write(imageURLs, to: output.temporary, progress: progress)
        guard let check = CGPDFDocument(output.temporary as CFURL), check.numberOfPages == imageURLs.count else {
            throw ConversionError.couldNotEncode
        }
        try output.publish(replacingExisting: true)
        return ConversionResult(outputURLs: [destination], exportedPages: imageURLs.count,
                                elapsedSeconds: Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9)
    }

    private func write(_ urls: [URL], to temporary: URL,
                       progress: @Sendable (ConversionProgress) -> Void) throws {
        guard let pdf = CGContext(temporary as CFURL, mediaBox: nil, nil) else { throw ConversionError.couldNotEncode }
        defer { pdf.closePDF() }
        for (index, url) in urls.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool { try Self.draw(url, into: pdf) }
            progress(ConversionProgress(completedPages: index + 1, totalPages: urls.count,
                                        message: "Added \(url.lastPathComponent) (\(index + 1) of \(urls.count))."))
            try Task.checkCancellation()
        }
    }

    private static func draw(_ url: URL, into pdf: CGContext) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw ConversionError.unreadableImage(url) }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let info = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = (info[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (info[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { throw ConversionError.unreadableImage(url) }
        let image = try decodedImage(source, at: index, longestSide: max(width, height), url: url)
        func dpi(_ key: CFString) -> CGFloat {
            let value = (info[key] as? NSNumber)?.doubleValue ?? 72
            return value.isFinite && value > 0 ? value : 72
        }
        let orientation = (info[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let quarterTurn = (5...8).contains(orientation)
        let horizontalDPI = dpi(quarterTurn ? kCGImagePropertyDPIHeight : kCGImagePropertyDPIWidth)
        let verticalDPI = dpi(quarterTurn ? kCGImagePropertyDPIWidth : kCGImagePropertyDPIHeight)
        var media = CGRect(x: 0, y: 0, width: CGFloat(image.width) * 72 / horizontalDPI,
                           height: CGFloat(image.height) * 72 / verticalDPI)
        let mediaData = Data(bytes: &media, count: MemoryLayout<CGRect>.size)
        try Task.checkCancellation()
        pdf.beginPDFPage([kCGPDFContextMediaBox: mediaData] as CFDictionary)
        pdf.setFillColor(gray: 1, alpha: 1)
        pdf.fill(media)
        pdf.draw(image, in: media)
        pdf.endPDFPage()
    }

    private static func decodedImage(_ source: CGImageSource, at index: Int, longestSide: Int, url: URL) throws -> CGImage {
        // Image I/O applies all eight EXIF orientations at the original resolution.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: longestSide,
                                        kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
              let space = image.colorSpace else { throw ConversionError.unreadableImage(url) }
        // An unavailable HEIC decoder can return a "complete" source and a lazy CGImage with no pixels.
        // Materializing its provider also keeps the PDF writer from retrying the decode after this check.
        let (length, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        guard !overflow, length > 0, let bytes = image.dataProvider?.data, CFDataGetLength(bytes) >= length,
              let provider = CGDataProvider(data: bytes),
              let decoded = CGImage(width: image.width, height: image.height, bitsPerComponent: image.bitsPerComponent,
                                    bitsPerPixel: image.bitsPerPixel, bytesPerRow: image.bytesPerRow, space: space,
                                    bitmapInfo: image.bitmapInfo, provider: provider, decode: image.decode,
                                    shouldInterpolate: image.shouldInterpolate, intent: image.renderingIntent) else {
            throw ConversionError.unreadableImage(url)
        }
        return decoded
    }
}
