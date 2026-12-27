import AppKit
import SwiftUI

@main
struct ZCamMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("Z录相机", id: "main") {
            ContentView()
                .environmentObject(model)
        }
        .defaultSize(width: 1360, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("录制") {
                Button(model.isRecording ? "停止录制" : "开始录制") { model.toggleRecording() }
                Button("打开保存文件夹") { model.revealFolder() }
                Button("更改保存位置…") { model.chooseFolder() }.disabled(model.isRecording)
                Divider()
                Button("重新连接 iPhone") { model.reconnect() }.disabled(model.isRecording)
            }
        }
    }
}

extension AppModel {
    static let shared = AppModel()
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        if model.isRecording {
            let alert = NSAlert()
            alert.messageText = "正在录制，确定要退出吗？"
            alert.informativeText = "退出前会先停止录制并完整保存当前文件。"
            alert.addButton(withTitle: "停止录制并退出")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        model.shutdown {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
