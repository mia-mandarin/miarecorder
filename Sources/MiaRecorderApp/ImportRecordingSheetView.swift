import AppKit
import MiaCore
import SwiftUI
import UniformTypeIdentifiers

/// Starts a project from material recorded elsewhere: a script (file or pasted) plus one or more audio files.
struct ImportRecordingSheetView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var scriptText = ""
    @State private var scriptFilename: String?
    @State private var treatBrackets = AppSettings.shared.treatBracketsAsNotes
    @State private var keepsLines = AppSettings.shared.keepsLinesWhole
    @State private var audioURLs: [URL] = []
    @State private var importError: String?
    @State private var isDropTargeted = false

    private static let scriptExtensions: Set<String> = ["txt", "md", "markdown", "docx"]

    private var hasScript: Bool {
        !scriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canImport: Bool {
        !audioURLs.isEmpty && !appState.isProcessingAI
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("导入已有录音")
                    .font(.system(size: 18, weight: .semibold))
                Text("提供脚本和录好的音频，AI 会按脚本对齐、去重；也可以自己框选剪辑。文件可直接拖入此窗口。")
                    .font(.system(size: 12))
                    .foregroundStyle(MiaTheme.secondaryText)
            }

            TextField("项目名称（可选）", text: $title)
                .textFieldStyle(.roundedBorder)

            scriptSection
            audioSection

            if let importError {
                Text(importError)
                    .font(.system(size: 12))
                    .foregroundStyle(MiaTheme.accent)
            } else if appState.isProcessingAI {
                Text("当前有正在进行的处理任务，请等待完成后再导入。")
                    .font(.system(size: 12))
                    .foregroundStyle(MiaTheme.amber)
            }

            HStack(spacing: 10) {
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("导入并人工剪辑") { startImport(runAICut: false) }
                    .disabled(!canImport)
                Button("导入并 AI 粗剪") { startImport(runAICut: true) }
                    .buttonStyle(.borderedProminent)
                    .tint(MiaTheme.accent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canImport)
            }
        }
        .padding(24)
        .frame(width: 580)
        .background(isDropTargeted ? MiaTheme.accentSoft : Color.clear)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDrop)
    }

    private var scriptSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("脚本")
                    .font(.system(size: 13, weight: .semibold))
                Text(scriptFilename ?? "可选；没有脚本时按自由录音处理")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MiaTheme.mutedText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Toggle("严格按行分句", isOn: $keepsLines)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                    .help("一行就是一句，再长也不拆开；只有括号的行并入上一句")
                Toggle("括号内容为注释", isOn: $treatBrackets)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                Button("选择文档…", action: pickScript)
                    .help("支持 .docx / .txt / .md")
            }
            TextEditor(text: $scriptText)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 150)
                .background(MiaTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(MiaTheme.hairline))
                .overlay(alignment: .topLeading) {
                    if scriptText.isEmpty {
                        Text("粘贴脚本，或选择 / 拖入文档…")
                            .font(.system(size: 13))
                            .foregroundStyle(MiaTheme.mutedText)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    private var audioSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("录音")
                    .font(.system(size: 13, weight: .semibold))
                Text(audioURLs.isEmpty ? "可多选，文件名与章节同名时会自动归位" : "已选 \(audioURLs.count) 个")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MiaTheme.mutedText)
                Spacer()
                Button("添加音频…", action: pickAudio)
                    .help("支持 .m4a / .wav / .mp3 / .aac / .aiff / .flac")
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(audioURLs, id: \.self) { url in
                        HStack(spacing: 8) {
                            Image(systemName: "waveform")
                                .foregroundStyle(MiaTheme.accent)
                            Text(url.lastPathComponent)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                audioURLs.removeAll { $0 == url }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(MiaTheme.mutedText)
                            }
                            .buttonStyle(.plain)
                            .help("移除")
                        }
                        .font(.system(size: 12))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(height: 120)
            .background(MiaTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(MiaTheme.hairline))
        }
    }

    private func pickScript() {
        let panel = NSOpenPanel()
        panel.title = "选择脚本"
        panel.allowedContentTypes = [
            UTType(filenameExtension: "docx") ?? .data,
            .plainText,
            UTType(filenameExtension: "md") ?? .plainText
        ]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        addFiles([url])
    }

    private func pickAudio() {
        let panel = NSOpenPanel()
        panel.title = "选择录音文件"
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        addFiles(panel.urls)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in addFiles([url]) }
            }
        }
        return !providers.isEmpty
    }

    private func addFiles(_ urls: [URL]) {
        importError = nil
        for url in urls {
            if Self.scriptExtensions.contains(url.pathExtension.lowercased()) {
                do {
                    let imported = try ScriptImporter.importScript(from: url, treatBracketsAsNotes: treatBrackets, keepsLinesWhole: keepsLines)
                    scriptText = imported.rawText
                    scriptFilename = url.lastPathComponent
                    if title.isEmpty { title = imported.suggestedTitle ?? "" }
                } catch {
                    importError = error.localizedDescription
                }
            } else if UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true {
                if !audioURLs.contains(url) { audioURLs.append(url) }
            } else {
                importError = "不支持的文件：\(url.lastPathComponent)"
            }
        }
        audioURLs.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func startImport(runAICut: Bool) {
        dismiss()
        appState.createProjectFromRecordings(
            title: title,
            scriptText: hasScript ? scriptText : "",
            treatBracketsAsNotes: treatBrackets,
            keepsLinesWhole: keepsLines,
            audioURLs: audioURLs,
            runAICut: runAICut
        )
    }
}
