import AppKit
import CoreGraphics

private enum SmokeCheck {
    enum Failure: LocalizedError {
        case document, outline, thumbnail

        var errorDescription: String? {
            switch self {
            case .document: "Could not open an unlocked PDF with a readable page tree."
            case .outline: "The bookmark tree failed verification."
            case .thumbnail: "The thumbnail pixels failed verification."
            }
        }
    }

    private static func outlineCount(in raw: CGPDFDocument) throws -> Int {
        var outlines: CGPDFDictionaryRef?, first: CGPDFDictionaryRef?
        guard let catalog = raw.catalog else { throw Failure.document }
        guard CGPDFDictionaryGetDictionary(catalog, "Outlines", &outlines), let outlines,
              CGPDFDictionaryGetDictionary(outlines, "First", &first), let first else { return 0 }
        var remaining = [first]
        var seen = Set<CGPDFDictionaryRef>()
        while let node = remaining.popLast() {
            guard seen.insert(node).inserted else { throw Failure.outline }
            for key in ["Next", "First"] {
                var child: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(node, key, &child), let child { remaining.append(child) }
            }
        }
        return seen.count
    }

    private static func renderThumbnail(_ page: CGPDFPage) throws {
        let width = 96, height = 128
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let crop = page.getBoxRect(.cropBox)
        guard !crop.isEmpty, crop.minX.isFinite, crop.minY.isFinite, crop.maxX.isFinite, crop.maxY.isFinite,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure.thumbnail }
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(bounds)
        bitmap.concatenate(page.getDrawingTransform(.cropBox, rect: bounds, rotate: 0, preserveAspectRatio: true))
        bitmap.clip(to: crop)
        bitmap.drawPDFPage(page)
        guard let image = bitmap.makeImage(), image.width == width, image.height == height,
              let pixels = image.dataProvider?.data, CFDataGetLength(pixels) >= width * height * 4
        else { throw Failure.thumbnail }
    }

    // PDFKit can register a packaged process with AppKit while opening its first page.
    // Keep this command usable on build hosts without a WindowServer.
    static func run(_ url: URL) throws -> String {
        guard let document = CGPDFDocument(url as CFURL), document.isUnlocked, document.numberOfPages > 0
        else { throw Failure.document }
        let count = document.numberOfPages
        let outlines = try outlineCount(in: document)
        let samples = Set([1, count / 2 + 1, count]).sorted()
        for index in samples {
            guard let page = document.page(at: index) else { throw Failure.document }
            try renderThumbnail(page)
        }
        return "smoke-check passed pages=\(count) outlineNodes=\(outlines) thumbnails=\(samples.count)"
    }
}

@MainActor
private func launchViewer(arguments: [String]) {
    let application = NSApplication.shared
    let delegate = AppDelegate(arguments: arguments)
    application.delegate = delegate
    application.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { application.run() }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--smoke-check" {
    guard arguments.count == 2 else {
        FileHandle.standardError.write(Data("Usage: LitePDF --smoke-check <path>\n".utf8))
        exit(64)
    }
    do {
        print(try SmokeCheck.run(URL(fileURLWithPath: arguments[1])))
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("smoke-check failed: \(error.localizedDescription)\n".utf8))
        exit(EXIT_FAILURE)
    }
}
launchViewer(arguments: arguments)
