import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import Conversion

@Suite struct ImageImportTests {
    private func image(in folder: URL, type: UTType, width: Int, height: Int, properties: [CFString: Any]) throws -> URL {
        let bitmap = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        let file = folder.appendingPathComponent("sample." + (type.preferredFilenameExtension ?? "img"))
        let target = try #require(CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, try #require(bitmap.makeImage()), properties as CFDictionary)
        try #require(CGImageDestinationFinalize(target))
        return file
    }

    @MainActor @Test func pngAndOrientedJPEGBecomeOrderedNonblankPagesAtPhysicalSize() async throws {
        let folder = try conversionDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let png = try image(in: folder, type: .png, width: 72, height: 36,
                            properties: [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144])
        let jpeg = try image(in: folder, type: .jpeg, width: 96, height: 40,
                             properties: [kCGImagePropertyOrientation: 6, kCGImagePropertyDPIWidth: 144,
                                          kCGImagePropertyDPIHeight: 72])
        let destination = folder.appendingPathComponent("Album.pdf")
        let counts = OSAllocatedUnfairLock(initialState: [Int]())
        let result = try await ImagesToPDFConverter.convert([jpeg, png], to: destination) { update in
            #expect(!Thread.isMainThread && update.totalPages == 2)
            counts.withLock { $0.append(update.completedPages) }
        }
        #expect(counts.withLock { $0 } == [1, 2])
        #expect(result.outputURLs == [destination] && result.exportedPages == 2)
        let document = try #require(CGPDFDocument(destination as CFURL))
        try #require(document.numberOfPages == 2)
        for (i, size) in [CGSize(width: 40, height: 48), CGSize(width: 36, height: 18)].enumerated() {
            let page = try #require(document.page(at: i + 1))
            let box = page.getBoxRect(.mediaBox)
            #expect(abs(box.width - size.width) < 0.1 && abs(box.height - size.height) < 0.1)
            let width = Int(size.width), height = Int(size.height)
            let bitmap = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            bitmap.drawPDFPage(page)
            let pixels = try Pixels(#require(bitmap.makeImage()))
            let first = pixels.rgb(width / 4, height / 4)
            let second = i == 0 ? pixels.rgb(width / 4, 3 * height / 4) : pixels.rgb(3 * width / 4, height / 4)
            #expect(first.0 > 215 && first.1 < 50 && first.2 < 50)
            #expect(second.2 > 215 && second.0 < 50 && second.1 < 50)
        }
    }

    @Test func failedAndCancelledImageImportPreserveThePreviousPDF() async throws {
        let folder = try conversionDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let png = try image(in: folder, type: .png, width: 48, height: 26, properties: [:])
        let bad = folder.appendingPathComponent("bad.png")
        let destination = folder.appendingPathComponent("Album.pdf")
        let old = Data("existing file".utf8)
        try old.write(to: bad)
        try old.write(to: destination)
        await #expect(throws: (any Error).self) { try await ImagesToPDFConverter.convert([png, bad], to: destination) }
        let job = Task {
            try await ImagesToPDFConverter.convert([png, png], to: destination) { update in
                if update.completedPages == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await job.value }
        #expect(try Data(contentsOf: destination) == old)
        let listing = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(Set(listing) == Set([png, bad, destination].map(\.lastPathComponent)))
    }

    @Test func heicProducesItsActualPixelsOrRejectsAnUnavailableSystemCodec() async throws {
        // A 32 × 24, 8-bit yellow HEIC. The test also works where the HEVC encoder is unavailable.
        let heic = try #require(Bundle.module.url(forResource: "yellow", withExtension: "heic"))
        let folder = try conversionDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Photo.pdf")
        let original = Data("Previous document".utf8)
        try original.write(to: file)
        do {
            _ = try await ImagesToPDFConverter.convert([heic], to: file)
            let document = try #require(CGPDFDocument(file as CFURL))
            let page = try #require(document.page(at: 1))
            #expect(page.getBoxRect(.mediaBox).size == CGSize(width: 32, height: 24))
            let bitmap = try #require(CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8,
                                                bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
                                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            bitmap.drawPDFPage(page)
            let (r, g, b) = try Pixels(#require(bitmap.makeImage())).rgb(16, 12)
            #expect(r > 220 && g > 220 && b < 30)
        } catch ConversionError.unreadableImage(let badURL) {
            #expect(badURL == heic)
            let source = try #require(CGImageSourceCreateWithURL(heic as CFURL, nil))
            let native = CGImageSourceCreateImageAtIndex(source, CGImageSourceGetPrimaryImageIndex(source),
                                                         [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            #expect(native?.dataProvider?.data == nil)
            #expect(try Data(contentsOf: file) == original)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [file.lastPathComponent])
    }
}
