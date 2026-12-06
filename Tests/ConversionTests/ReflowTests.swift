import CoreText
import Foundation
import PDFKit
import Testing
@testable import Conversion

private func lines(_ page: Int) -> [String] {
    ["中文导航 Chapter \(page)", "A & B <draft> \"yes\" 'no'", "# Heading *literal* [x]", "1. plain &amp; value"]
}

private func textFixture() throws -> Data {
    let font = CTFontCreateWithName("HiraginoSansGB-W3" as CFString, 14, nil)
    return try makePDF(pages: 3, media: CGRect(x: 0, y: 0, width: 420, height: 250)) { pdf, page in
        for (index, line) in lines(page).enumerated() {
            let run = NSAttributedString(string: line, attributes: [.init(kCTFontAttributeName as String): font])
            pdf.textMatrix = .identity
            pdf.textPosition = CGPoint(x: 18, y: 220 - 28 * index)
            CTLineDraw(CTLineCreateWithAttributedString(run), pdf)
        }
    }
}

private func xmlText(_ document: XMLDocument, path: String) throws -> [String] {
    try document.nodes(forXPath: path).map { $0.stringValue ?? "" }
}

@Suite struct ReflowConversionTests {
    @Test func textMarkdownAndHTMLPreserveSelectedBilingualPages() async throws {
        let folder = try conversionDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = try textFixture()
        let pages = [3, 1]
        let title = "阅读 & <notes>"
        for format in [ExportFormat.plainText, .markdown, .html] {
            let file = folder.appendingPathComponent(format.rawValue)
            try Data("old file".utf8).write(to: file)
            let result = try await ConversionWorker.convert(.init(sourceData: data, format: format,
                pageIndices: pages.map { $0 - 1 }, destinationURL: file, documentTitle: title))
            #expect(result.outputURLs == [file] && result.exportedPages == 2)
            let text = try String(contentsOf: file, encoding: .utf8)
            if format == .plainText {
                let expected = pages.map { (["--- Page \($0) ---"] + lines($0)).joined(separator: "\n") }
                #expect(text == expected.joined(separator: "\n\n") + "\n")
            } else if format == .markdown {
                #expect(text.hasPrefix("# 阅读 & \\<notes\\>\n\n## Page 3"))
                #expect(text.contains("## Page 1"))
                #expect(text.contains("\\# Heading \\*literal\\* \\[x\\]"))
                #expect(text.contains(#"1\. plain \&amp; value"#))
                let rendered = String(try AttributedString(markdown: text).characters)
                for page in pages {
                    for line in lines(page) { #expect(rendered.contains(line)) }
                }
            } else {
                #expect(text.hasPrefix("<!doctype html>") && text.contains("charset=\"utf-8\""))
                #expect(text.contains("A &amp; B &lt;draft&gt; &quot;yes&quot; &#39;no&#39;"))
                let xml = try XMLDocument(xmlString: text.replacingOccurrences(of: "<!doctype html>", with: ""), options: [])
                #expect(try xmlText(xml, path: "/html/head/title") == [title])
                #expect(try xmlText(xml, path: "//section/h2") == pages.map { "Page \($0)" })
                #expect(try xmlText(xml, path: "//section/p") == pages.flatMap(lines))
            }
        }
        let single = folder.appendingPathComponent("single.txt")
        _ = try await ConversionWorker.convert(.init(sourceData: data, format: .plainText, pageIndices: [1],
                                                    destinationURL: single, documentTitle: title))
        #expect(try String(contentsOf: single, encoding: .utf8) == lines(2).joined(separator: "\n") + "\n")
    }

    @Test func nativeAndFallbackWordPackagesPassCRCAndWordprocessingMLChecks() async throws {
        let folder = try conversionDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let title = "阅读 & <notes>"
        let fixture = try textFixture()
        let pages = [2, 3]
        let native = folder.appendingPathComponent("native.docx")
        _ = try await ConversionWorker.convert(.init(sourceData: fixture, format: .docx,
            pageIndices: pages.map { $0 - 1 }, destinationURL: native, documentTitle: title)) { _ in
            #expect(!Thread.isMainThread)
        }
        let fallback = folder.appendingPathComponent("fallback.docx")
        let text = pages.map { TextPage(number: $0, text: lines($0).joined(separator: "\n")) }
        try WordExport.fallback(title: title, pages: text).write(to: fallback)
        for archive in [native, fallback] {
            let contents = folder.appendingPathComponent(archive.deletingPathExtension().lastPathComponent)
            try unzip(["-tqq", archive.path])
            try unzip(["-qq", archive.path, "-d", contents.path])
            let types = try XMLDocument(contentsOf: contents.appendingPathComponent("[Content_Types].xml"))
            let mainType = #"//*[local-name()='Override' and @PartName='/word/document.xml']/@ContentType"#
            #expect(try xmlText(types, path: mainType) == ["application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"])
            let relations = try XMLDocument(contentsOf: contents.appendingPathComponent("_rels/.rels"))
            let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument"
            let relPath = "//*[local-name()='Relationship' and @Type='\(office)']/@Target"
            let target = try #require(xmlText(relations, path: relPath).first)
            #expect(target.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "word/document.xml")
            let document = try XMLDocument(contentsOf: contents.appendingPathComponent("word/document.xml"))
            let paragraphs = try document.nodes(forXPath: "//*[local-name()='body']/*[local-name()='p']")
            let strings = try paragraphs.map { node in
                try node.nodes(forXPath: ".//*[local-name()='t']").compactMap(\.stringValue).joined()
            }
            let expected = [title] + pages.flatMap { ["Page \($0)"] + lines($0) }
            #expect(strings.filter { !$0.isEmpty } == expected)
        }
    }

    @Test func cancelledSingleFileLeavesOriginalIntact() async throws {
        let folder = try conversionDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("original.txt")
        let original = Data("Keep this file".utf8)
        try original.write(to: file)
        let request = try ConversionRequest(sourceData: textFixture(), format: .plainText, pageIndices: [0, 1],
                                            destinationURL: file, documentTitle: "Cancel")
        let job = Task {
            try await ConversionWorker.convert(request) { update in
                if update.completedPages == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await job.value }
        #expect(try Data(contentsOf: file) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [file.lastPathComponent])
    }

    private func unzip(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
}
