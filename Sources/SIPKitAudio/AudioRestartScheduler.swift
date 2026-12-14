import Foundation

// Coalesce route changes and bound retries while hardware is settling.
@MainActor
final class AudioRestartScheduler {
    private let delays: [Duration]
    private var task: Task<Void, Never>?
    private var generation = UUID()

    init(delays: [Duration] = [.milliseconds(250), .milliseconds(400), .milliseconds(800)]) {
        self.delays = delays
    }

    func schedule(onExhausted: @escaping @MainActor @Sendable (Error) -> Void = { _ in },
                  _ restart: @escaping @MainActor @Sendable () throws -> Void) {
        cancel()
        let expectedGeneration = generation
        let delays = self.delays
        task = Task { @MainActor [weak self] in
            for (index, delay) in delays.enumerated() {
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled, self?.generation == expectedGeneration else { return }
                do {
                    try restart()
                    self?.finish(expectedGeneration)
                    return
                } catch {
                    // A route can briefly have no usable input during a change.
                    if index == delays.count - 1, !Task.isCancelled, self?.generation == expectedGeneration {
                        self?.finish(expectedGeneration)
                        onExhausted(error)
                        return
                    }
                }
            }
            self?.finish(expectedGeneration)
        }
    }

    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
    }

    private func finish(_ expectedGeneration: UUID) {
        if generation == expectedGeneration { task = nil }
    }
}
