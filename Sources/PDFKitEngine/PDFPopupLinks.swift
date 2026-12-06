import CoreGraphics
import Foundation

/// Quartz can serialize a second copy of a sticky note and its popup when rebuilding a page.
/// Repair the references in a private, freshly written sibling before publishing or extracting it.
package enum PDFPopupLinks {
    private struct Link {
        let owner: Int
        let key: String
        let target: Int
    }

    private static func annotations(in document: CGPDFDocument, on index: Int) throws -> [CGPDFDictionaryRef?] {
        guard let page = document.page(at: index + 1)?.dictionary else { throw PDFPageEditError.invalidIndex(index) }
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(page, "Annots", &array), let array else { return [] }
        return (0..<CGPDFArrayGetCount(array)).map { i in
            var entry: CGPDFDictionaryRef?
            return CGPDFArrayGetDictionary(array, i, &entry) ? entry : nil
        }
    }

    private static func inspect(_ document: CGPDFDocument?, pages: [Int]) throws -> [Int: [Link]] {
        guard let document else { throw PDFPageEditError.copyFailed }
        var changes: [Int: [Link]] = [:]
        for index in pages {
            let entries = try annotations(in: document, on: index)
            var byPopup: [CGPDFDictionaryRef: Set<Int>] = [:]
            var byParent: [CGPDFDictionaryRef: Set<Int>] = [:]
            for (j, entry) in entries.enumerated() {
                var type: UnsafePointer<CChar>?
                guard let popup = entry, CGPDFDictionaryGetName(popup, "Subtype", &type),
                      let type, String(cString: type) == "Popup" else { continue }
                byPopup[popup, default: []].insert(j)
                if let parent = StoredOutlineAction.dictionary("Parent", in: popup) {
                    byParent[parent, default: []].insert(j)
                    if let original = StoredOutlineAction.dictionary("Popup", in: parent) {
                        byPopup[original, default: []].insert(j)
                    }
                }
            }
            var claimed = Set<Int>()
            for (i, entry) in entries.enumerated() {
                guard let entry, let forward = StoredOutlineAction.dictionary("Popup", in: entry) else { continue }
                var candidates = byPopup[forward, default: []].union(byParent[entry, default: []])
                if let original = StoredOutlineAction.dictionary("Parent", in: forward) {
                    candidates.formUnion(byParent[original, default: []])
                }
                // A forward-only popup can legitimately live outside the page's Annots array.
                guard let j = candidates.first, let popup = entries[j] else { continue }
                guard candidates.count == 1, claimed.insert(j).inserted else { throw ambiguous }
                if forward != popup { changes[index, default: []].append(Link(owner: i, key: "/Popup", target: j)) }
                if let parent = StoredOutlineAction.dictionary("Parent", in: popup), parent != entry {
                    changes[index, default: []].append(Link(owner: j, key: "/Parent", target: i))
                }
            }
        }
        return changes
    }

    private static func verify(_ document: CGPDFDocument?, changes: [Int: [Link]]) throws {
        guard let document else { throw PDFPageEditError.copyFailed }
        for (index, links) in changes {
            let entries = try annotations(in: document, on: index)
            for link in links {
                guard entries.indices.contains(link.owner), entries.indices.contains(link.target),
                      let owner = entries[link.owner], let target = entries[link.target],
                      StoredOutlineAction.dictionary(String(link.key.dropFirst()), in: owner) == target else { throw ambiguous }
            }
        }
    }

    /// The caller owns this sibling exclusively. Append only the changed dictionaries, even for large scans.
    package static func repair(in file: URL, pages: [Int]) throws {
        guard !pages.isEmpty else { return }
        let changes = try inspect(CGPDFDocument(file as CFURL), pages: pages)
        guard !changes.isEmpty else { return }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let suffix = try update(data, changes: changes)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: suffix)
        try verify(CGPDFDocument(file as CFURL), changes: changes)
    }

    static func repaired(_ data: Data, pages: [Int]) throws -> Data {
        guard !pages.isEmpty else { return data }
        let changes = try inspect(CGDataProvider(data: data as CFData).flatMap(CGPDFDocument.init), pages: pages)
        guard !changes.isEmpty else { return data }
        var result = data
        result.append(try update(data, changes: changes))
        try verify(CGDataProvider(data: result as CFData).flatMap(CGPDFDocument.init), changes: changes)
        return result
    }

    private static func update(_ data: Data, changes: [Int: [Link]]) throws -> Data {
        let file = try QuartzPDF(data)
        var replacements: [Int: (Range<Int>, Range<Int>, Int)] = [:]
        for (page, links) in changes {
            let annotations = try file.annotations(on: page)
            for link in links {
                guard annotations.indices.contains(link.owner), annotations.indices.contains(link.target),
                      let owner = annotations[link.owner], let target = annotations[link.target] else { throw ambiguous }
                let dictionary = try file.object(owner)
                guard let field = try file.field(link.key, in: dictionary), try file.reference(field) != nil,
                      replacements[owner] == nil else { throw ambiguous }
                replacements[owner] = (dictionary, field, target)
            }
        }
        // An incremental update leaves streams, foreign dictionary entries and existing offsets intact.
        var result = Data()
        var offsets = [(Int, Int)]()
        for owner in replacements.keys.sorted() {
            guard let (dictionary, field, target) = replacements[owner] else { continue }
            offsets.append((owner, data.count + result.count))
            result.append(contentsOf: "\(owner) 0 obj\n".utf8)
            result.append(data[dictionary.lowerBound..<field.lowerBound])
            result.append(contentsOf: "\(target) 0 R".utf8)
            result.append(data[field.upperBound..<dictionary.upperBound])
            result.append(contentsOf: "\nendobj\n".utf8)
        }
        let start = data.count + result.count
        result.append(contentsOf: "xref\n".utf8)
        for (owner, offset) in offsets {
            guard offset < 10_000_000_000 else { throw ambiguous }
            result.append(contentsOf: "\(owner) 1\n".utf8)
            result.append(contentsOf: String(format: "%010lld 00000 n \n", Int64(offset)).utf8)
        }
        result.append(contentsOf: "trailer\n".utf8)
        result.append(data[file.trailer.dropLast(2)])
        result.append(contentsOf: " /Prev \(file.startXref) >>\nstartxref\n\(start)\n%%EOF\n".utf8)
        return result
    }

    fileprivate static var ambiguous: PDFPageEditError {
        .annotationMismatch("Could not verify a popup annotation's link to its parent on the page.")
    }
}

/// Reads only the classic xref and dictionaries written by PDFKit in the current save.
/// Source files (including object streams and incremental inputs) are parsed by PDFKit itself.
private struct QuartzPDF {
    let data: Data
    let startXref: Int
    let trailer: Range<Int>
    let offsets: [Int]

    init(_ bytes: Data) throws {
        data = bytes
        guard let marker = bytes.suffix(128).range(of: Data("startxref".utf8), options: .backwards) else { throw PDFPopupLinks.ambiguous }
        var tail = Tokens(bytes, at: marker.upperBound)
        let start = try tail.integer()
        guard bytes.indices.contains(start) else { throw PDFPopupLinks.ambiguous }
        startXref = start
        var cursor = Tokens(bytes, at: start)
        try cursor.expect("xref")
        try cursor.expect("0")
        let count = try cursor.integer()
        guard count > 0, count <= (bytes.count - cursor.index) / 18 else { throw PDFPopupLinks.ambiguous }
        var locations = [Int]()
        locations.reserveCapacity(count)
        for _ in 0..<count {
            let offset = try cursor.integer()
            let generation = try cursor.integer()
            let flag = try cursor.word()
            locations.append(flag == "n" && generation == 0 ? offset : -1)
        }
        offsets = locations
        try cursor.expect("trailer")
        trailer = try cursor.value()
        guard try field("/Prev", in: trailer) == nil else { throw PDFPopupLinks.ambiguous }
    }

    func object(_ number: Int) throws -> Range<Int> {
        guard offsets.indices.contains(number), data.indices.contains(offsets[number]) else { throw PDFPopupLinks.ambiguous }
        var cursor = Tokens(data, at: offsets[number])
        guard try cursor.integer() == number else { throw PDFPopupLinks.ambiguous }
        try cursor.expect("0")
        try cursor.expect("obj")
        return try cursor.value()
    }

    func field(_ key: String, in dict: Range<Int>) throws -> Range<Int>? {
        var cursor = Tokens(data, at: dict.lowerBound)
        try cursor.expect("<<")
        while cursor.index < dict.upperBound {
            let name = try cursor.word()
            if name == ">>" { return nil }
            guard name.hasPrefix("/") else { throw PDFPopupLinks.ambiguous }
            let value = try cursor.value()
            if name == key { return value }
        }
        throw PDFPopupLinks.ambiguous
    }

    func reference(_ value: Range<Int>) throws -> Int? {
        var cursor = Tokens(data, at: value.lowerBound)
        guard let number = Int(try cursor.word()), cursor.index < value.upperBound else { return nil }
        try cursor.expect("0")
        try cursor.expect("R")
        guard cursor.index == value.upperBound else { throw PDFPopupLinks.ambiguous }
        return number
    }

    private func array(_ field: Range<Int>) throws -> [Int?] {
        let range = try reference(field).map { try object($0) } ?? field
        var cursor = Tokens(data, at: range.lowerBound)
        try cursor.expect("[")
        var items = [Int?]()
        while true {
            let value = try cursor.value()
            if data[value].elementsEqual("]".utf8) { return items }
            items.append(try reference(value))
        }
    }

    func annotations(on page: Int) throws -> [Int?] {
        guard let root = try field("/Root", in: trailer), let catalog = try reference(root),
              let pages = try field("/Pages", in: object(catalog)), var node = try reference(pages) else { throw PDFPopupLinks.ambiguous }
        var index = page
        var visited = Set<Int>()
        while visited.insert(node).inserted {
            let dictionary = try object(node)
            if let field = try field("/Annots", in: dictionary), index == 0 { return try array(field) }
            guard let kids = try field("/Kids", in: dictionary) else { break }
            var child: Int?
            for ref in try array(kids) {
                guard let ref else { throw PDFPopupLinks.ambiguous }
                let count = try field("/Count", in: object(ref)).map { range in
                    var cursor = Tokens(data, at: range.lowerBound)
                    return try cursor.integer()
                } ?? 1
                if index < count { child = ref; break }
                index -= count
            }
            guard let child else { break }
            node = child
        }
        throw PDFPopupLinks.ambiguous
    }
}

/// Tokens are byte ranges. In particular, a reference-looking word inside Contents, a hex
/// string or a nested dictionary cannot be mistaken for the parent's /Popup field.
private struct Tokens {
    let data: Data
    var index: Int
    init(_ data: Data, at index: Int) { self.data = data; self.index = index }

    mutating func integer() throws -> Int {
        guard let n = Int(try word()), n >= 0 else { throw PDFPopupLinks.ambiguous }
        return n
    }

    mutating func expect(_ text: String) throws {
        guard try word() == text else { throw PDFPopupLinks.ambiguous }
    }

    mutating func word() throws -> String { String(decoding: data[try token()], as: UTF8.self) }

    mutating func value() throws -> Range<Int> {
        let first = try token()
        let ch = data[first.lowerBound]
        if ch == 91 || (ch == 60 && first.count == 2 && data[first.lowerBound + 1] == 60) {
            var depth = 1
            while depth > 0 {
                let next = try token()
                switch data[next.lowerBound] {
                case 91: depth += 1
                case 93, 62: depth -= 1
                case 60 where next.count == 2 && data[next.lowerBound + 1] == 60: depth += 1
                default: break
                }
            }
        } else if (48...57).contains(ch) {
            var ahead = self
            if (try? ahead.word()) == "0", (try? ahead.word()) == "R" { self = ahead }
        }
        return first.lowerBound..<index
    }

    private mutating func token() throws -> Range<Int> {
        while index < data.count {
            let ch = data[index]
            if ch == 37 {
                while index < data.count && data[index] != 10 && data[index] != 13 { index += 1 }
            } else if ch <= 32 { index += 1 } else { break }
        }
        guard index < data.count else { throw PDFPopupLinks.ambiguous }
        let start = index, ch = data[index]
        index += 1
        switch ch {
        case 40:
            var depth = 1
            while index < data.count && depth > 0 {
                let byte = data[index]
                index += 1
                if byte == 92 { if index < data.count { index += 1 } }
                else if byte == 40 { depth += 1 }
                else if byte == 41 { depth -= 1 }
            }
            guard depth == 0 else { throw PDFPopupLinks.ambiguous }
        case 60:
            if index < data.count && data[index] == 60 { index += 1 }
            else {
                guard let end = data[index...].firstIndex(of: 62) else { throw PDFPopupLinks.ambiguous }
                index = end + 1
            }
        case 62:
            if index < data.count && data[index] == 62 { index += 1 }
        case 91, 93: break
        default:
            while index < data.count {
                let byte = data[index]
                if byte <= 32 || [37, 40, 41, 47, 60, 62, 91, 93].contains(byte) { break }
                index += 1
            }
        }
        return start..<index
    }
}

