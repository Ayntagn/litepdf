import Foundation

struct TextPage {
    let number: Int
    let lines: [String]

    init(number: Int, text: String) {
        self.number = number
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .newlines)
        self.lines = normalized.isEmpty ? [] : normalized.components(separatedBy: .newlines)
    }
}

enum ReflowExport {
    static func data(format: ExportFormat, title: String, pages: [TextPage]) throws -> Data {
        let title = title.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        let heading = title.isEmpty ? "Document" : title
        if format == .docx { return try WordExport.data(title: heading, pages: pages) }
        var blocks = [String]()
        for page in pages {
            try Task.checkCancellation()
            let heading = "Page \(page.number)"
            switch format {
            case .plainText:
                let header = pages.count == 1 ? [] : ["--- \(heading) ---"]
                blocks.append((header + page.lines).joined(separator: "\n"))
            case .markdown:
                let paragraphs = page.lines.filter { !$0.isEmpty }.map(markdownLiteral)
                blocks.append((["## \(heading)"] + paragraphs).joined(separator: "\n\n"))
            case .html:
                let paragraphs = page.lines.map { "<p>\(escapedMarkup($0))</p>" }.joined(separator: "\n")
                blocks.append("<section>\n<h2>\(heading)</h2>\n\(paragraphs)\n</section>")
            case .docx, .png, .jpeg:
                throw ConversionError.couldNotEncode
            }
        }
        let body = blocks.joined(separator: "\n\n")
        let text: String
        switch format {
        case .plainText:
            text = body + "\n"
        case .markdown:
            text = "# \(markdownLiteral(heading))\n\n\(body)\n"
        case .html:
            let title = escapedMarkup(heading)
            text = """
            <!doctype html>
            <html lang="und">
            <head><meta charset="utf-8" /><title>\(title)</title>
            <style>body{font:1rem/1.55 system-ui,sans-serif;max-width:48rem;margin:3rem auto;padding:0 1rem}section{margin:2rem 0}p{white-space:pre-wrap}</style>
            </head><body>
            <h1>\(title)</h1>
            \(body)
            </body></html>

            """
        default:
            throw ConversionError.couldNotEncode
        }
        return Data(text.utf8)
    }

    private static func markdownLiteral(_ line: String) -> String {
        let inlineSyntax = CharacterSet(charactersIn: "\\\u{60}*_[]<>|~")
        var result = ""
        for scalar in line.unicodeScalars {
            if inlineSyntax.contains(scalar) { result.append("\\") }
            result.unicodeScalars.append(scalar)
        }
        // Escape actual entities and block openers while leaving ordinary punctuation readable.
        result = result.replacingOccurrences(of: #"&(?=(?:#[0-9]+|#[xX][a-fA-F0-9]+|[A-Za-z][A-Za-z0-9]*);)"#,
                                             with: #"\\&"#, options: .regularExpression)
        result = result.replacingOccurrences(of: #"^([ \t]*)([#=+-])"#,
                                             with: #"$1\\$2"#, options: .regularExpression)
        return result.replacingOccurrences(of: #"^([ \t]*[0-9]{1,9})([.)])(?=[ \t]|$)"#,
                                           with: #"$1\\$2"#, options: .regularExpression)
    }
}

/// Escapes HTML text and WordprocessingML text, including XML 1.0's restricted control characters.
func escapedMarkup(_ text: String) -> String {
    var result = ""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "&": result += "&amp;"
        case "<": result += "&lt;"
        case ">": result += "&gt;"
        case "\"": result += "&quot;"
        case "'": result += "&#39;"
        default:
            switch scalar.value {
            case 9, 10, 13, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF:
                result.unicodeScalars.append(scalar)
            default:
                result.append("\u{FFFD}")
            }
        }
    }
    return result
}
