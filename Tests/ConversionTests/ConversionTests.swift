import AppKit
import CoreGraphics
import Foundation
import ImageIO
import os
import PDFKit
import ReaderCore
import Testing
import UniformTypeIdentifiers
@testable import Conversion

func conversionDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("LitePDF-conversion-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

func makePDF(pages: Int, media: CGRect, draw: (CGContext, Int) -> Void) throws -> Data {
    let data = NSMutableData()
    let consumer = try #require(CGDataConsumer(data: data))
    var box = media
    let pdf = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
    for number in 1...pages {
        pdf.beginPDFPage(nil)
        draw(pdf, number)
        pdf.endPDFPage()
    }
    pdf.closePDF()
    return data as Data
}

private func cropFixture() throws -> Data {
    let bytes = try makePDF(pages: 4, media: CGRect(x: 0, y: 0, width: 140, height: 100)) { pdf, _ in
        pdf.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        pdf.fill(CGRect(x: 30, y: 25, width: 20, height: 15))
    }
    let document = try #require(PDFDocument(data: bytes))
    for index in 0..<4 {
        let page = try #require(document.page(at: index))
        page.setBounds(CGRect(x: 20, y: 10, width: 100, height: 60), for: .cropBox)
        page.rotation = 90 * index
    }
    return try #require(document.dataRepresentation())
}

/// Decodes varied source pixel layouts into top-down sRGB byte rows for independent pixel assertions.
struct Pixels {
    let bytes: Data
    let width: Int
    let height: Int

    init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmap = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                            bytesPerRow: width * 4, space: space,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        bytes = Data(bytes: try #require(bitmap.data), count: width * height * 4)
    }

    func rgb(_ x: Int, _ row: Int) -> (UInt8, UInt8, UInt8) {
        let i = 4 * (width * row + x)
        return (bytes[i], bytes[i + 1], bytes[i + 2])
    }

    func redBounds() -> CGRect {
        var minX = width, minY = height, maxX = -1, maxY = -1
        for row in 0..<height {
            for x in 0..<width {
                let (r, g, b) = rgb(x, row)
                if r > 170 && g < 80 && b < 80 {
                    minX = min(x, minX)
                    maxX = max(x, maxX)
                    minY = min(row, minY)
                    maxY = max(row, maxY)
                }
            }
        }
        return maxX < minX ? .null : CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }
}

func decodeImage(_ file: URL) throws -> CGImage {
    let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}

@Suite struct RasterConversionTests {
    @MainActor @Test func selectedPagesAtTwoResolutionsAndBothEncodings() async throws {
        let data = try cropFixture()
        let indices = try PageRangeParser.parse("2-3", pageCount: 4)
        for format in [ExportFormat.png, .jpeg] {
            for dpi in [72, 144] {
                let folder = try conversionDirectory()
                defer { try? FileManager.default.removeItem(at: folder) }
                let request = ConversionRequest(sourceData: data, format: format, pageIndices: indices, destinationURL: folder,
                                                imageConfig: .init(dpi: dpi), documentTitle: "Review/A:B.pdf")
                let counts = OSAllocatedUnfairLock(initialState: [Int]())
                let finished = try await ConversionWorker.convert(request) { update in
                    #expect(!Thread.isMainThread)
                    #expect(update.totalPages == 2 && !update.message.isEmpty)
                    counts.withLock { $0.append(update.completedPages) }
                }
                #expect(counts.withLock { $0 } == [1, 2])
                #expect(finished.elapsedSeconds > 0 && finished.exportedPages == 2)
                let ext = format == .png ? "png" : "jpg"
                #expect(finished.outputURLs.map(\.lastPathComponent) == ["Review_A_B_page_002.\(ext)", "Review_A_B_page_003.\(ext)"])
                let expectedBounds = [CGRect(x: 15, y: 10, width: 15, height: 20),
                                      CGRect(x: 70, y: 15, width: 20, height: 15)]
                for (offset, file) in finished.outputURLs.enumerated() {
                    let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
                    let type = format == .png ? UTType.png : .jpeg
                    #expect(CGImageSourceGetType(source) as String? == type.identifier)
                    let info = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
                    for key in [kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] {
                        let density = try #require(info[key] as? NSNumber)
                        #expect(abs(density.doubleValue - Double(dpi)) < 0.1)
                    }
                    let pixels = try Pixels(decodeImage(file))
                    let scale = dpi / 72
                    #expect(pixels.width == (offset == 0 ? 60 : 100) * scale)
                    #expect(pixels.height == (offset == 0 ? 100 : 60) * scale)
                    let bounds = pixels.redBounds()
                    let expected = expectedBounds[offset].applying(.init(scaleX: CGFloat(scale), y: CGFloat(scale)))
                    #expect(abs(bounds.minX - expected.minX) <= 1 && abs(bounds.maxX - expected.maxX) <= 1)
                    #expect(abs(bounds.minY - expected.minY) <= 1 && abs(bounds.maxY - expected.maxY) <= 1)
                    let (r, g, b) = pixels.rgb(0, 0)
                    #expect(r > 245 && g > 245 && b > 245)
                }
            }
        }
    }

    @Test func unrotatedAndCounterclockwiseQuarterTurns() async throws {
        let folder = try conversionDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await ConversionWorker.convert(.init(sourceData: cropFixture(), format: .png,
            pageIndices: [0, 3], destinationURL: folder, imageConfig: .init(dpi: 72), documentTitle: "Angles"))
        let bounds = try result.outputURLs.map { try Pixels(decodeImage($0)).redBounds() }
        #expect(bounds == [CGRect(x: 10, y: 30, width: 20, height: 15), CGRect(x: 30, y: 70, width: 15, height: 20)])
    }

    @MainActor @Test func annotationVisibilityControlsTheRenderedContent() async throws {
        let document = try #require(PDFDocument(data: cropFixture()))
        let page = try #require(document.page(at: 0))
        let mark = PDFAnnotation(bounds: CGRect(x: 65, y: 25, width: 20, height: 20), forType: .square, withProperties: nil)
        mark.color = .blue
        mark.interiorColor = .blue
        page.addAnnotation(mark)
        let data = try #require(document.dataRepresentation())
        let folder = try conversionDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        for show in [true, false] {
            let result = try await ConversionWorker.convert(.init(sourceData: data, format: .png, pageIndices: [0],
                destinationURL: folder, imageConfig: .init(dpi: 72, renderAnnotations: show), documentTitle: "\(show)"))
            let (r, g, b) = try Pixels(decodeImage(result.outputURLs[0])).rgb(55, 35)
            #expect(b > 235)
            #expect(show ? (r < 25 && g < 25) : (r > 235 && g > 235))
        }
    }

    @Test func rasterPageOrderAndContentSurviveDecoderRecycling() async throws {
        let folder = try conversionDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = try makePDF(pages: 17, media: CGRect(x: 0, y: 0, width: 42, height: 12)) { pdf, number in
            pdf.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            pdf.fill(CGRect(x: 2 * number, y: 2, width: 2, height: 6))
        }
        let indices = Array((0..<17).reversed())
        let result = try await ConversionWorker.convert(.init(sourceData: data, format: .png, pageIndices: indices,
            destinationURL: folder, imageConfig: .init(dpi: 72), documentTitle: "Batch"))
        try #require(result.outputURLs.count == indices.count)
        for (index, file) in zip(indices, result.outputURLs) {
            let mark = try Pixels(decodeImage(file)).redBounds()
            #expect(mark == CGRect(x: 2 * (index + 1), y: 4, width: 2, height: 6))
        }
    }

    @Test func cancellationBetweenPagesRemovesStagedImages() async throws {
        let folder = try conversionDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let request = try ConversionRequest(sourceData: cropFixture(), format: .png, pageIndices: [0, 1, 2],
                                            destinationURL: folder, documentTitle: "Cancel")
        let (arrivals, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let job = Task {
            defer { signal.finish() }
            return try await ConversionWorker.convert(request) { update in
                if update.completedPages == 1 {
                    signal.yield()
                    _ = release.wait(timeout: .now() + 5)
                }
            }
        }
        var iterator = arrivals.makeAsyncIterator()
        let received = await iterator.next() != nil
        job.cancel()
        release.signal()
        #expect(received)
        await #expect(throws: CancellationError.self) { try await job.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func lateNameCollisionRollsBackOnlyNewFiles() async throws {
        let folder = try conversionDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = Data("existing output".utf8)
        let existing = folder.appendingPathComponent("Book_page_002.png")
        try original.write(to: existing)
        let request = try ConversionRequest(sourceData: cropFixture(), format: .png, pageIndices: [0, 1, 2],
                                            destinationURL: folder, documentTitle: "Book")
        await #expect(throws: (any Error).self) { try await ConversionWorker.convert(request) }
        #expect(try Data(contentsOf: existing) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [existing.lastPathComponent])
    }
}
