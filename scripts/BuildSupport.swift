import CoreGraphics
import Darwin
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

private struct BuildError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func iconImages(in folder: URL) -> [(url: URL, pixels: Int, dpi: Int)] {
    [16, 32, 128, 256, 512].flatMap { size in
        [1, 2].map { scale in
            let suffix = scale == 2 ? "@2x" : ""
            return (folder.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"), size * scale, 72 * scale)
        }
    }
}

private func icon(at url: URL, pixels: Int, dpi: Int) throws {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let canvas = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                 bytesPerRow: pixels * 4, space: space,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw BuildError("Could not create the icon bitmap.")
    }
    let scale = CGFloat(pixels) / 128
    canvas.scaleBy(x: scale, y: scale)
    let tile = CGPath(roundedRect: CGRect(x: 8, y: 8, width: 112, height: 112),
                      cornerWidth: 25, cornerHeight: 25, transform: nil)
    canvas.addPath(tile)
    canvas.setFillColor(CGColor(srgbRed: 0.08, green: 0.27, blue: 0.30, alpha: 1))
    canvas.fillPath()

    let paper = CGMutablePath()
    paper.move(to: CGPoint(x: 40, y: 25))
    paper.addLine(to: CGPoint(x: 88, y: 25))
    paper.addQuadCurve(to: CGPoint(x: 93, y: 30), control: CGPoint(x: 93, y: 25))
    paper.addLine(to: CGPoint(x: 93, y: 80))
    paper.addLine(to: CGPoint(x: 71, y: 102))
    paper.addLine(to: CGPoint(x: 40, y: 102))
    paper.addQuadCurve(to: CGPoint(x: 35, y: 97), control: CGPoint(x: 35, y: 102))
    paper.addLine(to: CGPoint(x: 35, y: 30))
    paper.addQuadCurve(to: CGPoint(x: 40, y: 25), control: CGPoint(x: 35, y: 25))
    paper.closeSubpath()
    canvas.setFillColor(CGColor(srgbRed: 0.97, green: 0.97, blue: 0.93, alpha: 1))
    canvas.addPath(paper)
    canvas.fillPath()

    canvas.setFillColor(CGColor(srgbRed: 0.67, green: 0.80, blue: 0.79, alpha: 1))
    canvas.move(to: CGPoint(x: 71, y: 102))
    canvas.addLine(to: CGPoint(x: 71, y: 84))
    canvas.addQuadCurve(to: CGPoint(x: 75, y: 80), control: CGPoint(x: 71, y: 80))
    canvas.addLine(to: CGPoint(x: 93, y: 80))
    canvas.fillPath()

    canvas.setFillColor(CGColor(srgbRed: 0.89, green: 0.35, blue: 0.24, alpha: 1))
    canvas.move(to: CGPoint(x: 45, y: 102))
    canvas.addLine(to: CGPoint(x: 58, y: 102))
    canvas.addLine(to: CGPoint(x: 58, y: 71))
    canvas.addLine(to: CGPoint(x: 51.5, y: 76))
    canvas.addLine(to: CGPoint(x: 45, y: 71))
    canvas.fillPath()
    canvas.setStrokeColor(CGColor(srgbRed: 0.20, green: 0.39, blue: 0.41, alpha: 1))
    canvas.setLineWidth(4)
    canvas.setLineCap(.round)
    canvas.strokeLineSegments(between: [CGPoint(x: 46, y: 56), CGPoint(x: 81, y: 56),
                                        CGPoint(x: 46, y: 45), CGPoint(x: 70, y: 45)])
    guard let image = canvas.makeImage(),
          let png = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw BuildError("Could not create \(url.lastPathComponent).")
    }
    let properties = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary
    CGImageDestinationAddImage(png, image, properties)
    guard CGImageDestinationFinalize(png) else { throw BuildError("Could not finish the icon PNG.") }
}

private func packIconset(_ folder: URL, to url: URL) throws {
    let images = iconImages(in: folder)
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.icns.identifier as CFString,
                                                            images.count, nil) else {
        throw BuildError("Could not create the ICNS destination.")
    }
    for image in images {
        guard let source = CGImageSourceCreateWithURL(image.url as CFURL, nil) else {
            throw BuildError("Could not read \(image.url.lastPathComponent).")
        }
        let resolution = [kCGImagePropertyDPIWidth: image.dpi, kCGImagePropertyDPIHeight: image.dpi] as CFDictionary
        CGImageDestinationAddImageFromSource(destination, source, 0, resolution)
    }
    guard CGImageDestinationFinalize(destination) else { throw BuildError("Could not finish the ICNS file.") }
}

private func smokeFixture(at url: URL) throws {
    let data = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: 240, height: 320)
    guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, nil)
    else { throw BuildError("Could not create the smoke PDF.") }
    for page in 0..<3 {
        context.beginPDFPage(nil)
        context.fill(CGRect(x: 24 + page * 12, y: 48, width: 90, height: 110))
        context.endPDFPage()
    }
    context.closePDF()
    guard let pdf = PDFDocument(data: data as Data) else { throw BuildError("Could not reopen the smoke PDF.") }
    let root = PDFOutline()
    for index in [0, 2] {
        guard let page = pdf.page(at: index) else { throw BuildError("Missing smoke fixture page.") }
        let bookmark = PDFOutline()
        bookmark.label = "Page \(index + 1)"
        bookmark.destination = PDFDestination(page: page, at: CGPoint(x: 24, y: 250))
        root.insertChild(bookmark, at: root.numberOfChildren)
    }
    pdf.outlineRoot = root
    pdf.insert(PDFPage(), at: 3)
    pdf.removePage(at: 3)
    guard pdf.write(to: url) else { throw BuildError("Could not write the smoke PDF.") }
}

// On repeat builds, exchange both complete directories in one filesystem operation. The
// caller keeps the previous bundle in staging until the installed executable passes its check.
private func publish(_ source: URL, to target: URL) throws {
    if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return }
    guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let existing = try target.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard existing.isDirectory == true, existing.isSymbolicLink != true else {
        throw BuildError("Expected an application directory at \(target.path).")
    }
    guard renamex_np(source.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

do {
    let args = CommandLine.arguments
    if args.count == 3, args[1] == "assets" {
        let stage = URL(fileURLWithPath: args[2], isDirectory: true)
        let iconset = stage.appendingPathComponent("AppIcon.iconset", isDirectory: true)
        try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: false)
        for image in iconImages(in: iconset) { try icon(at: image.url, pixels: image.pixels, dpi: image.dpi) }
        try smokeFixture(at: stage.appendingPathComponent("smoke.pdf"))
    } else if args.count == 4, args[1] == "pack-icon" {
        try packIconset(URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3]))
    } else if args.count == 4, args[1] == "publish" {
        try publish(URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3]))
    } else {
        throw BuildError("Expected an assets, pack-icon, or publish command.")
    }
} catch {
    FileHandle.standardError.write(Data("LitePDF packaging failed: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
