#if os(iOS)
import AVFAudio
import Foundation
import SIPKitAudio
import SIPKitMedia

/// Connect this to the existing CXProviderDelegate. It never creates a second provider.
/// Reporting pushes, staging Answer actions and selecting accounts stay with the app.
@MainActor
public final class CallKitAudioController {
    private let audio = NativeCallAudio()
    private var focusedSession: RTPAudioSession?
    public private(set) var isActive = false
    public var onAudioError: ((Error) -> Void)? {
        get { audio.onAudioError }
        set { audio.onAudioError = newValue }
    }
    public init() {}
    public func prepare() throws { try audio.prepare() }
    public func didActivate(_ session: AVAudioSession) throws {
        isActive = true
        if let focusedSession, !audio.running { try audio.start(session: focusedSession) }
    }
    public func didDeactivate(_ session: AVAudioSession) {
        isActive = false; audio.stop()
    }
    /// The caller must complete SIP hold/unhold before changing the audio focus.
    public func focus(_ session: RTPAudioSession?) throws {
        if let focusedSession, let session, focusedSession === session, audio.running { return }
        focusedSession = session; audio.stop()
        if isActive, let session { try audio.start(session: session) }
    }
    public func refreshRoute() throws {
        guard isActive, let focusedSession else { return }
        try audio.start(session: focusedSession)
    }
    public func setSpeaker(_ enabled: Bool) throws { try audio.setSpeaker(enabled) }
    public func reset() { focusedSession = nil; isActive = false; audio.stop() }
}
#endif
