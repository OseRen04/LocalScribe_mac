import AppKit
import SwiftUI

@MainActor
struct SettingsView: View {
    @ObservedObject var preferences: AppPreferences
    let isBusy: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("設定").font(.title2.bold())
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TabView {
                storage.tabItem { Label("録音と保存先", systemImage: "externaldrive") }
                transcription.tabItem { Label("文字起こしと権限", systemImage: "text.bubble") }
            }.frame(height: 470)
            Button("標準の設定に戻す") { preferences.restoreDefaults() }.disabled(isBusy)
        }
        .padding(22).frame(width: 630)
    }

    private var storage: some View {
        VStack(alignment: .leading, spacing: 15) {
            Toggle("録音停止後にMP3を自動保存", isOn: $preferences.automaticMP3)
            folderChoice("MP3の保存先", path: $preferences.mp3Folder, fallback: "各録音のフォルダ")
            Text("録音タイトルをファイル名に使います。システム音声とマイクは1本のMP3にまとめ、元のWAVも残します。")
            if AppPaths.ffmpeg == nil {
                Text("MP3保存には brew install ffmpeg を実行してください。")
                    .foregroundStyle(.orange).textSelection(.enabled)
            }
            Divider()
            Toggle("3分ごとにWAVを予備保存", isOn: $preferences.backupEnabled)
            folderChoice("予備録音の保存先", path: $preferences.backupFolder, fallback: "各録音のフォルダ内の Backup")
            Text("停止時に最後の3分未満の区間も保存します。Macの故障に備える場合は外付けSSDなどのフォルダを選んでください。")
            Text("別の場所に保存したMP3や予備録音は、録音ライブラリから削除しても残ります。")
                .foregroundStyle(.secondary)
            Spacer()
        }.padding(18).disabled(isBusy)
    }

    private func folderChoice(_ title: String, path: Binding<String>, fallback: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.bold()).foregroundStyle(.secondary)
            HStack {
                Text(path.wrappedValue.isEmpty ? fallback : path.wrappedValue)
                    .lineLimit(1).truncationMode(.middle).help(path.wrappedValue)
                Spacer()
                Button("選択…") {
                    let panel = NSOpenPanel()
                    panel.title = title
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url { path.wrappedValue = url.path }
                }
                Button("標準") { path.wrappedValue = "" }.disabled(path.wrappedValue.isEmpty)
            }
        }
    }

    private var transcription: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("このMacにあるwhisper.cppと音声認識モデルを使います。")
                    .foregroundStyle(.secondary).font(.subheadline)

                VStack(alignment: .leading, spacing: 16) {
                    pathSetting(title: "whisper-cli", path: $preferences.executablePath,
                                exists: preferences.executableExists, choose: chooseExecutable)
                    pathSetting(title: "音声認識モデル（ggml形式の.bin）", path: $preferences.modelPath,
                                exists: preferences.modelExists, choose: chooseModel)
                    Text("日本語には多言語モデルを指定してください。.en専用モデルは使えません。")
                        .font(.caption).foregroundStyle(.secondary)
                }.disabled(isBusy)

                Divider()
                Form {
                    Picker("認識する言語", selection: $preferences.language) {
                        Text("日本語").tag("ja")
                        Text("英語").tag("en")
                        Text("自動検出").tag("auto")
                    }
                    Toggle("MetalによるGPU処理", isOn: $preferences.useGPU)
                    Toggle("録音停止後に自動で文字起こし", isOn: $preferences.transcribeAfterRecording)
                }.disabled(isBusy)

                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("macOSの権限").font(.headline)
                    Text("システム音声の取得には画面収録／システムオーディオの権限が必要です。映像ファイルは保存しません。マイク併用時にはマイク権限も必要です。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("画面収録の設定を開く") { openPrivacyPane("Privacy_ScreenCapture") }
                        Button("マイクの設定を開く") { openPrivacyPane("Privacy_Microphone") }
                    }
                    Text("許可を変更した場合は、アプリを終了して起動し直してください。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                HStack {
                    Text(preferences.isReady ? "● 必要なファイルを確認済み" : "● ファイルの指定を確認してください")
                        .font(.caption).foregroundStyle(preferences.isReady ? Color.green : Color.orange)
                }
            }
            .padding(18)
        }
    }

    private func pathSetting(title: String, path: Binding<String>, exists: Bool, choose: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Label(exists ? "ファイルあり" : "未設定", systemImage: exists ? "checkmark.circle.fill" : "circle")
                    .font(.caption).foregroundStyle(exists ? Color.green : Color.secondary)
            }
            HStack {
                TextField("ローカルファイルのパス", text: path).textFieldStyle(.roundedBorder)
                Button("選択…", action: choose)
            }
        }
    }

    private func chooseExecutable() {
        if let path = chooseFile(title: "whisper-cliを選択") { preferences.executablePath = path }
    }

    private func chooseModel() {
        if let path = chooseFile(title: "ggmlモデル（.bin）を選択") { preferences.modelPath = path }
    }

    private func chooseFile(title: String) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = AppPaths.support
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private func openPrivacyPane(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }
}
