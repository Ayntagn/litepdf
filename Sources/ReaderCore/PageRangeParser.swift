import Foundation

public enum PageRangeError: LocalizedError, Equatable, Sendable {
    case noPages, emptyInput, emptyComponent, invalidNumber(String), invalidRange(String)
    case outsideDocument(page: Int, pageCount: Int)

    public var errorDescription: String? {
        switch self {
        case .noPages: "The document has no pages."
        case .emptyInput: "Enter a page number or range."
        case .emptyComponent: "A page number or range is missing between separators."
        case .invalidNumber(let text): "“\(text)” is not a whole page number."
        case .invalidRange(let text): "“\(text)” is not an ascending page range."
        case .outsideDocument(let page, let count): "Page \(page) is outside the document’s range of 1–\(count)."
        }
    }
}

public enum PageRangeParser {
    public static func parse(_ input: String, pageCount: Int) throws -> [Int] {
        guard pageCount > 0 else { throw PageRangeError.noPages }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw PageRangeError.emptyInput }

        func pageNumber(_ fragment: Substring) throws -> Int {
            let digits = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(digits)
            else { throw PageRangeError.invalidNumber(digits) }
            guard (1...pageCount).contains(number) else {
                throw PageRangeError.outsideDocument(page: number, pageCount: pageCount)
            }
            return number
        }

        var indices = IndexSet()
        for component in text.split(separator: ",", omittingEmptySubsequences: false) {
            let part = component.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !part.isEmpty else { throw PageRangeError.emptyComponent }
            let ends = part.split(separator: "-", omittingEmptySubsequences: false)
            guard ends.count <= 2, ends.allSatisfy({ !$0.isEmpty }) else { throw PageRangeError.invalidRange(part) }
            let first = try pageNumber(ends[0])
            let last = ends.count == 2 ? try pageNumber(ends[1]) : first
            guard first <= last else { throw PageRangeError.invalidRange(part) }
            indices.insert(integersIn: (first - 1)..<last)
        }
        return Array(indices)
    }
}
