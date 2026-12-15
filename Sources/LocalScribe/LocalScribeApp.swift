import AppKit
import SwiftUI

@main
@MainActor
struct LocalScribeApp: App {
    @NSApplicationDelegateAdaptor(LocalScribeAppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("LocalScribe", id: "main") {
            ContentView(model: model, preferences: model.preferences)
                .onAppear {
                    delegate.model = model
                    NSApplication.shared.setActivationPolicy(.regular)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                .frame(minWidth: 920, minHeight: 670)
        }
        .defaultSize(width: 1_140, height: 800)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("設定…") { model.showingSettings = true }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {}
        }
    }
}

@MainActor
final class LocalScribeAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.isBusy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "処理を終了してアプリを閉じますか？"
        switch model.activity {
        case .exportingMP3:
            alert.messageText = "MP3の保存が終わったらアプリを閉じますか？"
            alert.informativeText = "保存が終わるまでアプリを開いたままにします。"
        case .transcribing:
            alert.informativeText = "文字起こしを中止します。録音済みの音声は残ります。"
        default:
            alert.informativeText = "録音を停止して、取得済みの音声を保存します。"
        }
        alert.addButton(withTitle: model.activity == .exportingMP3 ? "保存後に閉じる" : "処理を終了して閉じる")
        alert.addButton(withTitle: "続ける")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        Task {
            await model.prepareForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
