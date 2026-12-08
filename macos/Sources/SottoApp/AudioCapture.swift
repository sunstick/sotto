import AVFoundation
import CoreAudio
import Foundation

/// Captures microphone audio via AVAudioEngine and converts to 16kHz mono Int16 PCM chunks.
final class AudioCapture {
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private let targetFormat: AVAudioFormat
    private let queue = DispatchQueue(label: "com.sunstick.sotto.audio")
    private var pendingPCM = Data()
    private let chunkByteSize = 3200 // 100ms at 16kHz Int16 mono

    var onPCMChunk: ((Data) -> Void)?
    var onAudioLevel: ((Float) -> Void)?

    init() {
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        )!
    }

    func start() throws {
        stop()

        do {
            try startWithLiveInputDevice()
        } catch {
            // CoreAudio/AVFAudio can transiently fail right after sleep/wake or Bluetooth
            // route switches ("config change pending"). Retry once with a fresh device lookup.
            teardownEngineOnly()
            Thread.sleep(forTimeInterval: 0.12)
            try startWithLiveInputDevice()
        }
    }

    private func startWithLiveInputDevice() throws {
        guard let deviceID = resolveLiveInputDeviceID() else {
            throw NSError(
                domain: "SottoAudio",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone found (check Sound Input settings and macOS Mic permission)."]
            )
        }

        let eng = AVAudioEngine()
        let input = eng.inputNode
        try bindInputDevice(deviceID, on: input)

        // Check both hardware input format and bus output format.
        // When AUHAL fails to bind a stale device, outputFormat can return a bogus
        // 44.1kHz/2ch fallback while inputFormat reports 0 Hz / 0 ch.
        let hwInputFormat = input.inputFormat(forBus: 0)
        let tapFormat = input.outputFormat(forBus: 0)
        guard hwInputFormat.sampleRate > 0, hwInputFormat.channelCount > 0,
              tapFormat.sampleRate > 0, tapFormat.channelCount > 0 else {
            throw NSError(
                domain: "SottoAudio",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone input format (check macOS Mic permission)."]
            )
        }

        // Convert from hardware format (e.g. 48kHz float32) -> 16kHz mono Int16 PCM
        guard let conv = AVAudioConverter(from: tapFormat, to: targetFormat) else {
            throw NSError(
                domain: "SottoAudio",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Unable to create AVAudioConverter for microphone."]
            )
        }
        self.converter = conv
        self.engine = eng
        queue.sync {
            self.pendingPCM.removeAll(keepingCapacity: true)
        }

        // Pass format: nil so the tap follows the node's active bus format cleanly
        input.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buffer, _ in
            self?.process(buffer: buffer)
        }

        eng.prepare()
        do {
            try eng.start()
        } catch {
            teardownEngineOnly()
            throw error
        }
    }

    private func teardownEngineOnly() {
        if let eng = engine {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        engine = nil
        converter = nil
    }

    func stop() {
        teardownEngineOnly()

        queue.sync {
            if !pendingPCM.isEmpty {
                let tail = pendingPCM
                pendingPCM.removeAll(keepingCapacity: true)
                onPCMChunk?(tail)
            }
        }
    }

    // MARK: - CoreAudio Input Device Resolution

    /// Resolves a currently alive CoreAudio input device, preferring the system default input
    /// and falling back to an alive built-in (or any alive) input device if the default is stale.
    private func resolveLiveInputDeviceID() -> AudioDeviceID? {
        if let defaultID = defaultSystemInputDeviceID(), isUsableInputDevice(defaultID) {
            return defaultID
        }

        let candidates = allAudioDeviceIDs().filter { isUsableInputDevice($0) }
        if let builtIn = candidates.first(where: { transportType(of: $0) == kAudioDeviceTransportTypeBuiltIn }) {
            return builtIn
        }
        return candidates.first
    }

    private func defaultSystemInputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private func allAudioDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var propSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &propSize
        ) == noErr, propSize > 0 else {
            return []
        }

        let count = Int(propSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &propSize,
            &devices
        ) == noErr else {
            return []
        }
        return devices
    }

    private func isUsableInputDevice(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }

        var isAlive: UInt32 = 0
        var aliveSize = UInt32(MemoryLayout<UInt32>.size)
        var aliveAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let aliveStatus = AudioObjectGetPropertyData(
            deviceID,
            &aliveAddress,
            0,
            nil,
            &aliveSize,
            &isAlive
        )
        guard aliveStatus == noErr, isAlive != 0 else { return false }

        return inputChannelCount(of: deviceID) > 0
    }

    private func inputChannelCount(of deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var propSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &propSize) == noErr,
              propSize >= MemoryLayout<AudioBufferList>.size else {
            return 0
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(propSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &propSize, rawPtr) == noErr else {
            return 0
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(
            rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        )
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func transportType(of deviceID: AudioDeviceID) -> UInt32 {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else {
            return 0
        }
        return transport
    }

    private func bindInputDevice(_ deviceID: AudioDeviceID, on input: AVAudioInputNode) throws {
        guard let audioUnit = input.audioUnit else {
            throw NSError(
                domain: "SottoAudio",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "Microphone audio unit unavailable."]
            )
        }
        var targetID = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &targetID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Failed to bind microphone input device (CoreAudio status \(status))."]
            )
        }
    }

    private func process(buffer: AVAudioPCMBuffer) {
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
        }
        guard let converter = self.converter else { return }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else {
            return
        }

        var error: NSError?
        var consumed = false
        converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard error == nil, outBuffer.frameLength > 0, let int16Ptr = outBuffer.int16ChannelData?[0] else {
            return
        }

        let count = Int(outBuffer.frameLength)
        // Compute normalized RMS level for HUD waveform
        var sumSq: Float = 0
        for i in 0..<count {
            let s = Float(int16Ptr[i]) / 32768.0
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(max(count, 1)))
        let level = min(1.0, max(0.0, rms * 6.0))
        onAudioLevel?(level)

        let bytes = Data(bytes: int16Ptr, count: count * MemoryLayout<Int16>.size)
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingPCM.append(bytes)
            while self.pendingPCM.count >= self.chunkByteSize {
                let slice = self.pendingPCM.prefix(self.chunkByteSize)
                self.pendingPCM.removeFirst(self.chunkByteSize)
                self.onPCMChunk?(Data(slice))
            }
        }
    }
}
