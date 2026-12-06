import Foundation

public enum ExportFormat: String, CaseIterable, Sendable {
    case png, jpeg, plainText, markdown, html, docx
}

public struct ImageExportConfig: Sendable {
    public let dpi: Int
    public let jpegQuality: Double
    public let renderAnnotations: Bool

    public init(dpi: Int = 144, jpegQuality: Double = 0.85, renderAnnotations: Bool = true) {
        self.dpi = dpi
        self.jpegQuality = jpegQuality
        self.renderAnnotations = renderAnnotations
    }
}

public struct ConversionRequest: Sendable {
    public let sourceData: Data
    public let format: ExportFormat
    public let pageIndices: [Int]
    public let destinationURL: URL
    public let imageConfig: ImageExportConfig
    public let documentTitle: String
    public let password: String?

    public init(sourceData: Data, format: ExportFormat, pageIndices: [Int], destinationURL: URL,
                imageConfig: ImageExportConfig = ImageExportConfig(), documentTitle: String,
                password: String? = nil) {
        self.sourceData = sourceData
        self.format = format
        self.pageIndices = pageIndices
        self.destinationURL = destinationURL
        self.imageConfig = imageConfig
        self.documentTitle = documentTitle
        self.password = password
    }
}

public struct ConversionProgress: Sendable {
    public let completedPages: Int
    public let totalPages: Int
    public let message: String

    public init(completedPages: Int, totalPages: Int, message: String) {
        self.completedPages = completedPages
        self.totalPages = totalPages
        self.message = message
    }
}

public struct ConversionResult: Sendable {
    public let outputURLs: [URL]
    public let exportedPages: Int
    public let elapsedSeconds: Double

    public init(outputURLs: [URL], exportedPages: Int, elapsedSeconds: Double) {
        self.outputURLs = outputURLs
        self.exportedPages = exportedPages
        self.elapsedSeconds = elapsedSeconds
    }
}

enum ConversionError: LocalizedError {
    case unreadablePDF, invalidPages, noImages, invalidImageSize, invalidQuality, couldNotEncode, archiveTooLarge
    case unreadableImage(URL), existingImage(URL)

    var errorDescription: String? {
        switch self {
        case .unreadablePDF: "The PDF could not be opened for export."
        case .invalidPages: "Select one or more pages in the document, each only once."
        case .noImages: "Select at least one image to create a PDF."
        case .invalidImageSize: "The page size and resolution could not be rendered."
        case .invalidQuality: "JPEG quality must be between 0% and 100%."
        case .couldNotEncode: "The output file could not be written."
        case .archiveTooLarge: "The document exceeds the size supported by the Word archive writer."
        case .unreadableImage(let url): "The image “\(url.lastPathComponent)” could not be read."
        case .existingImage(let url): "“\(url.lastPathComponent)” already exists. Choose another folder or rename the existing image."
        }
    }
}
