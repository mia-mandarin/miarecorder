import MiaCore
import SwiftUI

struct MainWindowView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 210, ideal: 235, max: 280)
        } detail: {
            Group {
                if let project = appState.activeProject {
                    switch appState.activeMode {
                    case .script:
                        ScriptSetupView(project: project)
                    case .record:
                        TeleprompterRecordView(project: project)
                    case .edit:
                        EditorView(project: project)
                    }
                } else {
                    emptyWelcomeView
                }
            }
            // Explicit zero minimums: a detail view taller than the window must never stretch the split
            // view, which would push the sidebar's top rows underneath the title bar.
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .background(MiaTheme.canvas)
            .overlay(alignment: .bottom) {
                if let toast = appState.toastMessage {
                    Text(toast)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.78), in: Capsule())
                        .padding(.bottom, appState.activeMode == .record ? 122 : 22) // clear of the recording controls
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .animation(.easeOut(duration: 0.2), value: appState.toastMessage)
                }
            }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    if appState.activeProject != nil {
                        Picker("工作区", selection: $appState.activeMode) {
                            ForEach(WorkspaceMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 240)
                    } else {
                        EmptyView()
                    }
                }

                ToolbarItem(placement: .primaryAction) {
                    Button {
                        appState.showExportSheet = true
                    } label: {
                        Label("导出", systemImage: "square.and.arrow.up")
                    }
                    .disabled(appState.activeProject?.sessions.isEmpty ?? true)
                }
            }
            .modifier(VisibleWindowToolbarModifier())
            .navigationTitle(appState.activeProject?.title ?? "MiaRecorder")
        }
        .sheet(isPresented: $appState.showExportSheet) {
            if let project = appState.activeProject {
                ExportSheetView(project: project)
                    .environmentObject(appState)
            }
        }
        .sheet(isPresented: $appState.showImportSheet) {
            ImportRecordingSheetView()
                .environmentObject(appState)
        }
        .alert("提示", isPresented: Binding(
            get: { appState.errorMessage != nil },
            set: { if !$0 { appState.errorMessage = nil } }
        )) {
            Button("好") { appState.errorMessage = nil }
        } message: {
            Text(appState.errorMessage ?? "")
        }
    }

    private var emptyWelcomeView: some View {
        VStack(spacing: 22) {
            Image(systemName: "waveform.and.mic")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(MiaTheme.accent)

            VStack(spacing: 8) {
                Text("MiaRecorder")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(MiaTheme.primaryText)
                Text("为双语教学设计的极简提词录音与本地 AI 智能剪辑")
                    .font(.system(size: 14))
                    .foregroundStyle(MiaTheme.secondaryText)
            }

            HStack(spacing: 14) {
                Button {
                    appState.createScriptProject()
                } label: {
                    Label("导入脚本开始录制", systemImage: "doc.text")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 11)
                        .background(MiaTheme.accent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    appState.createFreeformProject()
                } label: {
                    Label("无脚本自由录", systemImage: "mic")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(MiaTheme.primaryText)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 11)
                        .background(MiaTheme.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    appState.showImportSheet = true
                } label: {
                    Label("导入已有录音", systemImage: "square.and.arrow.down")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(MiaTheme.primaryText)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 11)
                        .background(MiaTheme.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)

            if BundledTools.locate() != nil {
                Label("本地离线 AI 模型已就绪（Whisper Turbo + Silero VAD）", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MiaTheme.sage)
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct VisibleWindowToolbarModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        } else {
            content
        }
    }
}
