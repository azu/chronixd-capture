@preconcurrency import AVFoundation
import Accelerate
import CoreAudio
import Foundation
import Speech
import Synchronization

// MARK: - MicrophoneCapture

final class MicrophoneCapture: @unchecked Sendable {
    // MARK: Lifecycle

    init(targetFormat: AVAudioFormat, inputContinuation: AsyncStream<AnalyzerInput>.Continuation,
         watchdog: AudioEngineWatchdog = AudioEngineWatchdog()) throws {
        self.watchdog = watchdog
        self.targetFormat = targetFormat
        self.inputContinuation = inputContinuation
        let engine = AVAudioEngine()
        audioEngine = engine

        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.microphonePermissionDenied
        }
        guard let initialConverter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw CaptureError.noCompatibleAudioFormat
        }
        currentDeviceName = Self.currentInputDeviceName()

        installInput(on: engine, node: inputNode, converter: initialConverter)
    }

    private func installInput(on engine: AVAudioEngine, node: AVAudioInputNode, converter: AVAudioConverter) {
        node.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            self?.handleBuffer(buffer, converter: converter)
        }

        tappedNode = node
        let generation = engineGeneration
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.engineQueue.async { [weak self] in
                guard let self, generation == self.engineGeneration else { return }
                // The default route may briefly advertise 0 Hz / 0 channels.
                self.routeChange += 1
                let change = self.routeChange
                self.engineQueue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
                    guard let self, generation == self.engineGeneration, change == self.routeChange else { return }
                    self.checkInput(configurationChanged: true)
                }
            }
        }
    }

    deinit {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        monitor?.cancel()
    }

    // MARK: Internal

    private var audioEngine: AVAudioEngine
    private var engineGeneration = 0
    private var routeChange = 0
    private let watchdog: AudioEngineWatchdog
    let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    let targetFormat: AVAudioFormat
    nonisolated(unsafe) private var configChangeObserver: NSObjectProtocol?
    // Serialize configuration notifications, timed retries and shutdown off the audio thread.
    private let engineQueue = DispatchQueue(label: "chronixd.microphone.engine")
    private var monitor: DispatchSourceTimer?
    private var recovery = AudioInputRecovery()
    private let lastBuffer = Mutex<TimeInterval?>(nil)
    private var tappedNode: AVAudioInputNode?

    /// When true, audio buffers are discarded (not sent to speech recognizer).
    nonisolated(unsafe) var isMuted: Bool = false

    /// Called when voice activity starts (silence → speech transition).
    nonisolated(unsafe) var onSpeechStart: (() -> Void)?
    /// Optional callback fired after each converted buffer is yielded to the analyzer.
    /// Use to fan out the same audio to a secondary consumer (e.g. diarization).
    nonisolated(unsafe) var onConvertedBuffer: ((AVAudioPCMBuffer) -> Void)?
    /// RMS threshold for voice activity detection.
    private let vadThreshold: Float = 0.01
    /// Silence duration (seconds) needed to consider speech ended.
    private let silenceDuration: TimeInterval = 0.3
    /// Whether currently in a speech segment.
    nonisolated(unsafe) private var inSpeech: Bool = false
    /// Timestamp when silence started.
    nonisolated(unsafe) private var silenceStartTime: Date?

    /// Current input device's localized name. nil if lookup fails.
    nonisolated(unsafe) private(set) var currentDeviceName: String?
    /// Cumulative frames yielded to SpeechAnalyzer (in target sample rate units).
    /// Used as the audio timeline that aligns with `SpeechTranscriber.Result.range`.
    nonisolated(unsafe) private var framesSentToAnalyzer: AVAudioFramePosition = 0
    private let rmsBuffer = RMSRingBuffer()

    /// Returns the average RMS over `[startSec, endSec]` of the audio timeline.
    /// Returns nil if no samples fall within the range.
    func averageRMS(fromAudioTimeSec startSec: Double, toAudioTimeSec endSec: Double) -> Float? {
        rmsBuffer.average(from: startSec, to: endSec)
    }

    func stop() {
        watchdog.stop()
        engineQueue.sync {
            monitor?.cancel()
            monitor = nil
            recovery.stop()
            detachInput()
            inputContinuation.finish()
        }
    }

    func start() throws {
        try engineQueue.sync {
            do {
                try audioEngine.start()
            } catch {
                throw CaptureError.microphonePermissionDenied
            }
            recovery.start(now: ProcessInfo.processInfo.systemUptime)
            let timer = DispatchSource.makeTimerSource(queue: engineQueue)
            timer.setEventHandler { [weak self] in self?.checkInput() }
            timer.schedule(deadline: .now() + 1, repeating: .seconds(1))
            monitor = timer
            timer.resume()
        }
    }

    // MARK: Private

    private func checkInput(configurationChanged: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        switch recovery.check(now: now, lastBuffer: lastBuffer.withLock { $0 }, configurationChanged: configurationChanged) {
        case nil:
            return
        case .recovered:
            FileHandle.standardError.write(Data("[capture] Audio input resumed\n".utf8))
        case let .restart(attempt):
            let reason = configurationChanged ? "configuration changed" : "no converted audio"
            FileHandle.standardError.write(Data("[capture] Restarting audio engine (\(reason), attempt=\(attempt))\n".utf8))
            let success = watchdog.watching { tryReconfigure(attempt: attempt) }
            recovery.didRestart(success: success, now: ProcessInfo.processInfo.systemUptime)
            if !success && attempt < AudioInputRecovery.maxAttempts {
                engineQueue.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
                    self?.checkInput()
                }
            }
        }
    }

    private func detachInput() {
        engineGeneration += 1
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        audioEngine.stop()
        // Looking up engine.inputNode again can block while the old route disappears.
        tappedNode?.removeTap(onBus: 0)
        tappedNode = nil
    }

    private func tryReconfigure(attempt: Int) -> Bool {
        // A route change can leave the previous graph unable to start (-10868).
        detachInput()
        audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let newInputFormat = inputNode.outputFormat(forBus: 0)
        guard newInputFormat.sampleRate > 0, newInputFormat.channelCount > 0 else {
            if isatty(STDERR_FILENO) != 0 {
                FileHandle.standardError.write(Data("[capture] Reconfigure attempt \(attempt): invalid input format: \(newInputFormat)\n".utf8))
            }
            return false
        }
        guard let newConverter = AVAudioConverter(from: newInputFormat, to: targetFormat) else {
            if isatty(STDERR_FILENO) != 0 {
                FileHandle.standardError.write(Data("[capture] Reconfigure attempt \(attempt): failed to rebuild AVAudioConverter\n".utf8))
            }
            return false
        }
        currentDeviceName = Self.currentInputDeviceName()
        installInput(on: audioEngine, node: inputNode, converter: newConverter)
        do {
            try audioEngine.start()
            if isatty(STDERR_FILENO) != 0 {
                FileHandle.standardError.write(Data("[capture] Audio engine started, waiting for audio (attempt=\(attempt), sampleRate=\(newInputFormat.sampleRate))\n".utf8))
            }
            return true
        } catch {
            if isatty(STDERR_FILENO) != 0 {
                FileHandle.standardError.write(Data("[capture] Reconfigure attempt \(attempt): engine.start() failed (input=\(newInputFormat)): \(error)\n".utf8))
            }
            return false
        }
    }

    private func sendSilentBuffer(frameLength: AVAudioFrameCount, converter: AVAudioConverter) {
        let frameCapacity = AVAudioFrameCount(
            ceil(Double(frameLength) * targetFormat.sampleRate / converter.inputFormat.sampleRate)
        )
        guard frameCapacity > 0,
              let silentBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCapacity) else { return }
        silentBuffer.frameLength = frameCapacity
        // Buffer is already zero-filled on creation
        submit(silentBuffer, rms: 0)
    }

    private func handleBuffer(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        if isMuted {
            inSpeech = false
            silenceStartTime = nil
            // Send a silent buffer to keep SpeechAnalyzer alive and avoid
            // internal CheckedThrowingContinuation leaks in the Speech framework.
            sendSilentBuffer(frameLength: buffer.frameLength, converter: converter)
            return
        }
        // Voice Activity Detection: detect silence → speech transition
        var rms: Float = 0
        if let channelData = buffer.floatChannelData {
            let frames = Int(buffer.frameLength)
            var sumOfSquares: Float = 0
            vDSP_svesq(channelData[0], 1, &sumOfSquares, vDSP_Length(frames))
            rms = sqrt(sumOfSquares / Float(max(frames, 1)))
            if rms > vadThreshold {
                silenceStartTime = nil
                if !inSpeech {
                    inSpeech = true
                    onSpeechStart?()
                }
            } else {
                if silenceStartTime == nil {
                    silenceStartTime = Date()
                } else if let start = silenceStartTime, Date().timeIntervalSince(start) >= silenceDuration {
                    inSpeech = false
                }
            }
        }
        let frameCapacity = AVAudioFrameCount(
            ceil(Double(buffer.frameLength) * targetFormat.sampleRate / converter.inputFormat.sampleRate)
        )
        guard frameCapacity > 0 else { return }
        guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCapacity) else { return }

        var error: NSError?
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let sourceBuffer = buffer
        converter.convert(to: convertedBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        if error == nil, convertedBuffer.frameLength > 0 {
            submit(convertedBuffer, rms: rms)
        }
    }

    private func submit(_ buffer: AVAudioPCMBuffer, rms: Float) {
        inputContinuation.yield(AnalyzerInput(buffer: buffer))
        let now = ProcessInfo.processInfo.systemUptime
        lastBuffer.withLock { $0 = now }
        recordRMS(rms, framesAdvanced: buffer.frameLength)
        onConvertedBuffer?(buffer)
    }

    /// Append the RMS sample at the midpoint of the most recently yielded buffer
    /// and advance the analyzer-side audio timeline by `framesAdvanced` frames.
    private func recordRMS(_ rms: Float, framesAdvanced: AVAudioFrameCount) {
        guard targetFormat.sampleRate > 0 else { return }
        let midFrame = framesSentToAnalyzer + AVAudioFramePosition(framesAdvanced / 2)
        let midTimeSec = Double(midFrame) / targetFormat.sampleRate
        rmsBuffer.append(audioTimeSec: midTimeSec, rms: rms)
        framesSentToAnalyzer += AVAudioFramePosition(framesAdvanced)
    }

    private static func currentInputDeviceName() -> String? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let getStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            0, nil,
            &size,
            &deviceID
        )
        guard getStatus == noErr, deviceID != 0 else { return nil }

        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let nameStatus = withUnsafeMutablePointer(to: &name) { ptr -> OSStatus in
            ptr.withMemoryRebound(to: UInt8.self, capacity: Int(nameSize)) { rawPtr in
                AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, rawPtr)
            }
        }
        guard nameStatus == noErr, let unmanaged = name else { return nil }
        return unmanaged.takeRetainedValue() as String
    }
}

// MARK: - RMSRingBuffer

private final class RMSRingBuffer: @unchecked Sendable {
    private struct Sample {
        let audioTimeSec: Double
        let rms: Float
    }

    private let lock = NSLock()
    private var samples: [Sample] = []
    /// Drop samples older than this many seconds before the newest sample.
    private let retentionSec: Double = 60.0

    func append(audioTimeSec: Double, rms: Float) {
        lock.lock()
        defer { lock.unlock() }
        samples.append(Sample(audioTimeSec: audioTimeSec, rms: rms))
        let cutoff = audioTimeSec - retentionSec
        if let firstFresh = samples.firstIndex(where: { $0.audioTimeSec >= cutoff }), firstFresh > 0 {
            samples.removeFirst(firstFresh)
        }
    }

    func average(from startSec: Double, to endSec: Double) -> Float? {
        lock.lock()
        defer { lock.unlock() }
        guard endSec >= startSec else { return nil }
        var sum: Double = 0
        var count = 0
        for sample in samples where sample.audioTimeSec >= startSec && sample.audioTimeSec <= endSec {
            sum += Double(sample.rms)
            count += 1
        }
        guard count > 0 else { return nil }
        return Float(sum / Double(count))
    }
}
