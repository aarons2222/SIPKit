import Foundation
import SIPKit
#if !os(Android)
import AVFAudio
import SIPKitAudio
import SIPKitCallKit
#endif
import SIPKitMedia

public typealias SIPPhoneAccount = SIPAccount
public typealias SIPPhoneCodec = SIPKit.AudioCodec
public typealias SIPPhoneCall = SIPCall
public typealias SIPPhoneEvent = SIPEvent

/// A ready-to-integrate phone endpoint. Owns signalling and one media session per
/// call. The application owns its CXProvider, PushKit reports and account secrets.
#if os(Android)
@PhoneActor
#else
@MainActor
#endif
public final class SIPPhone {
    public let events: AsyncStream<SIPPhoneEvent>
    public private(set) var calls: [SIPPhoneCall] = []
    public private(set) var focusedCallID: UUID?
    public var onAudioError: ((any Error) -> Void)?
    private let client: SIPClient
    private let useInfoDTMF: Bool
    public var registrationCallID: String { get async { await client.registrationCallID } }
    public var lastRegistrationStatus: Int { get async { await client.lastRegistrationStatus } }
    private let continuation: AsyncStream<SIPPhoneEvent>.Continuation
    private var observer: Task<Void, Never>?
    private var media: [UUID: RTPAudioSession] = [:]
    private var ready: Set<UUID> = []
    private var mutedCalls: Set<UUID> = []
    private var recovery: Task<Void, Error>?
    private var recoveryID = UUID()
    private var answers: [UUID: Task<Void, Error>] = [:]
    private var keypad: [UUID: [(id: UUID, task: Task<Void, Error>)]] = [:]
    private var audioActive = false
    private var focusChanging = false
    private var pendingFocusRestore: (attempt: UUID, previous: UUID)?
    private var callSetupActive = false
    private var eventsClosed = false
    #if os(iOS)
    private let audio = CallKitAudioController()
    #else
    let audio = NativeCallAudio()
    private var macAudioSession: RTPAudioSession?
    #endif

    public init(account: SIPPhoneAccount, transportFactory: (@Sendable () -> any SIPTransport)? = nil) {
        useInfoDTMF = account.useInfoDTMF
        client = SIPClient(account: account, transportFactory: transportFactory)
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(256))
        audio.onAudioError = { [weak self] error in self?.onAudioError?(error) }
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
        try await register(forceRefresh: true)
    }
    private func register(forceRefresh: Bool) async throws {
        guard !eventsClosed else { throw SIPKitError.invalidState("The event stream closed; create a new endpoint") }
        try await client.register(forceRefresh: forceRefresh)
    }
    public func unregister() async throws { try await client.unregister() }

    /// Places a call and returns its stable handle. Ringing/answer/end arrive on events.
    @discardableResult public func call(_ destination: String, id: UUID = UUID()) async throws -> UUID {
        try await call(destination, id: id, initiallyMuted: false)
    }
    /// Apply mute before any media can be sent, including on a consultation call.
    @discardableResult public func call(_ destination: String, id: UUID = UUID(), initiallyMuted: Bool) async throws -> UUID {
        guard !callSetupActive, !focusChanging else { throw SIPKitError.invalidState("Another call operation is in progress") }
        try Task.checkCancellation()
        callSetupActive = true; defer { finishCallSetup() }
        guard media[id] == nil else { throw SIPKitError.invalidState("Call handle is already in use") }
        try await register(forceRefresh: false)
        try Task.checkCancellation()
        guard await client.calls.count < 2 else { throw SIPKitError.invalidState("Call limit reached") }
        let uri = try SIPURI(destination), previous = focusedCallID
        let heldPrevious = try await holdPrevious(except: id)
        do {
            try Task.checkCancellation()
            let session = try RTPAudioSession(ipv6: true, initiallyMuted: initiallyMuted)
            media[id] = session
            let offer = try await client.audioOffer(port: session.localPort)
            focusedCallID = id
            if heldPrevious, let previous { pendingFocusRestore = (id, previous) }
            _ = try await client.dial(uri, offer: offer, id: id)
            return id
        } catch {
            if pendingFocusRestore?.attempt == id { pendingFocusRestore = nil }
            if let session = media.removeValue(forKey: id) { await session.stop() }
            await restoreAfterSetupFailure(previous, held: heldPrevious)
            throw error
        }
    }
    public func ring(_ id: UUID) async throws { try await client.ring(id) }
    public func answer(_ id: UUID) async throws {
        if let answer = answers[id] { try await answer.value; return }
        guard let call = await client.calls.first(where: { $0.id == id }), !call.outgoing else {
            throw SIPKitError.invalidState("No incoming call for this handle")
        }
        if let answer = answers[id] { try await answer.value; return }
        if [.connecting, .active, .recovering].contains(call.phase) { return }
        let operation = Task { try await self.performAnswer(id) }
        answers[id] = operation; defer { answers[id] = nil }
        try await operation.value
    }
    private func performAnswer(_ id: UUID) async throws {
        guard !callSetupActive, !focusChanging else { throw SIPKitError.invalidState("Another call operation is in progress") }
        callSetupActive = true; defer { finishCallSetup() }
        let previous = focusedCallID, heldPrevious = try await holdPrevious(except: id)
        do {
            let session = try media[id] ?? RTPAudioSession(ipv6: true); media[id] = session
            let answer = try await client.audioAnswer(id, port: session.localPort)
            focusedCallID = id
            if heldPrevious, let previous { pendingFocusRestore = (id, previous) }
            try await client.answer(id, description: answer)
        } catch {
            if pendingFocusRestore?.attempt == id { pendingFocusRestore = nil }
            if let session = media.removeValue(forKey: id) { await session.stop() }
            await restoreAfterSetupFailure(previous, held: heldPrevious)
            throw error
        }
    }
    public func reject(_ id: UUID, status: Int = 486) async throws { try await client.reject(id, status: status) }
    public func hangUp(_ id: UUID) async throws {
        cancelKeypad(id); ready.remove(id); refreshAudio()
        try await client.hangUp(id)
    }
    public func setHeld(_ held: Bool, callID id: UUID) async throws {
        // CallKit may deliver an unhold directly, without a separate focus request.
        // Use the same two-dialog negotiation and rollback as an explicit swap.
        if !held, focusedCallID != id { try await focusCall(id); return }
        guard !focusChanging, !callSetupActive else { throw SIPKitError.invalidState("An audio focus change is in progress") }
        try await client.setHeld(held, callID: id)
        if pendingFocusRestore?.previous == id { pendingFocusRestore = nil }
        calls = await client.calls; refreshAudio()
    }
    public func setMuted(_ muted: Bool, callID id: UUID) async throws {
        guard let session = media[id] else { throw SIPKitError.invalidState("No media for this call") }
        if muted { mutedCalls.insert(id) } else { mutedCalls.remove(id) }
        session.muteState.setMuted(muted)
    }
    public func sendDTMF(_ digits: String, callID id: UUID) async throws {
        guard focusedCallID == id, let session = media[id], ready.contains(id),
              calls.contains(where: { $0.id == id && !$0.localHeld }) else {
            throw SIPKitError.invalidState("No active media for this call")
        }
        guard (keypad[id]?.count ?? 0) < 32 else { throw SIPKitError.invalidState("The call's keypad queue is full") }
        let token = UUID(), previous = keypad[id]?.last?.task
        let task = Task {
            _ = await previous?.result
            try Task.checkCancellation()
            if useInfoDTMF { try await client.sendInfoDTMF(digits, callID: id) }
            else { try await session.sendDTMFSequence(digits) }
        }
        keypad[id, default: []].append((token, task))
        defer {
            keypad[id]?.removeAll { $0.id == token }
            if keypad[id]?.isEmpty == true { keypad[id] = nil }
        }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    private func cancelKeypad(_ id: UUID) {
        for entry in keypad.removeValue(forKey: id) ?? [] { entry.task.cancel() }
    }
    /// Hold the old call, resume the selected call, and move audio after both succeed.
    public func focusCall(_ id: UUID) async throws {
        guard !focusChanging, !callSetupActive else { throw SIPKitError.invalidState("An audio focus change is in progress") }
        focusChanging = true; defer { focusChanging = false }
        guard await client.calls.contains(where: { $0.id == id && $0.phase == .active }) else {
            throw SIPKitError.invalidState("The selected call is not active")
        }
        let previous = focusedCallID, heldPrevious = try await holdPrevious(except: id)
        do {
            try await client.setHeld(false, callID: id)
            calls = await client.calls
            guard calls.contains(where: { $0.id == id && $0.phase == .active && !$0.localHeld }) else {
                throw SIPKitError.invalidState("The selected call ended during the focus change")
            }
            focusedCallID = id; pendingFocusRestore = nil; refreshAudio()
        } catch {
            if heldPrevious, let previous { try? await client.setHeld(false, callID: previous) }
            calls = await client.calls
            focusedCallID = calls.first(where: { $0.id == previous })?.id
            refreshAudio(); throw error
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
        recoveryID = UUID(); recovery?.cancel(); recovery = nil
        audioDidDeactivate(); focusedCallID = nil; pendingFocusRestore = nil
        for id in Array(keypad.keys) { cancelKeypad(id) }
        #if os(iOS)
        audio.reset()
        #else
        macAudioSession = nil
        #endif
        let sessions = Array(media.values); media.removeAll(); ready.removeAll(); mutedCalls.removeAll(); calls = []
        await client.disconnect()
        for session in sessions { await session.stop() }
    }
    public func packetCounts(for id: UUID) async -> (sent: UInt32, received: UInt32)? {
        await media[id]?.packetCounts
    }
    public func negotiatedCodec(for id: UUID) async -> SIPPhoneCodec? {
        await client.negotiatedCodec(for: id)
    }
    /// Invoke after the application's network monitor reports a usable new route.
    /// Confirmed dialogs keep their identifiers while TLS and RTP endpoints change.
    public func recoverConnection() async throws {
        guard !eventsClosed else { throw SIPKitError.invalidState("The event stream closed; create a new endpoint") }
        if let recovery { try await recovery.value; return }
        let id = UUID()
        recoveryID = id
        let task = Task { try await self.recoverCalls() }
        recovery = task
        defer { if recoveryID == id { recovery = nil } }
        try await task.value
    }

    private func recoverCalls() async throws {
        try Task.checkCancellation()
        // A route notification can race with a push-triggered INVITE on a usable flow.
        try await client.reconnect(preservingIncomingCalls: true)
        guard let connection = await client.localConnection else { throw SIPKitError.transport("No recovered TLS endpoint") }
        var firstError: Error?
        for call in await client.calls where call.phase == .recovering {
            try Task.checkCancellation()
            do { try await relocateMedia(for: call.id, address: connection.localAddress) }
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    private func relocateMedia(for id: UUID, address: String) async throws {
        guard var description = try await client.localDescription(id) else { return }
        try Task.checkCancellation()
        let previous = media[id]
        let muteState = previous?.muteState ?? AudioMuteState(muted: mutedCalls.contains(id))
        let replacement = try RTPAudioSession(ipv6: true, muteState: muteState)
        cancelKeypad(id)
        media[id] = replacement; ready.remove(id); refreshAudio()
        description.address = address; description.version &+= 1
        for index in description.media.indices where description.media[index].kind == "audio" && description.media[index].port != 0 {
            description.media[index].port = replacement.localPort
            description.media[index].connectionAddress = nil
            description.media[index].attributes.removeAll { $0.hasPrefix("rtcp:") }
            description.media[index].attributes.append("rtcp:\(replacement.localPort + 1)")
        }
        do { try await client.renegotiate(id, description: description); await previous?.stop() }
        catch {
            await replacement.stop(); await previous?.stop()
            if media[id] === replacement { media.removeValue(forKey: id); ready.remove(id) }
            refreshAudio(); throw error
        }
    }
    private func finishCallSetup() {
        callSetupActive = false
        restoreFocusIfIdle()
    }

    private func restoreFocusIfIdle() {
        guard !callSetupActive, focusedCallID == nil, let pending = pendingFocusRestore else { return }
        Task { [weak self] in
            guard let self, !self.callSetupActive, self.focusedCallID == nil,
                  self.pendingFocusRestore?.attempt == pending.attempt else { return }
            self.pendingFocusRestore = nil
            try? await self.focusCall(pending.previous)
        }
    }

    private func restoreAfterSetupFailure(_ previous: UUID?, held: Bool) async {
        if held, let previous { try? await client.setHeld(false, callID: previous) }
        calls = await client.calls
        focusedCallID = calls.first(where: { $0.id == previous })?.id
        refreshAudio()
    }

    private func holdPrevious(except id: UUID) async throws -> Bool {
        guard let previous = focusedCallID, previous != id,
              let call = await client.calls.first(where: { $0.id == previous }),
              call.phase != .ending, !call.localHeld else { return false }
        guard call.phase == .active else { throw SIPKitError.invalidState("The current call cannot be held yet") }
        try await client.setHeld(true, callID: previous); return true
    }
    private func consume(_ event: SIPEvent) async {
        switch event {
        case .callChanged(let call):
            calls = await client.calls
            if call.localHeld || [.recovering, .ending, .ended, .failed].contains(call.phase) { cancelKeypad(call.id) }
            if call.phase == .recovering { ready.remove(call.id) }
            if call.phase == .active, pendingFocusRestore?.attempt == call.id { pendingFocusRestore = nil }
            if [.ended, .failed].contains(call.phase) {
                mutedCalls.remove(call.id); ready.remove(call.id)
                let restore = pendingFocusRestore?.attempt == call.id && focusedCallID == call.id ? pendingFocusRestore?.previous : nil
                if pendingFocusRestore?.previous == call.id || (pendingFocusRestore?.attempt == call.id && restore == nil) {
                    pendingFocusRestore = nil
                }
                if focusedCallID == call.id { focusedCallID = nil }
                refreshAudio()
                if let session = media.removeValue(forKey: call.id) { await session.stop() }
                // An immediate failure can arrive before dial() or answer() returns.
                // Let the setup defer retry restoration once it releases the focus guard.
                if restore != nil { restoreFocusIfIdle() }
            } else {
                refreshAudio()
            }
        case .remoteMedia(let id, let description):
            guard let session = media[id] else { break }
            calls = await client.calls
            guard calls.contains(where: { $0.id == id && [.ringing, .connecting, .active].contains($0.phase) }) else { break }
            do {
                try await session.start(remote: AudioSDP.parameters(in: description))
                if media[id] === session { ready.insert(id); refreshAudio() }
            } catch {
                if media[id] === session { onAudioError?(error); try? await client.hangUp(id) }
            }
        default: break
        }
        if case .dropped = continuation.yield(event) { eventsClosed = true; await disconnect(); continuation.finish() }
    }
    private func refreshAudio() {
        #if os(Android)
        let audiblePhases: Set<SIPCallPhase> = [.active]
        #else
        let audiblePhases: Set<SIPCallPhase> = [.ringing, .connecting, .active]
        #endif
        let selected = focusedCallID.flatMap { id -> RTPAudioSession? in
            guard ready.contains(id), calls.contains(where: {
                $0.id == id && !$0.localHeld && audiblePhases.contains($0.phase)
            }) else { return nil }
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
        for entries in keypad.values { for entry in entries { entry.task.cancel() } }
        let client = client, sessions = Array(media.values)
        Task { for session in sessions { await session.stop() }; await client.disconnect() }
    }
}
