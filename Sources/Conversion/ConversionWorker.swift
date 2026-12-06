import Foundation
import PDFKit

private final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = 0

    func increment() -> Int {
        lock.withLock {
            completed += 1
            return completed
        }
    }
}

/// Each export owns an isolated executor and bounded multi-core worker pool with short-lived decoders.
public actor ConversionWorker {
    public static func convert(_ request: ConversionRequest,
                               progress: @escaping @Sendable (ConversionProgress) -> Void = { _ in })
        async throws -> ConversionResult {
        try await ConversionWorker().run(request, progress: progress)
    }

    private func run(_ request: ConversionRequest,
                     progress: @escaping @Sendable (ConversionProgress) -> Void) async throws -> ConversionResult {
        let started = DispatchTime.now().uptimeNanoseconds
        try Task.checkCancellation()
        let count = try autoreleasepool { try Self.open(request.sourceData, password: request.password).pageCount }
        let indices = request.pageIndices
        guard !indices.isEmpty, indices.allSatisfy({ (0..<count).contains($0) }),
              Set(indices).count == indices.count else { throw ConversionError.invalidPages }

        let isImage = request.format == .png || request.format == .jpeg
        let stem = RasterExport.stem(from: request.documentTitle)
        var outputs = [StagedOutput]()
        defer { for output in outputs { output.discard() } }

        if isImage {
            outputs = indices.map { pageIndex in
                let name = RasterExport.filename(stem: stem, page: pageIndex + 1, total: count, format: request.format)
                return StagedOutput(request.destinationURL.appendingPathComponent(name))
            }
            try await Self.exportRasterPages(
                request: request, indices: indices, outputs: outputs, progress: progress
            )
            try Task.checkCancellation()
            try StagedOutput.publishImages(outputs)
        } else {
            let textPages = try await Self.extractTextPages(
                request: request, indices: indices, progress: progress
            )
            try Task.checkCancellation()
            let output = StagedOutput(request.destinationURL)
            outputs.append(output)
            let data = try ReflowExport.data(format: request.format, title: request.documentTitle, pages: textPages)
            try Task.checkCancellation()
            try data.write(to: output.temporary)
            try output.publish(replacingExisting: true)
        }
        return ConversionResult(outputURLs: outputs.map(\.destination), exportedPages: indices.count,
                                elapsedSeconds: Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9)
    }

    private static func exportRasterPages(
        request: ConversionRequest,
        indices: [Int],
        outputs: [StagedOutput],
        progress: @escaping @Sendable (ConversionProgress) -> Void
    ) async throws {
        let total = indices.count
        let counter = ProgressCounter()
        let pairs = zip(indices, outputs.map(\.temporary)).map { (pageIndex: $0, destination: $1) }
        if pairs.count <= 2 {
            try autoreleasepool {
                let doc = try open(request.sourceData, password: request.password)
                for pair in pairs {
                    try Task.checkCancellation()
                    guard let page = doc.page(at: pair.pageIndex) else { throw ConversionError.invalidPages }
                    try RasterExport.write(page, format: request.format, config: request.imageConfig, to: pair.destination)
                    let done = counter.increment()
                    progress(ConversionProgress(completedPages: done, totalPages: total,
                                                message: "Processed page \(pair.pageIndex + 1) (\(done) of \(total))."))
                }
            }
            return
        }

        // Bounded multi-core pool: small 2-page batches keep each decoder short-lived and bound peak RSS.
        let concurrency = min(max(2, ProcessInfo.processInfo.activeProcessorCount / 2), 3)
        let batchSize = 2
        var batches: [[(pageIndex: Int, destination: URL)]] = []
        var offset = 0
        while offset < pairs.count {
            let end = min(pairs.count, offset + batchSize)
            batches.append(Array(pairs[offset..<end]))
            offset = end
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            var nextBatch = 0
            func submitNext() {
                guard nextBatch < batches.count else { return }
                let batch = batches[nextBatch]
                nextBatch += 1
                group.addTask {
                    try autoreleasepool {
                        try Task.checkCancellation()
                        let doc = try open(request.sourceData, password: request.password)
                        for item in batch {
                            try Task.checkCancellation()
                            try autoreleasepool {
                                guard let page = doc.page(at: item.pageIndex) else { throw ConversionError.invalidPages }
                                try RasterExport.write(page, format: request.format, config: request.imageConfig, to: item.destination)
                            }
                            let done = counter.increment()
                            progress(ConversionProgress(completedPages: done, totalPages: total,
                                                        message: "Processed page \(item.pageIndex + 1) (\(done) of \(total))."))
                        }
                    }
                }
            }
            for _ in 0..<min(concurrency, batches.count) { submitNext() }
            while try await group.next() != nil {
                try Task.checkCancellation()
                submitNext()
            }
        }
    }

    private static func extractTextPages(
        request: ConversionRequest,
        indices: [Int],
        progress: @escaping @Sendable (ConversionProgress) -> Void
    ) async throws -> [TextPage] {
        let total = indices.count
        let counter = ProgressCounter()
        if total <= 24 {
            return try autoreleasepool {
                let doc = try open(request.sourceData, password: request.password)
                var pages = [TextPage]()
                pages.reserveCapacity(total)
                for pageIndex in indices {
                    try Task.checkCancellation()
                    guard let page = doc.page(at: pageIndex) else { throw ConversionError.invalidPages }
                    pages.append(TextPage(number: pageIndex + 1, text: page.string ?? ""))
                    let done = counter.increment()
                    progress(ConversionProgress(completedPages: done, totalPages: total,
                                                message: "Processed page \(pageIndex + 1) (\(done) of \(total))."))
                }
                return pages
            }
        }

        let workers = min(max(2, ProcessInfo.processInfo.activeProcessorCount), 6)
        let chunkSize = (total + workers - 1) / workers
        var chunks: [(start: Int, slice: [Int])] = []
        var offset = 0
        while offset < total {
            let end = min(total, offset + chunkSize)
            chunks.append((offset, Array(indices[offset..<end])))
            offset = end
        }
        var results = Array<TextPage?>(repeating: nil, count: total)
        try await withThrowingTaskGroup(of: (Int, [TextPage]).self) { group in
            for chunk in chunks {
                group.addTask {
                    try autoreleasepool {
                        let doc = try open(request.sourceData, password: request.password)
                        var local = [TextPage]()
                        local.reserveCapacity(chunk.slice.count)
                        for pageIndex in chunk.slice {
                            try Task.checkCancellation()
                            guard let page = doc.page(at: pageIndex) else { throw ConversionError.invalidPages }
                            local.append(TextPage(number: pageIndex + 1, text: page.string ?? ""))
                            let done = counter.increment()
                            progress(ConversionProgress(completedPages: done, totalPages: total,
                                                        message: "Processed page \(pageIndex + 1) (\(done) of \(total))."))
                        }
                        return (chunk.start, local)
                    }
                }
            }
            for try await (start, local) in group {
                for (i, page) in local.enumerated() {
                    results[start + i] = page
                }
            }
        }
        return results.compactMap { $0 }
    }

    private static func open(_ data: Data, password: String?) throws -> PDFDocument {
        guard let document = PDFDocument(data: data) else { throw ConversionError.unreadablePDF }
        if document.isLocked {
            guard let password, document.unlock(withPassword: password), !document.isLocked else {
                throw ConversionError.unreadablePDF
            }
        }
        return document
    }
}
