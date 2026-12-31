import MiaCore
import SwiftUI

struct SidebarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var renamingProjectId: UUID?
    @State private var renameText = ""
    @State private var projectPendingDeletion: Project?

    var body: some View {
        // List MUST be the direct root view of NavigationSplitView's sidebar column so macOS
        // natively preserves the safe area below the close/minimize/fullscreen traffic lights.
        List {
            Section {
                VStack(spacing: 8) {
                    Button {
                        appState.createScriptProject()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.text.fill")
                                .font(.system(size: 13))
                            Text("新建脚本项目")
                                .font(.system(size: 13, weight: .medium))
                            Spacer()
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(MiaTheme.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        appState.createFreeformProject()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "waveform")
                                .font(.system(size: 13))
                            Text("无脚本快录")
                                .font(.system(size: 13, weight: .medium))
                            Spacer()
                        }
                        .foregroundStyle(MiaTheme.primaryText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(MiaTheme.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        appState.showImportSheet = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 13))
                            Text("导入已有录音")
                                .font(.system(size: 13, weight: .medium))
                            Spacer()
                        }
                        .foregroundStyle(MiaTheme.primaryText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(MiaTheme.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("提供脚本和已经录好的音频，直接进入 AI 或人工剪辑")
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 6, bottom: 8, trailing: 6))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            if let project = appState.activeProject, !project.chapters.isEmpty {
                Section("当前章节") {
                    ForEach(Array(project.chapters.enumerated()), id: \.element.id) { idx, chapter in
                        Button {
                            appState.selectedChapterId = chapter.id
                            if let firstSpoken = chapter.lines.first(where: { !$0.isNoteOnly }) {
                                appState.jumpToLine(firstSpoken.id)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text(String(format: "%02d", idx + 1))
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(MiaTheme.mutedText)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(chapter.explicitFilename ?? chapter.title)
                                        .font(.system(size: 12.5, weight: appState.selectedChapterId == chapter.id ? .semibold : .regular))
                                        .foregroundStyle(MiaTheme.primaryText)
                                        .lineLimit(1)
                                    let spokenCount = chapter.lines.filter { !$0.isNoteOnly && !$0.isAdLib }.count
                                    let matchedCount = chapter.lines.filter { !$0.isNoteOnly && !$0.isAdLib && $0.selectedTake != nil }.count
                                    Text(matchedCount > 0 ? "\(matchedCount)/\(spokenCount) 已匹配" : "\(spokenCount) 句")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(MiaTheme.mutedText)
                                }
                                Spacer()
                                if chapter.activeWarningCount > 0 {
                                    HStack(spacing: 2) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.system(size: 9))
                                        Text("\(chapter.activeWarningCount)")
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    }
                                    .foregroundStyle(MiaTheme.amber)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(MiaTheme.amberSoft, in: Capsule())
                                } else if chapter.lines.contains(where: { $0.selectedTake != nil }) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(MiaTheme.sage.opacity(0.85))
                                }
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(
                            appState.selectedChapterId == chapter.id
                                ? MiaTheme.accentSoft
                                : Color.clear
                        )
                    }
                }
            }

            Section("最近项目") {
                if appState.projects.isEmpty {
                    Text("暂无项目")
                        .font(.system(size: 12))
                        .foregroundStyle(MiaTheme.mutedText)
                } else {
                    ForEach(appState.projects) { project in
                        projectRow(project)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .alert(
            "删除项目「\(projectPendingDeletion?.title ?? "")」？",
            isPresented: Binding(
                get: { projectPendingDeletion != nil },
                set: { if !$0 { projectPendingDeletion = nil } }
            ),
            presenting: projectPendingDeletion
        ) { project in
            Button("删除", role: .destructive) { appState.deleteProject(project.id) }
            Button("取消", role: .cancel) {}
        } message: { project in
            if project.sessions.isEmpty {
                Text("脚本将被永久删除，无法撤销。")
            } else {
                Text("脚本、剪辑结果和 \(project.sessions.count) 段录音（共 \(formatDuration(project.totalRecordedDuration))）将被永久删除，无法撤销。已导出的文件不受影响。")
            }
        }
        .alert("重命名项目", isPresented: Binding(
            get: { renamingProjectId != nil },
            set: { if !$0 { renamingProjectId = nil } }
        )) {
            TextField("项目名称", text: $renameText)
            Button("取消", role: .cancel) { renamingProjectId = nil }
            Button("保存") {
                if let id = renamingProjectId {
                    appState.renameProject(id, to: renameText)
                }
                renamingProjectId = nil
            }
        }
    }

    @ViewBuilder
    private func projectRow(_ project: Project) -> some View {
        let isSelected = appState.activeProjectId == project.id
        Button {
            appState.selectProject(project)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: project.mode == .freeform ? "waveform.circle" : "doc.text")
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? MiaTheme.accent : MiaTheme.secondaryText)
                VStack(alignment: .leading, spacing: 2) {
                    Text(project.title)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(MiaTheme.primaryText)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if project.totalRecordedDuration > 0 {
                            Text(formatDuration(project.totalRecordedDuration))
                        } else {
                            Text("未录制")
                        }
                        if project.mode == .scripted {
                            Text("· \(project.spokenLines.count) 句")
                        }
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(MiaTheme.mutedText)
                }
                Spacer()
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isSelected ? MiaTheme.elevated : Color.clear)
        .contextMenu {
            Button("重命名") {
                renameText = project.title
                renamingProjectId = project.id
            }
            Divider()
            Button("删除项目…", role: .destructive) {
                projectPendingDeletion = project
            }
        }
    }
}
