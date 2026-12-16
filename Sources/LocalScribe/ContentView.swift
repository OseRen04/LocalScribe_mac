import AppKit
import SwiftUI

private let localScribeAccent = Color(red: 0.15, green: 0.40, blue: 0.95)

@MainActor
struct ContentView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var preferences: AppPreferences
    @State private var search = ""
    @State private var pendingDeletion: RecordingSession?

    private var visibleSessions: [RecordingSession] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? model.sessions : model.sessions.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.captureTarget.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 30)).foregroundStyle(localScribeAccent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("LocalScribe").font(.headline)
                        Text("音声を、このMacで文字に").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(18)

                TextField("録音を探す", text: $search)
                    .textFieldStyle(.roundedBorder).padding(.horizontal, 14).padding(.bottom, 14)

                HStack {
                    Text("録音ライブラリ").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(model.sessions.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.padding(.horizontal, 18).padding(.bottom, 8)

                if visibleSessions.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(search.isEmpty ? "まだ録音がありません" : "該当する録音がありません")
                            .font(.subheadline)
                        Text("録音した音声と文字起こしが\nここに保存されます。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(18)
                    Spacer()
                } else {
                    List(selection: $model.selectedSessionID) {
                        ForEach(visibleSessions) { session in
                            SessionRow(session: session)
                                .tag(session.id)
                                .contextMenu {
                                    Button(role: .destructive) { pendingDeletion = session } label: {
                                        Label("録音を削除…", systemImage: "trash")
                                    }
                                    .disabled(model.isBusy)
                                }
                        }
                    }
                    .listStyle(.sidebar)
                    .disabled(model.isBusy)
                }

                Divider()
                Button { model.recoverBackup() } label: {
                    Label("予備録音からMP3を復元…", systemImage: "arrow.counterclockwise")
                }.disabled(model.isBusy).padding(.horizontal, 14).padding(.top, 12)
                HStack(spacing: 7) {
                    Image(systemName: "internaldrive")
                    Text("録音・文字起こしは端末内で処理")
                }
                .font(.caption2).foregroundStyle(.secondary).padding(16)
            }
            .navigationSplitViewColumnWidth(min: 230, ideal: 255, max: 320)
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        recorderCard
                        if let error = model.errorMessage { errorBanner(error) }
                        if preferences.transcribeAfterRecording && !preferences.isReady { setupCard }
                        transcriptCard
                    }.padding(24)
                }
                Divider()
                HStack(spacing: 8) {
                    Circle().fill(model.activity == .recording ? .red : localScribeAccent).frame(width: 6, height: 6)
                    Text(model.statusMessage).lineLimit(2)
                    Spacer()
                    Text("LOCAL · v0.3.0").tracking(1.1)
                }
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 24).padding(.vertical, 12)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .tint(localScribeAccent)
        .alert(item: $pendingDeletion) { session in
            Alert(
                title: Text("「\(session.title)」を削除しますか？"),
                message: Text("\(session.createdAt.formatted(date: .abbreviated, time: .shortened))・\(durationLabel(session.durationSeconds))\n録音フォルダ内のWAV・MP3・予備録音・文字起こしをまとめてゴミ箱に移します。別の場所に保存したファイルは残ります。"),
                primaryButton: .destructive(Text("ゴミ箱に移す")) { model.trashRecording(id: session.id) },
                secondaryButton: .cancel(Text("キャンセル"))
            )
        }
        .sheet(isPresented: $model.showingSettings) { SettingsView(preferences: preferences, isBusy: model.isBusy) }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text("録音と文字起こし").font(.system(size: 24, weight: .bold))
                Text("Meet、YouTube、Macで再生する音声を保存")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Button { model.showingSettings = true } label: {
                Label("設定", systemImage: "slider.horizontal.3")
            }.controlSize(.large)
        }.padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 6)
    }

    private var recorderCard: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Label("新しい録音", systemImage: "waveform").font(.headline)
                Spacer()
                if model.activity == .recording {
                    HStack(spacing: 6) {
                        Circle().fill(.red).frame(width: 7, height: 7)
                        Text("REC").font(.caption.weight(.bold)).foregroundStyle(.red)
                    }
                }
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    Text(durationLabel(model.recordingStartedAt.map { timeline.date.timeIntervalSince($0) } ?? 0))
                        .font(.system(size: 25, weight: .medium, design: .monospaced))
                }
            }

            TextField("録音タイトル・MP3ファイル名（省略時は日時）", text: $model.recordingTitle)
                .textFieldStyle(.roundedBorder).controlSize(.large).disabled(model.isBusy)

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("録音対象").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    HStack(spacing: 7) {
                        Picker("録音対象", selection: $model.applicationID) {
                            Text("Mac全体").tag(Optional<Int32>.none)
                            ForEach(model.applications) { app in
                                Text(app.name).tag(Optional(app.id))
                            }
                            if let selected = model.applicationID,
                               !model.applications.contains(where: { $0.id == selected }) {
                                Text("終了したアプリ · 選び直してください").tag(Optional(selected))
                            }
                        }.labelsHidden().disabled(model.isBusy)
                        Button { model.refreshApplications() } label: {
                            if model.refreshingApplications { ProgressView().controlSize(.small).frame(width: 14, height: 14) }
                            else { Image(systemName: "arrow.clockwise") }
                        }
                        .help("録音対象のアプリ一覧を取得（画面収録権限が必要）")
                        .disabled(model.isBusy || model.refreshingApplications)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 9) {
                    Text("自分の声").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Toggle("マイクも録音", isOn: $model.includeMicrophone)
                        .toggleStyle(.switch).controlSize(.small).disabled(model.isBusy)
                }.frame(width: 160, alignment: .leading)
            }

            Text(model.applicationID == nil
                 ? "Mac全体では通知音なども入ります。アプリ指定でも、ブラウザ内の全タブの音声が対象です。"
                 : "選んだアプリの音声を録音します。ブラウザでは全タブの音声が対象です。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 16) {
                AudioLevelMeter(label: "システム音声", level: model.systemLevel, color: localScribeAccent)
                if model.includeMicrophone {
                    AudioLevelMeter(label: "マイク", level: model.microphoneLevel, color: .teal)
                }
            }

            recordingOptions
            HStack(spacing: 12) {
                if model.activity == .recording {
                    Button { model.stopRecording() } label: {
                        Label("録音を停止して保存", systemImage: "stop.fill").frame(minWidth: 165)
                    }
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                } else {
                    Button { model.startRecording() } label: {
                        Label(model.activity == .starting ? "準備中…" : "録音を開始", systemImage: "record.circle")
                            .frame(minWidth: 165)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(model.isBusy || model.refreshingApplications)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                }
                if model.activity == .starting || model.activity == .stopping { ProgressView().controlSize(.small) }
                else {
                    Text(preferences.transcribeAfterRecording ? "停止後に自動で文字起こし" : "録音後、手動で文字起こし")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if model.includeMicrophone {
                Text("マイク併用時はイヤホン推奨。スピーカーの音をマイクが拾うと二重に記録されます。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .background(.background, in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Color.primary.opacity(0.07)))
    }

    private var recordingOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 16) {
                Toggle("停止後にMP3を保存", isOn: $preferences.automaticMP3)
                Toggle("3分ごとにWAVを予備保存", isOn: $preferences.backupEnabled)
                Spacer()
                Button("保存先…") { model.showingSettings = true }
            }.disabled(model.isBusy).controlSize(.small)
            if preferences.automaticMP3 && AppPaths.ffmpeg == nil {
                Text("MP3保存にはFFmpegが必要です。ターミナルで brew install ffmpeg を実行してください。")
                    .foregroundStyle(.orange).textSelection(.enabled)
            }
            if model.activity == .recording && preferences.backupEnabled {
                ForEach(model.includeMicrophone ? ["system", "microphone"] : ["system"], id: \.self) { source in
                    let count = model.backupCounts[source] ?? 0
                    let failure = model.backupErrors[source]
                    let saved = count == 0 ? "最初の区間を保存中" : "\(durationLabel(Double(count) * 180))まで確定"
                    Text("\(sourceLabel(source))の予備 · \(failure ?? saved)")
                        .foregroundStyle(failure == nil ? Color.secondary : Color.orange)
                }
            }
        }.font(.caption)
    }

    private var transcriptCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.selectedSession?.title ?? "文字起こし").font(.headline).textSelection(.enabled)
                    if let session = model.selectedSession {
                        Text("\(session.captureTarget) · \(durationLabel(session.durationSeconds)) · \(session.status.label)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let session = model.selectedSession {
                    Button("MP3で保存…") { model.exportMP3() }
                        .disabled(model.isBusy || session.tracks.isEmpty)
                        .help("音声をまとめて名前を付けて保存")
                    Button { model.showRecordingFolder() } label: { Image(systemName: "folder") }
                        .help("保存先を開く")
                    Button(role: .destructive) { pendingDeletion = session } label: {
                        Image(systemName: "trash")
                    }
                    .help("録音を削除…")
                    .accessibilityLabel("録音を削除")
                    .disabled(model.isBusy)
                }
            }

            if let session = model.selectedSession {
                if let path = session.savedMP3Path {
                    Button { model.revealMP3(path) } label: {
                        Label((path as NSString).lastPathComponent, systemImage: "waveform")
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(.link).help("Finderで表示 · \(path)")
                }
                HStack(spacing: 8) {
                    ForEach(session.tracks, id: \.source) { track in
                        Button { model.togglePlayback(track) } label: {
                            Label(sourceLabel(track.source),
                                  systemImage: model.playingSource == track.source ? "stop.fill" : "play.fill")
                        }.disabled(model.isBusy).controlSize(.small)
                    }
                    Spacer(minLength: 0)
                    if model.activity == .exportingMP3 {
                        ProgressView().controlSize(.small)
                        Text("MP3を保存中…").font(.caption)
                    } else if model.activity == .transcribing {
                        ProgressView().controlSize(.small)
                        Button("中止") { model.cancelTranscription() }
                    } else {
                        Button(model.transcript.isEmpty ? "文字起こし" : "再実行") { model.transcribeSelected() }
                            .disabled(!model.canTranscribe)
                    }
                    exportMenu(for: session)
                    Button { model.copyTranscript() } label: { Image(systemName: "doc.on.doc") }
                        .help("文字起こしをコピー").disabled(model.transcript.isEmpty)
                }

                if !session.warnings.isEmpty {
                    Text(session.warnings.joined(separator: "\n"))
                        .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
                if let error = session.lastError, model.errorMessage == nil {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            }

            Divider()
            if model.transcript.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: model.activity == .transcribing ? "text.magnifyingglass" : "text.bubble")
                        .font(.system(size: 32)).foregroundStyle(localScribeAccent.opacity(0.65))
                    Text(model.activity == .transcribing ? "このMacで文字起こし中" : "文字起こし結果がここに表示されます")
                        .font(.subheadline.weight(.medium))
                    Text(model.activity == .transcribing
                         ? "処理時間は録音の長さ・モデル・Macの性能で変わります。"
                         : "録音が終わると、時刻と音声の種類を付けて保存します。")
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity).frame(height: 180)
            } else {
                TranscriptTextView(text: model.transcript).frame(minHeight: 260, idealHeight: 340)
                Text("音声認識には誤りが含まれます。固有名詞・数字は録音と照合してください。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .background(.background, in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Color.primary.opacity(0.07)))
    }

    private func exportMenu(for session: RecordingSession) -> some View {
        Menu("書き出す") {
            if session.tracks.count > 1 {
                Button("MP3で保存（システム音声＋マイク）…") { model.exportMP3() }
                ForEach(session.tracks, id: \.source) { track in
                    Button("MP3で保存（\(sourceLabel(track.source))のみ）…") {
                        model.exportMP3(source: track.source)
                    }
                }
            } else {
                Button("MP3で保存…") { model.exportMP3() }.disabled(session.tracks.isEmpty)
            }
            Divider()
            Group {
                Button("テキスト（.txt）") { model.exportTranscript(extension: "txt") }
                Button("字幕（.srt）") { model.exportTranscript(extension: "srt") }
                Button("区間データ（.json）") { model.exportTranscript(extension: "json") }
            }
            .disabled(model.transcript.isEmpty)
        }
        .disabled(model.isBusy || (session.tracks.isEmpty && model.transcript.isEmpty))
    }

    private var setupCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "shippingbox").font(.title2).foregroundStyle(localScribeAccent)
            VStack(alignment: .leading, spacing: 5) {
                Text("文字起こし環境の設定が必要です").font(.subheadline.weight(.semibold))
                Text("Setup.commandでエンジンとモデルを準備してください。録音だけなら先に使えます。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("設定を確認") { model.showingSettings = true }
        }
        .padding(16).background(localScribeAccent.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            Text(message).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button { model.errorMessage = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).help("閉じる")
        }
        .padding(14).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct SessionRow: View {
    let session: RecordingSession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(session.title).font(.subheadline.weight(.medium)).lineLimit(2)
            HStack {
                Text(session.createdAt, format: .dateTime.month().day().hour().minute())
                Spacer()
                Text(durationLabel(session.durationSeconds)).monospacedDigit()
            }.font(.caption2).foregroundStyle(.secondary)
            Text(session.status.label).font(.caption2)
                .foregroundStyle(session.status == .completed ? localScribeAccent : .secondary)
        }.padding(.vertical, 7)
    }
}

private struct AudioLevelMeter: View {
    let label: String
    let level: Float
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.07))
                    Capsule().fill(color).frame(width: geometry.size.width * CGFloat(max(0, min(1, level))))
                }
            }.frame(height: 5)
        }.frame(maxWidth: .infinity)
    }
}

private struct TranscriptTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let view = NSTextView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.font = NSFont.systemFont(ofSize: 14)
        view.textColor = .labelColor
        view.textContainerInset = NSSize(width: 4, height: 8)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let view = nsView.documentView as? NSTextView else { return }
        if view.string != text { view.string = text; view.scrollToBeginningOfDocument(nil) }
        view.textColor = .labelColor
    }
}
