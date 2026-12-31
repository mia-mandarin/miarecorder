import AppKit
import MiaCore
import SwiftUI
import UniformTypeIdentifiers

struct ExportSheetView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let project: Project

    @State private var format: ExportFormat = AppSettings.shared.defaultExportFormat
    @State private var mode: ExportMode = .combined
    @State private var includeSRT: Bool = AppSettings.shared.includeSRTByDefault
    @State private var isExporting = false
    @State private var exportedFiles: [URL] = []
    @State private var exportSummary: String?
    @State private var exportError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("导出音频与字幕")
                    .font(.system(size: 18, weight: .semibold))
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(MiaTheme.mutedText)
                }
                .buttonStyle(.plain)
            }

            Divider().opacity(0.6)

            // Format picker
            HStack {
                Text("音频格式")
                    .font(.system(size: 13.5, weight: .medium))
                    .frame(width: 90, alignment: .leading)
                Picker("", selection: $format) {
                    ForEach(ExportFormat.allCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            // Export mode (combined vs split by chapter)
            if project.hasMeaningfulChapters {
                HStack(alignment: .top) {
                    Text("导出方式")
                        .font(.system(size: 13.5, weight: .medium))
                        .frame(width: 90, alignment: .leading)
                        .padding(.top, 4)

                    VStack(alignment: .leading, spacing: 10) {
                        Picker("", selection: $mode) {
                            Text("合并为单个文件").tag(ExportMode.combined)
                            Text("按章节拆分导出").tag(ExportMode.splitByChapter)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()

                        if mode == .splitByChapter {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("将导出以下文件（共 \(project.chapters.count) 章）：")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(MiaTheme.secondaryText)
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(Array(project.chapters.enumerated()), id: \.element.id) { idx, ch in
                                            let name = ch.suggestedExportFilename(index: idx, format: format)
                                            Text("• \(name)" + (includeSRT ? "  +  .srt" : ""))
                                                .font(.system(size: 11.5, design: .monospaced))
                                                .foregroundStyle(MiaTheme.primaryText)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .frame(maxHeight: 150)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(MiaTheme.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }

            Toggle("同时导出 SRT 字幕文件", isOn: $includeSRT)
                .font(.system(size: 13))

            // Polish summary
            let polishParts: [String] = [
                project.polishSettings.enableDenoise ? "轻度降噪" : nil,
                "\(project.polishSettings.crossfadeMs)ms 平滑拼接",
                project.polishSettings.enableLoudnessNorm ? String(format: "%.0f LUFS (YouTube 标准)", project.polishSettings.targetLUFS) : nil
            ].compactMap { $0 }

            Label(polishParts.joined(separator: " · "), systemImage: "wand.and.stars")
                .font(.system(size: 11.5))
                .foregroundStyle(MiaTheme.secondaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MiaTheme.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            if let exportError {
                Text(exportError)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }

            if let exportSummary {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(MiaTheme.sage)
                    Text(exportSummary)
                        .font(.system(size: 12.5))
                        .foregroundStyle(MiaTheme.primaryText)
                    Spacer()
                    if let first = exportedFiles.first {
                        Button("在访达中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([first])
                        }
                        .font(.system(size: 12, weight: .medium))
                    }
                }
                .padding(12)
                .background(MiaTheme.sageSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            Spacer(minLength: 4)

            HStack {
                Text("预计总时长：\(formatDuration(project.selectedExportDuration))")
                    .font(.system(size: 12))
                    .foregroundStyle(MiaTheme.mutedText)
                Spacer()
                if isExporting {
                    ProgressView().controlSize(.small)
                }
                Button("取消") {
                    dismiss()
                }
                .buttonStyle(.bordered)

                Button("选择位置并导出") {
                    chooseDestinationAndExport()
                }
                .buttonStyle(.borderedProminent)
                .tint(MiaTheme.accent)
                .disabled(isExporting || project.selectedExportDuration <= 0)
            }
        }
        .padding(24)
        .frame(width: 480)
        .onAppear {
            if project.chapters.count > 1 || project.chapters.contains(where: { $0.explicitFilename != nil }) {
                mode = .splitByChapter
            }
        }
    }

    private func chooseDestinationAndExport() {
        AppSettings.shared.defaultExportFormat = format
        AppSettings.shared.includeSRTByDefault = includeSRT

        let destURL: URL
        if mode == .combined {
            let panel = NSSavePanel()
            panel.title = "导出合并音频"
            panel.nameFieldStringValue = "\(Chapter.sanitizeFilename(project.title)).\(format.fileExtension)"
            panel.allowedContentTypes = format == .wav ? [.wav] : [.mpeg4Audio]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            destURL = url
        } else {
            let panel = NSOpenPanel()
            panel.title = "选择章节导出文件夹"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            destURL = url
        }

        isExporting = true
        exportError = nil
        exportSummary = nil

        let request = ExportRequest(
            format: format,
            mode: mode,
            includeSRT: includeSRT,
            destinationURL: destURL
        )
        let pid = project.id
        let store = appState.store

        Task.detached(priority: .userInitiated) {
            do {
                let result = try AudioExporter.export(project: project, request: request) { session in
                    store.sessionAudioURL(for: session, in: pid)
                }
                await MainActor.run {
                    self.isExporting = false
                    self.exportedFiles = result.outputFiles
                    self.exportSummary = String(
                        format: "导出成功！共 %d 个文件（时长 %@，%.1f LUFS）",
                        result.outputFiles.count,
                        formatDuration(result.totalDuration),
                        result.measuredLUFS
                    )
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.exportError = error.localizedDescription
                }
            }
        }
    }
}
