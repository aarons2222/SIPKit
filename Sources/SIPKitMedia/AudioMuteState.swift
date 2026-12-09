import Foundation

/// A synchronous mute setting shared by media sessions belonging to one call.
/// Keep the same instance when replacing a session during connection recovery.
public final class AudioMuteState: @unchecked Sendable {
    private let lock = NSLock()
    private var muted: Bool

    public init(muted: Bool = false) {
        self.muted = muted
    }

    public var isMuted: Bool { lock.withLock { muted } }

    /// Changes the setting immediately, including for any replacement session.
    public func setMuted(_ value: Bool) {
        lock.withLock { muted = value }
    }
}
