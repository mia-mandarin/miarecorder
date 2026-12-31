import XCTest
@testable import MiaCore

final class DecimalTests: XCTestCase {
    private func lines(_ text: String) -> [String] {
        ScriptParser.parse(rawText: text, treatBracketsAsNotes: true)[0].lines.map(\.spokenText)
    }

    /// Only paragraphs over 120 characters are split into sentences.
    func testDecimalPointDoesNotEndASentence() {
        let english = ["It costs 3.5 dollars.", "I have 3.", "You have 5."]
        let chinese = ["这个苹果3.5元。", "那个2元。"]
        let filler = String(repeating: "and so on ", count: 13) + "end."
        XCTAssertEqual(lines((english + [filler]).joined(separator: " ")), english + [filler])
        XCTAssertEqual(lines(chinese.joined() + filler), chinese + [filler])
    }

    func testTokensReadDecimalsAloud() {
        XCTAssertEqual(BilingualText.tokenize("3.14元"), ["三", "点", "一", "四", "元"])
        XCTAssertEqual(BilingualText.tokenize("about 12.5 cups."), ["about", "twelve", "point", "five", "cups"])
        XCTAssertEqual(BilingualText.tokenize("I have 3. 5 more"), ["i", "have", "three", "five", "more"])
    }

    func testWhisperDecimalStaysOneWord() throws {
        func token(_ text: String, _ from: Int) -> [String: Any] { ["text": text, "offsets": ["from": from, "to": from + 200], "p": 0.9] }
        let json: [String: Any] = ["transcription": [[
            "offsets": ["from": 0, "to": 2000], "text": " costs 3.5 dollars.",
            "tokens": [token(" costs", 0), token(" 3", 300), token(".", 500), token("5", 700), token(" dollars", 1000), token(".", 1300)]
        ]]]
        let words = try WhisperASRService.parseWhisperJSON(data: JSONSerialization.data(withJSONObject: json))[0].words
        XCTAssertEqual(words.map(\.text), ["costs", "3.5", "dollars"])
        XCTAssertEqual(words.map(\.followedBySentenceBreak), [false, false, true])
    }

    func testSpokenPointIsKept() {
        for (script, spoken) in [("这个苹果3.5元。", "这 个 苹 果 三 点 五 元"), ("It costs 3.5 dollars today.", "it costs three point five dollars today")] {
            var project = Project(title: "t", mode: .scripted, rawScript: script, chapters: ScriptParser.parse(rawText: script, treatBracketsAsNotes: true))
            let session = RecordingSession(audioFilename: "a.wav", duration: 6)
            project.sessions = [session]
            let words = spoken.split(separator: " ").enumerated().map { i, w in
                WordToken(text: String(w), startTime: 1 + Double(i) * 0.3, endTime: 1.25 + Double(i) * 0.3)
            }
            ScriptAligner.alignSession(project: &project, sessionId: session.id, asrSegments: [
                ASRSegment(startTime: 1, endTime: words.last!.endTime, text: spoken, words: words)
            ])
            let kept = project.allLines[0].selectedTake?.words.filter { !$0.isMuted }.map(\.text)
            XCTAssertEqual(kept, words.map(\.text))
        }
    }
}
