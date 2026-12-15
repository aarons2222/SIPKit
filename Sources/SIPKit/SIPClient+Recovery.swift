import Foundation

extension SIPClient {
    /// Reopen TLS and registration while retaining confirmed dialogs. The application then
    /// relocates each RTP endpoint and calls renegotiate(); it owns route-change policy.
    public func reconnect(preservingIncomingCalls: Bool = false) async throws {
        try requireUsableClient()
        if let operation = reconnectOperation { _ = try await operation.value; return }
        // A network notification must not cancel the registrar's removal transaction.
        if let removal = registrationContext.operation, !registrationContext.operationEnabled {
            try await removal.value
            return
        }
        if !calls.isEmpty { setRegistrationIntent(true) }
        let token = UUID(), intent = registrationContext.intent; reconnectOperationID = token
        let operation = Task {
            try Task.checkCancellation()
            return try await self.performReconnect(intent: intent, preservingIncomingCalls: preservingIncomingCalls)
        }
        reconnectOperation = operation; defer { if reconnectOperationID == token { reconnectOperation = nil } }
        _ = try await operation.value
    }
    private func performReconnect(intent: UUID, preservingIncomingCalls: Bool) async throws -> RecoveryResult {
        guard registrationContext.intent == intent else { throw CancellationError() }
        // The INVITE can reach this actor after the app checks its mirrored call inventory.
        if preservingIncomingCalls, connectionInfo != nil, calls.contains(where: {
            !$0.outgoing && [.incoming, .ringing, .connecting].contains($0.phase)
        }) { return .preserved }
        connectionOperationID = UUID(); connectionOperation?.cancel(); connectionOperation = nil
        cancelRegistrationSchedule()
        let registration = registrationContext.operation
        registrationContext.operationID = UUID(); registrationContext.operation = nil; registration?.cancel()
        let old = transport; transport = nil; connectionInfo = nil; connectionGeneration = UUID()
        receiveTask?.cancel(); receiveTask = nil
        failTransactions(SIPKitError.transport("TLS connection is being replaced"))
        failWrites(SIPKitError.transport("TLS connection is being replaced"))
        for id in Array(dialogs.records.keys) where dialogs.records[id]?.endedAt == nil { prepareForRecovery(id) }
        await old?.close(); _ = try? await registration?.value
        try Task.checkCancellation()
        guard registrationContext.intent == intent else { throw CancellationError() }
        if registrationContext.desired {
            try await changeRegistration(enabled: true, forceRefresh: true)
            return .registered
        }
        try await connectForRegistration()
        return .connected
    }

    func connectionLost(_ reason: String, generation: UUID) async {
        guard generation == connectionGeneration else { return }
        let old = transport; transport = nil; connectionInfo = nil; connectionGeneration = UUID()
        cancelRegistrationSchedule(); failTransactions(SIPKitError.transport(reason))
        failWrites(SIPKitError.transport(reason))
        for id in Array(dialogs.records.keys) where dialogs.records[id]?.endedAt == nil { prepareForRecovery(id) }
        emit(.registration(.failed(reason))); emit(.disconnected(reason))
        if registrationContext.desired, registrationContext.operation == nil { scheduleRegistrationRetry() }
        await old?.close()
    }
    private func prepareForRecovery(_ id: UUID) {
        guard var record = dialogs.records[id], record.endedAt == nil else { return }
        guard record.established, [.active, .recovering].contains(record.call.phase), record.awaitingACK == nil else {
            finish(id, reason: .failure("Connection lost before the dialog could be recovered")); return
        }
        record.call.phase = .recovering; record.offerPending = false; record.negotiationGeneration = UUID()
        if record.recoveryDeadline == nil {
            record.recoveryDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                await self?.expireRecovery(id)
            }
        }
        dialogs.records[id] = record; emit(.callChanged(record.call))
    }
    private func expireRecovery(_ id: UUID) {
        guard dialogs.records[id]?.call.phase == .recovering else { return }
        failEstablishedDialog(id, reason: "Connection recovery timed out")
    }
}
