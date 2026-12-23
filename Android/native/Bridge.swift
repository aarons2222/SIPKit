import Foundation
import SIPKit
import SIPKitPlatform

// Control messages use UTF-8 bytes, avoiding JNI modified UTF-8. Audio never goes through JSON.
func emit(_ id: Int64, _ message: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
    data.withUnsafeBytes { sk_event(id, $0.baseAddress, Int32($0.count)) }
}

private struct Settings: Decodable {
    let username, password, domain, host, userAgent: String
    let port: UInt16
    let udp, info, legacyContact, sendOnly: Bool
    let instance: UUID
    let codecs: [AudioCodec]
    let timeout: Int
}

private struct Command: Decodable {
    let op: String
    let settings: Settings?
    let call: UUID?
    let value: String?
    let enabled: Bool?
    let status: Int?
}

@PhoneActor private final class Endpoint {
    static var registry: [Int64: Endpoint] = [:]
    let phone: SIPPhone
    var observer: Task<Void, Never>?
    var meters: [UUID: Task<Void, Never>] = [:]

    private func observeMedia(_ call: SIPCall, endpoint: Int64) {
        if call.phase != .active || call.localHeld {
            meters.removeValue(forKey: call.id)?.cancel()
        } else if meters[call.id] == nil {
            meters[call.id] = Task { [phone] in
                while !Task.isCancelled {
                    if let packets = await phone.packetCounts(for: call.id), !Task.isCancelled {
                        emit(endpoint, ["event": "packets", "id": call.id.uuidString,
                                        "sent": packets.sent, "received": packets.received])
                    }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
    }
    func stop() {
        observer?.cancel()
        for meter in meters.values { meter.cancel() }
        meters.removeAll()
    }

    init(_ id: Int64, _ settings: Settings) throws {
        var account = try SIPAccount(username: settings.username, password: settings.password,
                                     domain: settings.domain, host: settings.host, port: settings.port)
        account.useInfoDTMF = settings.info
        account.userAgent = settings.userAgent
        account.registrationInstanceID = settings.instance
        account.registrationMode = settings.legacyContact ? .legacyTLSContact : .automatic
        account.tlsKeepAlivePolicy = settings.sendOnly ? .sendOnly : .requirePong
        account.codecs = settings.codecs
        account.transactionTimeout = .seconds(settings.timeout)
        let host = account.host, port = account.port, udp = settings.udp, policy = account.tlsKeepAlivePolicy
        phone = SIPPhone(account: account) {
            AndroidTransport(host: host, port: port, udp: udp, keepAlivePolicy: policy)
        }
        phone.audio.endpoint = id
        phone.onAudioError = { _ in emit(id, ["event": "audioError"]) }
        observer = Task { [weak self, phone] in
            for await event in phone.events {
                guard !Task.isCancelled else { return }
                switch event {
                case .registration(let registration):
                    let state: String
                    switch registration {
                    case .unregistered: state = "unregistered"
                    case .registering: state = "registering"
                    case .registered: state = "registered"
                    case .failed: state = "failed"
                    }
                    let status = await phone.lastRegistrationStatus
                    let reference = await phone.registrationCallID
                    emit(id, ["event": "registration", "state": state, "status": status, "callID": reference])
                case .callChanged(let call):
                    self?.observeMedia(call, endpoint: id)
                    let reason: String
                    switch call.endReason {
                    case nil: reason = ""
                    case .local: reason = "local"
                    case .remote: reason = "remote"
                    case .declined: reason = "declined"
                    case .answeredElsewhere: reason = "answeredElsewhere"
                    case .cancelled: reason = "cancelled"
                    case .failure: reason = "failure"
                    }
                    emit(id, ["event": "call", "id": call.id.uuidString, "dialogID": call.dialogID,
                              "remoteURI": call.remoteURI.rawValue, "displayName": call.remoteDisplayName,
                              "outgoing": call.outgoing, "phase": call.phase.rawValue,
                              "localHeld": call.localHeld, "remoteHeld": call.remoteHeld,
                              "status": call.lastStatus, "reason": reason])
                case .remoteMedia(let call, _):
                    let codec = await phone.negotiatedCodec(for: call)
                    emit(id, ["event": "media", "id": call.uuidString, "codec": codec?.rawValue ?? ""])
                case .disconnected: emit(id, ["event": "disconnected"])
                }
            }
            if !Task.isCancelled { emit(id, ["event": "disconnected"]) }
        }
    }

    static func perform(_ id: Int64, _ command: Command) async throws {
        let invalid = SIPKitError.invalidState("Invalid phone command")
        if command.op == "open" {
            guard registry[id] == nil, let settings = command.settings else { throw invalid }
            registry[id] = try Endpoint(id, settings)
            return
        }
        guard let endpoint = registry[id] else { throw invalid }
        let phone = endpoint.phone
        switch command.op {
        case "close":
            registry.removeValue(forKey: id)
            endpoint.stop()
            await phone.disconnect()
        case "register": try await phone.register()
        case "unregister": try await phone.unregister()
        case "disconnect": await phone.disconnect()
        case "recover": try await phone.recoverConnection()
        case "activate": try phone.audioDidActivate()
        case "deactivate": phone.audioDidDeactivate()
        default:
            guard let call = command.call else { throw invalid }
            switch command.op {
            case "call": try await phone.call(command.value ?? "", id: call, initiallyMuted: command.enabled ?? false)
            case "ring": try await phone.ring(call)
            case "answer": try await phone.answer(call)
            case "reject": try await phone.reject(call, status: command.status ?? 486)
            case "hangUp": try await phone.hangUp(call)
            case "hold": try await phone.setHeld(command.enabled ?? false, callID: call)
            case "mute": try await phone.setMuted(command.enabled ?? false, callID: call)
            case "focus": try await phone.focusCall(call)
            case "dtmf": try await phone.sendDTMF(command.value ?? "", callID: call)
            default: throw invalid
            }
        }
    }
}

@_cdecl("sk_command")
func submit(_ id: Int64, _ token: Int64, _ bytes: UnsafeRawPointer, _ count: Int32) {
    let data = Data(bytes: bytes, count: Int(count))
    Task { @PhoneActor in
        do {
            try await Endpoint.perform(id, JSONDecoder().decode(Command.self, from: data))
            emit(id, ["event": "result", "token": token])
        } catch {
            // Never copy server-provided text, SDP or credentials into an exception.
            var status = 0
            let category: String
            switch error {
            case SIPKitError.sipResponse(let code, _): category = "SIP response"; status = code
            case SIPKitError.authentication: category = "Authentication"
            case SIPKitError.timedOut: category = "Timeout"
            case SIPKitError.transport: category = "Transport"
            case SIPKitError.invalidURI: category = "Invalid URI"
            case SIPKitError.noCompatibleCodec, SIPKitError.invalidSDP: category = "Media negotiation"
            case SIPKitError.invalidState: category = "Invalid state"
            default: category = "Phone operation"
            }
            emit(id, ["event": "result", "token": token, "error": category, "status": status])
        }
    }
}
