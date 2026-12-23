import Foundation
import SIPKit
import SIPKitMedia
import SIPKitPlatform

// Android's main looper does not drain DispatchQueue.main.
@globalActor public actor PhoneActor {
    public static let shared = PhoneActor()
}

// A fresh token for each activation prevents a late microphone callback from a
// previously focused call from reaching another one.
private final class Inputs: @unchecked Sendable {
    static let shared = Inputs()
    private let lock = NSLock()
    private var next: Int64 = 0
    private typealias Input = (stream: AsyncStream<[Float]>.Continuation, mute: AudioMuteState)
    private var streams: [Int64: Input] = [:]

    func add(_ stream: AsyncStream<[Float]>.Continuation, mute: AudioMuteState) -> Int64 {
        lock.withLock { next += 1; streams[next] = (stream, mute); return next }
    }

    func remove(_ id: Int64) { lock.withLock { streams.removeValue(forKey: id) }?.stream.finish() }

    func capture(_ id: Int64, samples: UnsafePointer<Float>) {
        guard let input = lock.withLock({ streams[id] }) else { return }
        // Capture-time mute also protects frames still queued when the user unmutes.
        input.stream.yield(input.mute.isMuted ? [Float](repeating: 0, count: 960) :
            Array(UnsafeBufferPointer(start: samples, count: 960)))
    }
}

@_cdecl("sk_capture")
func capture(_ token: Int64, _ samples: UnsafePointer<Float>) {
    Inputs.shared.capture(token, samples: samples)
}

@PhoneActor final class NativeCallAudio {
    var onAudioError: ((any Error) -> Void)?
    var endpoint: Int64 = 0
    private var token: Int64 = 0
    private var microphone: Task<Void, Never>?
    private var speaker: Task<Void, Never>?
    var running: Bool { token != 0 }

    func prepare() throws {}
    func setSpeaker(_ enabled: Bool) throws {
        throw SIPKitError.invalidState("Select the Android communication device in the host app")
    }

    func start(session: RTPAudioSession) throws {
        stop()
        let (frames, input) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(3))
        let current = Inputs.shared.add(input, mute: session.muteState)
        token = current
        microphone = Task { [weak self] in
            do {
                for await frame in frames {
                    try Task.checkCancellation()
                    try await session.send(samples: frame)
                }
            } catch {
                if !Task.isCancelled, self?.token == current { self?.onAudioError?(error) }
            }
        }
        speaker = Task { [weak self] in
            for await frame in await session.audioFrames() {
                guard !Task.isCancelled, self?.token == current else { return }
                guard frame.count == 960 else { continue }
                frame.withUnsafeBufferPointer { sk_play(current, $0.baseAddress) }
            }
        }
        emit(endpoint, ["event": "audio", "token": current])
    }

    func stop() {
        guard running else { return }
        Inputs.shared.remove(token)
        microphone?.cancel(); microphone = nil
        speaker?.cancel(); speaker = nil
        token = 0
        emit(endpoint, ["event": "audio", "token": 0])
    }
}
