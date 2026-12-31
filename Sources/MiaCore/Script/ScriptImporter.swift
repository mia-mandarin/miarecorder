import Foundation

public struct ImportedScript: Sendable {
    public let suggestedTitle: String?
    public let rawText: String
    public let chapters: [Chapter]

    public init(suggestedTitle: String?, rawText: String, chapters: [Chapter]) {
        self.suggestedTitle = suggestedTitle
        self.rawText = rawText
        self.chapters = chapters
    }
}

public enum ScriptImporterError: LocalizedError {
    case unsupportedFormat(String)
    case readFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext): return "不支持的脚本格式：.\(ext)（支持 .docx / .txt / .md）"
        case .readFailed(let msg): return "读取脚本失败：\(msg)"
        }
    }
}

public enum ScriptImporter {
    public static func loadText(from url: URL) throws -> String {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "txt", "md", "markdown":
            do {
                return try String(contentsOf: url, encoding: .utf8)
            } catch {
                throw ScriptImporterError.readFailed(error.localizedDescription)
            }
        case "docx":
            return try extractTextFromDocx(url: url)
        default:
            throw ScriptImporterError.unsupportedFormat(ext)
        }
    }

    public static func importScript(from url: URL, treatBracketsAsNotes: Bool, keepsLinesWhole: Bool = false) throws -> ImportedScript {
        let rawText = try loadText(from: url)
        let parsed = ScriptParser.parse(rawText: rawText, treatBracketsAsNotes: treatBracketsAsNotes, keepsLinesWhole: keepsLinesWhole)
        let (title, cleanedChapters) = extractLeadingTitleIfAny(chapters: parsed)
        return ImportedScript(
            suggestedTitle: title ?? url.deletingPathExtension().lastPathComponent,
            rawText: rawText,
            chapters: cleanedChapters
        )
    }

    /// If the first chapter is `"默认章节"` containing only a single short title line followed by
    /// explicit chapters (e.g., `Chinese Measure Words Finally Explained` before `00_Opening.wav`),
    /// promote it as the project title and drop the dummy `"默认章节"`.
    public static func extractLeadingTitleIfAny(chapters: [Chapter]) -> (title: String?, chapters: [Chapter]) {
        guard chapters.count >= 2,
              let first = chapters.first,
              first.explicitFilename == nil,
              first.title == "默认章节",
              first.lines.count == 1,
              let onlyLine = first.lines.first,
              !onlyLine.isNoteOnly,
              onlyLine.text.count <= 90,
              chapters[1].explicitFilename != nil || chapters[1].title != "默认章节" else {
            return (nil, chapters)
        }
        return (onlyLine.text.trimmingCharacters(in: .whitespacesAndNewlines), Array(chapters.dropFirst()))
    }

    private static func extractTextFromDocx(url: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", url.path, "word/document.xml"]

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw ScriptImporterError.readFailed("无法解压 .docx 文件：\(error.localizedDescription)")
        }
        let xmlData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0, !xmlData.isEmpty else {
            let msg = String(data: errData, encoding: .utf8) ?? "找不到 word/document.xml"
            throw ScriptImporterError.readFailed(msg)
        }

        let parser = DocxXMLTextParser()
        return parser.parse(data: xmlData)
    }
}

private final class DocxXMLTextParser: NSObject, XMLParserDelegate {
    private var paragraphs: [String] = []
    private var currentParagraph = ""
    private var insideText = false

    func parse(data: Data) -> String {
        paragraphs = []
        currentParagraph = ""
        insideText = false
        let xml = XMLParser(data: data)
        xml.delegate = self
        xml.parse()
        return paragraphs.joined(separator: "\n")
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if local == "p" {
            currentParagraph = ""
        } else if local == "t" {
            insideText = true
        } else if local == "br" || local == "cr" {
            currentParagraph += "\n"
        } else if local == "tab" {
            currentParagraph += "\t"
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideText {
            currentParagraph += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if local == "t" {
            insideText = false
        } else if local == "p" {
            let trimmed = currentParagraph.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                paragraphs.append(trimmed)
            }
            currentParagraph = ""
        }
    }
}
