import Foundation

extension SIPClient {
    struct DialogState {
        var records: [UUID: Dialog] = [:]
        var hangupOperations: [UUID: Task<Void, Error>] = [:]
        var cancelledDials: [UUID: ContinuousClock.Instant] = [:]
    }

    struct SessionSchedule {
        let timer: SessionTimer
        let token: UUID
        let refresh: Task<Void, Never>?
        let expiry: Task<Void, Never>

        func cancel() {
            refresh?.cancel()
            expiry.cancel()
        }
    }
    struct Dialog {
        var call: SIPCall
        var invite: SIPMessage
        var localHeader: String
        var remoteHeader: String
        var target: SIPURI
        var routes: [SIPURI] = []
        var localCSeq: UInt32
        var remoteCSeq: UInt32 = 0
        var localSDP: SessionDescription?
        var remoteSDP: SessionDescription?
        var codec: AudioCodec?
        var cancelRequested = false
        var cancelSent = false
        var receivedProvisional = false
        var offerPending = false
        var awaitingACK: UInt32?
        var awaitingSDPAnswer = false
        var answerResponse: SIPMessage?
        var ringingDeadline: Task<Void, Never>?
        var answerTimer: Task<Void, Never>?
        var endedAt: ContinuousClock.Instant?
        var established = false
        var negotiationGeneration: UUID?
        var recoveryDeadline: Task<Void, Never>?
        var proposedSessionTimer: SessionTimer?
        var sessionSchedule: SessionSchedule?
        var peerAllowsUpdate = false
        var selectedInitialTag: String?
        var earlyAnswers: [String: SessionDescription] = [:]
    }

    /// Returns immediately; progress and terminal results arrive on events.
    public func dial(_ destination: SIPURI, offer: SessionDescription, id: UUID = UUID()) async throws -> UUID {
        try Task.checkCancellation()
        try requireUsableClient()
        guard !registrationContext.signedOut else { throw SIPKitError.invalidState("Register again before dialling") }
        guard connectionInfo != nil else { throw SIPKitError.invalidState("Connect before dialling") }
        prune()
        guard dialogs.cancelledDials[id] == nil else { throw CancellationError() }
        guard dialogs.records[id] == nil, calls.count < 2 else { throw SIPKitError.invalidState("Call limit reached or duplicate ID") }
        _ = try AudioSDP.parameters(in: offer, codecs: account.codecs)
        let sipID = Self.dialogID(for: id), tag = UUID().uuidString
        var request = try makeRequest("INVITE", uri: destination, callID: sipID, cseq: 1,
                                     from: "<\(account.identity)>;tag=\(tag)", to: "<\(destination)>", routes: serviceRoutes)
        request.body = try offer.encoded(); request["Content-Type"] = "application/sdp"
        request["Session-Expires"] = String(SessionTimer.preferred)
        request["Min-SE"] = String(SessionTimer.minimum)
        let call = SIPCall(id: id, dialogID: sipID, remoteURI: destination, outgoing: true, phase: .dialling)
        dialogs.records[id] = Dialog(call: call, invite: request, localHeader: request["From"]!, remoteHeader: request["To"]!,
                             target: destination, localCSeq: 1, localSDP: offer)
        emit(.callChanged(call))
        try requireEventStream()
        Task { await self.performOutgoing(id) }
        return id
    }
    public func ring(_ id: UUID) async throws {
        guard var record = dialogs.records[id], !record.call.outgoing, record.call.phase == .incoming else { return }
        record.call.phase = .ringing; dialogs.records[id] = record
        do {
            try await respond(to: record.invite, code: 180, reason: "Ringing", to: record.localHeader)
        } catch {
            if dialogs.records[id]?.call.phase == .ringing { dialogs.records[id]?.call.phase = .incoming }
            throw error
        }
        if let current = dialogs.records[id], current.call.phase == .ringing { emit(.callChanged(current.call)) }
    }
    public func incomingOffer(_ id: UUID) throws -> SessionDescription {
        guard let record = dialogs.records[id], record.endedAt == nil, !record.call.outgoing,
              let offer = record.remoteSDP else { throw SIPKitError.invalidState("No incoming offer") }
        return offer
    }
    public func answer(_ id: UUID, description: SessionDescription) async throws {
        if let record = dialogs.records[id], !record.call.outgoing, record.endedAt == nil,
           [.connecting, .active].contains(record.call.phase), record.localSDP != nil { return }
        guard var record = dialogs.records[id], !record.call.outgoing, [.incoming, .ringing].contains(record.call.phase) else {
            throw SIPKitError.invalidState("Call can no longer be answered")
        }
        let remote = record.remoteSDP
        let accepted = try remote.map { try AudioSDP.validateAnswer(description, to: $0, codecs: account.codecs) }
        if remote == nil { _ = try AudioSDP.parameters(in: description, codecs: account.codecs) }
        record.ringingDeadline?.cancel(); record.ringingDeadline = nil
        record.localSDP = description; record.call.phase = .connecting; record.awaitingACK = record.invite.cseq?.number
        record.awaitingSDPAnswer = remote == nil
        record.call.lastStatus = 200
        record.established = true
        dialogs.records[id] = record
        emit(.callChanged(record.call))
        let response: SIPMessage
        do {
            response = try await respond(to: record.invite, code: 200, reason: "OK", to: record.localHeader,
                                         description: description,
                                         headers: record.proposedSessionTimer?.responseHeaders(to: record.invite) ?? [])
        } catch {
            finish(id, reason: .failure(String(describing: error)))
            throw error
        }
        guard let current = dialogs.records[id], current.endedAt == nil, current.call.phase != .ending,
              current.remoteCSeq == record.remoteCSeq else { return }
        dialogs.records[id]?.answerResponse = response
        setSessionTimer(record.proposedSessionTimer, id: id)
        dialogs.records[id]?.proposedSessionTimer = nil
        if let remote, let accepted { publishMedia(remote, accepted: accepted, answeringLocally: true, id: id) }
        if current.awaitingACK != nil { scheduleAnswerRetransmission(id) }
    }
    public func reject(_ id: UUID, status: Int = 486) async throws {
        guard let record = dialogs.records[id], !record.call.outgoing, [.incoming, .ringing].contains(record.call.phase),
              (300...699).contains(status) else { throw SIPKitError.invalidState("Cannot reject this call") }
        dialogs.records[id]?.call.lastStatus = status
        finish(id, reason: .declined)
        try await respond(to: record.invite, code: status, reason: status == 486 ? "Busy Here" : "Decline", to: record.localHeader)
    }
    public func hangUp(_ id: UUID) async throws {
        if let operation = dialogs.hangupOperations[id] { try await operation.value; return }
        guard var record = dialogs.records[id] else {
            dialogs.cancelledDials[id] = .now; prune(); return
        }
        guard record.endedAt == nil else { return }
        if record.call.outgoing, !record.established {
            record.cancelRequested = true; record.call.phase = .ending; dialogs.records[id] = record
            emit(.callChanged(record.call))
            if record.receivedProvisional { Task { await self.cancelInvite(id) } }
            return
        }
        if !record.established, record.call.phase == .ending { return }
        let operation = Task { try await self.performHangup(id) }
        dialogs.hangupOperations[id] = operation
        defer { dialogs.hangupOperations.removeValue(forKey: id) }
        try await operation.value
    }
    private func performHangup(_ id: UUID) async throws {
        guard var record = dialogs.records[id], record.endedAt == nil else { return }
        if !record.call.outgoing, [.incoming, .ringing].contains(record.call.phase) { try await reject(id); return }
        record.call.phase = .ending; dialogs.records[id] = record; emit(.callChanged(record.call))
        finish(id, reason: .local)
        let (_, response) = try await requestInDialog("BYE", id: id, allowEnded: true)
        guard let status = response.status, (200...299).contains(status) || status == 481 else {
            throw Self.responseError(response)
        }
    }
    public func setHeld(_ held: Bool, callID id: UUID) async throws {
        guard let record = dialogs.records[id], record.call.phase == .active, let local = record.localSDP else {
            throw SIPKitError.invalidState("Call is not ready for a hold change")
        }
        // A pending hold has not yet changed localHeld. An opposite request must
        // not succeed as a no-op while the first change can still commit.
        guard !record.offerPending else { throw SIPKitError.invalidState("A media negotiation is in progress") }
        if record.call.localHeld == held { return }
        let offer = local.withDirection(held ? .sendonly : .sendrecv)
        try await negotiate(id, description: offer, held: held)
    }
    public func localDescription(_ id: UUID) throws -> SessionDescription? {
        guard let record = dialogs.records[id], record.endedAt == nil else { throw SIPKitError.invalidState("Dialog ended") }
        return record.localSDP
    }
    public func negotiatedCodec(for id: UUID) -> AudioCodec? {
        guard let record = dialogs.records[id], record.endedAt == nil else { return nil }
        return record.codec
    }
    func publishMedia(_ remote: SessionDescription, accepted: AudioMediaParameters,
                              answeringLocally: Bool = false, id: UUID) {
        dialogs.records[id]?.codec = accepted.codec
        if answeringLocally || dialogs.records[id]?.call.localHeld != true {
            let peerDirection = remote.media[accepted.mediaIndex].direction
                ?? remote.attributes.compactMap(MediaDirection.init(rawValue:)).last ?? .sendrecv
            let peerAddress = remote.media[accepted.mediaIndex].connectionAddress ?? remote.address
            dialogs.records[id]?.call.remoteHeld = [.sendonly, .inactive].contains(peerDirection) || ["0.0.0.0", "::"].contains(peerAddress)
        }
        let direction = answeringLocally ? accepted.direction.answerDirection : accepted.direction
        let media = AudioSDP.mediaDescription(remote, selecting: accepted, direction: direction)
        emit(.remoteMedia(callID: id, description: media))
    }
    public func renegotiate(_ id: UUID, description: SessionDescription) async throws {
        try await negotiate(id, description: description, held: nil)
    }
    private func negotiate(_ id: UUID, description: SessionDescription, held: Bool?) async throws {
        try Task.checkCancellation()
        // Reserve the offer before yielding, including while the negotiation task is queued.
        guard var record = dialogs.records[id], record.endedAt == nil, [.active, .recovering].contains(record.call.phase), !record.offerPending else {
            throw SIPKitError.invalidState("Dialog is not ready for negotiation")
        }
        _ = try AudioSDP.parameters(in: description, codecs: account.codecs)
        let token = UUID(), wasRecovering = record.call.phase == .recovering
        record.negotiationGeneration = token; record.offerPending = true; dialogs.records[id] = record
        // Once an offer is on the wire, finish its ACK even if the UI task is cancelled.
        let negotiation = Task {
            try await self.performNegotiation(id, description: description, held: held, token: token, wasRecovering: wasRecovering)
        }
        try await negotiation.value
    }
    private func performNegotiation(_ id: UUID, description: SessionDescription, held: Bool?,
                                    token: UUID, wasRecovering: Bool) async throws {
        guard dialogs.records[id]?.negotiationGeneration == token, dialogs.records[id]?.endedAt == nil else { throw CancellationError() }
        defer { if dialogs.records[id]?.negotiationGeneration == token { dialogs.records[id]?.offerPending = false; dialogs.records[id]?.negotiationGeneration = nil } }
        var accepted = false
        do {
            let (invite, response) = try await requestInDialog("INVITE", id: id, description: description)
            guard let status = response.status, (200...299).contains(status) else { throw Self.responseError(response) }
            accepted = true
            guard var current = dialogs.records[id] else { throw CancellationError() }
            if let contact = response["Contact"] {
                do {
                    current.target = try Self.addressURI(contact)
                    dialogs.records[id]?.target = current.target
                } catch {
                    // The peer committed its offer change. Acknowledge on the last usable
                    // route before tearing down a dialog we can no longer safely refresh.
                    try? await sendDialogACK(response, dialog: current, invite: invite)
                    throw error
                }
            }
            try await sendDialogACK(response, dialog: current, invite: invite)
            let remote = try Self.sdp(in: response)
            let media = try AudioSDP.validateAnswer(remote, to: description, codecs: account.codecs)
            let timer = try SessionTimer.confirmed(by: response)
            guard dialogs.records[id]?.endedAt == nil, dialogs.records[id]?.negotiationGeneration == token else { throw CancellationError() }
            dialogs.records[id]?.localSDP = description; dialogs.records[id]?.remoteSDP = remote
            if let held { dialogs.records[id]?.call.localHeld = held }
            dialogs.records[id]?.call.phase = .active; dialogs.records[id]?.call.lastStatus = 200
            dialogs.records[id]?.recoveryDeadline?.cancel(); dialogs.records[id]?.recoveryDeadline = nil
            setSessionTimer(timer, id: id)
            publishMedia(remote, accepted: media, id: id)
            if let call = dialogs.records[id]?.call { emit(.callChanged(call)) }
        } catch {
            let dialogLost: Bool
            switch error as? SIPKitError {
            case .timedOut, .sipResponse(408, _), .sipResponse(481, _): dialogLost = true
            default: dialogLost = false
            }
            if dialogs.records[id]?.endedAt == nil, dialogs.records[id]?.negotiationGeneration == token, wasRecovering || accepted || dialogLost {
                if case SIPKitError.sipResponse(let status, _) = error { dialogs.records[id]?.call.lastStatus = status }
                // A rejected recovery offer leaves the original dialog alive at the peer.
                failEstablishedDialog(id, reason: String(describing: error))
            }
            throw error
        }
    }

    private func performOutgoing(_ id: UUID) async {
        do {
            var credentials = DigestCredentials()
            for attempt in 0..<4 {
                guard let record = dialogs.records[id], record.endedAt == nil else { return }
                let request = record.invite
                let response = try await transact(request, callID: id)
                guard dialogs.records[id]?.endedAt == nil else { return }
                guard let status = response.status else { throw SIPKitError.invalidMessage("Missing response status") }
                dialogs.records[id]?.call.lastStatus = status
                if status >= 300 { try await sendFailureACK(request: request, response: response) }
                let challenging = status == 401 || status == 407
                let minimum = try SessionTimer.retryMinimum(in: response, request: request)
                if (challenging || minimum != nil), attempt < 3 {
                    guard var next = dialogs.records[id] else { return }
                    if next.cancelRequested { finish(id, reason: .cancelled); return }
                    next.localCSeq &+= 1
                    guard case .request(_, let requestURI) = request.startLine else { return }
                    var retry = try makeRequest("INVITE", uri: requestURI, callID: next.call.dialogID, cseq: next.localCSeq,
                                                from: next.localHeader, to: next.remoteHeader)
                    retry.body = request.body; retry["Content-Type"] = "application/sdp"
                    retry.headers += request.headers.filter {
                        ["route", "session-expires", "min-se"].contains(SIPHeader.canonical($0.name))
                    }
                    if challenging {
                        let proxy = status == 407
                        credentials.record(try Self.challenge(from: response, proxy: proxy), proxy: proxy)
                    }
                    try credentials.apply(to: &retry, account: account, method: "INVITE", uri: requestURI)
                    if let minimum { SessionTimer.applyMinimum(minimum, to: &retry) }
                    next.invite = retry
                    next.receivedProvisional = false; next.cancelSent = false
                    next.remoteSDP = nil; next.codec = nil; next.earlyAnswers.removeAll()
                    dialogs.records[id] = next; continue
                }
                guard (200...299).contains(status) else { throw Self.responseError(response) }
                guard let record = dialogs.records[id], let key = AnswerKey(response) else { throw SIPKitError.invalidMessage("Missing dialog tag") }
                var dialog = try answeredDialog(record, response: response)
                let early = dialog.earlyAnswers[key.remoteTag]
                dialog.earlyAnswers.removeAll()
                dialog.established = true; dialogs.records[id] = dialog
                try await sendDialogACK(response, dialog: dialog, invite: request)
                guard dialogs.records[id]?.endedAt == nil else { return }
                let remote: SessionDescription
                if response.body.isEmpty, let early { remote = early }
                else { remote = try Self.sdp(in: response) }
                guard let offered = dialog.localSDP else { throw SIPKitError.invalidState("Missing local offer") }
                let media = try AudioSDP.validateAnswer(remote, to: offered, codecs: account.codecs)
                let timer = try SessionTimer.confirmed(by: response)
                dialogs.records[id]?.remoteSDP = remote; dialogs.records[id]?.call.phase = .active
                if dialogs.records[id]?.cancelRequested == true { try await hangUp(id); return }
                setSessionTimer(timer, id: id)
                publishMedia(remote, accepted: media, id: id)
                if let call = dialogs.records[id]?.call { emit(.callChanged(call)) }; return
            }
        } catch {
            let cancelled = dialogs.records[id]?.cancelRequested == true
            guard dialogs.records[id]?.endedAt == nil else { return }
            let established = dialogs.records[id]?.established == true
            if !established, error as? SIPKitError == .timedOut, dialogs.records[id]?.receivedProvisional == true {
                dialogs.records[id]?.cancelRequested = true
                Task { await self.cancelInvite(id) }
            }
            if cancelled { finish(id, reason: .cancelled) }
            else { finish(id, reason: .failure(String(describing: error))) }
            if established { _ = try? await requestInDialog("BYE", id: id, allowEnded: true) }
        }
    }

    /// Send PBX feature codes one confirmed INFO transaction at a time.
    public func sendInfoDTMF(_ digits: String, callID id: UUID) async throws {
        guard (1...64).contains(digits.utf8.count), digits.allSatisfy({ "0123456789*#ABCD".contains($0) }) else {
            throw SIPKitError.invalidState("Invalid keypad sequence")
        }
        for digit in digits {
            try Task.checkCancellation()
            let (_, response) = try await authenticatedRequest("INFO", callID: id) {
                guard var record = dialogs.records[id], record.call.phase == .active, !record.call.localHeld else {
                    throw SIPKitError.invalidState("No active call for keypad")
                }
                record.localCSeq &+= 1
                dialogs.records[id] = record
                var request = try dialogRequest("INFO", record: record, cseq: record.localCSeq)
                request["Content-Type"] = "application/dtmf-relay"
                request.body = Data("Signal=\(digit)\r\nDuration=250\r\n".utf8)
                return request
            }
            guard let status = response.status, (200...299).contains(status) else { throw Self.responseError(response) }
        }
    }

    typealias Exchange = (request: SIPMessage, response: SIPMessage)

    private func requestInDialog(_ method: String, id: UUID, description: SessionDescription? = nil,
                                 allowEnded: Bool = false) async throws -> Exchange {
        try await authenticatedRequest(method, callID: id) {
            guard var record = dialogs.records[id], record.endedAt == nil || allowEnded else { throw SIPKitError.invalidState("Dialog ended") }
            record.localCSeq &+= 1; dialogs.records[id] = record
            var request = try dialogRequest(method, record: record, cseq: record.localCSeq)
            if SessionTimer.methods.contains(method), let timer = record.sessionSchedule?.timer {
                request["Session-Expires"] = timer.requestValue
                request["Min-SE"] = String(SessionTimer.minimum)
            }
            if let description { request.body = try description.encoded(); request["Content-Type"] = "application/sdp" }
            return request
        }
    }
    func authenticatedRequest(_ method: String, callID: UUID?, make: () throws -> SIPMessage) async throws -> Exchange {
        var credentials = DigestCredentials()
        var retryMinimum: UInt32?
        for attempt in 0..<4 {
            var request = try make()
            if case .request(_, let uri) = request.startLine {
                try credentials.apply(to: &request, account: account, method: method, uri: uri)
            }
            if let retryMinimum { SessionTimer.applyMinimum(retryMinimum, to: &request) }
            let response = try await transact(request, callID: callID)
            if method == "INVITE", let status = response.status, status >= 300 { try await sendFailureACK(request: request, response: response) }
            if response.status == 401 || response.status == 407 {
                let proxy = response.status == 407
                let challenge = try Self.challenge(from: response, proxy: proxy)
                guard case .request = request.startLine else { throw SIPKitError.invalidState("Missing request URI") }
                credentials.record(challenge, proxy: proxy)
                continue
            }
            if attempt < 3, let minimum = try SessionTimer.retryMinimum(in: response, request: request) {
                retryMinimum = minimum
                continue
            }
            return (request, response)
        }
        throw SIPKitError.authentication("In-dialog challenge limit exceeded")
    }
    private func dialogRequest(_ method: String, record: Dialog, cseq: UInt32) throws -> SIPMessage {
        try makeRequest(method, uri: record.target, callID: record.call.dialogID, cseq: cseq,
                        from: record.localHeader, to: record.remoteHeader, routes: record.routes)
    }
    func sendDialogACK(_ response: SIPMessage, dialog: Dialog, invite: SIPMessage) async throws {
        guard let key = AnswerKey(response), let sequence = response.cseq, let transport else { throw SIPKitError.invalidState("No ACK dialog") }
        var ack = try dialogRequest("ACK", record: dialog, cseq: sequence.number)
        // RFC 3261 §22.1 requires the exact credentials of this INVITE, including
        // proxy challenges. A re-INVITE may have different credentials from call setup.
        ack.headers += invite.headers.filter {
            let name = SIPHeader.canonical($0.name)
            return name == "authorization" || name == "proxy-authorization"
        }
        transactions.acknowledgements[key] = (.sent(ack), .now + .seconds(64))
        try await sendWithDeadline(ack, over: transport)
    }
    func sendFailureACK(request: SIPMessage, response: SIPMessage) async throws {
        guard case .request(_, let uri) = request.startLine, let sequence = request.cseq, let transport else { return }
        var ack = request; ack.startLine = .request(method: "ACK", uri: uri); ack.body = Data()
        ack["CSeq"] = "\(sequence.number) ACK"; ack["To"] = response["To"]; ack["Content-Type"] = nil
        try await sendWithDeadline(ack, over: transport)
    }
    func cancelInvite(_ id: UUID) async {
        guard var record = dialogs.records[id], record.cancelRequested, !record.cancelSent,
              !record.established, case .request(_, let uri) = record.invite.startLine else { return }
        record.cancelSent = true; dialogs.records[id] = record
        // The CANCEL response does not complete the INVITE. Bound the wait for its final
        // response even if the registrar acknowledges CANCEL but never sends the 487.
        if let key = Self.transactionKey(record.invite) {
            setDeadline(for: key, after: min(account.transactionTimeout, account.inviteRingingTimeout))
        }
        var request = record.invite; request.startLine = .request(method: "CANCEL", uri: uri)
        request["CSeq"] = "\(record.invite.cseq!.number) CANCEL"; request.body = Data(); request["Content-Type"] = nil
        _ = try? await transact(request)
    }

    func receiveInvite(_ message: SIPMessage) async throws {
        guard acceptsAccountRequests else { try await respond(to: message, code: 480, reason: "Temporarily Unavailable"); return }
        guard Self.parameter("tag", in: message["To"]!) == nil else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
        guard calls.count < 2 else { try await respond(to: message, code: 486, reason: "Busy Here"); return }
        guard !dialogs.records.values.contains(where: { $0.call.dialogID == message["Call-ID"] && $0.endedAt == nil }) else { try await respond(to: message, code: 482, reason: "Loop Detected"); return }
        guard let from = message["From"], Self.parameter("tag", in: from) != nil, let contact = message["Contact"],
              let sequence = message.cseq?.number else {
            throw SIPKitError.invalidMessage("A From tag and Contact are required")
        }
        var timeout = account.inviteRingingTimeout
        if let expires = message["Expires"], let seconds = UInt32(expires) {
            timeout = min(timeout, .seconds(seconds))
        }
        guard timeout > .zero else {
            try await respond(to: message, code: 487, reason: "Request Terminated")
            return
        }
        let offer = try message.body.isEmpty ? nil : Self.sdp(in: message)
        if let offer { _ = try AudioSDP.parameters(in: offer, codecs: account.codecs) }
        let timer = try SessionTimer.accepting(message)
        let id = UUID(), local = message["To"]! + ";tag=" + UUID().uuidString
        var call = SIPCall(id: id, dialogID: message["Call-ID"]!, remoteURI: try Self.addressURI(from), outgoing: false, phase: .incoming)
        call.remoteInvite = SIPRemoteInvite(message, sequence: sequence, observing: account.observedInviteHeaders)
        if let start = Self.addressStart(in: from) {
            let display = from[..<start].trimmingCharacters(in: .whitespaces)
            call.remoteDisplayName = display.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }
        let routes = try message.values(for: "Record-Route").flatMap(Self.headerList).map(Self.addressURI)
        dialogs.records[id] = Dialog(call: call, invite: message, localHeader: local, remoteHeader: from,
            target: try Self.addressURI(contact), routes: routes, localCSeq: UInt32.random(in: 1...1_000_000),
            remoteCSeq: sequence, remoteSDP: offer, proposedSessionTimer: timer,
            peerAllowsUpdate: SessionTimer.allowsUpdate(message))
        let deadline = ContinuousClock.now + timeout
        dialogs.records[id]?.ringingDeadline = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.expireIncomingInvite(id)
        }
        do { try await respond(to: message, code: 100, reason: "Trying") }
        catch { finish(id, reason: .failure(String(describing: error))); throw error }
        if let current = dialogs.records[id], current.call.phase == .incoming { emit(.callChanged(current.call)) }
    }
    private func expireIncomingInvite(_ id: UUID) async {
        guard let record = dialogs.records[id], !record.call.outgoing,
              [.incoming, .ringing].contains(record.call.phase) else { return }
        // Detach this timer before finish() cancels the other dialog tasks.
        dialogs.records[id]?.ringingDeadline = nil
        dialogs.records[id]?.call.lastStatus = 487
        finish(id, reason: .cancelled)
        _ = try? await respond(to: record.invite, code: 487, reason: "Request Terminated", to: record.localHeader)
    }

    func receiveAnswerACK(_ message: SIPMessage, id: UUID, sequence: UInt32) {
        guard var record = dialogs.records[id], record.endedAt == nil, record.awaitingACK == sequence else { return }
        record.answerTimer?.cancel(); record.answerTimer = nil; record.awaitingACK = nil
        record.answerResponse = nil; record.offerPending = false
        if record.call.phase != .ending { record.call.phase = .active }
        if record.awaitingSDPAnswer {
            do {
                guard let local = record.localSDP else { throw SIPKitError.invalidSDP("Missing local offer") }
                let remote = try Self.sdp(in: message)
                let media = try AudioSDP.validateAnswer(remote, to: local, codecs: account.codecs)
                record.remoteSDP = remote; record.awaitingSDPAnswer = false
                dialogs.records[id] = record
                publishMedia(remote, accepted: media, id: id)
            } catch {
                failEstablishedDialog(id, reason: "Invalid SDP answer in ACK")
                return
            }
        } else { dialogs.records[id] = record }
        if let call = dialogs.records[id]?.call { emit(.callChanged(call)) }
    }
    func receiveSessionRefresh(_ message: SIPMessage, id: UUID, isInvite: Bool) async throws {
        guard var record = dialogs.records[id], record.endedAt == nil, record.established,
              [.active, .connecting].contains(record.call.phase) else {
            try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return
        }
        guard !record.offerPending, record.awaitingACK == nil else {
            try await respond(to: message, code: 491, reason: "Request Pending"); return
        }
        guard let sequence = message.cseq?.number, sequence > record.remoteCSeq, let local = record.localSDP else {
            try await respond(to: message, code: 500, reason: "CSeq Out Of Order"); return
        }
        record.remoteCSeq = sequence
        dialogs.records[id] = record
        let timer = try SessionTimer.accepting(message)
        let remote = try message.body.isEmpty ? nil : Self.sdp(in: message)
        var description: SessionDescription? = isInvite ? local : nil
        var accepted: AudioMediaParameters?
        if let remote {
            let localParameters = try AudioSDP.parameters(in: local)
            var answer = try AudioSDP.answer(to: remote, address: localParameters.address, port: localParameters.port,
                                            sessionID: local.sessionID, version: local.version &+ 1, codecs: account.codecs)
            if record.call.localHeld { answer = answer.withDirection(.inactive) }
            accepted = try AudioSDP.validateAnswer(answer, to: remote, codecs: account.codecs)
            description = answer
            record.remoteSDP = remote
            record.localSDP = answer
        }
        record.awaitingACK = isInvite ? sequence : nil
        record.awaitingSDPAnswer = isInvite && remote == nil
        if isInvite {
            record.call.remoteInvite = SIPRemoteInvite(message, sequence: sequence, observing: account.observedInviteHeaders)
        }
        record.offerPending = true
        if message["Allow"] != nil { record.peerAllowsUpdate = SessionTimer.allowsUpdate(message) }
        if let contact = message["Contact"] { record.target = try Self.addressURI(contact) }
        dialogs.records[id] = record
        let response: SIPMessage
        do {
            response = try await respond(to: message, code: 200, reason: "OK", to: record.localHeader,
                                         description: description, headers: timer?.responseHeaders(to: message) ?? [])
        }
        catch { finish(id, reason: .failure(String(describing: error))); throw error }
        guard let current = dialogs.records[id], current.endedAt == nil, current.call.phase != .ending,
              current.remoteCSeq == record.remoteCSeq else { return }
        setSessionTimer(timer, id: id)
        if current.awaitingACK != nil {
            dialogs.records[id]?.answerResponse = response
            scheduleAnswerRetransmission(id)
        } else if !isInvite { dialogs.records[id]?.offerPending = false }
        if let remote, let accepted {
            publishMedia(remote, accepted: accepted, answeringLocally: true, id: id)
            if let call = dialogs.records[id]?.call { emit(.callChanged(call)) }
        }
    }

    private func scheduleAnswerRetransmission(_ id: UUID) {
        guard dialogs.records[id]?.endedAt == nil, let sequence = dialogs.records[id]?.awaitingACK else { return }
        dialogs.records[id]?.answerTimer?.cancel()
        let deadline = ContinuousClock.now + answerACKTimeout
        dialogs.records[id]?.answerTimer = Task { [weak self] in
            let clock = ContinuousClock()
            var interval = 0.5
            while clock.now < deadline {
                do { try await clock.sleep(until: min(clock.now.advanced(by: .seconds(interval)), deadline)) } catch { return }
                guard clock.now < deadline else { break }
                guard await self?.retransmitAnswer(id, sequence: sequence) == true else { return }
                interval = min(4, interval * 2)
            }
            await self?.expireAnswer(id, sequence: sequence)
        }
    }
    private func expireAnswer(_ id: UUID, sequence: UInt32) async {
        guard dialogs.records[id]?.endedAt == nil, dialogs.records[id]?.awaitingACK == sequence else { return }
        // This is the retransmission task. Leave it uncancelled so the BYE
        // transaction can run after finish() releases the local call.
        dialogs.records[id]?.answerTimer = nil
        finish(id, reason: .failure("ACK timeout"))
        _ = try? await requestInDialog("BYE", id: id, allowEnded: true)
    }
    private func retransmitAnswer(_ id: UUID, sequence: UInt32?) async -> Bool {
        guard let record = dialogs.records[id], record.endedAt == nil, record.awaitingACK == sequence, let response = record.answerResponse else { return false }
        guard let transport else { return false }
        try? await sendWithDeadline(response, over: transport)
        return dialogs.records[id]?.awaitingACK == sequence && dialogs.records[id]?.endedAt == nil
    }
    private func setSessionTimer(_ timer: SessionTimer?, id: UUID) {
        guard dialogs.records[id]?.endedAt == nil else { return }
        dialogs.records[id]?.sessionSchedule?.cancel()
        dialogs.records[id]?.sessionSchedule = nil
        guard let timer else { return }
        let token = UUID(), sleep = sessionTimerSleep
        let expiry = Task { [weak self] in
            do { try await sleep(.seconds(timer.expirySeconds)) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.expireSession(id, token: token)
        }
        let refresh: Task<Void, Never>? = timer.localRefreshes ? Task { [weak self] in
            var delay = Duration.seconds(Double(timer.interval) / 2)
            while !Task.isCancelled {
                do { try await sleep(delay) } catch { return }
                guard !Task.isCancelled, let self, let retry = await self.refreshSession(id, token: token) else { return }
                delay = retry
            }
        } : nil
        dialogs.records[id]?.sessionSchedule = SessionSchedule(timer: timer, token: token, refresh: refresh, expiry: expiry)
    }
    private func refreshSession(_ id: UUID, token: UUID) async -> Duration? {
        guard let record = dialogs.records[id], record.endedAt == nil, record.sessionSchedule?.token == token,
              let description = record.localSDP else { return nil }
        guard record.call.phase == .active, !record.offerPending, record.awaitingACK == nil else { return .seconds(1) }
        do {
            if record.peerAllowsUpdate {
                try await refreshWithUpdate(id, token: token)
            } else {
                try await negotiate(id, description: description, held: nil)
            }
        } catch SIPKitError.sipResponse(let status, _) where record.peerAllowsUpdate && (status == 405 || status == 501) {
            dialogs.records[id]?.peerAllowsUpdate = false
            return .zero
        } catch SIPKitError.sipResponse(491, _) {
            // RFC 3261 assigns different back-off windows to the two dialog participants.
            return record.call.outgoing ? .milliseconds(Int.random(in: 2100...4000)) : .milliseconds(Int.random(in: 0...2000))
        } catch {}
        return nil
    }
    private func refreshWithUpdate(_ id: UUID, token: UUID) async throws {
        let generation = connectionGeneration
        dialogs.records[id]?.offerPending = true
        defer {
            if dialogs.records[id]?.sessionSchedule?.token == token, connectionGeneration == generation {
                dialogs.records[id]?.offerPending = false
            }
        }
        let response: SIPMessage
        do {
            response = try await requestInDialog("UPDATE", id: id).response
        } catch SIPKitError.timedOut {
            expireSession(id, token: token)
            return
        }
        guard dialogs.records[id]?.sessionSchedule?.token == token, connectionGeneration == generation else { return }
        guard let status = response.status, (200...299).contains(status) else {
            if response.status == 408 || response.status == 481 { expireSession(id, token: token) }
            throw Self.responseError(response)
        }
        do {
            let timer = try SessionTimer.confirmed(by: response)
            if let contact = response["Contact"] { dialogs.records[id]?.target = try Self.addressURI(contact) }
            dialogs.records[id]?.offerPending = false
            if response["Allow"] != nil { dialogs.records[id]?.peerAllowsUpdate = SessionTimer.allowsUpdate(response) }
            setSessionTimer(timer, id: id)
        } catch {
            expireSession(id, token: token)
            throw error
        }
    }
    private func expireSession(_ id: UUID, token: UUID) {
        guard dialogs.records[id]?.sessionSchedule?.token == token else { return }
        failEstablishedDialog(id, reason: "SIP session refresh expired")
    }
    func failEstablishedDialog(_ id: UUID, reason: String) {
        guard let record = dialogs.records[id], record.endedAt == nil, record.established else { return }
        finish(id, reason: .failure(reason))
        // finish() cancels the dialog timers. Send BYE independently on the current flow only.
        guard connectionInfo != nil else { return }
        let generation = connectionGeneration
        Task {
            guard generation == connectionGeneration else { return }
            _ = try? await self.requestInDialog("BYE", id: id, allowEnded: true)
        }
    }
    func finish(_ id: UUID, reason: SIPCallEndReason) {
        guard var record = dialogs.records[id], record.endedAt == nil else { return }
        // A lost connection can leave a provisional response in the cache, or a failed
        // answer can leave none. A retry of that transaction must never ring a second time.
        if !record.call.outgoing, !record.established || (record.call.phase == .connecting && record.answerResponse == nil) {
            cacheTerminatedInvite(record)
        }
        record.ringingDeadline?.cancel(); record.ringingDeadline = nil
        record.answerTimer?.cancel(); record.answerTimer = nil; record.endedAt = .now
        record.recoveryDeadline?.cancel(); record.recoveryDeadline = nil
        record.sessionSchedule?.cancel(); record.sessionSchedule = nil
        if case .failure = reason, record.call.lastStatus < 300 { record.call.lastStatus = 503 }
        record.awaitingACK = nil; record.answerResponse = nil
        record.call.endReason = reason
        if case .failure = reason { record.call.phase = .failed } else { record.call.phase = .ended }
        dialogs.records[id] = record; emit(.callChanged(record.call))
        for key in transactions.pending.keys.filter({ transactions.pending[$0]?.callID == id }) {
            complete(key, result: .failure(CancellationError()))
        }
    }
    private func answeredDialog(_ original: Dialog, response: SIPMessage) throws -> Dialog {
        guard let to = response["To"], let contact = response["Contact"] else { throw SIPKitError.invalidMessage("Missing dialog target") }
        var record = original
        record.remoteHeader = to; record.target = try Self.addressURI(contact)
        record.peerAllowsUpdate = SessionTimer.allowsUpdate(response)
        record.routes = try response.values(for: "Record-Route").flatMap(Self.headerList).reversed().map(Self.addressURI)
        return record
    }
    /// Each answering branch creates its own dialog, even after local cancellation.
    func closeUnselectedAnswer(_ response: SIPMessage, original: Dialog) async throws {
        let fork = try answeredDialog(original, response: response)
        guard let sequence = response.cseq?.number else { return }
        let generation = connectionGeneration
        try? await sendDialogACK(response, dialog: fork, invite: original.invite)
        Task {
            var cseq = sequence
            _ = try? await authenticatedRequest("BYE", callID: nil) {
                guard connectionGeneration == generation else { throw CancellationError() }
                cseq &+= 1
                return try dialogRequest("BYE", record: fork, cseq: cseq)
            }
        }
    }
}
