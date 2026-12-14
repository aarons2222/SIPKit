import Foundation
import SIPKit
import SIPKitMedia

@main
enum SIPKitProbe {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            switch arguments.first {
            case "self-test":
                let codec = try OpusVoiceCodec()
                let signal = (0..<960).map { Float(sin(Double($0) * 2 * .pi * 440 / 48_000) * 0.2) }
                let packet = try codec.encode(signal), decoded = try codec.decode(packet)
                guard decoded.count == 960 else { throw OpusError.invalidFrameSize(decoded.count) }
                print("SIPKit: \(OpusVoiceCodec.version), 48 kHz mono, 20 ms, \(packet.count) encoded bytes, \(decoded.count) decoded samples")
                for kind in [AudioCodec.pcmu, .pcma] {
                    let codec = try G711VoiceCodec(codec: kind)
                    let encoded = try codec.encode(signal), decoded = try codec.decode(encoded)
                    guard encoded.count == 160, decoded.count == 960 else { throw AudioCodecError.invalidFrameSize(decoded.count) }
                    print("SIPKit: \(kind.rtpName), 8 kHz RTP / 48 kHz PCM, 20 ms, \(encoded.count) encoded bytes, \(decoded.count) decoded samples")
                }
            case "bindings":
                var account = try configuredAccount(file: fileConfiguration())
                account.transactionTimeout = .seconds(8)
                let bindings = try await SIPClient.queryRegistrationBindings(for: account)
                print("Registrar returned \(bindings.count) SIP binding(s).")
                for (index, expiry) in bindings.enumerated() {
                    let lifetime = expiry.map { "\($0) seconds remaining" } ?? "expiry unavailable"
                    print("Binding \(index + 1): \(lifetime)")
                }
            case "register":
                let client = try SIPClient(account: configuredAccount(file: fileConfiguration()))
                do {
                    try await client.register()
                    print("TLS registration succeeded")
                    try await client.unregister()
                    print("Unregistered successfully")
                    await client.disconnect()
                } catch { await client.disconnect(); throw error }
            case "call":
                guard arguments.count >= 2 else { throw SIPKitError.invalidState("Supply an explicit SIP destination") }
                let seconds = arguments.count > 2 ? Int(arguments[2]) ?? 0 : 10
                guard (1...60).contains(seconds) else { throw SIPKitError.invalidState("Call duration must be 1...60 seconds") }
                try await call(destination: SIPURI(arguments[1]), seconds: seconds)
            default:
                print("Usage: sipkit-probe self-test | bindings | register | call sip:destination@domain [seconds]")
                print("bindings reads the account's current registrar bindings without changing them.")
                print("PBX commands read a local JSON file via SIPKIT_CONFIG, or SIPKIT_USER/PASSWORD/DOMAIN and optional SIPKIT_HOST/PORT/MEDIA_ADDRESS.")
                print("call sends a quiet 440 Hz test tone; it does not access the microphone.")
            }
        } catch {
            FileHandle.standardError.write(Data("SIPKit probe failed: \(error)\n".utf8))
            exit(1)
        }
    }
    private static func configuredAccount(file: ProbeConfiguration?) throws -> SIPAccount {
        if let file {
            var account = try SIPAccount(username: file.username, password: file.password, domain: file.domain,
                                         host: file.host, port: file.port ?? 5061, codec: file.codec)
            if let codecs = file.codecs {
                guard file.codec == nil, !codecs.isEmpty, Set(codecs).count == codecs.count else {
                    throw SIPKitError.invalidState("Use either codec or a nonempty unique codecs preference list")
                }
                account.codecs = codecs
            }
            return account
        }
        let environment = ProcessInfo.processInfo.environment
        guard let user = environment["SIPKIT_USER"], let password = environment["SIPKIT_PASSWORD"],
              let domain = environment["SIPKIT_DOMAIN"], !password.isEmpty else {
            throw SIPKitError.invalidState("Set SIPKIT_USER, SIPKIT_PASSWORD and SIPKIT_DOMAIN locally; do not put credentials in command arguments")
        }
        let port: UInt16
        if let text = environment["SIPKIT_PORT"] {
            guard let value = UInt16(text), value > 0 else { throw SIPKitError.invalidState("SIPKIT_PORT must be 1...65535") }
            port = value
        } else { port = 5061 }
        let codec: AudioCodec?
        if let name = environment["SIPKIT_CODEC"] {
            guard let parsed = AudioCodec(rawValue: name.lowercased()) else { throw SIPKitError.invalidState("SIPKIT_CODEC must be opus, pcmu or pcma") }
            codec = parsed
        } else { codec = nil }
        return try SIPAccount(username: user, password: password, domain: domain, host: environment["SIPKIT_HOST"], port: port, codec: codec)
    }
    private static func call(destination: SIPURI, seconds: Int) async throws {
        let file = try fileConfiguration()
        let client = try SIPClient(account: configuredAccount(file: file))
        let mediaAddress = file?.mediaAddress ?? ProcessInfo.processInfo.environment["SIPKIT_MEDIA_ADDRESS"]
        let media = try RTPAudioSession(ipv6: true)
        var sender: Task<Void, Error>?
        var timer: Task<Void, Error>?
        var callFailure: SIPKitError?
        do {
            try await client.register()
            guard let info = await client.localConnection else { throw SIPKitError.invalidState("No TLS address") }
            let address = mediaAddress ?? info.localAddress
            let offer = try await client.audioOffer(port: media.localPort, address: address)
            let id = try await client.dial(destination, offer: offer)
            eventLoop: for await event in client.events {
                switch event {
                case .remoteMedia(let callID, let description) where callID == id:
                    try await media.start(remote: AudioSDP.parameters(in: description))
                    if sender == nil { sender = Task {
                        var offset: Double = 0
                        while !Task.isCancelled {
                            let samples = (0..<960).map { Float(sin((offset + Double($0)) * 2 * .pi * 440 / 48_000) * 0.1) }
                            do { try await media.send(samples: samples) }
                            catch {
                                guard !Task.isCancelled else { return }
                                try? await client.hangUp(id)
                                throw error
                            }
                            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                            offset += 960
                        }
                    } }
                case .callChanged(let call) where call.id == id:
                    print("Call \(call.phase.rawValue)")
                    if call.phase == .active, timer == nil {
                        timer = Task {
                            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                            try await client.hangUp(id)
                        }
                    }
                    if [.ended, .failed].contains(call.phase) {
                        if call.phase == .failed || timer == nil {
                            callFailure = .invalidState("Test call ended with SIP status \(call.lastStatus) and reason \(String(describing: call.endReason))")
                        }
                        break eventLoop
                    }
                case .disconnected(let reason):
                    throw SIPKitError.transport(reason)
                default: break
                }
            }
            // A local terminal event precedes the BYE response. Keep TLS open until
            // the transaction completes and propagate sender or hang-up failures.
            timer?.cancel(); sender?.cancel()
            let hangupResult = await timer?.result
            let sendResult = await sender?.result
            await media.stop()
            try await client.unregister(); await client.disconnect()
            try sendResult?.get()
            try hangupResult?.get()
            if let callFailure { throw callFailure }
        } catch { timer?.cancel(); sender?.cancel(); await media.stop(); await client.disconnect(); throw error }
    }
    private struct ProbeConfiguration: Decodable {
        let username: String
        let password: String
        let domain: String
        let port: UInt16?
        let host: String?
        let mediaAddress: String?
        let codec: AudioCodec?
        let codecs: [AudioCodec]?
    }
    private static func fileConfiguration() throws -> ProbeConfiguration? {
        guard let path = ProcessInfo.processInfo.environment["SIPKIT_CONFIG"] else { return nil }
        do { return try JSONDecoder().decode(ProbeConfiguration.self, from: Data(contentsOf: URL(fileURLWithPath: path))) }
        catch { throw SIPKitError.invalidState("Cannot read or decode the supplied local PBX configuration") }
    }
}
