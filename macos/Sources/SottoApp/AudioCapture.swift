import AVFoundation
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
        let eng = AVAudioEngine()
        let input = eng.inputNode
        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(
                domain: "SottoAudio",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone input format (check macOS Mic permission)."]
            )
        }

        // Convert from hardware format (e.g. 48kHz float32) -> 16kHz mono Int16 PCM
        let conv = AVAudioConverter(from: hwFormat, to: targetFormat)
        guard let conv else {
            throw NSError(
                domain: "SottoAudio",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Unable to create AVAudioConverter for microphone."]
            )
        }
        self.converter = conv
        self.engine = eng
        self.pendingPCM.removeAll(keepingCapacity: true)

        input.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
            self?.process(buffer: buffer)
        }

        eng.prepare()
        try eng.start()
    }

    func stop() {
        if let eng = engine {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        engine = nil
        converter = nil

        queue.sync {
            if !pendingPCM.isEmpty {
                let tail = pendingPCM
                pendingPCM.removeAll(keepingCapacity: true)
                onPCMChunk?(tail)
            }
        }
    }

    private func process(buffer: AVAudioPCMBuffer) {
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
