import Foundation
import Testing
@testable import SIPKitAudio

@Suite struct AudioRestartSchedulerTests {
    private enum Failure: Error { case unavailable }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func retriesTransientFailuresThenStops() async throws {
        let scheduler = AudioRestartScheduler(delays: [.milliseconds(1), .milliseconds(1), .milliseconds(1)])
        let (completed, continuation) = AsyncStream<Int>.makeStream()
        var attempts = 0
        scheduler.schedule {
            attempts += 1
            if attempts < 3 { throw Failure.unavailable }
            continuation.yield(attempts)
            continuation.finish()
        }
        #expect(await completed.first(where: { @Sendable _ in true }) == 3)
        try await Task.sleep(for: .milliseconds(20))
        #expect(attempts == 3)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func stoppingTheCallCancelsThePendingRestart() async throws {
        let scheduler = AudioRestartScheduler(delays: [.milliseconds(30)])
        var attempts = 0
        scheduler.schedule { attempts += 1 }
        scheduler.cancel()
        try await Task.sleep(for: .milliseconds(80))
        #expect(attempts == 0)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func aNewRouteReplacesThePendingRestart() async throws {
        let scheduler = AudioRestartScheduler(delays: [.milliseconds(10)])
        let (completed, continuation) = AsyncStream<Bool>.makeStream()
        var oldAttempts = 0
        scheduler.schedule { oldAttempts += 1 }
        scheduler.schedule {
            continuation.yield(true)
            continuation.finish()
        }
        #expect(await completed.first(where: { @Sendable _ in true }) == true)
        #expect(oldAttempts == 0)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func permanentlyUnavailableAudioDoesNotRetryForever() async throws {
        let scheduler = AudioRestartScheduler(delays: [.milliseconds(1), .milliseconds(1), .milliseconds(1)])
        let (completed, continuation) = AsyncStream<Bool>.makeStream()
        var attempts = 0
        var notifications = 0
        scheduler.schedule(onExhausted: { error in
            notifications += 1
            continuation.yield(error is Failure)
            continuation.finish()
        }) {
            attempts += 1
            throw Failure.unavailable
        }
        #expect(await completed.first(where: { @Sendable _ in true }) == true)
        try await Task.sleep(for: .milliseconds(20))
        #expect(attempts == 3)
        #expect(notifications == 1)
    }
}
