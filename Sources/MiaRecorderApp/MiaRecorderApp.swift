import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct MiaRecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup("MiaRecorder") {
            MainWindowView()
                .environmentObject(appState)
                .frame(minWidth: 1020, minHeight: 660)
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: true))
        .defaultSize(width: 1220, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建脚本项目") {
                    appState.createScriptProject()
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("无脚本快录") {
                    appState.createFreeformProject()
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])

                Button("导入已有录音…") {
                    appState.showImportSheet = true
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .undoRedo) {
                Button("撤销剪辑") {
                    appState.undoEdit()
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!appState.canUndo)

                Button("重做剪辑") {
                    appState.redoEdit()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!appState.canRedo)
            }
        }
    }
}
