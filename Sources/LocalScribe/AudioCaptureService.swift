import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

enum CaptureTarget: Hashable {
    case mac
    case legacyMac
    case application(Int32)

    var applicationID: Int32? {
        if case .application(let id) = self { return id }
        return nil
    }

    var usesScreenCaptureKit: Bool { self != .mac }
}

struct CaptureApplication: Identifiable, Hashable {
    let id: Int32
    let name: String
    let bundleIdentifier: String
}

struct CapturedTrack {
    let source: String
    let url: URL
    /// WAVs contain leading and intermediate silence on the common session timeline.
    let offsetSeconds: Double
    let durationSeconds: Double
}

struct CaptureResult {
    let tracks: [CapturedTrack]
    let durationSeconds: Double
    let warnings: [String]
}

private enum AudioCaptureError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        }
    }
}

/// Owns the macOS permissions and device lifetime. Main WAV writes and sample
/// conversion use one serial queue.
/// ScreenCaptureKit's audio filter is per application, including all browser tabs.
/// References:
/// https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos
/// https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration/capturesaudio
@MainActor
final class AudioCaptureService: NSObject {
    var onLevel: ((String, Float) -> Void)?
    var onFailure: ((String) -> Void)?

    private let audioQueue = DispatchQueue(label: "local.localscribe.audio", qos: .userInitiated)
    private let makeSystemTap: () -> WholeMacInput
    private var systemTap: WholeMacInput?
    private var stream: SCStream?
    private var streamOutput: AudioStreamOutput?
    private var microphone: AVAudioEngine?
    private var microphoneObserver: NSObjectProtocol?
    private var writers: [AudioTrackWriter] = []
    private var epoch: Double = 0
    private var activeCaptureID: UUID?
    private var isStarting = false
    private var isStopping = false
    private var lastResult: CaptureResult?
    private var failures: [String] = []
    private var didReportFailure = false
    private var stopWaiters: [CheckedContinuation<CaptureResult, Error>] = []

    init(makeSystemTap: @escaping () -> WholeMacInput = { SystemAudioTap() }) {
        self.makeSystemTap = makeSystemTap
        super.init()
    }

    // Listing processes must not initiate a screen recording authorization request.
    func applications() -> [CaptureApplication] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.compactMap { app -> CaptureApplication? in
            guard app.processIdentifier != ownPID, app.processIdentifier > 0,
                  !app.isTerminated, app.activationPolicy != .prohibited,
                  let name = app.localizedName, !name.isEmpty else { return nil }
            return CaptureApplication(id: app.processIdentifier, name: name,
                                      bundleIdentifier: app.bundleIdentifier ?? "")
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func start(directory: URL, target: CaptureTarget, includeMicrophone: Bool,
               prepareSession: () throws -> Void) async throws {
        guard activeCaptureID == nil, !isStarting, !isStopping else {
            throw AudioCaptureError.message("録音の開始・停止処理が完了していません。")
        }
        isStarting = true
        let captureID = UUID()
        activeCaptureID = captureID
        defer {
            isStarting = false
            if writers.isEmpty {
                systemTap?.stop()
                systemTap = nil
                activeCaptureID = nil
            }
        }
        failures = []
        didReportFailure = false
        lastResult = nil

        let filter: SCContentFilter?
        if target.usesScreenCaptureKit {
            filter = try await screenFilter(applicationID: target.applicationID)
        } else {
            filter = nil
        }
        if includeMicrophone {
            try await authorizeMicrophone()
        }

        let report: (String) -> Void = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.activeCaptureID == captureID else { return }
                self.recordFailure(message)
            }
        }
        if !target.usesScreenCaptureKit {
            let tap = makeSystemTap()
            try await tap.start(onFailure: report)
            systemTap = tap
        }
        // Only create a library entry after source selection and permission checks.
        try prepareSession()
        epoch = hostClockSeconds()
        let level: (String, Float) -> Void = { [weak self] source, value in
            Task { @MainActor [weak self] in
                guard let self, self.activeCaptureID == captureID else { return }
                self.onLevel?(source, value)
            }
        }
        let systemWriter = try AudioTrackWriter(source: "system", url: directory.appendingPathComponent("system.wav"),
                                               epoch: epoch, onLevel: level, onFailure: report)
        writers = [systemWriter]

        do {
            if let filter {
                let configuration = SCStreamConfiguration()
                configuration.capturesAudio = true
                configuration.excludesCurrentProcessAudio = true
                configuration.sampleRate = 48_000
                configuration.channelCount = 2
                // No .screen output is registered or saved. Minimize unused visual work.
                configuration.width = 2
                configuration.height = 2
                configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                configuration.showsCursor = false
                configuration.queueDepth = 3

                let output = AudioStreamOutput(writer: systemWriter, onFailure: report)
                let newStream = SCStream(filter: filter, configuration: configuration, delegate: output)
                stream = newStream
                streamOutput = output

                try newStream.addStreamOutput(output, type: .audio, sampleHandlerQueue: audioQueue)
            } else if let systemTap {
                let queue = audioQueue
                systemTap.receive { pcm, timestamp in
                    let arrived = hostClockSeconds()
                    queue.async { systemWriter.append(pcm, timestamp: timestamp, arrival: arrived) }
                }
            } else {
                throw AudioCaptureError.message("システム音声の入力を初期化できませんでした。")
            }
            if includeMicrophone {
                let micWriter = try AudioTrackWriter(source: "microphone", url: directory.appendingPathComponent("microphone.wav"),
                                                    epoch: epoch, onLevel: level, onFailure: report)
                writers.append(micWriter)
                try startMicrophone(writer: micWriter, onFailure: report)
            }
            try await stream?.startCapture()
            if let first = failures.first {
                didReportFailure = true
                onFailure?(first)
            }
        } catch {
            // A microphone may already be running if ScreenCaptureKit startup fails.
            // Always stop both producers and close any partial WAV before returning.
            stopMicrophone()
            systemTap?.stop()
            systemTap = nil
            try? await stream?.stopCapture()
            let elapsed = max(0, hostClockSeconds() - epoch)
            let currentWriters = writers
            _ = await finishWriters(currentWriters, duration: elapsed)
            writers = []
            stream = nil
            streamOutput = nil
            throw AudioCaptureError.message("録音を開始できませんでした。\(error.localizedDescription)")
        }
    }

    /// Idempotent after a successful stop. Errors stopping the OS stream do not
    /// discard the audio already written; those errors are returned as warnings.
    func stop() async throws -> CaptureResult {
        if isStopping {
            return try await withCheckedThrowingContinuation { continuation in
                stopWaiters.append(continuation)
            }
        }
        guard !isStarting else {
            throw AudioCaptureError.message("録音の開始処理中です。開始が完了してから停止してください。")
        }
        guard !writers.isEmpty else {
            if let lastResult { return lastResult }
            return CaptureResult(tracks: [], durationSeconds: 0, warnings: [])
        }
        isStopping = true
        let duration = max(0, hostClockSeconds() - epoch)
        stopMicrophone()
        systemTap?.stop()
        systemTap = nil
        do {
            try await stream?.stopCapture()
        } catch {
            failures.append("音声ストリームの終了時: \(error.localizedDescription)")
        }
        // This queue barrier follows all callbacks already enqueued by either source.
        // Late callbacks see a closed writer and are ignored.
        let currentWriters = writers
        let completed = await finishWriters(currentWriters, duration: duration)
        let tracks = completed.compactMap(\.track)
        let allWarnings = failures + completed.flatMap(\.warnings)
        var uniqueWarnings: [String] = []
        for warning in allWarnings where !uniqueWarnings.contains(warning) {
            uniqueWarnings.append(warning)
        }
        let result = CaptureResult(tracks: tracks, durationSeconds: duration, warnings: uniqueWarnings)
        stream = nil
        streamOutput = nil
        activeCaptureID = nil
        writers = []
        lastResult = result
        isStopping = false
        onLevel?("system", 0)
        onLevel?("microphone", 0)
        let waiting = stopWaiters
        stopWaiters.removeAll()
        for continuation in waiting { continuation.resume(returning: result) }
        return result
    }

    private func screenFilter(applicationID: Int32?) async throws -> SCContentFilter {
        let content = try await shareableContent()
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? content.displays.first else {
            throw AudioCaptureError.message("利用できるディスプレイがありません。画面を接続してから再試行してください。")
        }
        if let applicationID {
            guard let application = content.applications.first(where: { $0.processID == applicationID }) else {
                throw AudioCaptureError.message("選択したアプリが終了したか、録音対象として取得できません。一覧を更新して選び直してください。")
            }
            return SCContentFilter(display: display, including: [application], exceptingWindows: [])
        } else {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            return SCContentFilter(display: display,
                                   excludingApplications: content.applications.filter { $0.processID == ownPID },
                                   exceptingWindows: [])
        }
    }

    private func shareableContent() async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw AudioCaptureError.message("録音対象を取得できません。画面収録／システムオーディオ録音の権限を確認し、LocalScribeを再起動してください。\(error.localizedDescription)")
        }
    }

    private func authorizeMicrophone() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            let granted = await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { continuation.resume(returning: $0) }
            }
            guard granted else {
                throw AudioCaptureError.message("マイクが許可されていません。システム設定で許可するか、マイク録音をオフにしてください。")
            }
        case .denied, .restricted:
            throw AudioCaptureError.message("マイクが許可されていません。システム設定で許可するか、マイク録音をオフにしてください。")
        @unknown default:
            throw AudioCaptureError.message("マイクの権限を確認できません。")
        }
    }

    private func startMicrophone(writer: AudioTrackWriter, onFailure: @escaping (String) -> Void) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioCaptureError.message("利用できるマイクがありません。入力機器を接続するか、マイク録音をオフにしてください。")
        }
        let queue = audioQueue
        input.installTap(onBus: 0, bufferSize: 2_048, format: format) { buffer, time in
            // The tap's PCM memory is borrowed. Copy it before this callback returns.
            guard let copied = copyAudioBuffer(buffer) else {
                onFailure("マイクの音声バッファを確保できませんでした。録音を停止してください。")
                return
            }
            let arrived = hostClockSeconds()
            let timestamp = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : nil
            queue.async { writer.append(copied, timestamp: timestamp, arrival: arrived) }
        }
        microphone = engine
        engine.prepare()
        try engine.start()
        microphoneObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                     object: engine, queue: .main) { _ in
            onFailure("マイクの入力設定が変更されました。録音を停止し、入力機器を確認してから再開してください。")
        }
    }

    private func stopMicrophone() {
        if let microphoneObserver {
            NotificationCenter.default.removeObserver(microphoneObserver)
            self.microphoneObserver = nil
        }
        if let microphone {
            microphone.stop()
            microphone.inputNode.removeTap(onBus: 0)
            self.microphone = nil
        }
    }

    private func recordFailure(_ message: String) {
        guard activeCaptureID != nil else { return }
        if !failures.contains(message) { failures.append(message) }
        guard !isStarting, !isStopping, !didReportFailure else { return }
        didReportFailure = true
        onFailure?(message)
    }

    private func finishWriters(_ currentWriters: [AudioTrackWriter], duration: Double) async -> [FinishedAudioTrack] {
        await withCheckedContinuation { continuation in
            audioQueue.async {
                continuation.resume(returning: currentWriters.map { $0.finish(duration: duration) })
            }
        }
    }
}

private final class AudioStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    private let writer: AudioTrackWriter
    private let onFailure: (String) -> Void

    init(writer: AudioTrackWriter, onFailure: @escaping (String) -> Void) {
        self.writer = writer
        self.onFailure = onFailure
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .audio, CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return }
        guard frameCount < 1_048_576,
              let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              asbd.pointee.mFormatID == kAudioFormatLinearPCM,
              let format = AVAudioFormat(streamDescription: asbd),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else {
            writer.fail("システム音声の形式を読み取れませんでした。")
            return
        }
        pcm.frameLength = AVAudioFrameCount(frameCount)
        // Copying is essential: CMSampleBuffer's backing storage is not ours.
        // https://developer.apple.com/documentation/coremedia/cmsamplebuffercopypcmdataintoaudiobufferlist(_:at:framecount:into:)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0,
                                                                 frameCount: Int32(frameCount),
                                                                 into: pcm.mutableAudioBufferList)
        guard status == noErr else {
            writer.fail("システム音声の取り込みに失敗しました (\(status))。")
            return
        }
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        writer.append(pcm, timestamp: pts.isFinite ? pts : nil, arrival: hostClockSeconds())
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onFailure("システム音声の録音が中断されました。\(error.localizedDescription)")
    }
}

private struct FinishedAudioTrack {
    let track: CapturedTrack?
    let warnings: [String]
}

enum AudioTrackFormat {
    static var wavSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    }
}

/// All methods after initialization must run on AudioCaptureService.audioQueue.
/// Output is mono, 16 kHz, signed 16-bit little-endian WAV. Conversion retains
/// silence; timestamp gaps are explicitly padded to keep both tracks aligned.
private final class AudioTrackWriter {
    private let source: String
    private let url: URL
    private let epoch: Double
    private let onLevel: (String, Float) -> Void
    private let onFailure: (String) -> Void
    private let outputFormat: AVAudioFormat
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var writtenFrames: AVAudioFramePosition = 0
    private var receivedFrames: UInt64 = 0
    private var maximumPeak: Float = 0
    private var lastLevelTime: Double = 0
    private var warnings: [String] = []
    private var failed = false
    private var closed = false
    private var usedFallbackTimestamp = false
    private var cachedFinish: FinishedAudioTrack?
    private let sampleRate: Double = 16_000
    // Standard RIFF WAV has a 4 GiB size limit. Keep room for its header/chunks.
    private let maximumFrames: AVAudioFramePosition = 2_000_000_000

    init(source: String, url: URL, epoch: Double, onLevel: @escaping (String, Float) -> Void,
         onFailure: @escaping (String) -> Void) throws {
        self.source = source
        self.url = url
        self.epoch = epoch
        self.onLevel = onLevel
        self.onFailure = onFailure
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                         channels: 1, interleaved: false) else {
            throw AudioCaptureError.message("保存用の音声形式を作成できません。")
        }
        outputFormat = format
        // Never silently truncate another recording if a session directory is reused.
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw AudioCaptureError.message("同名の録音ファイルが既に存在します: \(url.lastPathComponent)")
        }
        file = try AVAudioFile(forWriting: url, settings: AudioTrackFormat.wavSettings,
                               commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func append(_ pcm: AVAudioPCMBuffer, timestamp: Double?, arrival: Double) {
        guard !closed, !failed, pcm.frameLength > 0 else { return }
        do {
            let inputDuration = Double(pcm.frameLength) / pcm.format.sampleRate
            guard inputDuration.isFinite, inputDuration > 0, inputDuration <= 60 else {
                throw AudioCaptureError.message("音声バッファの長さが不正です。")
            }
            let start: Double
            if let timestamp, timestamp.isFinite, timestamp >= epoch - 2, timestamp <= arrival + 1 {
                start = max(epoch, timestamp)
            } else {
                start = max(epoch, arrival - inputDuration)
                if !usedFallbackTimestamp {
                    warnings.append("\(displayName): 音声時刻を取得できず、受信時刻で補正しました。時刻に小さなずれが生じる可能性があります。")
                    usedFallbackTimestamp = true
                }
            }
            // Absolute validation above prevents bad PTS values filling hours of zeros.
            let target = AVAudioFramePosition(((start - epoch) * sampleRate).rounded())
            if converter == nil || inputFormat?.isEqual(pcm.format) != true {
                try flushConverter()
                guard let newConverter = AVAudioConverter(from: pcm.format, to: outputFormat) else {
                    throw AudioCaptureError.message("\(displayName)を16 kHzに変換できません。")
                }
                newConverter.primeMethod = .none
                converter = newConverter
                inputFormat = pcm.format
            }
            guard let converter else { return }
            // Ignore sub-40 ms differences from resampler latency and clock rounding.
            // Larger gaps represent absent samples and must not collapse the timeline.
            if target > writtenFrames && (receivedFrames == 0 || target - writtenFrames > 640) {
                try flushConverter()
                converter.reset()
                try writeSilence(until: target)
            }
            let overlap = max(0, writtenFrames - target)
            var skip = overlap > 640 ? Int(overlap) : 0
            var supplied = false
            let capacity = AVAudioFrameCount(ceil(Double(pcm.frameLength) * sampleRate / pcm.format.sampleRate) + 64)
            for _ in 0..<16 {
                guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
                    throw AudioCaptureError.message("音声変換用のメモリを確保できません。")
                }
                var conversionError: NSError?
                let status = converter.convert(to: output, error: &conversionError) { _, state in
                    if supplied {
                        state.pointee = .noDataNow
                        return nil
                    }
                    supplied = true
                    state.pointee = .haveData
                    return pcm
                }
                if let conversionError { throw conversionError }
                guard status != .error else { throw AudioCaptureError.message("音声の変換に失敗しました。") }
                if output.frameLength > 0 {
                    receivedFrames += UInt64(output.frameLength)
                    updateLevel(output, now: arrival)
                    try write(output, skipping: &skip)
                }
                if status != .haveData || output.frameLength == 0 { break }
            }
        } catch {
            fail("\(displayName)の保存に失敗しました。\(error.localizedDescription)")
        }
    }

    func fail(_ message: String) {
        guard !closed, !failed else { return }
        failed = true
        warnings.append(message)
        onFailure(message)
    }

    func finish(duration: Double) -> FinishedAudioTrack {
        if let cachedFinish { return cachedFinish }
        if !failed {
            do {
                try flushConverter()
                if receivedFrames > 0 {
                    let target = AVAudioFramePosition((max(0, duration) * sampleRate).rounded())
                    try writeSilence(until: target)
                }
            } catch {
                warnings.append("\(displayName)の終了処理: \(error.localizedDescription)")
            }
        }
        closed = true
        converter = nil
        file = nil // AVAudioFile closes the descriptor and finalizes the WAV header.
        if receivedFrames == 0 {
            warnings.append("\(displayName)の音声を取得できませんでした。録音対象と権限を確認してください。")
        } else if maximumPeak < 0.000_1 {
            warnings.append("\(displayName)の音声レベルがほぼ無音でした。対象の再生状態と入力機器を確認してください。")
        }
        let track = receivedFrames > 0 && writtenFrames > 0
            ? CapturedTrack(source: source, url: url, offsetSeconds: 0, durationSeconds: Double(writtenFrames) / sampleRate)
            : nil
        let result = FinishedAudioTrack(track: track, warnings: warnings)
        cachedFinish = result
        return result
    }

    private var displayName: String { source == "system" ? "システム音声" : "マイク" }

    private func flushConverter() throws {
        guard let converter, !failed else { return }
        for _ in 0..<16 {
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4_096) else {
                throw AudioCaptureError.message("音声の終了処理用メモリを確保できません。")
            }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                state.pointee = .endOfStream
                return nil
            }
            if let error { throw error }
            guard status != .error else { throw AudioCaptureError.message("音声変換の終了処理に失敗しました。") }
            if output.frameLength > 0 {
                var skip = 0
                try write(output, skipping: &skip)
            }
            if status == .endOfStream || output.frameLength == 0 { break }
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer, skipping: inout Int) throws {
        let skipped = min(skipping, Int(buffer.frameLength))
        skipping -= skipped
        let count = Int(buffer.frameLength) - skipped
        guard count > 0 else { return }
        guard writtenFrames + AVAudioFramePosition(count) < maximumFrames else {
            throw AudioCaptureError.message("WAV形式で保存できる長さの上限に達しました。新しい録音を開始してください。")
        }
        guard let file else { throw AudioCaptureError.message("録音ファイルが閉じられています。") }
        if skipped == 0 {
            try file.write(from: buffer)
        } else {
            guard let trimmed = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(count)),
                  let source = buffer.floatChannelData?[0], let destination = trimmed.floatChannelData?[0] else {
                throw AudioCaptureError.message("音声の時刻補正用メモリを確保できません。")
            }
            trimmed.frameLength = AVAudioFrameCount(count)
            destination.update(from: source.advanced(by: skipped), count: count)
            try file.write(from: trimmed)
        }
        writtenFrames += AVAudioFramePosition(count)
    }

    private func writeSilence(until target: AVAudioFramePosition) throws {
        guard target > writtenFrames else { return }
        guard target < maximumFrames else {
            throw AudioCaptureError.message("録音がWAV形式の長さの上限を超えました。")
        }
        guard let silence = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 8_192),
              let samples = silence.floatChannelData?[0] else {
            throw AudioCaptureError.message("無音区間の保存用メモリを確保できません。")
        }
        samples.initialize(repeating: 0, count: 8_192)
        while writtenFrames < target {
            silence.frameLength = AVAudioFrameCount(min(8_192, target - writtenFrames))
            var skip = 0
            try write(silence, skipping: &skip)
        }
    }

    private func updateLevel(_ buffer: AVAudioPCMBuffer, now: Double) {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        var squareSum: Float = 0
        var count: Float = 0
        var peak: Float = 0
        let step = max(1, Int(buffer.frameLength) / 512)
        for index in stride(from: 0, to: Int(buffer.frameLength), by: step) {
            let sample = samples[index].isFinite ? samples[index] : 0
            squareSum += sample * sample
            peak = max(peak, abs(sample))
            count += 1
        }
        maximumPeak = max(maximumPeak, peak)
        guard now - lastLevelTime >= 0.08 else { return }
        lastLevelTime = now
        let rms = sqrt(squareSum / max(count, 1))
        let decibels = 20 * log10(max(rms, 0.000_001))
        onLevel(source, max(0, min(1, (decibels + 60) / 60)))
    }
}

private func hostClockSeconds() -> Double {
    CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
}

/// AVAudioEngine reuses its tap buffers. This copy supports interleaved and
/// noninterleaved formats without assuming Float32 hardware input.
private func copyAudioBuffer(_ original: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    guard original.frameLength > 0,
          let copy = AVAudioPCMBuffer(pcmFormat: original.format, frameCapacity: original.frameLength) else { return nil }
    copy.frameLength = original.frameLength
    let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: original.audioBufferList))
    let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
    guard source.count == destination.count else { return nil }
    for index in 0..<source.count {
        guard let input = source[index].mData, let output = destination[index].mData,
              source[index].mDataByteSize <= destination[index].mDataByteSize else { return nil }
        memcpy(output, input, Int(source[index].mDataByteSize))
    }
    return copy
}
