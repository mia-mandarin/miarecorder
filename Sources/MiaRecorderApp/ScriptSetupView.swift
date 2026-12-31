import MiaCore
import SwiftUI
import UniformTypeIdentifiers

struct ScriptSetupView: View {
    @EnvironmentObject private var appState: AppState
    let project: Project

    @State private var draftText = ""
    @State private var treatBrackets = true
    @State private var keepsLines = false
    @State private var isDropTargeted = false
    @State private var editingUnlocked = false
    @State private var showUnlockConfirmation = false

    /// Any script change rebuilds the chapters and drops every take, so it needs explicit consent first.
    private var isLocked: Bool {
        (appState.activeProject ?? project).hasCuts && !editingUnlocked
    }

    var body: some View {
        VStack(spacing: 0) {
            // Subtle header strip
            HStack(spacing: 12) {
                TextField("项目标题", text: Binding(
                    get: { appState.activeProject?.title ?? "" },
                    set: { newVal in appState.updateActiveProject { $0.title = newVal } }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(MiaTheme.primaryText)

                Spacer()

                Button {
                    openScriptFilePanel()
                } label: {
                    Label("导入文档", systemImage: "doc.badge.plus")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MiaTheme.primaryText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(MiaTheme.elevated, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isLocked)
                .help("支持 .docx / .txt / .md")

                Toggle("严格按行分句", isOn: $keepsLines)
                    .toggleStyle(.switch)
                    .disabled(isLocked)
                    .controlSize(.small)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MiaTheme.secondaryText)
                    .fixedSize()
                    .help("一行就是一句，再长也不拆开；只有括号的行并入上一句。逐句录制时，剪辑只修整每句的首尾，中间的停顿和语气声都保留")
                    .onChange(of: keepsLines) { _, newValue in
                        appState.reparseScript(rawText: draftText, treatBracketsAsNotes: treatBrackets, keepsLinesWhole: newValue)
                    }

                Toggle("括号内容作为非朗读注释", isOn: $treatBrackets)
                    .toggleStyle(.switch)
                    .disabled(isLocked)
                    .controlSize(.small)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MiaTheme.secondaryText)
                    .fixedSize()
                    .onChange(of: treatBrackets) { _, newValue in
                        appState.reparseScript(rawText: draftText, treatBracketsAsNotes: newValue, keepsLinesWhole: keepsLines)
                    }
            }
            .padding(.horizontal, 36)
            .padding(.top, 24)
            .padding(.bottom, 14)

            if isLocked {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(MiaTheme.amber)
                    Text("本项目已有剪辑结果，修改脚本会将其清除，因此脚本已锁定。")
                        .foregroundStyle(MiaTheme.primaryText)
                    Spacer()
                    Button("修改脚本…") { showUnlockConfirmation = true }
                }
                .font(.system(size: 12.5))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(MiaTheme.amberSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 36)
                .padding(.bottom, 12)
            }

            // Paper-like distraction-free script editor
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(MiaTheme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(isDropTargeted ? MiaTheme.accent : MiaTheme.hairline, lineWidth: isDropTargeted ? 2 : 1)
                    )

                if isLocked {
                    // Read-only text rather than a disabled TextEditor, which still accepts keyboard focus
                    ScrollView {
                        Text(draftText)
                            .font(.system(size: 15.5))
                            .lineSpacing(7)
                            .foregroundStyle(MiaTheme.secondaryText)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 5)
                    }
                    .padding(22)
                } else {
                    TextEditor(text: $draftText)
                        .font(.system(size: 15.5))
                        .lineSpacing(7)
                        .foregroundStyle(MiaTheme.primaryText)
                        .scrollContentBackground(.hidden)
                        .padding(22)
                        .onChange(of: draftText) { _, newValue in
                            appState.reparseScript(rawText: newValue, treatBracketsAsNotes: treatBrackets, keepsLinesWhole: keepsLines)
                        }
                }

                if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("在这里粘贴教学脚本，或拖入 .docx / .txt / .md 文件…\n\n支持：\n• 单独一行 xxx.wav（无需 #）或 Markdown 标题（# / ##）作为章节拆分\n• 中英双语混合脚本与拼音\n• [画面说明] / (备注) 可选作为非朗读提示")
                        .font(.system(size: 14.5))
                        .lineSpacing(6)
                        .foregroundStyle(MiaTheme.mutedText)
                        .padding(27)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 36)
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers)
            }

            // Minimal bottom summary & CTA
            HStack {
                let current = appState.activeProject ?? project
                HStack(spacing: 10) {
                    Label("已识别 \(current.chapters.count) 个章节 · \(current.spokenLines.count) 句", systemImage: "text.alignleft")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MiaTheme.secondaryText)

                    if current.chapters.contains(where: { $0.explicitFilename != nil }) {
                        Text("含自定义文件名导出")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(MiaTheme.sage)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(MiaTheme.sageSoft, in: Capsule())
                    }
                }

                Spacer()

                Button {
                    appState.reparseScript(rawText: draftText, treatBracketsAsNotes: treatBrackets, keepsLinesWhole: keepsLines)
                    appState.focusedLineId = appState.activeProject?.spokenLines.first?.id
                    appState.activeMode = .record
                } label: {
                    HStack(spacing: 6) {
                        Text("开始录音")
                            .font(.system(size: 14, weight: .semibold))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(MiaTheme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 18)
        }
        .alert("修改脚本会清除剪辑结果", isPresented: $showUnlockConfirmation) {
            Button("继续修改", role: .destructive) { editingUnlocked = true }
            Button("取消", role: .cancel) {}
        } message: {
            Text("脚本一旦改动，本项目已有的 AI 与手工剪辑都会被清除，无法撤销。录音文件会保留，可以重新剪辑。")
        }
        .onAppear {
            draftText = project.rawScript
            treatBrackets = project.treatBracketsAsNotes
            keepsLines = project.keepsLinesWhole
        }
        .onChange(of: project.id) { _, _ in
            editingUnlocked = false
            draftText = appState.activeProject?.rawScript ?? ""
            treatBrackets = appState.activeProject?.treatBracketsAsNotes ?? true
            keepsLines = appState.activeProject?.keepsLinesWhole ?? false
        }
    }

    private func openScriptFilePanel() {
        let panel = NSOpenPanel()
        panel.title = "导入教学脚本"
        panel.allowedContentTypes = [
            UTType(filenameExtension: "docx") ?? .data,
            .plainText,
            UTType(filenameExtension: "md") ?? .plainText
        ]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importScriptURL(url)
    }

    private func importScriptURL(_ url: URL) {
        do {
            let imported = try ScriptImporter.importScript(from: url, treatBracketsAsNotes: treatBrackets, keepsLinesWhole: keepsLines)
            draftText = imported.rawText
            appState.applyImportedScript(imported, treatBracketsAsNotes: treatBrackets, keepsLinesWhole: keepsLines)
            appState.showToast("已导入 \(url.lastPathComponent)")
        } catch {
            appState.errorMessage = error.localizedDescription
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !isLocked, let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url,
                  ["txt", "md", "markdown", "docx"].contains(url.pathExtension.lowercased()) else {
                return
            }
            Task { @MainActor in
                importScriptURL(url)
            }
        }
        return true
    }
}
