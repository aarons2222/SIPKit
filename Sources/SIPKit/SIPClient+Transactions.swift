import Foundation

extension SIPClient {
    struct TransactionState {
        var pending: [String: Transaction] = [:]
        var pendingWrites: [UUID: PendingWrite] = [:]
        var failedInvites: [String: (request: SIPMessage, generation: UUID, expires: ContinuousClock.Instant)] = [:]
        var serverCache: [String: CachedResponse] = [:]
        var acknowledgements: [AnswerKey: (ack: InviteACK, expires: ContinuousClock.Instant)] = [:]
    }

    struct AnswerKey: Hashable {
        let transaction: String
        let localTag: String
        let remoteTag: String
        init?(_ message: SIPMessage) {
            guard let transaction = SIPClient.transactionKey(message),
                  let localTag = SIPClient.parameter("tag", in: message["From"] ?? ""),
                  let remoteTag = SIPClient.parameter("tag", in: message["To"] ?? "") else { return nil }
            self.transaction = transaction; self.localTag = localTag; self.remoteTag = remoteTag
        }
    }
    enum InviteACK {
        case sent(SIPMessage)
        case awaitingLateAnswer(call: UUID, target: SIPURI, invite: SIPMessage)
    }

    struct Transaction {
        let request: SIPMessage
        let continuation: CheckedContinuation<SIPMessage, Error>
        var deadline: Task<Void, Never>?
        var retransmit: Task<Void, Never>?
        var provisional = false
        var deadlineID = UUID()
        let callID: UUID?
    }
    struct CachedResponse { let message: SIPMessage; let expires: ContinuousClock.Instant }
    struct PendingWrite {
        let continuation: CheckedContinuation<Void, Error>
        let deadline: Task<Void, Never>
        let generation: UUID
    }

    func sendWithDeadline(_ message: SIPMessage, over transport: any SIPTransport) async throws {
        let id = UUID(), generation = connectionGeneration
        let timeout = min(account.transactionTimeout, .seconds(5))
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                let deadline = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.expireWrite(id)
                }
                transactions.pendingWrites[id] = PendingWrite(continuation: continuation, deadline: deadline, generation: generation)
                Task { [weak self] in
                    do {
                        try await transport.send(message)
                        await self?.completeWrite(id, result: .success(()))
                    } catch {
                        await self?.completeWrite(id, result: .failure(error))
                    }
                }
            }
        } onCancel: { [weak self] in
            Task { await self?.completeWrite(id, result: .failure(CancellationError())) }
        }
    }
    private func completeWrite(_ id: UUID, result: Result<Void, Error>) {
        guard let write = transactions.pendingWrites.removeValue(forKey: id) else { return }
        write.deadline.cancel()
        write.continuation.resume(with: result)
    }
    private func expireWrite(_ id: UUID) async {
        guard let write = transactions.pendingWrites[id] else { return }
        completeWrite(id, result: .failure(SIPKitError.timedOut))
        await connectionLost("SIP write timed out", generation: write.generation)
    }
    func failWrites(_ error: Error) {
        for id in Array(transactions.pendingWrites.keys) {
            completeWrite(id, result: .failure(error))
        }
    }

    func transact(_ request: SIPMessage, callID: UUID? = nil) async throws -> SIPMessage {
        guard let key = Self.transactionKey(request), transport != nil else { throw SIPKitError.invalidState("Missing transaction or transport") }
        let timeout = account.transactionTimeout, generation = connectionGeneration
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                transactions.pending[key] = Transaction(request: request, continuation: continuation, callID: callID)
                setDeadline(for: key, after: timeout)
                Task { [weak self] in await self?.writeTransaction(key, generation: generation) }
            }
        } onCancel: { [weak self] in Task { await self?.complete(key, result: .failure(CancellationError())) } }
    }
    func setDeadline(for key: String, after delay: Duration) {
        guard var transaction = transactions.pending[key] else { return }
        transaction.deadline?.cancel()
        let token = UUID()
        transaction.deadlineID = token
        transaction.deadline = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.expireTransaction(key, token: token)
        }
        transactions.pending[key] = transaction
    }

    private func expireTransaction(_ key: String, token: UUID) {
        // A cancelled timer may already be waiting to enter this actor.
        guard transactions.pending[key]?.deadlineID == token else { return }
        complete(key, result: .failure(SIPKitError.timedOut))
    }

    func complete(_ key: String, result: Result<SIPMessage, Error>) {
        guard let transaction = transactions.pending.removeValue(forKey: key) else { return }
        // Keep the transaction branch for repeated non-2xx finals and late 487s after timeout.
        if transport != nil, transaction.request.method == "INVITE",
           !(200...299).contains((try? result.get().status) ?? 0) {
            var request = transaction.request
            request.body = Data()
            transactions.failedInvites[key] = (request, connectionGeneration, .now + .seconds(64))
        }
        if case .failure = result, transaction.request.method == "INVITE", let id = transaction.callID,
           let answer = AnswerKey(transaction.request), let dialog = dialogs.records[id] {
            var invite = transaction.request
            invite.body = Data()
            transactions.acknowledgements[answer] = (.awaitingLateAnswer(call: id, target: dialog.target, invite: invite), .now + .seconds(64))
        }
        transaction.retransmit?.cancel()
        transaction.deadline?.cancel(); transaction.continuation.resume(with: result)
    }
    private func writeTransaction(_ key: String, generation: UUID) async {
        guard connectionGeneration == generation, let request = transactions.pending[key]?.request, let transport else { return }
        do { try await sendWithDeadline(request, over: transport) }
        catch { complete(key, result: .failure(error)); return }
        guard connectionInfo?.isDatagram == true, transactions.pending[key] != nil else { return }
        // RFC 3261 timers A and E. The existing transaction deadline bounds both.
        transactions.pending[key]?.retransmit = Task { [weak self] in
            var delay = 500
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let next = await self?.retryDatagram(key, generation: generation, delay: delay) else { return }
                delay = next
            }
        }
    }
    private func retryDatagram(_ key: String, generation: UUID, delay: Int) async -> Int? {
        guard !Task.isCancelled, generation == connectionGeneration, let transport,
              let current = transactions.pending[key] else { return nil }
        let invite = current.request.method == "INVITE"
        if invite && current.provisional { return nil }
        do { try await sendWithDeadline(current.request, over: transport) }
        catch { complete(key, result: .failure(error)); return nil }
        return invite ? min(32_000, delay * 2) : (current.provisional ? 4_000 : min(4_000, delay * 2))
    }
    func failTransactions(_ error: Error) {
        for key in Array(transactions.pending.keys) { complete(key, result: .failure(error)) }
    }
    func receive(_ message: SIPMessage, generation: UUID) async {
        guard generation == connectionGeneration else { return }
        prune()
        if let status = message.status {
            guard let key = Self.transactionKey(message) else { return }
            if let transaction = transactions.pending[key] {
                let localTag = Self.parameter("tag", in: transaction.request["From"] ?? "")
                guard Self.parameter("tag", in: message["From"] ?? "") == localTag else { return }
                if let remoteTag = Self.parameter("tag", in: transaction.request["To"] ?? ""),
                   Self.parameter("tag", in: message["To"] ?? "") != remoteTag { return }
                if status < 200 {
                    transactions.pending[key]?.provisional = true
                    if let id = transaction.callID, transaction.request.method == "INVITE" {
                        if dialogs.records[id]?.receivedProvisional == false, dialogs.records[id]?.established == false {
                            setDeadline(for: key, after: account.inviteRingingTimeout)
                        }
                        dialogs.records[id]?.call.lastStatus = status
                        dialogs.records[id]?.receivedProvisional = true
                        if status >= 180, dialogs.records[id]?.cancelRequested != true, dialogs.records[id]?.established == false {
                            dialogs.records[id]?.call.phase = .ringing
                            if let call = dialogs.records[id]?.call { emit(.callChanged(call)) }
                            if let tag = Self.parameter("tag", in: message["To"] ?? ""), !message.body.isEmpty,
                               Self.hasSDPContentType(message),
                               let local = dialogs.records[id]?.localSDP,
                               let early = try? SessionDescription(data: message.body),
                               let media = try? AudioSDP.validateAnswer(early, to: local, codecs: account.codecs) {
                                if let answers = dialogs.records[id]?.earlyAnswers, answers[tag] != nil || answers.count < 16 {
                                    dialogs.records[id]?.earlyAnswers[tag] = early
                                }
                                publishMedia(early, accepted: media, id: id)
                            }
                        }
                        if dialogs.records[id]?.cancelRequested == true { Task { await self.cancelInvite(id) } }
                    }
                } else {
                    if status < 300, let id = transaction.callID, transaction.request.method == "INVITE",
                       dialogs.records[id]?.established == false {
                        dialogs.records[id]?.selectedInitialTag = Self.parameter("tag", in: message["To"] ?? "")
                    }
                    complete(key, result: .success(message))
                }
            } else if status >= 300, let saved = transactions.failedInvites[key],
                      saved.generation == generation,
                      Self.parameter("tag", in: message["From"] ?? "") == Self.parameter("tag", in: saved.request["From"] ?? "") {
                if let expected = Self.parameter("tag", in: saved.request["To"] ?? ""),
                   Self.parameter("tag", in: message["To"] ?? "") != expected { return }
                try? await sendFailureACK(request: saved.request, response: message)
            } else if (200...299).contains(status), message.cseq?.method == "INVITE", let answer = AnswerKey(message) {
                if let saved = transactions.acknowledgements[answer], let transport {
                    switch saved.ack {
                    case .sent(let ack):
                        try? await sendWithDeadline(ack, over: transport)
                    case .awaitingLateAnswer(let id, let priorTarget, let invite):
                        if var dialog = dialogs.records[id] {
                            dialog.target = message["Contact"].flatMap { try? Self.addressURI($0) } ?? priorTarget
                            try? await sendDialogACK(message, dialog: dialog, invite: invite)
                        }
                    }
                } else if let dialog = dialogs.records.values.first(where: {
                    $0.call.outgoing && $0.call.dialogID == message["Call-ID"] && Self.transactionKey($0.invite) == key &&
                    Self.parameter("tag", in: $0.localHeader) == answer.localTag
                }), dialog.endedAt != nil || dialog.selectedInitialTag != answer.remoteTag {
                    try? await closeUnselectedAnswer(message, original: dialog)
                }
            }
            return
        }
        guard let method = message.method, let sequence = message.cseq, sequence.method == method,
              message.values(for: "From").count == 1, message.values(for: "To").count == 1,
              message.values(for: "Call-ID").count == 1, let sipID = message["Call-ID"], !sipID.isEmpty,
              Self.transactionKey(message) != nil else { return }
        if method != "ACK", let key = Self.transactionKey(message), let cached = transactions.serverCache[key] {
            if let transport { try? await sendWithDeadline(cached.message, over: transport) }
            return
        }
        let matched = dialogs.records.first { _, value in
            value.call.dialogID == sipID && Self.parameter("tag", in: message["To"]!) == Self.parameter("tag", in: value.localHeader)
                && Self.parameter("tag", in: message["From"]!) == Self.parameter("tag", in: value.remoteHeader)
        }?.key
        do {
            if method != "ACK", method != "CANCEL" {
                let required = message.values(for: "Require").flatMap(Self.headerList).filter {
                    let tag = $0.lowercased()
                    return !tag.isEmpty && !(tag == "outbound" && registrationContext.outboundNegotiated)
                        && !(tag == "timer" && SessionTimer.methods.contains(method))
                }
                if !required.isEmpty {
                    try await respond(to: message, code: 420, reason: "Bad Extension", unsupported: required)
                    return
                }
            }
            switch method {
            case "OPTIONS": try await respond(to: message, code: 200, reason: "OK")
            case "NOTIFY": try await receiveMessageWaiting(message)
            case "INVITE":
                if let matched { try await receiveSessionRefresh(message, id: matched, isInvite: true) }
                else { try await receiveInvite(message) }
            case "UPDATE":
                guard let matched else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
                try await receiveSessionRefresh(message, id: matched, isInvite: false)
            case "ACK":
                if let id = matched { receiveAnswerACK(message, id: id, sequence: sequence.number) }
            case "CANCEL":
                let original = dialogs.records.first { _, value in
                    value.call.dialogID == sipID && value.invite.cseq?.number == sequence.number
                        && Self.topViaBranch(value.invite) == Self.topViaBranch(message)
                }
                guard let (id, record) = original, !record.call.outgoing else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
                let elsewhere = message.values(for: "Reason").flatMap(Self.headerList).contains { reason in
                    let protocolName = reason.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces)
                    return protocolName.lowercased() == "sip" && Self.parameter("cause", in: reason) == "200"
                }
                await acknowledgeTermination(message, id: id, record: record, reason: elsewhere ? .answeredElsewhere : .cancelled)
            case "BYE":
                guard let id = matched, var record = dialogs.records[id], record.endedAt == nil else { try await respond(to: message, code: 481, reason: "Call Does Not Exist"); return }
                guard sequence.number > record.remoteCSeq else { try await respond(to: message, code: 500, reason: "CSeq Out Of Order"); return }
                record.remoteCSeq = sequence.number; dialogs.records[id] = record
                await acknowledgeTermination(message, id: id, record: record, reason: .remote)
            default: try await respond(to: message, code: 405, reason: "Method Not Allowed")
            }
        } catch SessionTimer.NegotiationError.intervalTooSmall(let minimum) {
            _ = try? await respond(to: message, code: 422, reason: "Session Interval Too Small",
                                  headers: [.init("Min-SE", String(minimum))])
        } catch {
            if method != "ACK", generation == connectionGeneration {
                _ = try? await respond(to: message, code: 488, reason: "Not Acceptable Here")
            }
        }
    }

    private func acknowledgeTermination(_ request: SIPMessage, id: UUID, record: Dialog, reason: SIPCallEndReason) async {
        // BYE on an early dialog also needs a final response to the outstanding INVITE.
        // A CANCEL received after the final response has no effect on the dialog.
        let pending = !record.call.outgoing && [.incoming, .ringing].contains(record.call.phase)
        if pending { dialogs.records[id]?.call.lastStatus = 487 }
        if pending || request.method == "BYE" { finish(id, reason: reason) }
        let generation = connectionGeneration
        _ = try? await respond(to: request, code: 200, reason: "OK", to: request.method == "CANCEL" ? record.localHeader : nil)
        if pending, generation == connectionGeneration {
            _ = try? await respond(to: record.invite, code: 487, reason: "Request Terminated", to: record.localHeader)
        }
    }

    private func receiveMessageWaiting(_ message: SIPMessage) async throws {
        guard let handler = account.onMessageWaiting else {
            try await respond(to: message, code: 405, reason: "Method Not Allowed")
            return
        }
        guard message.values(for: "Event").count == 1,
              Self.headerValue("Event", in: message) == "message-summary" else {
            try await respond(to: message, code: 489, reason: "Bad Event",
                              headers: [.init("Allow-Events", "message-summary")])
            return
        }
        // A late notification on a shared transport must not update the next account.
        guard acceptsAccountRequests, case .request(_, let target) = message.startLine,
              target.user == account.identity.user,
              let to = message["To"], Self.parameter("tag", in: to) == nil,
              (try? Self.addressURI(to))?.user == account.identity.user,
              message.values(for: "Subscription-State").count == 1,
              Self.headerValue("Subscription-State", in: message) == "terminated" else {
            try await respond(to: message, code: 481, reason: "Subscription Does Not Exist")
            return
        }
        guard message.values(for: "Content-Type").count == 1,
              Self.headerValue("Content-Type", in: message) == "application/simple-message-summary" else {
            try await respond(to: message, code: 415, reason: "Unsupported Media Type",
                              headers: [.init("Accept", "application/simple-message-summary")])
            return
        }
        guard let count = Self.newVoiceMessageCount(in: message.body) else {
            try await respond(to: message, code: 400, reason: "Invalid Message Summary")
            return
        }
        // Only cache a successful acknowledgement on the flow that received the notification.
        let generation = connectionGeneration
        try await respond(to: message, code: 200, reason: "OK")
        if acceptsAccountRequests, generation == connectionGeneration { handler(count) }
    }

    private static func headerValue(_ name: String, in message: SIPMessage) -> String? {
        message[name]?.split(separator: ";", omittingEmptySubsequences: false).first?
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static func newVoiceMessageCount(in body: Data) -> Int? {
        guard body.count <= 4_096, let text = String(data: body, encoding: .utf8),
              !text.contains("\0") else { return nil }
        let fields = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .prefix(while: { !$0.isEmpty })
            .map { $0.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false) }
        guard let status = fields.first, status.count == 2,
              status[0].trimmingCharacters(in: .whitespaces).lowercased() == "messages-waiting",
              ["yes", "no"].contains(status[1].trimmingCharacters(in: .whitespaces).lowercased()) else { return nil }
        let voice = fields.dropFirst().filter {
            $0[0].trimmingCharacters(in: .whitespaces).lowercased() == "voice-message"
        }
        guard voice.count == 1, voice[0].count == 2,
              let match = voice[0][1].wholeMatch(of: #/[ \t]*([0-9]+)[ \t]*/[ \t]*([0-9]+)[ \t]*(?:\([ \t]*([0-9]+)[ \t]*/[ \t]*([0-9]+)[ \t]*\)[ \t]*)?/#),
              let newCount = UInt32(match.1), UInt32(match.2) != nil else { return nil }
        if let newUrgent = match.3, let oldUrgent = match.4 {
            guard UInt32(newUrgent) != nil, UInt32(oldUrgent) != nil else { return nil }
        }
        return Int(exactly: newCount)
    }

    private func baseResponse(to request: SIPMessage, code: Int, reason: String, to: String?) -> SIPMessage {
        var response = SIPMessage(.response(status: code, reason: reason))
        response.headers = request.headers.filter { ["via", "from", "to", "call-id", "cseq", "record-route"].contains(SIPHeader.canonical($0.name)) }
        if let to { response["To"] = to }
        else if code > 100, let address = response["To"], Self.parameter("tag", in: address) == nil {
            response["To"] = address + ";tag=" + UUID().uuidString
        }
        response["User-Agent"] = account.userAgent; response["Allow"] = allowedMethods
        return response
    }

    func cacheTerminatedInvite(_ record: Dialog) {
        guard let key = Self.transactionKey(record.invite) else { return }
        let response = baseResponse(to: record.invite, code: 487, reason: "Request Terminated", to: record.localHeader)
        transactions.serverCache[key] = CachedResponse(message: response, expires: .now + .seconds(64))
    }

    @discardableResult
    func respond(to request: SIPMessage, code: Int, reason: String, to: String? = nil,
                         description: SessionDescription? = nil, unsupported: [String] = [],
                         headers: [SIPHeader] = []) async throws -> SIPMessage {
        var response = baseResponse(to: request, code: code, reason: reason, to: to)
        if !unsupported.isEmpty { response["Unsupported"] = unsupported.joined(separator: ", ") }
        if (200...299).contains(code), let method = request.method, SessionTimer.methods.contains(method) {
            response["Contact"] = try contact()
            response["Supported"] = "timer"
        }
        response.headers += headers
        if let description { response.body = try description.encoded(); response["Content-Type"] = "application/sdp" }
        guard let transport else { throw SIPKitError.transport("No active SIP transport") }
        let key = Self.transactionKey(request)
        let prior = key.flatMap { transactions.serverCache[$0] }
        let generation = connectionGeneration
        if let key {
            // An unanswered INVITE may stay live beyond the normal transaction cache.
            let lifetime = request.method == "INVITE" && code < 200
                ? max(.seconds(64), account.inviteRingingTimeout) : .seconds(64)
            transactions.serverCache[key] = CachedResponse(message: response, expires: .now + lifetime)
        }
        do { try await sendWithDeadline(response, over: transport) }
        catch {
            let terminalDecision = request.method == "BYE" || request.method == "CANCEL" || (request.method == "INVITE" && code >= 300)
            if !terminalDecision, connectionGeneration == generation, let key, transactions.serverCache[key]?.message == response {
                // A failed 180 leaves the original 100 in force for a retransmission.
                // Never restore a provisional response after a failed final answer.
                transactions.serverCache[key] = code < 200 ? prior : nil
            }
            throw error
        }
        guard connectionGeneration == generation else { throw CancellationError() }
        return response
    }
}
