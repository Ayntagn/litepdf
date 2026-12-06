import AppKit
import Foundation

enum WordExport {
    static func data(title: String, pages: [TextPage]) throws -> Data {
        let rich = NSMutableAttributedString()
        func attributes(size: CGFloat, level: Int) -> [NSAttributedString.Key: Any] {
            let paragraph = NSMutableParagraphStyle()
            paragraph.headerLevel = level
            paragraph.paragraphSpacing = level == 0 ? 4 : 8
            return [.font: level == 0 ? NSFont.systemFont(ofSize: size) : NSFont.boldSystemFont(ofSize: size),
                    .paragraphStyle: paragraph]
        }
        rich.append(NSAttributedString(string: title + "\n", attributes: attributes(size: 20, level: 1)))
        let heading = attributes(size: 15, level: 2)
        let body = attributes(size: 12, level: 0)
        for page in pages {
            try Task.checkCancellation()
            rich.append(NSAttributedString(string: "Page \(page.number)\n", attributes: heading))
            for line in page.lines { rich.append(NSAttributedString(string: line + "\n", attributes: body)) }
        }
        let range = NSRange(location: 0, length: rich.length)
        if let native = try? rich.data(from: range, documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML]),
           native.starts(with: [0x50, 0x4b, 0x03, 0x04]) {
            return native
        }
        return try fallback(title: title, pages: pages)
    }

    static func fallback(title: String, pages: [TextPage]) throws -> Data {
        let xml = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
        let wordNS = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
        let types = xml + """
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        <Default Extension="xml" ContentType="application/xml"/>
        <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
        </Types>
        """
        let relationships = xml + """
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """
        func paragraph(_ text: String, headingLevel: Int? = nil) -> String {
            let paragraphStyle = headingLevel.map { #"<w:pPr><w:outlineLvl w:val="\#($0)"/></w:pPr>"# } ?? ""
            let runStyle = headingLevel.map { #"<w:rPr><w:b/><w:sz w:val="\#($0 == 0 ? 40 : 30)"/></w:rPr>"# } ?? ""
            return #"<w:p>\#(paragraphStyle)<w:r>\#(runStyle)<w:t xml:space="preserve">\#(escapedMarkup(text))</w:t></w:r></w:p>"#
        }
        var document = xml + #"<w:document xmlns:w="\#(wordNS)"><w:body>"# + paragraph(title, headingLevel: 0)
        for page in pages {
            try Task.checkCancellation()
            document += paragraph("Page \(page.number)", headingLevel: 1)
            for line in page.lines { document += paragraph(line) }
        }
        document += "<w:sectPr/></w:body></w:document>"
        return try StoredZIP.archive([("[Content_Types].xml", types), ("_rels/.rels", relationships),
                                      ("word/document.xml", document)])
    }
}

/// ZIP method 0. OOXML needs just three UTF-8 XML parts and a central directory.
private enum StoredZIP {
    private static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = value & 1 == 0 ? value >> 1 : (value >> 1) ^ 0xEDB88320
        }
        return value
    }

    static func archive(_ parts: [(String, String)]) throws -> Data {
        var archive = Data()
        var directory = Data()
        for (filename, text) in parts {
            try Task.checkCancellation()
            let name = Data(filename.utf8), body = Data(text.utf8)
            guard let length = UInt32(exactly: body.count), let offset = UInt32(exactly: archive.count),
                  let nameLength = UInt16(exactly: name.count) else { throw ConversionError.archiveTooLarge }
            let crc = ~body.reduce(UInt32.max) { value, byte in
                (value >> 8) ^ crcTable[Int((value ^ UInt32(byte)) & 255)]
            }
            var fields = Data()
            fields.uint16(20)       // minimum ZIP version
            fields.uint16(0x0800)   // UTF-8 names
            fields.uint16(0)        // stored
            fields.uint16(0)        // DOS time
            fields.uint16(33)       // 1980-01-01
            fields.uint32(crc)
            fields.uint32(length)
            fields.uint32(length)
            fields.uint16(nameLength)
            fields.uint16(0)        // extra field length

            archive.uint32(0x04034B50)
            archive.append(fields)
            archive.append(name)
            archive.append(body)

            directory.uint32(0x02014B50)
            directory.uint16(20)    // version made by
            directory.append(fields)
            directory.uint16(0)     // comment length
            directory.uint16(0)     // disk number
            directory.uint16(0)     // internal attributes
            directory.uint32(0)     // external attributes
            directory.uint32(offset)
            directory.append(name)
        }
        guard let count = UInt16(exactly: parts.count), let start = UInt32(exactly: archive.count),
              let size = UInt32(exactly: directory.count) else { throw ConversionError.archiveTooLarge }
        archive.append(directory)
        archive.uint32(0x06054B50)
        archive.uint16(0)
        archive.uint16(0)
        archive.uint16(count)
        archive.uint16(count)
        archive.uint32(size)
        archive.uint32(start)
        archive.uint16(0)
        return archive
    }
}

private extension Data {
    mutating func uint16(_ value: UInt16) { appendLittleEndian(value) }
    mutating func uint32(_ value: UInt32) { appendLittleEndian(value) }

    private mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
