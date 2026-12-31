import XCTest
@testable import MiaCore

final class ScriptParserTests: XCTestCase {
    func testMarkdownAndWavChapters() {
        let script = """
        # 01_intro.wav
        大家好！Welcome to Chinese class.
        今天我们学习生词。[微笑]

        02_vocab.wav
        不好意思 (bù hǎo yì si) — excuse me.
        没关系 — no problem.

        ## 练习部分
        请跟我读。
        """

        let chapters = ScriptParser.parse(rawText: script, treatBracketsAsNotes: true)
        XCTAssertEqual(chapters.count, 3)

        XCTAssertEqual(chapters[0].explicitFilename, "01_intro.wav")
        XCTAssertEqual(chapters[0].title, "01_intro")
        XCTAssertEqual(chapters[0].lines.count, 2)
        XCTAssertEqual(chapters[0].lines[1].spokenText, "今天我们学习生词。")
        XCTAssertFalse(chapters[0].lines[1].noteSpans.isEmpty)

        XCTAssertEqual(chapters[1].explicitFilename, "02_vocab.wav")
        XCTAssertEqual(chapters[1].lines[0].spokenText, "不好意思 — excuse me.")

        XCTAssertNil(chapters[2].explicitFilename)
        XCTAssertEqual(chapters[2].title, "练习部分")
        XCTAssertEqual(chapters[2].suggestedExportFilename(index: 2, format: .wav), "03_练习部分.wav")
    }

    func testBracketNotesToggleOff() {
        let script = "今天学习中文 (slowly) [微笑]"
        let chapters = ScriptParser.parse(rawText: script, treatBracketsAsNotes: false)
        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters[0].lines.count, 1)
        XCTAssertEqual(chapters[0].lines[0].spokenText, script)
        XCTAssertTrue(chapters[0].lines[0].noteSpans.isEmpty)
        XCTAssertFalse(chapters[0].lines[0].isNoteOnly)
    }

    func testKeepingLinesWhole() throws {
        let long = String(repeating: "This is one of several sentences. ", count: 6).trimmingCharacters(in: .whitespaces)
        let script = "[开场画面]\n\(long)\n\n（停顿一下）【看镜头】。\n短句 (笑)\n(slowly) go on\n02.wav\n[片头]\n第二章。"
        XCTAssertGreaterThan(ScriptParser.parse(rawText: script, treatBracketsAsNotes: true)[0].lines.count, 6)

        let chapters = ScriptParser.parse(rawText: script, treatBracketsAsNotes: true, keepsLinesWhole: true)
        let first = chapters[0].lines
        XCTAssertEqual(first.map(\.text), [
            "[开场画面]", long + " （停顿一下）【看镜头】。", "短句 (笑)", "(slowly) go on"
        ])
        XCTAssertEqual(first.map(\.isNoteOnly), [true, false, false, false])
        XCTAssertTrue(first[1].spokenText.hasPrefix(long))
        XCTAssertFalse(first[1].spokenText.contains("停顿"))
        // Never joins the chapter before
        XCTAssertEqual(chapters[1].lines.map(\.text), ["[片头]", "第二章。"])

        // Read aloud when brackets aren't notes, still with the sentence before
        let spoken = ScriptParser.parse(rawText: "你好\n(nǐ hǎo)", treatBracketsAsNotes: false, keepsLinesWhole: true)
        XCTAssertEqual(spoken[0].lines.map(\.spokenText), ["你好 (nǐ hǎo)"])
    }

    func testProjectsSavedBeforeTheOptionStillOpen() throws {
        let project = Project(title: "old", keepsLinesWhole: true)
        let data = try JSONEncoder().encode(project)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: data), project)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["keepsLinesWhole"] = nil
        let opened = try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertFalse(opened.keepsLinesWhole)
        XCTAssertEqual(opened.id, project.id)
    }

    func testNoteOnlyLineDetected() {
        let script = "[画面切换：展示咖啡馆照片]\n我们去喝咖啡吧。"
        let chapters = ScriptParser.parse(rawText: script, treatBracketsAsNotes: true)
        XCTAssertEqual(chapters[0].lines.count, 2)
        XCTAssertTrue(chapters[0].lines[0].isNoteOnly)
        XCTAssertFalse(chapters[0].lines[1].isNoteOnly)
    }

    func testStandaloneAudioFilenameHeadersWithoutHash() {
        let script = """
        intro.wav
        大家好，这是开场白。

        1.1_vocab.wav
        不好意思 means excuse me.

        第一课(上).wav
        请跟我读。

        03_outro.wav：
        Thanks for watching!

        `DIALOGUE.WAV`
        你叫什么名字？

        请把文件保存为 test.wav。
        """

        let chapters = ScriptParser.parse(rawText: script, treatBracketsAsNotes: true)
        XCTAssertEqual(chapters.count, 5)

        XCTAssertEqual(chapters[0].explicitFilename, "intro.wav")
        XCTAssertEqual(chapters[0].title, "intro")
        XCTAssertEqual(chapters[0].lines.count, 1)

        XCTAssertEqual(chapters[1].explicitFilename, "1.1_vocab.wav")
        XCTAssertEqual(chapters[1].title, "1.1_vocab")
        XCTAssertEqual(chapters[1].lines.count, 1)

        XCTAssertEqual(chapters[2].explicitFilename, "第一课(上).wav")
        XCTAssertEqual(chapters[2].title, "第一课(上)")
        XCTAssertEqual(chapters[2].lines.count, 1)

        XCTAssertEqual(chapters[3].explicitFilename, "03_outro.wav")
        XCTAssertEqual(chapters[3].title, "03_outro")
        XCTAssertEqual(chapters[3].lines.count, 1)

        XCTAssertEqual(chapters[4].explicitFilename, "DIALOGUE.WAV")
        XCTAssertEqual(chapters[4].title, "DIALOGUE")
        XCTAssertEqual(chapters[4].lines.count, 2)
        XCTAssertEqual(chapters[4].lines[1].text, "请把文件保存为 test.wav。")
    }

    func testDocxImportOnRealTestScriptIfPresent() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let docxURL = repoRoot.appendingPathComponent("real-test/量词长视频-脚本.docx")
        guard FileManager.default.fileExists(atPath: docxURL.path) else {
            throw XCTSkip("real-test docx not present")
        }

        let imported = try ScriptImporter.importScript(from: docxURL, treatBracketsAsNotes: true)
        XCTAssertEqual(imported.suggestedTitle, "Chinese Measure Words Finally Explained")
        XCTAssertEqual(imported.chapters.count, 6)
        XCTAssertEqual(imported.chapters.first?.explicitFilename, "00_Opening.wav")
        XCTAssertEqual(imported.chapters.last?.explicitFilename, "05_Ending.wav")
        XCTAssertEqual(imported.chapters.flatMap(\.lines).filter { !$0.isNoteOnly }.count, 138)
    }
}
