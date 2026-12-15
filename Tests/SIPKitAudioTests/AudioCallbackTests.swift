import AVFAudio
import Foundation
import Testing
@testable import SIPKitAudio
import SIPKitMedia

@Suite struct AudioCallbackTests {
    @Test(.timeLimit(.minutes(1))) @MainActor
    func changedHeadsetFormatStopsStaleConversionAndRequestsOneRestart() async throws {
        let original = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let headset = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let (changes, signal) = AsyncStream<Void>.makeStream()
        var restarts = 0
        let processor = try CaptureProcessor(input: original, output: original) {
            restarts += 1
            signal.finish()
        }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: headset, frameCapacity: 320))
        buffer.frameLength = 320
        let tap = TapInvocation(callback: CallAudioCallbacks.inputTap(processor: processor), buffer: buffer)
        await withCheckedContinuation { completion in
            DispatchQueue(label: "SIPKit.Tests.RouteChange").async {
                tap.run(); tap.run()
                completion.resume()
            }
        }
        for await _ in changes {}
        for await _ in processor.frames { Issue.record("Unexpected audio from the old converter") }
        #expect(restarts == 1)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func microphoneTapAcceptsTheAudioQueue() async throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                              channels: 1, interleaved: false))
        let processor = try CaptureProcessor(input: format, output: format)
        defer { processor.finish() }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
        buffer.frameLength = 960
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<960 { samples[index] = Float(sin(Double(index) * 0.05)) * 0.1 }
        let invocation = TapInvocation(callback: CallAudioCallbacks.inputTap(processor: processor), buffer: buffer)
        let output = Task { await processor.frames.first(where: { @Sendable _ in true }) }
        let wasMainThread = await withCheckedContinuation { continuation in
            DispatchQueue(label: "SIPKit.Tests.AudioTap").async {
                invocation.run()
                continuation.resume(returning: Thread.isMainThread)
            }
        }
        #expect(!wasMainThread)
        let frame = try #require(await output.value)
        #expect(frame.count == 960)
        #expect(frame.contains { abs($0) > 0.01 })
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func capturedAudioStaysMutedWhenUnmutedBeforeQueueDrains() async throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                               channels: 1, interleaved: false))
        let muteState = AudioMuteState(muted: true)
        let processor = try CaptureProcessor(input: format, output: format, muteState: muteState)
        defer { processor.finish() }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
        buffer.frameLength = 960
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<960 { samples[index] = 0.5 }
        processor.submit(buffer)
        muteState.setMuted(false)
        processor.submit(buffer)
        var frames = processor.frames.makeAsyncIterator()
        let muted = try #require(await frames.next())
        let resumed = try #require(await frames.next())
        #expect(muted.allSatisfy { abs($0) < 0.000_001 })
        #expect(resumed.contains { abs($0) > 0.01 })
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func playbackCompletionHopsFromAudioQueueToMainActor() async {
        let (completed, continuation) = AsyncStream<Bool>.makeStream()
        let invocation = PlaybackInvocation(callback: CallAudioCallbacks.playbackCompletion {
            MainActor.preconditionIsolated()
            continuation.yield(true)
            continuation.finish()
        })
        let wasMainThread = await withCheckedContinuation { continuation in
            DispatchQueue(label: "SIPKit.Tests.PlaybackCompletion").async {
                invocation.run()
                continuation.resume(returning: Thread.isMainThread)
            }
        }
        #expect(!wasMainThread)
        #expect(await completed.first(where: { @Sendable _ in true }) == true)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func configurationCallbackHopsToMainActor() async {
        let (completed, continuation) = AsyncStream<Bool>.makeStream()
        let callback = CallAudioCallbacks.configurationChange {
            MainActor.preconditionIsolated()
            continuation.yield(true)
            continuation.finish()
        }
        DispatchQueue(label: "SIPKit.Tests.AudioConfiguration").async {
            callback(Notification(name: .AVAudioEngineConfigurationChange))
        }
        #expect(await completed.first(where: { @Sendable _ in true }) == true)
    }
}

// AVFAudio's imported blocks and PCM buffers are not Sendable. These test-only
// owners transfer each invocation once to the same kind of queue used by AVFAudio.
private struct TapInvocation: @unchecked Sendable {
    let callback: AVAudioNodeTapBlock
    let buffer: AVAudioPCMBuffer
    func run() { callback(buffer, AVAudioTime(sampleTime: 0, atRate: 48_000)) }
}
private struct PlaybackInvocation: @unchecked Sendable {
    let callback: AVAudioPlayerNodeCompletionHandler
    func run() { callback(.dataPlayedBack) }
}
