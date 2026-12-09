import AVFAudio
import Foundation
import SIPKitMedia

public enum CallAudioError: Error { case invalidFormat; case converterUnavailable }

/// CallKit owns activation. Call prepare() first and start() only after didActivate.
@MainActor
public final class NativeCallAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var capture: CaptureProcessor?
    private var sendTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var installedTap = false
    private var queuedPlayback = 0
    private var generation = UUID()
    private var hasStarted = false
    private var currentSession: RTPAudioSession?
    private let configurationObservation = AudioConfigurationObservation()
    public var running: Bool { hasStarted && engine.isRunning }

    public init() {
        engine.attach(player)
        configurationObservation.token = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main,
            using: CallAudioCallbacks.configurationChange { [weak self] in
                guard let self, self.hasStarted, !self.engine.isRunning, let session = self.currentSession else { return }
                do { try self.start(session: session) } catch { self.stop() }
            })
    }
    deinit {
        sendTask?.cancel(); playbackTask?.cancel(); capture?.finish()
    }
    public func prepare() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        // Voice chat enables the Bluetooth hands-free route on supported iOS versions.
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [])
        try session.setPreferredSampleRate(48_000)
        try session.setPreferredIOBufferDuration(0.02)
        #endif
    }
    public func start(session: RTPAudioSession) throws {
        stop()
        let generation = UUID(); self.generation = generation
        try engine.inputNode.setVoiceProcessingEnabled(true)
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                              channels: 1, interleaved: false) else { throw CallAudioError.invalidFormat }
        let processor = try CaptureProcessor(input: inputFormat, output: outputFormat, muteState: session.muteState)
        capture = processor
        engine.connect(player, to: engine.mainMixerNode, format: outputFormat)
        engine.inputNode.installTap(onBus: 0, bufferSize: 960, format: inputFormat,
                                    block: CallAudioCallbacks.inputTap(processor: processor))
        installedTap = true
        do { try engine.start() } catch { stop(); throw error }
        player.play(); hasStarted = true; currentSession = session
        sendTask = Task { [weak self] in
            for await samples in processor.frames {
                guard !Task.isCancelled, let self, self.generation == generation else { break }
                do { try await session.send(samples: samples) }
                catch {
                    // UDP errors during a route change must not permanently silence
                    // an otherwise live call. Signalling owns connection recovery.
                    if error is POSIXError, !Task.isCancelled, self.generation == generation { continue }
                    if self.generation == generation { self.stop() }
                    break
                }
            }
        }
        playbackTask = Task { [weak self] in
            let frames = await session.audioFrames()
            for await samples in frames {
                guard !Task.isCancelled, let self, self.generation == generation else { break }
                self.play(samples, format: outputFormat, generation: generation)
            }
        }
    }
    public func stop() {
        hasStarted = false; currentSession = nil
        generation = UUID(); sendTask?.cancel(); sendTask = nil; playbackTask?.cancel(); playbackTask = nil
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        capture?.finish(); capture = nil; player.stop(); engine.stop(); queuedPlayback = 0
    }
    public func setSpeaker(_ enabled: Bool) throws {
        #if os(iOS)
        try AVAudioSession.sharedInstance().overrideOutputAudioPort(enabled ? .speaker : .none)
        #endif
    }
    private func play(_ samples: [Float], format: AVAudioFormat, generation: UUID) {
        guard running, queuedPlayback < 8, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        queuedPlayback += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack,
                              completionHandler: CallAudioCallbacks.playbackCompletion { [weak self] in
            guard let self, self.generation == generation else { return }
            self.queuedPlayback = max(0, self.queuedPlayback - 1)
        })
    }
}

/// AVFAudio invokes these callbacks on its own queues. Creating them in a nonisolated
/// context prevents a legacy Objective-C block from inheriting MainActor isolation.
enum CallAudioCallbacks {
    nonisolated static func inputTap(processor: CaptureProcessor) -> AVAudioNodeTapBlock {
        { @Sendable [processor] buffer, _ in processor.submit(buffer) }
    }

    nonisolated static func playbackCompletion(
        _ completion: @escaping @MainActor @Sendable () -> Void
    ) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        { @Sendable _ in Task { @MainActor in completion() } }
    }

    nonisolated static func configurationChange(
        _ action: @escaping @MainActor @Sendable () -> Void
    ) -> @Sendable (Notification) -> Void {
        { @Sendable _ in Task { @MainActor in action() } }
    }
}

private final class AudioConfigurationObservation: @unchecked Sendable {
    var token: NSObjectProtocol?
    deinit { if let token { NotificationCenter.default.removeObserver(token) } }
}

/// Codec/conversion work runs off the audio callback. Queues and captured buffers are bounded.
final class CaptureProcessor: @unchecked Sendable {
    let frames: AsyncStream<[Float]>
    private let continuation: AsyncStream<[Float]>.Continuation
    private let queue = DispatchQueue(label: "SIPKit.AudioCapture", qos: .userInteractive)
    private let slots = DispatchSemaphore(value: 3)
    private let converter: AVAudioConverter
    private let output: AVAudioFormat
    private let muteState: AudioMuteState
    private var accumulated: [Float] = []
    private let lock = NSLock()
    private var closed = false
    init(input: AVAudioFormat, output: AVAudioFormat, muteState: AudioMuteState = AudioMuteState()) throws {
        guard let converter = AVAudioConverter(from: input, to: output) else { throw CallAudioError.converterUnavailable }
        self.converter = converter; self.output = output; self.muteState = muteState
        (frames, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
    }
    func submit(_ buffer: AVAudioPCMBuffer) {
        let muted = muteState.isMuted
        guard slots.wait(timeout: .now()) == .success else { return }
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { slots.signal(); return }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard source.count == destination.count else { slots.signal(); return }
        // Decide at capture time as well as send time, so audio recorded while muted
        // cannot emerge from the conversion queue after the user unmutes.
        for index in source.indices {
            if let src = source[index].mData, let dst = destination[index].mData {
                let count = min(source[index].mDataByteSize, destination[index].mDataByteSize)
                if muted { memset(dst, 0, Int(count)) } else { memcpy(dst, src, Int(count)) }
            }
        }
        let captured = CapturedBuffer(value: copy)
        queue.async { [self] in
            defer { slots.signal() }
            guard !lock.withLock({ closed }) else { return }
            let capacity = AVAudioFrameCount(ceil(Double(captured.value.frameLength) * output.sampleRate / captured.value.format.sampleRate)) + 64
            guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return }
            var supplied = false; var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, state in
                if supplied { state.pointee = .noDataNow; return nil }
                supplied = true; state.pointee = .haveData; return captured.value
            }
            guard error == nil, status != .error, let samples = converted.floatChannelData?[0] else { return }
            accumulated.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(converted.frameLength)))
            while accumulated.count >= 960 {
                continuation.yield(Array(accumulated.prefix(960))); accumulated.removeFirst(960)
            }
        }
    }
    func finish() { lock.withLock { closed = true }; continuation.finish() }
    private struct CapturedBuffer: @unchecked Sendable { let value: AVAudioPCMBuffer }
}
