import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum RasterExport {
    static func stem(from title: String) -> String {
        let stem = title.lowercased().hasSuffix(".pdf") ? String(title.dropLast(4)) : title
        let unsafe = CharacterSet(charactersIn: "/:\\").union(.controlCharacters)
        let parts = stem.components(separatedBy: unsafe).filter { !$0.isEmpty }
        let trimmed = parts.joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return trimmed.isEmpty ? "Document" : trimmed
    }

    static func filename(stem: String, page: Int, total: Int, format: ExportFormat) -> String {
        let digits = String(page)
        let padding = String(repeating: "0", count: max(3, String(total).count) - digits.count)
        let suffix = "_page_\(padding)\(digits).\(format == .jpeg ? "jpg" : "png")"
        var name = ""
        var length = suffix.utf8.count
        for character in stem {
            length += character.utf8.count
            guard length <= Int(NAME_MAX) else { break }
            name.append(character)
        }
        return (name.isEmpty ? "Document" : name) + suffix
    }

    static func write(_ page: PDFPage, format: ExportFormat, config: ImageExportConfig, to url: URL) throws {
        let scale = CGFloat(config.dpi) / 72
        let crop = page.bounds(for: .cropBox)
        let turned = !page.rotation.isMultiple(of: 180)
        guard config.dpi > 0, let width = Int(exactly: ceil((turned ? crop.height : crop.width) * scale)),
              let height = Int(exactly: ceil((turned ? crop.width : crop.height) * scale)),
              width > 0, height > 0 else { throw ConversionError.invalidImageSize }
        let (stride, overflow) = width.multipliedReportingOverflow(by: 4)
        guard !overflow, !stride.multipliedReportingOverflow(by: height).overflow,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: stride, space: colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ConversionError.invalidImageSize
        }
        if format == .jpeg, !(0...1).contains(config.jpegQuality) { throw ConversionError.invalidQuality }
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.scaleBy(x: scale, y: scale)
        // PDFPage.draw applies both the crop offset and intrinsic rotation (exploration report, section D).
        page.displaysAnnotations = config.renderAnnotations
        page.draw(with: .cropBox, to: bitmap)
        try Task.checkCancellation()

        let type: UTType = format == .jpeg ? .jpeg : .png
        guard let image = bitmap.makeImage(),
              let target = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw ConversionError.couldNotEncode
        }
        var properties: [CFString: Any] = [kCGImagePropertyDPIWidth: config.dpi, kCGImagePropertyDPIHeight: config.dpi]
        if format == .jpeg { properties[kCGImageDestinationLossyCompressionQuality] = config.jpegQuality }
        CGImageDestinationAddImage(target, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(target) else { throw ConversionError.couldNotEncode }
    }
}
