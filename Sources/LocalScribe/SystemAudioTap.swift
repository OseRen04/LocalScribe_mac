import AVFoundation
import CoreAudio
import Foundation

protocol WholeMacInput: AnyObject {
    func start(onFailure: @escaping (String) -> Void) async throws
    func receive(_ callback: @escaping (AVAudioPCMBuffer, Double?) -> Void)
    func stop()
}

/// Private, audio-only input for the whole Mac (macOS 14.2+).
/// https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps
final class SystemAudioTap: WholeMacInput {
    typealias Receiver = (AVAudioPCMBuffer, Double?) -> Void
    private let ioQueue = DispatchQueue(label: "local.localscribe.system-tap", qos: .userInteractive)
    // Accessed only on ioQueue. Drop buffers until authorization and storage are ready.
    private var receiver: Receiver?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var running = false

    private struct TapError: LocalizedError {
        let step: String
        let status: OSStatus
        var errorDescription: String? {
            "システム音声の\(step)に失敗しました（\(status)）。「システムオーディオ録音のみ」の許可と出力機器を確認してください。必要なら録音対象で「Mac全体（従来方式）」を選択できます。"
        }
    }

    private func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw TapError(step: step, status: status) }
    }

    /// Start before creating the session so an authorization dialog isn't recorded.
    func start(onFailure: @escaping (String) -> Void) async throws {
        // The HAL may wait for the user's answer. Keep the window responsive.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try self.openDevice(onFailure: onFailure)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func openDevice(onFailure: @escaping (String) -> Void) throws {
        let tap = CATapDescription(stereoGlobalTapButExcludeProcesses: Self.ownAudioProcess())
        tap.name = "LocalScribe"
        tap.isPrivate = true
        tap.uuid = UUID()
        tap.muteBehavior = .unmuted
        do {
            let createTap = AudioHardwareCreateProcessTap(tap, &tapID)
            try check(createTap, "入力作成")
            guard tapID != kAudioObjectUnknown else { throw TapError(step: "入力作成", status: -1) }

            let subTap: [String: Any] = [
                kAudioSubTapUIDKey: tap.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true
            ]
            let description: [String: Any] = [
                kAudioAggregateDeviceNameKey: "LocalScribe",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [subTap]
            ]
            let createDevice = AudioHardwareCreateAggregateDevice(description as CFDictionary, &deviceID)
            try check(createDevice, "録音機器作成")
            guard deviceID != kAudioObjectUnknown else { throw TapError(step: "録音機器作成", status: -1) }

            guard let format = Self.inputFormat(deviceID, kAudioDevicePropertyStreamFormat,
                                                 kAudioObjectPropertyScopeInput)
                    ?? Self.inputFormat(tapID, kAudioTapPropertyFormat, kAudioObjectPropertyScopeGlobal) else {
                throw TapError(step: "形式確認", status: -1)
            }

            let createProc = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, ioQueue) {
                [weak self] _, input, inputTime, _, _ in
                guard let self, let receive = self.receiver else { return }
                guard input.pointee.mNumberBuffers > 0, input.pointee.mBuffers.mDataByteSize > 0 else { return }
                guard let pcm = Self.copyInput(input, format: format) else {
                    self.receiver = nil
                    onFailure("システム音声の形式が変化したか、音声をコピーできませんでした。出力機器を確認してください。")
                    return
                }
                let time = inputTime.pointee
                let valid = time.mFlags.contains(.hostTimeValid) && time.mHostTime != 0
                receive(pcm, valid ? AVAudioTime.seconds(forHostTime: time.mHostTime) : nil)
            }
            try check(createProc, "入力登録")
            guard let procID else { throw TapError(step: "入力登録", status: -1) }
            try check(AudioDeviceStart(deviceID, procID), "録音開始")
            running = true
        } catch {
            stop()
            throw error
        }
    }

    func receive(_ callback: @escaping Receiver) {
        ioQueue.sync { receiver = callback }
    }

    func stop() {
        if let procID {
            if running { AudioDeviceStop(deviceID, procID) }
            running = false
            AudioDeviceDestroyIOProcID(deviceID, procID)
            self.procID = nil
        }
        if deviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(deviceID)
            deviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
    }

    private static func inputFormat(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                    _ scope: AudioObjectPropertyScope) -> AVAudioFormat? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &asbd) == noErr,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mBytesPerFrame > 0,
              asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 else { return nil }
        return AVAudioFormat(streamDescription: &asbd)
    }

    // A PID isn't an AudioObjectID. Apps without an audio client can have no object yet.
    private static func ownAudioProcess() -> [AudioObjectID] {
        var pid = ProcessInfo.processInfo.processIdentifier
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? [object] : []
    }

    /// The HAL owns the input only for the duration of the callback.
    static func copyInput(_ input: UnsafePointer<AudioBufferList>, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let stride = format.streamDescription.pointee.mBytesPerFrame
        guard let first = buffers.first, stride > 0, first.mDataByteSize % stride == 0 else { return nil }
        let frames = first.mDataByteSize / stride
        guard frames > 0, frames < 1_048_576,
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        copy.frameLength = frames
        let output = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard buffers.count == output.count else { return nil }
        for i in buffers.indices {
            guard let source = buffers[i].mData, let destination = output[i].mData,
                  buffers[i].mNumberChannels == output[i].mNumberChannels,
                  buffers[i].mDataByteSize == output[i].mDataByteSize else { return nil }
            memcpy(destination, source, Int(buffers[i].mDataByteSize))
        }
        return copy
    }
}
