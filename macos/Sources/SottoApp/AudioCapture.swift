import AudioToolbox
import CoreAudio
import Foundation
import os

/// Captures microphone audio via CoreAudio AudioQueue (input-only) and delivers 16kHz mono Int16 PCM chunks.
///
/// Using input-only `AudioQueueNewInput` instead of `AVAudioEngine` avoids creating a full-duplex
/// `CADefaultDeviceAggregate` device and avoids macOS `AUHAL` device-switch listener leaks that can
/// stall `AVAudioIOUnit_OSX::_GetHWFormat` in an infinite loop on the main thread.
final class AudioCapture: @unchecked Sendable {
    private let lifecycleQueue = DispatchQueue(label: "com.sunstick.sotto.audio.lifecycle", qos: .userInitiated)
    private let pcmQueue = DispatchQueue(label: "com.sunstick.sotto.audio.pcm", qos: .userInitiated)

    private var activeSession: CaptureSession?
    private var pendingPCM = Data()
    private let chunkByteSize = 3200 // 100ms at 16kHz Int16 mono
    private let bufferByteSize: UInt32 = 1600 // 50ms per AudioQueue buffer for responsive HUD waveform
    private let bufferCount = 4

    // Monotonic generation guarded by `stateLock` so a stop() cancels any in-flight async start().
    private let stateLock = OSAllocatedUnfairLock(initialState: UInt64(0))

    var onPCMChunk: ((Data) -> Void)?
    var onAudioLevel: ((Float) -> Void)?

    // MARK: - Public Lifecycle

    /// Starts microphone capture off the main thread with a timeout guard so CoreAudio stalls
    /// can never freeze the UI.
    func startAsync(timeoutSeconds: Double = 3.0) async throws {
        let targetGen = stateLock.withLock { gen -> UInt64 in
            gen &+= 1
            return gen
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: (Result<Void, Error>) -> Void = { result in
                let shouldResume = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume(with: result)
                }
            }

            let timeoutTask = Task.detached(priority: .userInitiated) { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                let stillCurrent = self.stateLock.withLock { $0 == targetGen }
                if stillCurrent {
                    // Advance generation so if the stalled CoreAudio call eventually returns,
                    // it immediately tears itself down instead of leaking an open mic.
                    self.stateLock.withLock { $0 &+= 1 }
                }
                finish(.failure(NSError(
                    domain: "SottoAudio",
                    code: -4,
                    userInfo: [NSLocalizedDescriptionKey: "Microphone startup timed out (CoreAudio busy)."]
                )))
            }

            lifecycleQueue.async { [weak self] in
                guard let self else {
                    timeoutTask.cancel()
                    finish(.failure(CancellationError()))
                    return
                }

                // Tear down any previous session first.
                self.teardownActiveSessionOnLifecycleQueue()

                guard self.isGenerationCurrent(targetGen) else {
                    timeoutTask.cancel()
                    finish(.failure(CancellationError()))
                    return
                }

                do {
                    try self.startWithRetryOnLifecycleQueue(expectedGeneration: targetGen)
                    timeoutTask.cancel()
                    if self.isGenerationCurrent(targetGen) {
                        finish(.success(()))
                    } else {
                        self.teardownActiveSessionOnLifecycleQueue()
                        finish(.failure(CancellationError()))
                    }
                } catch {
                    timeoutTask.cancel()
                    self.teardownActiveSessionOnLifecycleQueue()
                    finish(.failure(error))
                }
            }
        }
    }

    /// Stops microphone capture asynchronously off the main thread and discards buffered tail PCM.
    func stop() {
        stateLock.withLock { $0 &+= 1 }
        lifecycleQueue.async { [weak self] in
            self?.stopAndDiscardOnLifecycleQueue()
        }
    }

    /// Stops microphone capture off the main thread and returns any trailing PCM bytes not yet emitted.
    func stopAndDrainTailAsync() async -> Data {
        stateLock.withLock { $0 &+= 1 }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
            lifecycleQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: Data())
                    return
                }
                let tail = self.stopAndDrainTailOnLifecycleQueue()
                continuation.resume(returning: tail)
            }
        }
    }

    // MARK: - Lifecycle Queue Implementation

    private func isGenerationCurrent(_ gen: UInt64) -> Bool {
        stateLock.withLock { $0 == gen }
    }

    private func startWithRetryOnLifecycleQueue(expectedGeneration: UInt64) throws {
        do {
            try startWithLiveInputDeviceOnLifecycleQueue(expectedGeneration: expectedGeneration)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // CoreAudio can transiently fail right after sleep/wake or Bluetooth route switches.
            teardownActiveSessionOnLifecycleQueue()
            Thread.sleep(forTimeInterval: 0.12)
            guard isGenerationCurrent(expectedGeneration) else {
                throw CancellationError()
            }
            try startWithLiveInputDeviceOnLifecycleQueue(expectedGeneration: expectedGeneration)
        }
    }

    private func startWithLiveInputDeviceOnLifecycleQueue(expectedGeneration: UInt64) throws {
        guard let deviceID = resolveLiveInputDeviceID() else {
            throw NSError(
                domain: "SottoAudio",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone found (check Sound Input settings and macOS Mic permission)."]
            )
        }

        pcmQueue.sync {
            self.pendingPCM.removeAll(keepingCapacity: true)
        }

        let targetUID = deviceUID(of: deviceID)
        do {
            try startAudioQueue(deviceUID: targetUID, expectedGeneration: expectedGeneration)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // If explicit UID binding failed (e.g. device changed mid-flight), fall back to system default input.
            if targetUID != nil {
                teardownActiveSessionOnLifecycleQueue()
                guard isGenerationCurrent(expectedGeneration) else {
                    throw CancellationError()
                }
                try startAudioQueue(deviceUID: nil, expectedGeneration: expectedGeneration)
            } else {
                throw error
            }
        }
    }

    private func startAudioQueue(deviceUID: String?, expectedGeneration: UInt64) throws {
        var format = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        let session = CaptureSession { [weak self] data, level in
            guard let self else { return }
            self.onAudioLevel?(level)
            self.pcmQueue.async { [weak self] in
                guard let self else { return }
                self.pendingPCM.append(data)
                while self.pendingPCM.count >= self.chunkByteSize {
                    let slice = self.pendingPCM.prefix(self.chunkByteSize)
                    self.pendingPCM.removeFirst(self.chunkByteSize)
                    self.onPCMChunk?(Data(slice))
                }
            }
        }

        let retainedUserData = Unmanaged.passRetained(session).toOpaque()
        var queueRef: AudioQueueRef?
        let createStatus = AudioQueueNewInput(
            &format,
            audioQueueInputCallback,
            retainedUserData,
            nil,
            nil,
            0,
            &queueRef
        )
        guard createStatus == noErr, let aq = queueRef else {
            Unmanaged<CaptureSession>.fromOpaque(retainedUserData).release()
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(createStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize microphone AudioQueue (status \(createStatus))."]
            )
        }

        session.attach(queue: aq, retainedRef: retainedUserData)
        self.activeSession = session

        if let uid = deviceUID {
            let cfStr = uid as CFString
            var unmanagedUID = Unmanaged.passUnretained(cfStr)
            let bindStatus = withExtendedLifetime(cfStr) {
                AudioQueueSetProperty(
                    aq,
                    kAudioQueueProperty_CurrentDevice,
                    &unmanagedUID,
                    UInt32(MemoryLayout<Unmanaged<CFString>>.size)
                )
            }
            if bindStatus != noErr {
                teardownActiveSessionOnLifecycleQueue()
                throw NSError(
                    domain: NSOSStatusErrorDomain,
                    code: Int(bindStatus),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to bind microphone device (status \(bindStatus))."]
                )
            }
        }

        for _ in 0..<bufferCount {
            var bufferRef: AudioQueueBufferRef?
            let allocStatus = AudioQueueAllocateBuffer(aq, bufferByteSize, &bufferRef)
            guard allocStatus == noErr, let buf = bufferRef else {
                teardownActiveSessionOnLifecycleQueue()
                throw NSError(
                    domain: NSOSStatusErrorDomain,
                    code: Int(allocStatus),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to allocate microphone buffer (status \(allocStatus))."]
                )
            }
            let enqueueStatus = AudioQueueEnqueueBuffer(aq, buf, 0, nil)
            guard enqueueStatus == noErr else {
                teardownActiveSessionOnLifecycleQueue()
                throw NSError(
                    domain: NSOSStatusErrorDomain,
                    code: Int(enqueueStatus),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to enqueue microphone buffer (status \(enqueueStatus))."]
                )
            }
        }

        guard isGenerationCurrent(expectedGeneration) else {
            teardownActiveSessionOnLifecycleQueue()
            throw CancellationError()
        }

        let startStatus = AudioQueueStart(aq, nil)
        guard startStatus == noErr else {
            teardownActiveSessionOnLifecycleQueue()
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(startStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to start microphone capture (status \(startStatus))."]
            )
        }
    }

    private func teardownActiveSessionOnLifecycleQueue() {
        guard let session = activeSession else { return }
        activeSession = nil
        session.stopAndDispose()
    }

    private func stopAndDiscardOnLifecycleQueue() {
        teardownActiveSessionOnLifecycleQueue()
        pcmQueue.sync {
            pendingPCM.removeAll(keepingCapacity: true)
        }
    }

    private func stopAndDrainTailOnLifecycleQueue() -> Data {
        teardownActiveSessionOnLifecycleQueue()
        return pcmQueue.sync {
            let tail = pendingPCM
            pendingPCM.removeAll(keepingCapacity: true)
            return tail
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

    private func deviceUID(of deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &uid
        )
        guard status == noErr, let cfStr = uid?.takeRetainedValue() else {
            return nil
        }
        return cfStr as String
    }
}

// MARK: - AudioQueue Session & C Callback

/// Owns one `AudioQueueRef` instance with lock-free-safe stop/dispose semantics.
/// Retained via `Unmanaged` until `AudioQueueDispose(aq, true)` completes so callbacks
/// can never dereference a deallocated object.
private final class CaptureSession {
    private let activeLock = OSAllocatedUnfairLock(initialState: true)
    private let onBuffer: (Data, Float) -> Void
    private var queue: AudioQueueRef?
    private var retainedRef: UnsafeMutableRawPointer?

    init(onBuffer: @escaping (Data, Float) -> Void) {
        self.onBuffer = onBuffer
    }

    func attach(queue: AudioQueueRef, retainedRef: UnsafeMutableRawPointer) {
        self.queue = queue
        self.retainedRef = retainedRef
    }

    var isActive: Bool {
        activeLock.withLock { $0 }
    }

    func handleBuffer(queue inAQ: AudioQueueRef, buffer inBuffer: AudioQueueBufferRef) {
        guard isActive else { return }

        let byteCount = Int(inBuffer.pointee.mAudioDataByteSize)
        if byteCount >= MemoryLayout<Int16>.size {
            let sampleCount = byteCount / MemoryLayout<Int16>.size
            let int16Ptr = inBuffer.pointee.mAudioData.assumingMemoryBound(to: Int16.self)
            var sumSq: Float = 0
            for i in 0..<sampleCount {
                let s = Float(int16Ptr[i]) / 32768.0
                sumSq += s * s
            }
            let rms = sqrt(sumSq / Float(max(sampleCount, 1)))
            let level = min(1.0, max(0.0, rms * 6.0))
            let data = Data(bytes: inBuffer.pointee.mAudioData, count: byteCount)
            onBuffer(data, level)
        }

        if isActive {
            _ = AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, nil)
        }
    }

    func stopAndDispose() {
        activeLock.withLock { $0 = false }
        if let aq = queue {
            queue = nil
            AudioQueueStop(aq, true)
            AudioQueueDispose(aq, true)
        }
        if let ref = retainedRef {
            retainedRef = nil
            Unmanaged<CaptureSession>.fromOpaque(ref).release()
        }
    }
}

private func audioQueueInputCallback(
    inUserData: UnsafeMutableRawPointer?,
    inAQ: AudioQueueRef,
    inBuffer: AudioQueueBufferRef,
    inStartTime: UnsafePointer<AudioTimeStamp>,
    inNumberPacketDescriptions: UInt32,
    inPacketDescs: UnsafePointer<AudioStreamPacketDescription>?
) {
    guard let inUserData else { return }
    let session = Unmanaged<CaptureSession>.fromOpaque(inUserData).takeUnretainedValue()
    session.handleBuffer(queue: inAQ, buffer: inBuffer)
}
