import Foundation

public struct ScriptParser {
    private static let audioHeaderRegex = try! NSRegularExpression(
        pattern: #"^([^/\\\n\r。！？!?]+?\.(?:wav|m4a|mp3))$"#,
        options: [.caseInsensitive]
    )

    private static let markdownHeaderRegex = try! NSRegularExpression(
        pattern: #"^\s*(#{1,6})\s+(.+?)\s*$"#
    )

    private static let bracketNoteRegex = try! NSRegularExpression(
        pattern: #"(\[[^\]\n]*\]|【[^】\n]*】|\([^\)\n]*\)|（[^）\n]*）)"#
    )

    /// - Parameter keepsLinesWhole: makes every line one sentence, however long. A line with nothing but brackets
    ///   joins the sentence before it.
    public static func parse(rawText: String, treatBracketsAsNotes: Bool, keepsLinesWhole: Bool = false) -> [Chapter] {
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.components(separatedBy: "\n")

        var chapters: [Chapter] = []
        var currentChapter: Chapter?

        func ensureChapter() -> Chapter {
            if let existing = currentChapter {
                return existing
            }
            let defaultCh = Chapter(title: "默认章节", explicitFilename: nil, lines: [])
            currentChapter = defaultCh
            return defaultCh
        }

        func commitCurrentChapter() {
            if let ch = currentChapter {
                if !ch.lines.isEmpty || ch.explicitFilename != nil || ch.title != "默认章节" {
                    chapters.append(ch)
                }
                currentChapter = nil
            }
        }

        for rawLine in rawLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            // 1. Check Markdown header (# / ## / ###)
            if let mdTitle = matchMarkdownHeader(trimmed) {
                commitCurrentChapter()
                if let audioName = matchAudioFilename(mdTitle) {
                    let stem = URL(fileURLWithPath: audioName).deletingPathExtension().lastPathComponent
                    currentChapter = Chapter(title: stem, explicitFilename: audioName, lines: [])
                } else {
                    currentChapter = Chapter(title: mdTitle, explicitFilename: nil, lines: [])
                }
                continue
            }

            // 2. Check standalone audio filename header (e.g. 01_intro.wav)
            if let audioName = matchAudioFilename(trimmed) {
                commitCurrentChapter()
                let stem = URL(fileURLWithPath: audioName).deletingPathExtension().lastPathComponent
                currentChapter = Chapter(title: stem, explicitFilename: audioName, lines: [])
                continue
            }

            // 3. Regular content line: split only very long paragraphs (>120 chars)
            var chapter = ensureChapter()
            var chunks = trimmed.count > 120 && !keepsLinesWhole ? splitLongParagraph(trimmed) : [trimmed]
            if keepsLinesWhole, isOnlyBrackets(trimmed), let previous = chapter.lines.popLast() {
                chunks = [previous.text + " " + trimmed]
            }

            for chunk in chunks {
                let lineText = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
                if lineText.isEmpty { continue }

                let (spokenText, spans, isNoteOnly) = analyzeBrackets(lineText, treatBracketsAsNotes: treatBracketsAsNotes)
                let scriptLine = ScriptLine(
                    chapterId: chapter.id,
                    text: lineText,
                    spokenText: spokenText,
                    noteSpans: spans,
                    isNoteOnly: isNoteOnly
                )
                chapter.lines.append(scriptLine)
            }
            currentChapter = chapter
        }

        commitCurrentChapter()

        if chapters.isEmpty {
            return []
        }

        return chapters
    }

    private static func matchMarkdownHeader(_ line: String) -> String? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = markdownHeaderRegex.firstMatch(in: line, range: range),
              let titleRange = Range(match.range(at: 2), in: line) else {
            return nil
        }
        let title = String(line[titleRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    private static func matchAudioFilename(_ line: String) -> String? {
        var cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip optional trailing colon (: / ：)
        while let last = cleaned.last, last == ":" || last == "：" {
            cleaned.removeLast()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip optional wrapping Markdown emphasis/backticks (` * _)
        let wrapperChars: Set<Character> = ["`", "*", "_"]
        while cleaned.count >= 2,
              let first = cleaned.first, let last = cleaned.last,
              first == last, wrapperChars.contains(first) {
            cleaned.removeFirst()
            cleaned.removeLast()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        guard cleaned.count <= 120 else { return nil }
        let range = NSRange(cleaned.startIndex..., in: cleaned)
        guard let match = audioHeaderRegex.firstMatch(in: cleaned, range: range),
              let nameRange = Range(match.range(at: 1), in: cleaned) else {
            return nil
        }
        let filename = String(cleaned[nameRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? nil : filename
    }

    private static func isOnlyBrackets(_ line: String) -> Bool {
        let range = NSRange(line.startIndex..., in: line)
        guard bracketNoteRegex.firstMatch(in: line, range: range) != nil else { return false }
        let rest = bracketNoteRegex.stringByReplacingMatches(in: line, range: range, withTemplate: "")
        return !rest.contains { $0.isLetter || $0.isNumber }
    }

    private static func analyzeBrackets(_ text: String, treatBracketsAsNotes: Bool) -> (spoken: String, spans: [TextSpan], isNoteOnly: Bool) {
        guard treatBracketsAsNotes else {
            return (text, [], false)
        }

        let nsRange = NSRange(text.startIndex..., in: text)
        let matches = bracketNoteRegex.matches(in: text, range: nsRange)
        if matches.isEmpty {
            return (text, [], false)
        }

        var spans: [TextSpan] = []
        var spokenParts: [String] = []
        var cursor = text.startIndex

        for match in matches {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            if cursor < swiftRange.lowerBound {
                spokenParts.append(String(text[cursor..<swiftRange.lowerBound]))
            }
            let lowerOffset = text.distance(from: text.startIndex, to: swiftRange.lowerBound)
            let upperOffset = text.distance(from: text.startIndex, to: swiftRange.upperBound)
            spans.append(TextSpan(lowerBound: lowerOffset, upperBound: upperOffset))
            cursor = swiftRange.upperBound
        }
        if cursor < text.endIndex {
            spokenParts.append(String(text[cursor..<text.endIndex]))
        }

        let spoken = spokenParts
            .joined(separator: " ")
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let spokenTokens = BilingualText.tokenize(spoken)
        let isNoteOnly = spokenTokens.isEmpty
        return (spoken, spans, isNoteOnly)
    }

    private static func splitLongParagraph(_ paragraph: String) -> [String] {
        var result: [String] = []
        let chars = Array(paragraph)
        var start = 0
        var i = 0

        let chineseEnders: Set<Character> = ["。", "！", "？", "；"]
        let latinEnders: Set<Character> = [".", "!", "?"]

        while i < chars.count {
            let ch = chars[i]
            var shouldSplit = false

            if chineseEnders.contains(ch) {
                shouldSplit = true
            } else if latinEnders.contains(ch) {
                let nextIsSpaceOrEnd = (i + 1 >= chars.count) || chars[i + 1] == " "
                let isDecimal = ch == "."
                    && i > 0 && chars[i - 1].isNumber
                    && i + 1 < chars.count && chars[i + 1].isNumber
                let prevWord = precedingWord(in: chars, before: i).lowercased()
                let isAbbrev = ch == "." && ["mr", "mrs", "ms", "dr", "prof", "vs", "e.g", "i.e", "etc"].contains(prevWord)
                if nextIsSpaceOrEnd && !isDecimal && !isAbbrev {
                    shouldSplit = true
                }
            }

            if shouldSplit {
                let chunk = String(chars[start...i]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !chunk.isEmpty {
                    result.append(chunk)
                }
                start = i + 1
                while start < chars.count && chars[start] == " " {
                    start += 1
                }
                i = start
                continue
            }
            i += 1
        }

        if start < chars.count {
            let tail = String(chars[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                result.append(tail)
            }
        }
        return result.isEmpty ? [paragraph] : result
    }

    private static func precedingWord(in chars: [Character], before idx: Int) -> String {
        var j = idx - 1
        while j >= 0 && (chars[j].isLetter || chars[j] == ".") {
            j -= 1
        }
        if j + 1 < idx {
            return String(chars[(j + 1)..<idx])
        }
        return ""
    }
}
