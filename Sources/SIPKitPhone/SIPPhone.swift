import AVFAudio
import Foundation
import SIPKit
import SIPKitAudio
import SIPKitCallKit
import SIPKitMedia

public typealias SIPPhoneAccount = SIPAccount
public typealias SIPPhoneCodec = SIPKit.AudioCodec
public typealias SIPPhoneCall = SIPCall
public typealias SIPPhoneEvent = SIPEvent

/// A ready-to-integrate phone endpoint. Owns signalling and one media session per
/// call. The application owns its CXProvider, PushKit reports and account secrets.
@MainActor
public final class SIPPhone {
    public let events: AsyncStream<SIPPhoneEvent>
    public private(set) var calls: [SIPPhoneCall] = []
    public private(set) var focusedCallID: UUID?
    public var onAudioError: ((any Error) -> Void)?
    private let client: SIPClient
    private let continuation: AsyncStream<SIPPhoneEvent>.Continuation
    private var observer: Task<Void, Never>?
    private var media: [UUID: RTPAudioSession] = [:]
    private var ready: Set<UUID> = []
    private var answers: [UUID: Task<Void, Error>] = [:]
    private var audioActive = false
    private var focusChanging = false
    private var callSetupActive = false
    private var eventsClosed = false
    #if os(iOS)
    private let audio = CallKitAudioController()
    #else
    private let audio = NativeCallAudio()
    private var macAudioSession: RTPAudioSession?
    #endif

    public init(account: SIPPhoneAccount, transportFactory: (@Sendable () -> any SIPTransport)? = nil) {
        client = SIPClient(account: account, transportFactory: transportFactory)
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(256))
        observer = Task { [weak self, client] in
            for await event in client.events {
                guard !Task.isCancelled, let self else { return }
                await self.consume(event)
            }
            if !Task.isCancelled {
                self?.eventsClosed = true
                await self?.disconnect(); self?.continuation.finish()
            }
        }
    }
    public convenience init(username: String, password: String, domain: String, port: UInt16 = 5061,
                            codec: SIPPhoneCodec? = nil) throws {
        try self.init(account: SIPAccount(username: username, password: password, domain: domain, port: port, codec: codec))
    }
    public func register() async throws {
        guard !eventsClosed else { throw SIPKitError.invalidState("The event stream closed; create a new endpoint") }
        try await client.register()
    }
    public func unregister() async throws { try await client.unregister() }

    /// Places a call and returns its stable handle. Ringing/answer/end arrive on events.
    @discardableResult public func call(_ destination: String, id: UUID = UUID()) async throws -> UUID {
        guard !callSetupActive, !focusChanging else { throw SIPKitError.invalidState("Another call operation is in progress") }
        callSetupActive = true; defer { callSetupActive = false }
        guard media[id] == nil else { throw SIPKitError.invalidState("Call handle is already in use") }
        try await register()
        let uri = try SIPURI(destination), previous = focusedCallID
        let heldPrevious = try await holdPrevious(except: id)
        do {
            let session = try RTPAudioSession(ipv6: true); media[id] = session
            let offer = try await client.audioOffer(port: session.localPort)
            focusedCallID = id
            _ = try await client.dial(uri, offer: offer, id: id)
            return id
        } catch {
            if let session = media.removeValue(forKey: id) { await session.stop() }
            focusedCallID = previous
            if heldPrevious, let previous { try? await client.setHeld(false, callID: previous) }
            refreshAudio(); throw error
        }
    }
    public func ring(_ id: UUID) async throws { try await client.ring(id) }
    public func answer(_ id: UUID) async throws {
        if let answer = answers[id] { try await answer.value; return }
        guard let call = await client.calls.first(where: { $0.id == id }), !call.outgoing else {
            throw SIPKitError.invalidState("No incoming call for this handle")
        }
        if [.connecting, .active].contains(call.phase) { return }
        if let answer = answers[id] { try await answer.value; return }
        let operation = Task { try await self.performAnswer(id) }
        answers[id] = operation; defer { answers[id] = nil }
        try await operation.value
    }
    private func performAnswer(_ id: UUID) async throws {
        guard !callSetupActive, !focusChanging else { throw SIPKitError.invalidState("Another call operation is in progress") }
        callSetupActive = true; defer { callSetupActive = false }
        let previous = focusedCallID, heldPrevious = try await holdPrevious(except: id)
        do {
            let session = try media[id] ?? RTPAudioSession(ipv6: true); media[id] = session
            let answer = try await client.audioAnswer(id, port: session.localPort)
            focusedCallID = id
            try await client.answer(id, description: answer)
        } catch {
            focusedCallID = previous
            if heldPrevious, let previous { try? await client.setHeld(false, callID: previous) }
            if let session = media.removeValue(forKey: id) { await session.stop() }
            refreshAudio(); throw error
        }
    }
    public func reject(_ id: UUID, status: Int = 486) async throws { try await client.reject(id, status: status) }
    public func hangUp(_ id: UUID) async throws { try await client.hangUp(id) }
    public func setHeld(_ held: Bool, callID id: UUID) async throws {
        try await client.setHeld(held, callID: id)
        calls = await client.calls; refreshAudio()
    }
    public func setMuted(_ muted: Bool, callID id: UUID) async throws {
        guard let session = media[id] else { throw SIPKitError.invalidState("No media for this call") }
        await session.setMuted(muted)
    }
    public func sendDTMF(_ digits: String, callID id: UUID) async throws {
        guard let session = media[id] else { throw SIPKitError.invalidState("No media for this call") }
        try await session.sendDTMFSequence(digits)
    }
    /// Hold the old call, resume the selected call, and move audio after both succeed.
    public func focusCall(_ id: UUID) async throws {
        guard !focusChanging, !callSetupActive else { throw SIPKitError.invalidState("An audio focus change is in progress") }
        guard await client.calls.contains(where: { $0.id == id && $0.phase == .active }) else {
            throw SIPKitError.invalidState("The selected call is not active")
        }
        focusChanging = true; defer { focusChanging = false }
        let previous = focusedCallID, heldPrevious = try await holdPrevious(except: id)
        do {
            try await client.setHeld(false, callID: id)
            focusedCallID = id; calls = await client.calls; refreshAudio()
        } catch {
            if heldPrevious, let previous { try? await client.setHeld(false, callID: previous) }
            focusedCallID = previous; calls = await client.calls; refreshAudio(); throw error
        }
    }
    public func prepareAudio() throws { try audio.prepare() }
    /// Call only from the existing CXProviderDelegate.didActivate on iOS.
    public func audioDidActivate() throws {
        #if os(iOS)
        try audio.didActivate(AVAudioSession.sharedInstance())
        #endif
        audioActive = true; refreshAudio()
    }
    /// Always forward didDeactivate, including when a call survives an interruption.
    public func audioDidDeactivate() {
        audioActive = false
        #if os(iOS)
        audio.didDeactivate(AVAudioSession.sharedInstance())
        #else
        audio.stop()
        #endif
    }
    public func setSpeaker(_ enabled: Bool) throws { try audio.setSpeaker(enabled) }

    public func disconnect() async {
        audioDidDeactivate(); focusedCallID = nil
        await client.disconnect()
        let sessions = Array(media.values); media.removeAll(); ready.removeAll(); calls = []
        for session in sessions { await session.stop() }
    }
    public func negotiatedCodec(for id: UUID) async -> SIPPhoneCodec? {
        await client.negotiatedCodec(for: id)
    }
    /// Invoke after the application's network monitor reports a usable new route.
    /// Confirmed dialogs keep their identifiers while TLS and RTP endpoints change.
    public func recoverConnection() async throws {
        guard !eventsClosed else { throw SIPKitError.invalidState("The event stream closed; create a new endpoint") }
        try await client.reconnect()
        guard let connection = await client.localConnection else { throw SIPKitError.transport("No recovered TLS endpoint") }
        for call in await client.calls where call.phase == .recovering {
            guard var description = try await client.localDescription(call.id) else { continue }
            let replacement = try RTPAudioSession(ipv6: true), previous = media[call.id]
            media[call.id] = replacement; ready.remove(call.id); refreshAudio()
            description.address = connection.localAddress; description.version &+= 1
            for index in description.media.indices where description.media[index].kind == "audio" && description.media[index].port != 0 {
                description.media[index].port = replacement.localPort
                description.media[index].connectionAddress = nil
                description.media[index].attributes.removeAll { $0.hasPrefix("rtcp:") }
                description.media[index].attributes.append("rtcp:\(replacement.localPort + 1)")
            }
            do { try await client.renegotiate(call.id, description: description); await previous?.stop() }
            catch {
                await replacement.stop(); await previous?.stop()
                if media[call.id] === replacement { media.removeValue(forKey: call.id); ready.remove(call.id) }
                refreshAudio(); throw error
            }
        }
    }
    private func holdPrevious(except id: UUID) async throws -> Bool {
        guard let previous = focusedCallID, previous != id,
              let call = await client.calls.first(where: { $0.id == previous }), call.phase == .active, !call.localHeld else { return false }
        try await client.setHeld(true, callID: previous); return true
    }
    private func consume(_ event: SIPEvent) async {
        switch event {
        case .callChanged(let call):
            calls = await client.calls
            if [.ended, .failed].contains(call.phase) {
                ready.remove(call.id)
                if let session = media.removeValue(forKey: call.id) { await session.stop() }
                if focusedCallID == call.id { focusedCallID = nil }
            }
            refreshAudio()
        case .remoteMedia(let id, let description):
            guard let session = media[id] else { break }
            do {
                try await session.start(remote: AudioSDP.parameters(in: description))
                if media[id] === session { ready.insert(id); refreshAudio() }
            } catch { onAudioError?(error); try? await client.hangUp(id) }
        default: break
        }
        if case .dropped = continuation.yield(event) { eventsClosed = true; await disconnect(); continuation.finish() }
    }
    private func refreshAudio() {
        let selected = focusedCallID.flatMap { id -> RTPAudioSession? in
            guard ready.contains(id), !calls.contains(where: { $0.id == id && $0.localHeld }) else { return nil }
            return media[id]
        }
        do {
            #if os(iOS)
            try audio.focus(selected)
            #else
            if audioActive, let selected {
                if macAudioSession !== selected || !audio.running { try audio.start(session: selected); macAudioSession = selected }
            } else { audio.stop(); macAudioSession = nil }
            #endif
        } catch { onAudioError?(error) }
    }
    deinit {
        observer?.cancel(); continuation.finish()
        let client = client, sessions = Array(media.values)
        Task { for session in sessions { await session.stop() }; await client.disconnect() }
    }
}
