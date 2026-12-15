import AVFAudio
import Foundation
import OSLog
import SIPKitMedia

public enum CallAudioError: Error { case invalidFormat; case converterUnavailable }

/// CallKit owns activation. Call prepare() first and start() only after didActivate.
@MainActor
public final class NativeCallAudio {
    // Registration, signalling, and a no-op stop must not instantiate system audio units.
    private lazy var engine = AVAudioEngine()
    private lazy var player = AVAudioPlayerNode()
    private var capture: CaptureProcessor?
    private var sendTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var installedTap = false
    private var queuedPlayback = 0
    private var generation = UUID()
    private var hasStarted = false
    private var requestedSession: RTPAudioSession?
    private let restartScheduler = AudioRestartScheduler()
    private let configurationObservation = AudioConfigurationObservation()
    #if os(iOS)
    private let routeObservation = AudioConfigurationObservation()
    private var lastRouteIdentity: String?
    #endif
    private static let logger = Logger(subsystem: "SIPKit", category: "Audio")
    /// Asynchronous send failures and route changes that exhaust automatic retries.
    public var onAudioError: ((Error) -> Void)?
    public var running: Bool { hasStarted && engine.isRunning }

    public init() {}

    private func configureEngineIfNeeded() {
        guard configurationObservation.token == nil else { return }
        engine.attach(player)
        configurationObservation.token = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main,
            using: CallAudioCallbacks.configurationChange { [weak self] in
                guard let self, self.hasStarted, !self.engine.isRunning else { return }
                self.scheduleRestart(reason: "audio engine configuration changed")
            })
        #if os(iOS)
        routeObservation.token = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main,
            using: CallAudioCallbacks.routeChange { [weak self] reason in
                self?.handleRouteChange(reason)
            })
        #endif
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
        restartScheduler.cancel()
        requestedSession = session
        do {
            try startAudio(session: session)
        } catch {
            scheduleRestart(reason: "audio could not start")
            throw error
        }
    }
    private func startAudio(session: RTPAudioSession) throws {
        configureEngineIfNeeded()
        stopAudio()
        let generation = UUID(); self.generation = generation
        do {
            if !engine.inputNode.isVoiceProcessingEnabled { try engine.inputNode.setVoiceProcessingEnabled(true) }
            let inputFormat = engine.inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
                  let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                  channels: 1, interleaved: false) else { throw CallAudioError.invalidFormat }
            let processor = try CaptureProcessor(input: inputFormat, output: outputFormat, muteState: session.muteState) { [weak self] in
                guard let self, self.generation == generation else { return }
                self.scheduleRestart(reason: "microphone format changed")
            }
            capture = processor
            engine.connect(player, to: engine.mainMixerNode, format: outputFormat)
            // Use the live bus format. A headset can change it between the query and installation.
            engine.inputNode.installTap(onBus: 0, bufferSize: 960, format: nil,
                                        block: CallAudioCallbacks.inputTap(processor: processor))
            installedTap = true
            try engine.start()
            guard engine.isRunning, engine.inputNode.outputFormat(forBus: 0) == inputFormat else {
                throw CallAudioError.invalidFormat
            }
            player.play(); hasStarted = true
            #if os(iOS)
            lastRouteIdentity = Self.routeIdentity(AVAudioSession.sharedInstance())
            #endif
            sendTask = Task { [weak self] in
                for await samples in processor.frames {
                    guard !Task.isCancelled, let self, self.generation == generation else { break }
                    do { try await session.send(samples: samples) }
                    catch {
                        // UDP errors during a route change must not permanently silence
                        // an otherwise live call. Signalling owns connection recovery.
                        if error is POSIXError, !Task.isCancelled, self.generation == generation { continue }
                        if self.generation == generation, !Task.isCancelled {
                            self.stop()
                            self.onAudioError?(error)
                        }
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
        } catch {
            stopAudio()
            throw error
        }
    }
    public func stop() {
        requestedSession = nil
        restartScheduler.cancel()
        stopAudio()
    }
    private func stopAudio() {
        hasStarted = false
        generation = UUID(); sendTask?.cancel(); sendTask = nil; playbackTask?.cancel(); playbackTask = nil
        guard configurationObservation.token != nil else { return }
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        capture?.finish(); capture = nil; player.stop(); engine.stop(); queuedPlayback = 0
    }
    private func scheduleRestart(reason: String) {
        guard requestedSession != nil else { return }
        restartScheduler.schedule(onExhausted: { [weak self] error in self?.onAudioError?(error) }) { [weak self] in
            guard let self, let session = self.requestedSession else { return }
            do {
                try self.startAudio(session: session)
                Self.logger.info("Recovered call audio after \(reason, privacy: .public)")
            } catch {
                Self.logger.error("Call audio recovery failed after \(reason, privacy: .public): \(String(describing: error), privacy: .public)")
                throw error
            }
        }
    }
    #if os(iOS)
    private func handleRouteChange(_ reasonValue: UInt?) {
        guard requestedSession != nil,
              let reasonValue, let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
        let currentRoute = Self.routeIdentity(AVAudioSession.sharedInstance())
        let changed = currentRoute != lastRouteIdentity
        lastRouteIdentity = currentRoute
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .routeConfigurationChange:
            // Delayed notifications from ringing must not reset an already correct route.
            if changed || !running { scheduleRestart(reason: "audio route changed") }
        case .override, .categoryChange, .wakeFromSleep:
            // Respect CallKit's speaker selection if the engine survived the change.
            if hasStarted && !engine.isRunning { scheduleRestart(reason: "audio engine stopped during route change") }
        default:
            break
        }
    }
    private static func routeIdentity(_ session: AVAudioSession) -> String {
        func ports(_ ports: [AVAudioSessionPortDescription]) -> String {
            ports.map { "\($0.portType.rawValue):\($0.uid)" }.sorted().joined(separator: ",")
        }
        return "\(ports(session.currentRoute.inputs))|\(ports(session.currentRoute.outputs))|\(session.sampleRate)|\(session.inputNumberOfChannels)|\(session.outputNumberOfChannels)"
    }
    #endif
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

    #if os(iOS)
    nonisolated static func routeChange(
        _ action: @escaping @MainActor @Sendable (UInt?) -> Void
    ) -> @Sendable (Notification) -> Void {
        { @Sendable notification in
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            Task { @MainActor in action(reason) }
        }
    }
    #endif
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
    private let input: AVAudioFormat
    private let onFormatChange: @MainActor @Sendable () -> Void
    private let output: AVAudioFormat
    private let muteState: AudioMuteState
    private var accumulated: [Float] = []
    private let lock = NSLock()
    private var closed = false
    init(input: AVAudioFormat, output: AVAudioFormat, muteState: AudioMuteState = AudioMuteState(),
         onFormatChange: @escaping @MainActor @Sendable () -> Void = {}) throws {
        guard let converter = AVAudioConverter(from: input, to: output) else { throw CallAudioError.converterUnavailable }
        self.input = input; self.onFormatChange = onFormatChange
        self.converter = converter; self.output = output; self.muteState = muteState
        (frames, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
    }
    func submit(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        guard buffer.format == input else {
            // Never feed a stale converter. Coalesce callbacks until a new tap is installed.
            let notify = lock.withLock {
                guard !closed else { return false }
                closed = true
                return true
            }
            if notify {
                continuation.finish()
                Task { @MainActor [onFormatChange] in onFormatChange() }
            }
            return
        }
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
